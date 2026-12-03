import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/chat_controller.dart';
import '../models/connection_status.dart';

class ConnectionBanner extends ConsumerWidget {
  const ConnectionBanner({super.key, required this.me});

  final String me;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final status = ref.watch(chatControllerProvider(me).select((s) => s.status));
    if (status == ConnectionStatus.connected) return const SizedBox.shrink();

    final (text, color) = switch (status) {
      ConnectionStatus.connecting => ('連線中…', Colors.orange),
      _ => ('已斷線，自動重連中…', Colors.red),
    };
    return Container(
      width: double.infinity,
      color: color,
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Text(
        text,
        textAlign: TextAlign.center,
        style: const TextStyle(color: Colors.white),
      ),
    );
  }
}
