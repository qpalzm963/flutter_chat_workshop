import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/chat_controller.dart';
import '../models/message.dart';
import 'chat_input.dart';
import 'connection_banner.dart';
import 'loading_older_indicator.dart';
import 'message_bubble.dart';

// TODO(第 8 堂) ② 連線搬到 App 層級：ChatService 管 ACK / 逾時 / 補送，ChatController 每房一個
//   這裡：改吃 (me, room)：ChatController 的 Provider 參數改用 ChatArgs (me: _me, roomId: widget.room.id)、
//   標題用 room.titleFor(_me)；連線橫幅（ConnectionBanner）已經是看 connectionStatusProvider(me)
class ChatPage extends ConsumerStatefulWidget {
  const ChatPage({super.key, required this.me});

  final String me;

  @override
  ConsumerState<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends ConsumerState<ChatPage> {
  final _scroll = ScrollController();

  Message? _newest;
  bool _hasUnseen = false;

  String get _me => widget.me;

  /// 做事用（send / loadOlder / retry…）；要畫面跟著變的狀態用 ref.watch(chatControllerProvider(_me))
  ChatController get _chat => ref.read(chatControllerProvider(_me).notifier);

  /// reverse: true 時 offset 0 就是「最底部」
  bool get _isAtBottom => !_scroll.hasClients || _scroll.offset < 60;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
  }

  void _onScroll() {
    // reverse 列表的「頂部」是 maxScrollExtent：快到頂就拉舊訊息
    if (_scroll.position.pixels > _scroll.position.maxScrollExtent - 300) _chat.loadOlder();
    if (_hasUnseen && _isAtBottom) setState(() => _hasUnseen = false);
  }

  /// 新訊息進來時：在底部就自然出現；正在往上翻就只亮「有新訊息」，不把人拉走
  void _onNewList(List<Message> list) {
    final newest = list.isEmpty ? null : list.first;
    if (newest == null || newest.clientMsgId == _newest?.clientMsgId) return;
    final isFirstLoad = _newest == null;
    _newest = newest;
    if (isFirstLoad || newest.sender == _me || _isAtBottom) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) setState(() => _hasUnseen = true);
    });
  }

  void _scrollToBottom() {
    if (_scroll.hasClients) {
      _scroll.animateTo(0, duration: const Duration(milliseconds: 250), curve: Curves.easeOut);
    }
    setState(() => _hasUnseen = false);
  }

  void _send(String text) {
    unawaited(_chat.send(text));
    _scrollToBottom();
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final loadingOlder = ref.watch(chatControllerProvider(_me).select((s) => s.loadingOlder));
    final list = ref.watch(messagesProvider(_me)).value ?? const <Message>[]; // 最新在前，直接畫
    // 新訊息進來才需要判斷「要不要亮有新訊息」：用 listen 而不是在 build 裡做副作用
    ref.listen(messagesProvider(_me), (_, next) => _onNewList(next.value ?? const <Message>[]));
    return Scaffold(
      appBar: AppBar(title: Text('聊天室（$_me）')),
      body: Column(
        children: [
          ConnectionBanner(me: _me),
          Expanded(
            child: Stack(
              children: [
                ListView.builder(
                  controller: _scroll,
                  reverse: true, // Bottom-anchored：index 0 = 最新 = 最底
                  itemCount: list.length + 1, // 最後一個（最上面）是載入中轉圈
                  itemBuilder: (context, i) {
                    if (i == list.length) return LoadingOlderIndicator(loading: loadingOlder);
                    final m = list[i];
                    final isMine = m.sender == _me;
                    return MessageBubble(
                      key: ValueKey(m.clientMsgId),
                      sender: m.sender,
                      text: m.text,
                      ts: m.ts,
                      seq: m.seq,
                      isMine: isMine,
                      status: isMine ? m.status : null,
                      onRetry: () => _chat.retry(m),
                    );
                  },
                ),
                if (_hasUnseen)
                  Positioned(
                    bottom: 12,
                    left: 0,
                    right: 0,
                    child: Center(
                      child: ActionChip(
                        avatar: const Icon(Icons.arrow_downward, size: 16),
                        label: const Text('有新訊息'),
                        onPressed: _scrollToBottom,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          ChatInput(onSend: _send),
        ],
      ),
    );
  }
}
