import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/widgets.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/connection_status.dart';

export '../models/connection_status.dart';

/// WebSocket 通道：一通不掛斷的電話。
/// 負責：連線、心跳偵測假死、Exponential Backoff + Jitter 重連。
/// 不懂業務邏輯，只把 Server 事件（ack / message）往外丟。
/// 也盯著 App 生命週期：回到前景（resumed）就馬上確認連線，不等下一次心跳。
class ChatSocket with WidgetsBindingObserver {
  ChatSocket(this.url) {
    WidgetsBinding.instance.addObserver(this);
  }

  final Uri url;
  final status = ValueNotifier(ConnectionStatus.disconnected);
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  Stream<Map<String, dynamic>> get events => _events.stream;

  static const pingInterval = Duration(seconds: 10);
  static const pongTimeout = Duration(seconds: 5);
  static const maxBackoff = Duration(seconds: 30);

  WebSocketChannel? _channel;
  StreamSubscription<dynamic>? _sub;
  Timer? _pingTimer;
  Timer? _pongTimer;
  Timer? _reconnectTimer;
  int _attempt = 0;
  bool _disposed = false;
  final _random = Random();

  Future<void> connect() async {
    if (_disposed) return;
    status.value = ConnectionStatus.connecting;
    final channel = WebSocketChannel.connect(url);
    try {
      await channel.ready; // 握手：HTTP Upgrade → 101 Switching Protocols
    } catch (_) {
      _scheduleReconnect();
      return;
    }
    if (_disposed) {
      channel.sink.close();
      return;
    }
    _channel = channel;
    _attempt = 0;
    // onError 之後通常還會再來一次 onDone：兩個都走 _onClosed，靠裡面的 _channel == null 擋掉第二次
    _sub = channel.stream.listen(_onData, onDone: _onClosed, onError: (_) => _onClosed());
    _startHeartbeat();
    status.value = ConnectionStatus.connected;
  }

  /// 回傳 false 代表目前沒連線（呼叫端靠 ACK 逾時處理失敗）
  bool send(Map<String, dynamic> json) {
    final channel = _channel;
    if (channel == null) return false;
    channel.sink.add(jsonEncode(json));
    return true;
  }

  void _onData(dynamic data) {
    final json = jsonDecode(data as String) as Map<String, dynamic>;
    if (json['type'] == 'pong') {
      _pongTimer?.cancel();
      _pongTimer = null;
      return;
    }
    _events.add(json);
  }

  // ── Heartbeat：太久沒聲音就問一句「喂？」，等不到回應就主動掛斷 ──
  void _startHeartbeat() {
    _pingTimer = Timer.periodic(pingInterval, (_) => _ping());
  }

  void _ping() {
    send({'type': 'ping'});
    // 逾時不等 onDone：對假死的連線 sink.close()，onDone 可能遲遲不來，所以直接切斷線並排重連
    _pongTimer ??= Timer(pongTimeout, () {
      debugPrint('[ws] pong timeout → zombie connection, reconnect');
      _onClosed();
    });
  }

  /// App 回到前景：背景期間連線可能早就斷了，不等下一次心跳或 backoff。
  /// 連著 → 立刻送 ping 驗證；正在等重連 → 取消等待，馬上重連。
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || _disposed) return;
    if (_channel != null) {
      _ping();
    } else if (_reconnectTimer?.isActive ?? false) {
      _reconnectTimer!.cancel();
      _attempt = 0;
      connect();
    }
  }

  void _onClosed() {
    if (_channel == null) return; // 已處理過（onError + onDone、pong 逾時後又來的 onDone）
    _teardown(); // 先取消訂閱再 close：之後的 onDone 不會再進來
    status.value = ConnectionStatus.disconnected;
    _scheduleReconnect();
  }

  // ── Exponential Backoff + Jitter：1s → 2s → 4s → … 上限 30s，再加隨機毫秒 ──
  void _scheduleReconnect() {
    if (_disposed) return;
    status.value = ConnectionStatus.disconnected;
    if (_reconnectTimer?.isActive ?? false) return; // 已經排了一次：不重複排，backoff 才不會亂跳
    final base = Duration(seconds: min(pow(2, _attempt).toInt(), maxBackoff.inSeconds));
    final delay = base + Duration(milliseconds: _random.nextInt(1000));
    _attempt++;
    debugPrint('[ws] reconnect #$_attempt in ${delay.inMilliseconds}ms');
    _reconnectTimer = Timer(delay, connect);
  }

  void _teardown() {
    _pingTimer?.cancel();
    _pongTimer?.cancel();
    _pongTimer = null;
    _sub?.cancel();
    _channel?.sink.close();
    _channel = null;
  }

  void dispose() {
    _disposed = true;
    WidgetsBinding.instance.removeObserver(this);
    _reconnectTimer?.cancel();
    _teardown();
    _events.close();
    status.dispose();
  }
}
