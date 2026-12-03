import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../config.dart';
import '../models/message.dart';
import '../models/room.dart';
import 'chat_socket.dart';
import 'history_api.dart';
import 'local_message_store.dart';

/// App 層級（全 App 一條 WS）：
/// - 發送 / ACK / 逾時 / 補送（outbox）：ACK 只看 client_msg_id，跟哪個房間、房間有沒有開著無關
/// - 房間列表：連上就重拉 GET /rooms；room_added 新增；任何房間的新訊息更新預覽
/// 訊息本身由開著的那個房間的 ChatController 寫進 DB（沒開的房間只更新預覽，點進去再補洞）。
// TODO(第 9 堂) ② 收到 read 寫進 reads 表；自己的訊息顯示「已讀」/「已讀 N」
//   這裡：_onEvent 收到 {"type":"read"} 時寫進 DB（store.setRead）
//   提示：GET /rooms 回來的 reads（每個人讀到哪）也要寫進去。
//   收到的 read 是自己的呢？講師把你的水位線設回去的時候，要不要照收？
// TODO(第 9 堂) ① 回報已讀：可見最大 seq → Debounce 500ms → {"type":"read","room_id","seq"}
//   這裡：reportRead(roomId, seq)：只往前推，經 WS 回報；送得出去才推進本地水位線（store.advanceMyRead）
//   提示：水位線只能往前推：在哪幾個地方擋？送不出去（斷線）的話，本地水位線要不要先前進？
class ChatService {
  ChatService({required this.me, required this.store, HistoryApi? api})
    : api = api ?? HistoryApi(),
      socket = ChatSocket(wsUrl(me));

  final String me;
  final LocalMessageStore store;
  final HistoryApi api;
  final ChatSocket socket;

  static const ackTimeout = Duration(seconds: 5);
  final _ackTimers = <String, Timer>{};
  StreamSubscription<Map<String, dynamic>>? _sub;

  void start() {
    _sub = socket.events.listen(_onEvent);
    socket.status.addListener(_onStatusChanged);
    socket.connect();
  }

  // ───────────── 發送：Optimistic UI + ACK + 冪等 ─────────────

  Future<void> send(Message msg) async {
    await store.insertPending(msg); // 不等 Server，先上螢幕
    _transmit(msg);
  }

  /// 重試帶「同一個」clientMsgId → Server 去重，不會洗版
  Future<void> retry(Message msg) async {
    await store.updatePendingStatus(msg.clientMsgId, MessageStatus.sending);
    _transmit(msg);
  }

  void _transmit(Message msg) {
    socket.send({'type': 'send', 'client_msg_id': msg.clientMsgId, 'room_id': msg.roomId, 'text': msg.text});
    _ackTimers[msg.clientMsgId]?.cancel();
    _ackTimers[msg.clientMsgId] = Timer(ackTimeout, () {
      _ackTimers.remove(msg.clientMsgId);
      store.updatePendingStatus(msg.clientMsgId, MessageStatus.failed);
    });
  }

  // ───────────── 每次連上（含 App 剛啟動）：重拉房間列表 + 補送 ─────────────

  Future<void> _onStatusChanged() async {
    if (socket.status.value != ConnectionStatus.connected) return;
    // 先拉完房間再補送：從第 7 堂升上來的舊訊息 room_id 還是 ''，要等 adoptLegacyMessages 歸位，
    // 不然補送會帶 room_id: ''，被 Server 回「房間不存在」
    await _syncRooms();
    await _flushOutbox();
  }

  Future<void> _syncRooms() async {
    try {
      final json = await api.fetchRooms(me);
      await store.upsertRooms((json['rooms'] as List).cast<Map<String, dynamic>>());
      final assigned = json['assigned_room_id'] as String?;
      if (assigned != null) await store.adoptLegacyMessages(assigned);
    } catch (_) {
      // 拉不到列表不影響聊天，下次連上再拉
    }
  }

  /// Outbox：sending 與 failed 都補送，依建立時間、帶原本的 clientMsgId（冪等，不怕重複）
  Future<void> _flushOutbox() async {
    for (final m in await store.unsent()) {
      await retry(m);
    }
  }

  // ───────────── 接收 ─────────────

  Future<void> _onEvent(Map<String, dynamic> e) async {
    switch (e['type']) {
      case 'ack':
        final id = e['client_msg_id'] as String;
        _ackTimers.remove(id)?.cancel();
        final m = await store.markSent(id, seq: e['seq'] as int, ts: e['ts'] as int);
        if (m != null) await store.updatePreview(m);
      case 'message':
        await store.updatePreview(Message.fromServer(e));
      case 'room_added':
        await store.upsertRooms([e['room'] as Map<String, dynamic>]);
    }
  }

  void dispose() {
    for (final t in _ackTimers.values) {
      t.cancel();
    }
    _sub?.cancel();
    socket.status.removeListener(_onStatusChanged);
    socket.dispose();
  }
}

/// App 層級唯一的 ChatService：開 DB → 建立連線 → 開始收發。
/// autoDispose：沒人再看（返回暱稱頁）就自動 dispose，連線與計時器一起收乾淨。
final chatServiceProvider = FutureProvider.autoDispose.family<ChatService, String>((ref, me) async {
  ChatService? service;
  ref.onDispose(() => service?.dispose());
  final store = await LocalMessageStore.open(me);
  if (!ref.mounted) throw StateError('已離開，不再建立連線');
  return service = ChatService(me: me, store: store)..start();
});

/// 連線狀態：把 ChatSocket 的 ValueNotifier 接成 Provider，UI 與 Controller 都從這裡 watch / listen
final connectionStatusProvider = NotifierProvider.autoDispose
    .family<ConnectionStatusNotifier, ConnectionStatus, String>(ConnectionStatusNotifier.new);

class ConnectionStatusNotifier extends Notifier<ConnectionStatus> {
  ConnectionStatusNotifier(this.me);

  final String me;

  @override
  ConnectionStatus build() {
    final status = ref.watch(chatServiceProvider(me)).requireValue.socket.status;
    void onChanged() => state = status.value;
    status.addListener(onChanged);
    ref.onDispose(() => status.removeListener(onChanged));
    return status.value;
  }
}

/// 房間列表（依最後一則訊息時間排序）
final roomsProvider = StreamProvider.autoDispose.family<List<Room>, String>((ref, me) {
  return ref.watch(chatServiceProvider(me)).requireValue.store.watchRooms();
});
