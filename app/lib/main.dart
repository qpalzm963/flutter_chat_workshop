import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'config.dart';
import 'data/chat_service.dart';
import 'ui/chat_page.dart';

void main() {
  runApp(const ProviderScope(child: ChatWorkshopApp()));
}

class ChatWorkshopApp extends StatelessWidget {
  const ChatWorkshopApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Chat Workshop',
      theme: ThemeData(colorSchemeSeed: Colors.teal),
      home: const NamePage(),
    );
  }
}

/// 進聊天室前先取暱稱（用來判斷哪些訊息是「我的」；也是 WS 的身分）
class NamePage extends StatefulWidget {
  const NamePage({super.key});

  @override
  State<NamePage> createState() => _NamePageState();
}

class _NamePageState extends State<NamePage> {
  final _name = TextEditingController(text: presetUser);

  @override
  void initState() {
    super.initState();
    // 帶了 --dart-define=USER 就直接進聊天頁；按返回會回到這頁，聊天頁的 dispose() 才會被呼叫
    if (presetUser.isNotEmpty) WidgetsBinding.instance.addPostFrameCallback((_) => _enter());
  }

  void _enter() {
    final name = _name.text.trim();
    if (name.isEmpty) return;
    // 用 push 而不是 pushReplacement：聊天頁要能返回，才驗得到離開時有沒有收乾淨
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => _Boot(user: name)));
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('Flutter 聊天室工作坊', style: Theme.of(context).textTheme.headlineSmall),
              const SizedBox(height: 24),
              TextField(
                controller: _name,
                autofocus: true,
                onSubmitted: (_) => _enter(),
                decoration: const InputDecoration(labelText: '你的暱稱', border: OutlineInputBorder()),
              ),
              const SizedBox(height: 16),
              FilledButton(onPressed: _enter, child: const Text('進入聊天室')),
            ],
          ),
        ),
      ),
    );
  }
}

// TODO(第 8 堂) ② 連線搬到 App 層級：ChatService 管 ACK / 逾時 / 補送，ChatController 每房一個
//   這裡：改進房間列表 RoomListPage(me: user)（開 DB、建立 ChatService 並 start() 已由 chatServiceProvider 做好）

/// 開 DB、建立 App 層級的唯一連線（chatServiceProvider），然後進聊天頁。
/// 這個頁面一直 watch 著 service：只要它還在 Navigator 裡，連線就不會被 autoDispose 掉
class _Boot extends ConsumerWidget {
  const _Boot({required this.user});

  final String user;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return ref
        .watch(chatServiceProvider(user))
        .when(
          data: (_) => ChatPage(me: user),
          loading: () => const Scaffold(body: Center(child: CircularProgressIndicator())),
          error: (e, _) => Scaffold(body: Center(child: Text('啟動失敗：$e'))),
        );
  }
}
