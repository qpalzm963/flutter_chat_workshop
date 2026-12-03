import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../config.dart';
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

  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _sub;

  @override
  ChatState build() {
    ref.onDispose(_dispose);
    // 等 build() 回傳初始 state 後再開始連線，避免在 build() 內同步修改 state
    Future.microtask(connect);
    return const ChatState();
  }

  Future<void> connect() async {
    state = state.copyWith(status: ConnectionStatus.connecting);
    final channel = WebSocketChannel.connect(wsUrl(me)); // ws://host:8080/ws?user=我的名字
    _channel = channel;
    _sub = channel.stream.listen(
      _onData,
      onDone: () => state = state.copyWith(status: ConnectionStatus.disconnected),
      onError: (_) {},
    );
    try {
      await channel.ready; // 握手：HTTP Upgrade → 101 Switching Protocols
      if (!ref.mounted) return; // 握手期間已離開聊天頁
      state = state.copyWith(status: ConnectionStatus.connected);
    } catch (_) {
      if (!ref.mounted) return;
      state = state.copyWith(status: ConnectionStatus.disconnected);
    }
  }

  void _onData(dynamic data) {
    final json = jsonDecode(data as String) as Map<String, dynamic>;
    if (json['type'] != 'message') return; // 用 type 區分事件：其他種類先不處理
    final msg = Message(sender: json['sender'] as String, text: json['text'] as String, ts: json['ts'] as int);
    state = state.copyWith(messages: [msg, ...state.messages]); // 最新在前；產生新 List，Riverpod 才會通知
  }

  void send(String text) {
    // Server 會把訊息廣播給房間所有人（包含自己），所以這裡不用自己加進 List
    _channel?.sink.add(jsonEncode({'type': 'send', 'sender': me, 'text': text}));
  }

  void _dispose() {
    _sub?.cancel();
    _channel?.sink.close();
  }
}

/// 以使用者名稱為參數的聊天室 Controller Provider（autoDispose：離開聊天頁自動清理）
final chatControllerProvider = NotifierProvider.autoDispose.family<ChatController, ChatState, String>(
  ChatController.new,
);
