import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../models/connection_status.dart';
import '../models/message.dart';
import 'chat_service.dart';
import 'history_api.dart';

/// 一個房間的 Provider 參數：誰（me）在哪個房間（roomId）。Record 有值相等，可以直接當 family 的 key。
typedef ChatArgs = ({String me, String roomId});

/// 聊天室畫面需要的「控制狀態」。訊息列表不放這裡，它直接來自 DB 的 Stream（見下方 Provider）。
class ChatRoomState {
  const ChatRoomState({this.limit = HistoryApi.pageSize, this.loadingOlder = false});

  /// 本地查詢視窗大小（兩段式分頁的第一段：先擴大它，本地不夠才打 API）
  final int limit;
  final bool loadingOlder;

  ChatRoomState copyWith({int? limit, bool? loadingOlder}) {
    return ChatRoomState(limit: limit ?? this.limit, loadingOlder: loadingOlder ?? this.loadingOlder);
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

  // TODO(第 9 堂) ④ 進房定位第一則未讀：center key + 分隔線 +「跳到最新 ↓」
  //   這裡：在 ChatRoomState 加 ready / firstUnreadSeq / unreadAbove，新增 open()（build() 用 Future.microtask 呼叫）：
  //   先補洞，再用 room.myReadSeq 判斷第一則未讀在不在本地（store.hasSeq），在的話用 store.countFrom 把 limit 開大。
  //   提示：open() 先補洞，再判斷第一則未讀在不在本地。本地查詢視窗（limit）要夠大，才裝得下從 #51 到最新。
  //   不在本地：停在最底，提示上方還有幾則未讀。

  @override
  ChatRoomState build() {
    service = ref.read(chatServiceProvider(me)).requireValue;
    // 進房：開始收這個房間的訊息
    _sub = service.socket.events
        .where((e) => e['type'] == 'message' && e['room_id'] == roomId)
        .listen((e) => service.store.upsertFromServer([Message.fromServer(e)]));
    // 有網路就補資料：fireImmediately 讓「進房時已經連著」也會補一次，之後每次重連再補
    ref.listen(connectionStatusProvider(me), (_, status) => _onStatusChanged(status), fireImmediately: true);
    ref.onDispose(_dispose);
    return const ChatRoomState();
  }

  /// 只對「開著的房間」補洞（只有開著的房間才有 ChatController）；其他房間點進來時再補
  void _onStatusChanged(ConnectionStatus status) {
    if (status != ConnectionStatus.connected) return;
    _sync().catchError((Object _) {}); // 補洞失敗不影響聊天，下次重連再補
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

  // TODO(第 9 堂) ① 回報已讀：可見最大 seq → Debounce 500ms → {"type":"read","room_id","seq"}
  //   這裡：onVisibleMaxSeq(seq)：只往前推，Debounce 500ms 後呼叫 service.reportRead；
  //   斷線時沒報出去的、離開前最後看到的，也要補報（_onStatusChanged / _dispose）。
  //   提示：SeqTracker 包住每個氣泡，捲動時算出中心點在畫面內的最大 seq。
  //   水位線只能往前推：在哪幾個地方擋？送不出去（斷線）的話，本地水位線要不要先前進？

  void _dispose() {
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
