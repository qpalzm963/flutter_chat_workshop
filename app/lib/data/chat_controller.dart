import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../config.dart';
import '../models/connection_status.dart';
import '../models/message.dart';
import 'chat_socket.dart';
import 'local_message_store.dart';

/// 聊天室畫面需要的控制狀態（連線狀態）。訊息列表不放這裡：DB 才是唯一來源，見 [messagesProvider]
class ChatState {
  const ChatState({this.status = ConnectionStatus.disconnected});

  /// 連線狀態：從 [ChatSocket.status] 轉過來（連線橫幅已經接好）
  final ConnectionStatus status;

  ChatState copyWith({ConnectionStatus? status}) => ChatState(status: status ?? this.status);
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

  static const ackTimeout = Duration(seconds: 5);
  final _ackTimers = <String, Timer>{};
  final _uuid = const Uuid();

  @override
  ChatState build() {
    store = ref.read(localMessageStoreProvider(me)).requireValue;
    final socket = this.socket = ChatSocket(wsUrl(me));
    // socket.status 是 ValueNotifier：監聽它，轉成 state.status
    // TODO(第 6 堂) ① 連上時，本地 DB 是空的 → 抓最新一頁，寫進 DB
    //   提示：用 store.latestSeq() 判斷空不空。不是空的，就什麼都不做。
    //   （先準備 HistoryApi(me)；連上時呼叫一個方法，結果用 store.upsertFromServer 寫進 DB）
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

  /// 快捲到頂時由 UI 呼叫
  // TODO(第 6 堂) ③ 快捲到頂呼叫 loadOlder()：本地還有就開大視窗；不夠才用最舊 seq 打 before_seq
  //   提示：本地總數 store.count() 大於 limit 就把 limit 加一頁；否則用 store.oldestSeq() 打 before_seq，
  //   寫進 DB，limit 加上拿到的筆數。
  // TODO(第 6 堂) ④ 載入中不要重複打；判斷「沒有更早的訊息了」
  //   提示：捲動事件一秒會觸發很多次。拿到的不足一頁，或最舊的已經是 #1，就停。
  //   用 ChatState 的 loadingOlder 旗標當 Guard；非同步回來後先檢查 ref.mounted 再改 state。
  Future<void> loadOlder() async {}
}

/// 以使用者名稱為參數的聊天室 Controller Provider（autoDispose：離開聊天頁自動清理）
final chatControllerProvider = NotifierProvider.autoDispose.family<ChatController, ChatState, String>(
  ChatController.new,
);

/// 本地 DB：每個名字一個檔。_Boot 一直 watch 著它，DB 開好之前只顯示轉圈
final localMessageStoreProvider = FutureProvider.autoDispose.family<LocalMessageStore, String>(
  (ref, me) => LocalMessageStore.open(me),
);

/// 訊息列表（最新在前）：直接接 DB 的 Stream
// TODO(第 6 堂) ② watchMessages 加上 limit：只查本地最新的 N 則
//   提示：limit 放進 ChatState（int，預設 50）。DB 變了要重查，limit 變大也要重查：
//   這裡 ref.watch(chatControllerProvider(me).select((s) => s.limit))，變大時 Provider 會重新訂閱。
final messagesProvider = StreamProvider.autoDispose.family<List<Message>, String>((ref, me) {
  return ref.watch(localMessageStoreProvider(me)).requireValue.watchMessages();
});
