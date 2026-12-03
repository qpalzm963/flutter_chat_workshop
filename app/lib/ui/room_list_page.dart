import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/chat_service.dart';
import '../models/room.dart';
import 'connection_banner.dart';

class RoomListPage extends ConsumerStatefulWidget {
  const RoomListPage({super.key, required this.me});

  final String me;

  @override
  ConsumerState<RoomListPage> createState() => _RoomListPageState();
}

class _RoomListPageState extends ConsumerState<RoomListPage> {
  String get _me => widget.me;

  ChatService get _service => ref.read(chatServiceProvider(_me)).requireValue;

  void _open(Room room) {
    // TODO(第 8 堂) ⑤ 私聊：讓列表的 _open 打開 ChatPage(me, room)
    //   提示：starter 已經算好 dm:A:B，也在本地先建房。送出第一句時，Server 那邊會發生什麼事？
    //   這裡：打開這個房間的聊天頁：ChatPage 要改成吃 (me, room)
  }

  /// 私聊：選線上學員 → 算出 dm:A:B → 先在本地建房，第一則送出時 Server 自動建房
  Future<void> _newDm() async {
    final List<String> online;
    try {
      online = (await _service.api.fetchOnlineUsers()).where((u) => u != _me).toList();
    } catch (_) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('拿不到在線名單')));
      return;
    }
    if (!mounted) return;
    final other = await showModalBottomSheet<String>(
      context: context,
      builder: (context) => SafeArea(
        child: online.isEmpty
            ? const Padding(padding: EdgeInsets.all(24), child: Text('目前沒有其他人在線'))
            : ListView(
                shrinkWrap: true,
                children: [
                  for (final u in online)
                    ListTile(leading: const Icon(Icons.person), title: Text(u), onTap: () => Navigator.pop(context, u)),
                ],
              ),
      ),
    );
    if (other == null) return;
    final id = Room.dmId(_me, other);
    await _service.store.ensureRoom(Room(id: id, name: id, kind: 'dm', members: [_me, other]..sort()));
    final room = await _service.store.room(id);
    if (room != null && mounted) _open(room);
  }

  @override
  Widget build(BuildContext context) {
    final rooms = ref.watch(roomsProvider(_me)).value ?? const <Room>[];
    return Scaffold(
      appBar: AppBar(title: Text('聊天室（$_me）')),
      floatingActionButton: FloatingActionButton(tooltip: '私聊', onPressed: _newDm, child: const Icon(Icons.edit)),
      body: Column(
        children: [
          ConnectionBanner(me: _me),
          Expanded(
            child: rooms.isEmpty
                ? const Center(child: Text('還沒有房間'))
                : ListView.separated(
                    itemCount: rooms.length,
                    separatorBuilder: (_, _) => const Divider(height: 1),
                    itemBuilder: (context, i) => _RoomTile(room: rooms[i], me: _me, onTap: () => _open(rooms[i])),
                  ),
          ),
        ],
      ),
    );
  }
}

class _RoomTile extends StatelessWidget {
  const _RoomTile({required this.room, required this.me, required this.onTap});

  final Room room;
  final String me;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final icon = switch (room.kind) {
      'dm' => Icons.person,
      'lobby' => Icons.campaign,
      'private' => Icons.lock,
      _ => Icons.group,
    };
    final preview = room.lastText == null ? '還沒有訊息' : '${room.lastSender}：${room.lastText}';
    return ListTile(
      leading: CircleAvatar(child: Icon(icon)),
      title: Text(room.titleFor(me)),
      subtitle: Text(preview, maxLines: 1, overflow: TextOverflow.ellipsis),
      onTap: onTap,
    );
  }
}
