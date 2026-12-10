import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/connection_status.dart';

/// WebSocket 通道：一通不掛斷的電話。
/// 負責：連線、心跳偵測假死、斷線自動重連。不懂業務邏輯，只把 Server 事件往外丟。
class ChatSocket {
  ChatSocket(this.url);

  final Uri url;

  /// 連線狀態（連線橫幅已經接好）
  final status = ValueNotifier(ConnectionStatus.disconnected);
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  Stream<Map<String, dynamic>> get events => _events.stream;

  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _sub;

  Future<void> connect() async {
    final channel = WebSocketChannel.connect(url);
    try {
      await channel.ready; // 握手：HTTP Upgrade → 101 Switching Protocols
    } catch (_) {
      _scheduleReconnect();
      return;
    }
    _channel = channel;
    _sub = channel.stream.listen(_onData, onDone: _onClosed, onError: (_) => _onClosed());
    _startHeartbeat();
  }

  /// 回傳 false 代表目前沒連線
  bool send(Map<String, dynamic> json) {
    final channel = _channel;
    if (channel == null) return false;
    channel.sink.add(jsonEncode(json));
    return true;
  }

  void _onData(dynamic data) {
    final json = jsonDecode(data as String) as Map<String, dynamic>;
    _events.add(json);
  }

  void _onClosed() {
    if (_channel == null) return;
    _teardown();
    _scheduleReconnect();
  }

  void _startHeartbeat() {
    // TODO ① 心跳：每 10 秒送 {"type":"ping"}，5 秒內沒收到 pong 就主動斷線（呼叫 _onClosed）
    //   提示：用兩個 Timer（定時 ping / 等 pong）；在 _onData 收到 pong 時取消等待，斷線時停掉心跳。
  }

  void _scheduleReconnect() {}

  void _teardown() {
    _sub?.cancel();
    _channel?.sink.close();
    _channel = null;
  }

  void dispose() {
    _teardown();
    _events.close();
    status.dispose();
  }
}
