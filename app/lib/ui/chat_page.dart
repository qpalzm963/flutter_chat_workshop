import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/chat_controller.dart';
import 'chat_input.dart';
import 'connection_banner.dart';
import 'message_bubble.dart';

class ChatPage extends ConsumerStatefulWidget {
  const ChatPage({super.key, required this.me});

  final String me;

  @override
  ConsumerState<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends ConsumerState<ChatPage> {
  final _scroll = ScrollController();

  // TODO(第 3 堂) ① 改用 ListView.builder(reverse: true)
  //   提示：資料本來就是最新在前。改完之後，哪幾行程式可以刪掉？

  /// 一般列表：最新的在最下面，所以每次有新資料就跳到底（進房會閃一下的原因）
  void _jumpToBottom() {
    if (_scroll.hasClients) _scroll.jumpTo(_scroll.position.maxScrollExtent);
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final messages = ref.watch(chatControllerProvider(widget.me).select((s) => s.messages));
    // Controller 給的是「最新在前」，一般 ListView 從上往下畫，所以要反過來
    final list = messages.reversed.toList();
    WidgetsBinding.instance.addPostFrameCallback((_) => _jumpToBottom());

    return Scaffold(
      appBar: AppBar(title: Text('聊天室（${widget.me}）')),
      body: Column(
        children: [
          ConnectionBanner(me: widget.me),
          Expanded(
            child: ListView.builder(
              controller: _scroll,
              itemCount: list.length,
              itemBuilder: (context, i) {
                final m = list[i];
                return MessageBubble(sender: m.sender, text: m.text, ts: m.ts, isMine: m.sender == widget.me);
              },
            ),
          ),
          ChatInput(onSend: ref.read(chatControllerProvider(widget.me).notifier).send),
        ],
      ),
    );
  }
}
