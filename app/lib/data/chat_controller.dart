import 'dart:async';
import 'dart:math';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../models/connection_status.dart';
import '../models/message.dart';
import 'chat_service.dart';
import 'history_api.dart';

/// 一個房間的 Provider 參數：誰（me）在哪個房間（roomId）。Record 有值相等，可以直接當 family 的 key。
typedef ChatArgs = ({String me, String roomId});

/// 聊天室畫面需要的「控制狀態」。訊息列表與已讀不放這裡，它們直接來自 DB 的 Stream（見下方 Provider）。
class ChatRoomState {
  const ChatRoomState({
    this.limit = HistoryApi.pageSize,
    this.loadingOlder = false,
    this.ready = false,
    this.firstUnreadSeq,
    this.unreadAbove = 0,
  });

  /// 本地查詢視窗大小（兩段式分頁的第一段：先擴大它，本地不夠才打 API）
  final int limit;
  final bool loadingOlder;

  /// open() 做完了（補資料、決定畫面從哪開始）。之前畫面只顯示轉圈
  final bool ready;

  /// 進房時的第一則未讀（本地有這則才定位；null = 不用定位）
  final int? firstUnreadSeq;

  /// 第一則未讀不在本地（新裝置）：停在底部，提示上方還有幾則未讀
  final int unreadAbove;

  ChatRoomState copyWith({int? limit, bool? loadingOlder, bool? ready, int? firstUnreadSeq, int? unreadAbove}) {
    return ChatRoomState(
      limit: limit ?? this.limit,
      loadingOlder: loadingOlder ?? this.loadingOlder,
      ready: ready ?? this.ready,
      firstUnreadSeq: firstUnreadSeq ?? this.firstUnreadSeq,
      unreadAbove: unreadAbove ?? this.unreadAbove,
    );
  }
}

/// 一個房間一個（autoDispose：離開聊天頁自動清理）。單向資料流：
///   UI ──send()──▶ DB(sending) ──▶ WS
///   WS / REST ──寫入──▶ DB ──Stream(Provider)──▶ UI
class ChatController extends Notifier<ChatRoomState> {
  ChatController(this.args);

  final ChatArgs args;

  String get me => args.me;
  String get roomId => args.roomId;

  /// App 層級的 ChatService（_Boot 等它建好才會進到聊天室，所以這裡一定有值）。
  /// 存成欄位：onDispose 時不能再用 ref 去拿
  late ChatService service;

  bool _noMoreHistory = false;
  final _uuid = const Uuid();
  StreamSubscription<Map<String, dynamic>>? _sub;
  Timer? _readDebounce;
  int _visibleMaxSeq = 0;

  bool get _connected => service.socket.status.value == ConnectionStatus.connected;

  @override
  ChatRoomState build() {
    service = ref.read(chatServiceProvider(me)).requireValue;
    _sub = service.socket.events
        .where((e) => e['type'] == 'message' && e['room_id'] == roomId)
        .listen((e) => service.store.upsertFromServer([Message.fromServer(e)]));
    ref.listen(connectionStatusProvider(me), (_, status) => _onStatusChanged(status));
    ref.onDispose(_dispose);
    // 等 build() 回傳初始 state 後再開始，避免在 build() 內同步修改 state
    Future.microtask(open);
    return const ChatRoomState();
  }

  /// 進房：補資料（有網路才補）→ 決定畫面從哪開始
  Future<void> open() async {
    int? firstUnreadSeq;
    var limit = state.limit;
    var unreadAbove = 0;
    try {
      final myRead = (await service.store.room(roomId))?.myReadSeq ?? 0;
      if (_connected) {
        try {
          await _sync().timeout(const Duration(seconds: 4));
        } catch (_) {
          // 補不到就先看本地的
        }
      }
      final roomLast = (await service.store.room(roomId))?.lastSeq ?? 0;
      final lastSeq = max(roomLast, await service.store.latestSeq(roomId) ?? 0);
      if (lastSeq > myRead) {
        final first = myRead + 1;
        if (await service.store.hasSeq(roomId, first)) {
          firstUnreadSeq = first;
          limit = max(HistoryApi.pageSize, await service.store.countFrom(roomId, first) + 20);
        } else {
          unreadAbove = lastSeq - myRead;
        }
      }
    } finally {
      if (ref.mounted) {
        state = state.copyWith(ready: true, limit: limit, firstUnreadSeq: firstUnreadSeq, unreadAbove: unreadAbove);
      }
    }
  }

  void _onStatusChanged(ConnectionStatus status) {
    if (status != ConnectionStatus.connected) return;
    _sync().catchError((Object _) {}); // 補洞失敗不影響聊天，下次重連再補
    if (_visibleMaxSeq > 0) service.reportRead(roomId, _visibleMaxSeq); // 斷線時沒報出去的已讀
  }

  /// 本地是空的 → 抓最新一頁（第 6 堂）；不是空的 → 從 cursor 往後一頁頁補到底（第 7 堂）。
  /// DB 不空時不能抓最新一頁：中間會出現 App 不知道的斷層。
  Future<void> _sync() async {
    final store = service.store;
    if (await store.latestSeq(roomId) == null) {
      await store.upsertFromServer(await service.api.fetchMessages(roomId));
      return;
    }
    var cursor = await store.syncCursor(roomId, me) ?? 0;
    while (true) {
      final page = await service.api.fetchMessages(roomId, afterSeq: cursor, limit: 100);
      await store.upsertFromServer(page);
      if (page.length < 100) break;
      cursor = page.last.seq!;
    }
  }

  // ───────────── 發送 ─────────────

  Future<void> send(String text) => service.send(
    Message(
      clientMsgId: _uuid.v4(),
      roomId: roomId,
      sender: me,
      text: text,
      ts: DateTime.now().millisecondsSinceEpoch,
      status: MessageStatus.sending,
    ),
  );

  Future<void> retry(Message msg) => service.retry(msg);

  // ───────────── 兩段式分頁：先擴大本地視窗，本地不夠才以最舊 seq 打 before_seq ─────────────

  Future<void> loadOlder() async {
    if (state.loadingOlder || _noMoreHistory) return;
    state = state.copyWith(loadingOlder: true);
    try {
      final store = service.store;
      if (await store.count(roomId) > state.limit) {
        state = state.copyWith(limit: state.limit + HistoryApi.pageSize); // 第一段：本地還有，免打 API
        return;
      }
      final oldest = await store.oldestSeq(roomId);
      if (oldest == null || oldest <= 1) {
        _noMoreHistory = true; // seq 從 1 開始連續：最舊就是 1
        return;
      }
      final page = await service.api.fetchMessages(roomId, beforeSeq: oldest);
      if (page.length < HistoryApi.pageSize) _noMoreHistory = true;
      await store.upsertFromServer(page);
      if (ref.mounted) state = state.copyWith(limit: state.limit + page.length);
    } catch (_) {
      // 網路失敗：下次滑到頂再試
    } finally {
      if (ref.mounted) state = state.copyWith(loadingOlder: false);
    }
  }

  // ───────────── 已讀：畫面上真的看到才算，Debounce 500ms 回報 ─────────────

  void onVisibleMaxSeq(int seq) {
    if (seq <= _visibleMaxSeq) return; // 只往前推
    _visibleMaxSeq = seq;
    _readDebounce?.cancel();
    _readDebounce = Timer(const Duration(milliseconds: 500), () => service.reportRead(roomId, _visibleMaxSeq));
  }

  void _dispose() {
    _readDebounce?.cancel();
    if (_visibleMaxSeq > 0) service.reportRead(roomId, _visibleMaxSeq); // 離開前把最後看到的報出去
    _sub?.cancel();
  }
}

final chatControllerProvider = NotifierProvider.autoDispose.family<ChatController, ChatRoomState, ChatArgs>(
  ChatController.new,
);

/// 訊息列表（最新在前）：直接接 DB 的 Stream。limit 變大就重新訂閱、重新查詢。
final messagesProvider = StreamProvider.autoDispose.family<List<Message>, ChatArgs>((ref, args) {
  final limit = ref.watch(chatControllerProvider(args).select((s) => s.limit));
  return ref.watch(chatServiceProvider(args.me)).requireValue.store.watchMessages(args.roomId, limit);
});

/// 每個人的已讀水位線（user → seq）
final readsProvider = StreamProvider.autoDispose.family<Map<String, int>, ChatArgs>((ref, args) {
  return ref.watch(chatServiceProvider(args.me)).requireValue.store.watchReads(args.roomId);
});
