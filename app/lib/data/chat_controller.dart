import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../models/connection_status.dart';
import '../models/message.dart';

/// 聊天室畫面需要的狀態（連線狀態 + 訊息列表，最新在前）
class ChatState {
  const ChatState({this.status = ConnectionStatus.disconnected, this.messages = const []});

  /// 連線狀態：連線橫幅已經接好，狀態變了畫面就會變
  final ConnectionStatus status;

  /// 訊息列表，最新在前（index 0 是最新一則）。UI 用 ref.watch 已經接好。
  final List<Message> messages;

  ChatState copyWith({ConnectionStatus? status, List<Message>? messages}) {
    return ChatState(status: status ?? this.status, messages: messages ?? this.messages);
  }
}

/// 聊天室的大腦：UI 只透過 Riverpod Provider 跟它互動，不直接碰 WebSocket。
class ChatController extends Notifier<ChatState> {
  ChatController(this.me);

  /// 我的名字（也是連線身分）
  final String me;

  @override
  ChatState build() {
    ref.onDispose(_dispose);
    // 等 build() 回傳初始 state 後再開始連線，避免在 build() 內同步修改 state
    Future.microtask(connect);
    return const ChatState();
  }

  void connect() {
    // TODO(第 1 堂) ① 在 ChatController 裡建立連線：WebSocketChannel.connect(wsUrl(me))（config.dart 已提供；套件：web_socket_channel）
    // TODO(第 1 堂) ② 用 sink.add 送純字串，stream.listen 收到就顯示
    //   提示：收到的訊息先放進 state（最新在前，要產生新 List：state = state.copyWith(messages: [newMsg, ...state.messages])），
    //        畫面用 ref.watch 已經接好了
    // TODO(第 1 堂) ③ 送出前 jsonEncode，收到先 jsonDecode，看 type 決定怎麼處理
    //   提示：type 是 message 才轉成 Message（sender / text / ts）放進列表
  }

  void send(String text) {
    // TODO(第 1 堂) ② 用 sink.add 送純字串
    // TODO(第 1 堂) ③ 送出前 jsonEncode（{'type': 'send', 'sender': me, 'text': text}）
  }

  void _dispose() {
    // TODO(第 1 堂) ④ 在 dispose（ref.onDispose）取消訂閱、關掉連線
    //   想想看：講完電話不掛，會發生什麼事？
  }
}

/// 以使用者名稱為參數的聊天室 Controller Provider（autoDispose：離開聊天頁自動清理）
final chatControllerProvider = NotifierProvider.autoDispose.family<ChatController, ChatState, String>(
  ChatController.new,
);
