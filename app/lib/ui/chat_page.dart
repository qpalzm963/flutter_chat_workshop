import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/chat_controller.dart';
import '../models/message.dart';
import '../models/room.dart';
import 'chat_input.dart';
import 'connection_banner.dart';
import 'loading_older_indicator.dart';
import 'message_bubble.dart';

class ChatPage extends ConsumerStatefulWidget {
  const ChatPage({super.key, required this.me, required this.room});

  final String me;
  final Room room;

  @override
  ConsumerState<ChatPage> createState() => _ChatPageState();
}

// TODO(第 9 堂) ① 回報已讀：可見最大 seq → Debounce 500ms → {"type":"read","room_id","seq"}
//   這裡：用 SeqTracker（ui/seq_tracker.dart）包住氣泡，捲動時算出畫面上看得到的最大 seq，呼叫 controller 的 onVisibleMaxSeq
// TODO(第 9 堂) ② 收到 read 寫進 reads 表；自己的訊息顯示「已讀」/「已讀 N」
//   這裡：ref.watch(readsProvider(_args)) 算出自己訊息的 MessageBubble.readLabel（一對一顯示「已讀」，群組顯示「已讀 N」）
// TODO(第 9 堂) ④ 進房定位第一則未讀：center key + 分隔線 +「跳到最新 ↓」
//   這裡：CustomScrollView 的 center / anchor 定位到第一則未讀（UnreadDivider 分隔線），
//   未讀不在本地時顯示「上方還有幾則未讀」，定位模式下亮「跳到最新」
class _ChatPageState extends ConsumerState<ChatPage> {
  final _scroll = ScrollController();

  Message? _newest;
  bool _hasUnseen = false;

  String get _me => widget.me;

  ChatArgs get _args => (me: _me, roomId: widget.room.id);

  /// 做事用（send / loadOlder / retry…）；要畫面跟著變的狀態用 ref.watch(chatControllerProvider(_args))
  ChatController get _chat => ref.read(chatControllerProvider(_args).notifier);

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
    final loadingOlder = ref.watch(chatControllerProvider(_args).select((s) => s.loadingOlder));
    final list = ref.watch(messagesProvider(_args)).value ?? const <Message>[]; // 最新在前，直接畫
    // 新訊息進來才需要判斷「要不要亮有新訊息」：用 listen 而不是在 build 裡做副作用
    ref.listen(messagesProvider(_args), (_, next) => _onNewList(next.value ?? const <Message>[]));
    return Scaffold(
      appBar: AppBar(title: Text(widget.room.titleFor(_me))),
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
