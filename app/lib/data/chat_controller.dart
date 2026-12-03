import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../config.dart';
import '../models/connection_status.dart';
import '../models/message.dart';
import 'chat_socket.dart';
import 'history_api.dart';
import 'local_message_store.dart';

/// 聊天室畫面需要的控制狀態。訊息列表不放這裡：DB 才是唯一來源，見 [messagesProvider]
class ChatState {
  const ChatState({
    this.status = ConnectionStatus.disconnected,
    this.limit = HistoryApi.pageSize,
    this.loadingOlder = false,
  });

  /// 連線狀態：從 [ChatSocket.status] 轉過來（連線橫幅已經接好）
  final ConnectionStatus status;

  /// 本地查詢視窗大小（兩段式分頁的第一段：先擴大它，本地不夠才打 API）
  final int limit;
  final bool loadingOlder;

  ChatState copyWith({ConnectionStatus? status, int? limit, bool? loadingOlder}) {
    return ChatState(
      status: status ?? this.status,
      limit: limit ?? this.limit,
      loadingOlder: loadingOlder ?? this.loadingOlder,
    );
  }
}

/// 單向資料流：
///   UI ──send()──▶ DB(sending) ──▶ WS
///   WS ──寫入──▶ DB ──Stream(messagesProvider)──▶ UI
class ChatController extends Notifier<ChatState> {
  ChatController(this.me);

  /// 我的名字（也是連線身分）
  final String me;

  late ChatSocket socket;

  /// 本地 DB（SSOT）：UI 只看它，WS 只寫它。
  /// _Boot 等 DB 開好才會進到聊天室，所以這裡一定有值
  late LocalMessageStore store;
  late HistoryApi api;

  static const ackTimeout = Duration(seconds: 5);
  final _ackTimers = <String, Timer>{};
  final _uuid = const Uuid();
  bool _noMoreHistory = false;

  @override
  ChatState build() {
    store = ref.read(localMessageStoreProvider(me)).requireValue;
    api = HistoryApi(me);
    final socket = this.socket = ChatSocket(wsUrl(me));
    // socket.status 是 ValueNotifier：監聽它，轉成 state.status
    // 每次連上（包含 App 剛啟動）：補收 + 補送
    void onStatus() {
      state = state.copyWith(status: socket.status.value);
      if (socket.status.value != ConnectionStatus.connected) return;
      _sync();
      _flushOutbox();
    }

    socket.status.addListener(onStatus);
    final sub = socket.events.listen(_onEvent);
    ref.onDispose(() {
      for (final t in _ackTimers.values) {
        t.cancel();
      }
      socket.status.removeListener(onStatus);
      sub.cancel();
      socket.dispose();
    });
    // 等 build() 回傳初始 state 後再開始連線，避免在 build() 內同步修改 state
    Future.microtask(connect);
    return const ChatState();
  }

  void connect() => socket.connect();

  // TODO(課後挑戰) 重連時只抓最新一頁，不再從 cursor 一路補到底；跟本地接不上的地方就是洞

  /// 本地是空的 → 抓最新一頁（第 6 堂）；不是空的 → 從 cursor 往後一頁頁補到底（Delta Sync）。
  /// DB 不空時不能抓最新一頁：中間會出現 App 不知道的斷層。
  Future<void> _sync() async {
    try {
      if (await store.latestSeq() == null) {
        await store.upsertFromServer(await api.fetch());
        return;
      }
      var cursor = await store.syncCursor(me) ?? 0;
      while (true) {
        final page = await api.fetch(afterSeq: cursor, limit: 100);
        await store.upsertFromServer(page);
        if (page.length < 100) break;
        cursor = page.last.seq!;
      }
    } catch (_) {
      // 補洞失敗不影響聊天，下次重連再補
    }
  }

  /// Outbox：sending 與 failed 都補送，依建立時間、帶原本的 clientMsgId（冪等，不怕重複）
  Future<void> _flushOutbox() async {
    for (final m in await store.unsent()) {
      if (!ref.mounted) return; // 離開聊天頁了，不要再送
      await retry(m);
    }
  }

  // ───────────── 發送：Optimistic UI + ACK + 冪等 ─────────────

  Future<void> send(String text) async {
    final msg = Message(
      clientMsgId: _uuid.v4(),
      sender: me,
      text: text,
      ts: DateTime.now().millisecondsSinceEpoch,
      status: MessageStatus.sending,
    );
    await store.insertPending(msg); // 不等 Server，先上螢幕
    _transmit(msg);
  }

  /// 重試帶「同一個」clientMsgId → Server 去重，不會讓對方看到兩則
  Future<void> retry(Message msg) async {
    await store.updatePendingStatus(msg.clientMsgId, MessageStatus.sending);
    _transmit(msg);
  }

  void _transmit(Message msg) {
    socket.send({'type': 'send', 'client_msg_id': msg.clientMsgId, 'sender': msg.sender, 'text': msg.text});
    _ackTimers[msg.clientMsgId]?.cancel();
    _ackTimers[msg.clientMsgId] = Timer(ackTimeout, () {
      _ackTimers.remove(msg.clientMsgId);
      store.updatePendingStatus(msg.clientMsgId, MessageStatus.failed);
    });
  }

  // ───────────── 接收：一律寫進 DB ─────────────

  void _onEvent(Map<String, dynamic> json) {
    switch (json['type']) {
      case 'ack':
        final id = json['client_msg_id'] as String;
        _ackTimers.remove(id)?.cancel();
        store.markSent(id, seq: json['seq'] as int, ts: json['ts'] as int);
      case 'message':
        store.upsertFromServer([Message.fromServer(json)]);
    }
  }

  // TODO(課後挑戰) 滑到最新那一段的邊緣（洞的上緣）才用 before_seq 補那一段，補完跟下面的區段合併

  /// 快捲到頂時由 UI 呼叫。兩段式分頁：先擴大本地視窗，本地不夠才以最舊 seq 打 before_seq
  Future<void> loadOlder() async {
    if (state.loadingOlder || _noMoreHistory) return;
    state = state.copyWith(loadingOlder: true);
    try {
      if (await store.count() > state.limit) {
        if (ref.mounted) state = state.copyWith(limit: state.limit + HistoryApi.pageSize); // 第一段：本地還有，免打 API
        return;
      }
      final oldest = await store.oldestSeq();
      if (oldest == null || oldest <= 1) {
        _noMoreHistory = true; // seq 從 1 開始連續：最舊就是 1
        return;
      }
      final page = await api.fetch(beforeSeq: oldest);
      if (page.length < HistoryApi.pageSize) _noMoreHistory = true;
      await store.upsertFromServer(page);
      if (ref.mounted) state = state.copyWith(limit: state.limit + page.length);
    } catch (_) {
      // 網路失敗：下次滑到頂再試
    } finally {
      if (ref.mounted) state = state.copyWith(loadingOlder: false);
    }
  }
}

/// 以使用者名稱為參數的聊天室 Controller Provider（autoDispose：離開聊天頁自動清理）
final chatControllerProvider = NotifierProvider.autoDispose.family<ChatController, ChatState, String>(
  ChatController.new,
);

/// 本地 DB：每個名字一個檔。_Boot 一直 watch 著它，DB 開好之前只顯示轉圈
final localMessageStoreProvider = FutureProvider.autoDispose.family<LocalMessageStore, String>(
  (ref, me) => LocalMessageStore.open(me),
);

/// 訊息列表（最新在前）：直接接 DB 的 Stream，只看本地最新的 limit 則。limit 變大就重新訂閱、重新查詢。
final messagesProvider = StreamProvider.autoDispose.family<List<Message>, String>((ref, me) {
  final limit = ref.watch(chatControllerProvider(me).select((s) => s.limit));
  return ref.watch(localMessageStoreProvider(me)).requireValue.watchMessages(limit);
});
