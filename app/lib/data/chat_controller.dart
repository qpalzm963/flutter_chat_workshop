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
    // 等 build() 回傳初始 state 後再開始連線，避免在 build() 內同步修改 state
    Future.microtask(connect);
    return const ChatState();
  }

  void connect() {}

  void send(String text) {}
}

/// 以使用者名稱為參數的聊天室 Controller Provider（autoDispose：離開聊天頁自動清理）
final chatControllerProvider = NotifierProvider.autoDispose.family<ChatController, ChatState, String>(
  ChatController.new,
);
