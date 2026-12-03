import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../config.dart';
import '../models/connection_status.dart';
import '../models/message.dart';
import 'chat_socket.dart';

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

/// 聊天室的大腦：UI 只透過 Riverpod Provider 跟它互動。連線細節交給 [ChatSocket]。
class ChatController extends Notifier<ChatState> {
  ChatController(this.me);

  /// 我的名字（也是連線身分）
  final String me;

  late ChatSocket socket;

  @override
  ChatState build() {
    final socket = this.socket = ChatSocket(wsUrl(me));
    // socket.status 是 ValueNotifier：監聽它，轉成 state.status
    void onStatus() => state = state.copyWith(status: socket.status.value);
    socket.status.addListener(onStatus);
    final sub = socket.events.listen(_onEvent);
    ref.onDispose(() {
      socket.status.removeListener(onStatus);
      sub.cancel();
      socket.dispose();
    });
    // 等 build() 回傳初始 state 後再開始連線，避免在 build() 內同步修改 state
    Future.microtask(connect);
    return const ChatState();
  }

  void connect() => socket.connect();

  void _onEvent(Map<String, dynamic> json) {
    if (json['type'] != 'message') return;
    final msg = Message(sender: json['sender'] as String, text: json['text'] as String, ts: json['ts'] as int);
    state = state.copyWith(messages: [msg, ...state.messages]); // 最新在前；產生新 List，Riverpod 才會通知
  }

  void send(String text) => socket.send({'type': 'send', 'sender': me, 'text': text});
}

/// 以使用者名稱為參數的聊天室 Controller Provider（autoDispose：離開聊天頁自動清理）
final chatControllerProvider = NotifierProvider.autoDispose.family<ChatController, ChatState, String>(
  ChatController.new,
);
