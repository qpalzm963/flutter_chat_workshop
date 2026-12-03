import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../config.dart';
import '../models/connection_status.dart';
import '../models/message.dart';
import 'chat_socket.dart';
import 'local_message_store.dart';

/// 聊天室畫面需要的狀態（連線狀態 + 訊息列表，最新在前）
class ChatState {
  const ChatState({this.status = ConnectionStatus.disconnected, this.messages = const []});

  /// 連線狀態：從 [ChatSocket.status] 轉過來（連線橫幅已經接好）
  final ConnectionStatus status;

  /// 訊息列表，最新在前（index 0 是最新一則）
  final List<Message> messages;

  ChatState copyWith({ConnectionStatus? status, List<Message>? messages}) {
    return ChatState(status: status ?? this.status, messages: messages ?? this.messages);
  }
}

/// 單向資料流（做完第 5 堂之後）：
///   UI ──send()──▶ DB(sending) ──▶ WS
///   WS ──寫入──▶ DB ──Stream(messagesProvider)──▶ UI
class ChatController extends Notifier<ChatState> {
  ChatController(this.me);

  /// 我的名字（也是連線身分）
  final String me;

  late ChatSocket socket;

  /// 本地 DB（SSOT）。_Boot 等 DB 開好才會進到聊天室，所以這裡一定有值。
  // TODO(第 5 堂) ① ChatController 的記憶體 _list 拿掉，改用 LocalMessageStore
  //   提示：ChatState.messages、_setMessages、_update 都可以刪。ack 計時器留著。
  late LocalMessageStore store;

  static const ackTimeout = Duration(seconds: 5);

  final _ackTimers = <String, Timer>{};
  final _uuid = const Uuid();

  @override
  ChatState build() {
    store = ref.read(localMessageStoreProvider(me)).requireValue;
    final socket = this.socket = ChatSocket(wsUrl(me));
    // socket.status 是 ValueNotifier：監聽它，轉成 state.status
    void onStatus() => state = state.copyWith(status: socket.status.value);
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

  // ───────────── 發送：Optimistic UI + ACK + 冪等 ─────────────

  // TODO(第 5 堂) ③ 送出寫 sending、收到 ack 呼叫 markSent、收到 message 呼叫 upsertFromServer
  //   提示：send 改成 await store.insertPending(msg) 再送出；逾時和重試改呼叫 updatePendingStatus。
  void send(String text) {
    final msg = Message(
      clientMsgId: _uuid.v4(),
      sender: me,
      text: text,
      ts: DateTime.now().millisecondsSinceEpoch,
      status: MessageStatus.sending,
    );
    _setMessages([msg, ...state.messages]); // 不等 Server，先上螢幕
    _transmit(msg);
  }

  /// 重試帶「同一個」clientMsgId → Server 去重，不會讓對方看到兩則
  // TODO(第 5 堂) ③ 重試改呼叫 store.updatePendingStatus
  void retry(Message msg) {
    _update(msg.clientMsgId, (m) => m.copyWith(status: MessageStatus.sending));
    _transmit(msg);
  }

  void _transmit(Message msg) {
    socket.send({'type': 'send', 'client_msg_id': msg.clientMsgId, 'sender': msg.sender, 'text': msg.text});
    _ackTimers[msg.clientMsgId]?.cancel();
    _ackTimers[msg.clientMsgId] = Timer(ackTimeout, () {
      _ackTimers.remove(msg.clientMsgId);
      // TODO(第 5 堂) ③ 逾時改呼叫 store.updatePendingStatus（已經 sent 的不能被改回 failed）
      _update(msg.clientMsgId, (m) => m.status == MessageStatus.sent ? m : m.copyWith(status: MessageStatus.failed));
    });
  }

  // ───────────── 接收 ─────────────

  // TODO(第 5 堂) ③ 收到 ack 呼叫 store.markSent、收到 message 呼叫 store.upsertFromServer
  void _onEvent(Map<String, dynamic> json) {
    switch (json['type']) {
      case 'ack':
        final id = json['client_msg_id'] as String;
        _ackTimers.remove(id)?.cancel();
        _update(id, (m) => m.copyWith(status: MessageStatus.sent, seq: json['seq'] as int, ts: json['ts'] as int));
      case 'message':
        final msg = Message.fromServer(json);
        if (state.messages.any((m) => m.clientMsgId == msg.clientMsgId)) return;
        _setMessages([msg, ...state.messages]);
    }
  }

  /// O(n) 找到那一筆並替換（延伸：訊息很多時改用 Map 索引）
  void _update(String clientMsgId, Message Function(Message) change) {
    final i = state.messages.indexWhere((m) => m.clientMsgId == clientMsgId);
    if (i < 0) return;
    final next = [...state.messages];
    next[i] = change(next[i]);
    _setMessages(next);
  }

  /// 排序只信 Server 的 seq；還沒拿到 seq 的（自己剛送出的）排最前面。
  /// 一律產生新 List 寫回 state（不可就地改，否則 Riverpod 不會通知）
  void _setMessages(List<Message> list) {
    final sorted = [...list]
      ..sort((a, b) {
        if (a.seq == null && b.seq == null) return b.ts.compareTo(a.ts);
        if (a.seq == null || b.seq == null) return a.seq == null ? -1 : 1;
        return b.seq!.compareTo(a.seq!);
      });
    state = state.copyWith(messages: sorted);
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

/// 訊息列表（最新在前）。UI 只認這個 Provider。
// TODO(第 5 堂) ④ messages 改成 store.watchMessages()
//   提示：回傳 ref.watch(localMessageStoreProvider(me)).requireValue.watchMessages()，UI 一行都不用改。
final messagesProvider = StreamProvider.autoDispose.family<List<Message>, String>((ref, me) {
  final list = ref.watch(chatControllerProvider(me).select((s) => s.messages));
  return Stream.value(list);
});
