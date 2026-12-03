import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../models/connection_status.dart';
import '../models/message.dart';
import 'chat_service.dart';
import 'history_api.dart';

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

// TODO(第 8 堂) ② 連線搬到 App 層級：ChatService 管 ACK / 逾時 / 補送，ChatController 每房一個
//   這裡：ChatController 改成每個房間一個（吃 ChatArgs (me, roomId)，Provider 的 family 參數也改成 ChatArgs），
//   只處理自己房間的 message（依 room_id 過濾）；送出時帶 room_id，ACK / 逾時 / 補送交給 ChatService
//   提示：只收 room_id 是自己的 message。ACK 為什麼不用看 room_id？
// TODO(第 8 堂) 重連時只對「開著的房間」補洞，其他房間點進去再補
//   做法：ChatController 每房一個，在 build() 用 ref.listen(connectionStatusProvider(me), ...) 只對自己這間房 _sync；
//   補送（outbox）交給 ChatService（目前也在這裡 _flushOutbox）

/// 單向資料流：
///   UI ──send()──▶ DB(sending) ──▶ WS
///   WS ──寫入──▶ DB ──Stream(Provider)──▶ UI
class ChatController extends Notifier<ChatRoomState> {
  ChatController(this.me);

  /// 我的名字（也是連線身分）
  final String me;

  /// App 層級的 ChatService（_Boot 等它建好才會進到聊天室，所以這裡一定有值）。
  /// 存成欄位：onDispose 時不能再用 ref 去拿
  late ChatService service;

  static const ackTimeout = Duration(seconds: 5);
  final _ackTimers = <String, Timer>{};
  final _uuid = const Uuid();
  StreamSubscription<Map<String, dynamic>>? _sub;
  bool _noMoreHistory = false;

  @override
  ChatRoomState build() {
    service = ref.read(chatServiceProvider(me)).requireValue;
    _sub = service.socket.events.listen(_onEvent);
    // 每次連上（包含進頁面時已經連著）：補收 + 補送
    ref.listen(connectionStatusProvider(me), (_, status) => _onStatusChanged(status), fireImmediately: true);
    ref.onDispose(_dispose);
    return const ChatRoomState();
  }

  void _onStatusChanged(ConnectionStatus status) {
    if (status != ConnectionStatus.connected) return;
    _sync();
    _flushOutbox();
  }

  /// 本地是空的 → 抓最新一頁（第 6 堂）；不是空的 → 從 cursor 往後一頁頁補到底（Delta Sync）。
  /// DB 不空時不能抓最新一頁：中間會出現 App 不知道的斷層。
  Future<void> _sync() async {
    final store = service.store;
    try {
      if (await store.latestSeq() == null) {
        await store.upsertFromServer(await service.api.fetch());
        return;
      }
      var cursor = await store.syncCursor(me) ?? 0;
      while (true) {
        final page = await service.api.fetch(afterSeq: cursor, limit: 100);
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
    for (final m in await service.store.unsent()) {
      await retry(m);
    }
  }

  // ───────────── 發送：Optimistic UI + ACK + 冪等 ─────────────

  // TODO(第 8 堂) ③ Message 加 roomId，送出帶 room_id；查詢、分頁、補洞都加房間條件
  //   這裡：send / _transmit 帶 room_id；_sync、loadOlder 的查詢與 API 都加房間條件
  Future<void> send(String text) async {
    final msg = Message(
      clientMsgId: _uuid.v4(),
      sender: me,
      text: text,
      ts: DateTime.now().millisecondsSinceEpoch,
      status: MessageStatus.sending,
    );
    await service.store.insertPending(msg); // 不等 Server，先上螢幕
    _transmit(msg);
  }

  /// 重試帶「同一個」clientMsgId → Server 去重，不會讓對方看到兩則
  Future<void> retry(Message msg) async {
    await service.store.updatePendingStatus(msg.clientMsgId, MessageStatus.sending);
    _transmit(msg);
  }

  void _transmit(Message msg) {
    service.socket.send({'type': 'send', 'client_msg_id': msg.clientMsgId, 'sender': msg.sender, 'text': msg.text});
    _ackTimers[msg.clientMsgId]?.cancel();
    _ackTimers[msg.clientMsgId] = Timer(ackTimeout, () {
      _ackTimers.remove(msg.clientMsgId);
      service.store.updatePendingStatus(msg.clientMsgId, MessageStatus.failed);
    });
  }

  // ───────────── 接收：一律寫進 DB ─────────────

  void _onEvent(Map<String, dynamic> json) {
    switch (json['type']) {
      case 'ack':
        final id = json['client_msg_id'] as String;
        _ackTimers.remove(id)?.cancel();
        service.store.markSent(id, seq: json['seq'] as int, ts: json['ts'] as int);
      case 'message':
        service.store.upsertFromServer([Message.fromServer(json)]);
    }
  }

  /// 快捲到頂時由 UI 呼叫。兩段式分頁：先擴大本地視窗，本地不夠才以最舊 seq 打 before_seq
  Future<void> loadOlder() async {
    if (state.loadingOlder || _noMoreHistory) return;
    state = state.copyWith(loadingOlder: true);
    try {
      final store = service.store;
      if (await store.count() > state.limit) {
        state = state.copyWith(limit: state.limit + HistoryApi.pageSize); // 第一段：本地還有，免打 API
        return;
      }
      final oldest = await store.oldestSeq();
      if (oldest == null || oldest <= 1) {
        _noMoreHistory = true; // seq 從 1 開始連續：最舊就是 1
        return;
      }
      final page = await service.api.fetch(beforeSeq: oldest);
      if (page.length < HistoryApi.pageSize) _noMoreHistory = true;
      await store.upsertFromServer(page);
      if (ref.mounted) state = state.copyWith(limit: state.limit + page.length);
    } catch (_) {
      // 網路失敗：下次滑到頂再試
    } finally {
      if (ref.mounted) state = state.copyWith(loadingOlder: false);
    }
  }

  void _dispose() {
    for (final t in _ackTimers.values) {
      t.cancel();
    }
    _sub?.cancel();
  }
}

final chatControllerProvider = NotifierProvider.autoDispose.family<ChatController, ChatRoomState, String>(
  ChatController.new,
);

/// 訊息列表（最新在前）：直接接 DB 的 Stream。limit 變大就重新訂閱、重新查詢。
final messagesProvider = StreamProvider.autoDispose.family<List<Message>, String>((ref, me) {
  final limit = ref.watch(chatControllerProvider(me).select((s) => s.limit));
  return ref.watch(chatServiceProvider(me)).requireValue.store.watchMessages(limit);
});
