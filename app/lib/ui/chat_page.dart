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

  // TODO(第 3 堂) ② 用 _scroll 判斷「現在是不是在最底部」
  //   提示：reverse 之後，最底部的 offset 是多少？
  //        一定要剛好等於那個數字才算在底部嗎？用手指滑一下，想想看。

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
            // TODO(第 3 堂) ③ 往上翻時有新訊息：不拉回去，顯示「有新訊息 ↓」
            //   提示：提示元件和顯示 / 隱藏邏輯都自己寫。它要疊在列表的哪裡？
            //        怎麼知道「這次的資料裡有新訊息」，而不只是畫面重畫了一次？
            child: ListView.builder(
              controller: _scroll,
              itemCount: list.length,
              itemBuilder: (context, i) {
                final m = list[i];
                return MessageBubble(sender: m.sender, text: m.text, ts: m.ts, isMine: m.sender == widget.me);
              },
            ),
          ),
          // TODO(第 3 堂) ④ 點提示，或自己送出訊息 → 捲回最底部
          //   提示：jumpTo 和 animateTo 都可以，使用者的感覺有什麼不一樣？
          ChatInput(onSend: ref.read(chatControllerProvider(widget.me).notifier).send),
        ],
      ),
    );
  }
}
