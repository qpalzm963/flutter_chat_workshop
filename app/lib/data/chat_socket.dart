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

  // TODO(第 2 堂) ① 每 10 秒送 {"type":"ping"}，5 秒內沒收到 pong 就自己斷線
  //   提示：用兩個 Timer：一個定時送 ping，一個等 pong。收到 pong 就把等待的那個取消。
  //   提示：pong 逾時就直接當成斷線（停心跳、切 disconnected、排重連），不要等 onDone：對死掉的連線 close() 後，onDone 可能遲遲不來。
  // TODO(第 2 堂) ② 在 onDone / onError 裡排程重連
  //   提示：等待時間 1s、2s、4s… 翻倍，最多 30s，再加 0～1000 毫秒的隨機數。

  // TODO(第 2 堂) 加分：App 回到前景（AppLifecycleState.resumed）時立刻送 ping 或重連（WidgetsBindingObserver）

  Future<void> connect() async {
    final channel = WebSocketChannel.connect(url);
    try {
      await channel.ready; // 握手：HTTP Upgrade → 101 Switching Protocols
    } catch (_) {
      // TODO(第 2 堂) ② 連不上：排程重連
      return;
    }
    _channel = channel;
    _sub = channel.stream.listen(_onData, onDone: _onClosed, onError: (_) => _onClosed());
    // TODO(第 2 堂) ① 連上了：開始心跳
    // TODO(第 2 堂) ③ 連上之後，把重試次數歸零
    //   提示：不歸零會怎樣？斷第二次的時候想想看。
    // TODO(第 2 堂) ④ 把連線狀態推出去，讓橫幅顯示
    //   提示：三種狀態：connecting、connected、disconnected（等待重連）。橫幅元件已經接好，你只要送狀態。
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
    // TODO(第 2 堂) ① 收到 pong：取消等待 pong 的 Timer（pong 不用往外丟）
    _events.add(json);
  }

  void _onClosed() {
    _sub?.cancel();
    _channel = null;
    // TODO(第 2 堂) ① 停掉心跳（把 Timer 取消）
    // TODO(第 2 堂) ④ 把連線狀態推出去（disconnected）
    // TODO(第 2 堂) ② 排程重連
    //   提示：onError 之後通常還會再來一次 onDone，pong 逾時自己關連線也會進來 → 要防重（已經排了重連就不要再排）。
  }

  void dispose() {
    // TODO(第 2 堂) ⑤ 在 dispose 把所有 Timer 取消
    //   提示：離開頁面後還在背景偷偷重連，是很常見的 bug。
    _sub?.cancel();
    _channel?.sink.close();
    _events.close();
    status.dispose();
  }
}
