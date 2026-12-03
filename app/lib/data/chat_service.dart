import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../config.dart';
import '../models/connection_status.dart';
import '../models/room.dart';
import 'chat_socket.dart';
import 'history_api.dart';
import 'local_message_store.dart';

/// App 層級：全 App 唯一的一條連線。房間列表頁和每個房間的 ChatController 都透過它收送。
// TODO(第 8 堂) ② 連線搬到 App 層級：ChatService 管 ACK / 逾時 / 補送，ChatController 每房一個
//   這裡：把 ACK / 逾時 / 補送從 ChatController 搬到這裡：ACK 只看 client_msg_id，沒開著的房間也可能有待送的訊息
//   提示：starter 已用 chatServiceProvider 開好 DB、建立 ChatService 並 start()。
//   ChatController 改吃 ChatArgs (me, roomId)，從 chatServiceProvider 拿 service，只收 room_id 是自己的 message。ACK 為什麼不用看 room_id？
// TODO(第 8 堂) ④ 房間列表：連上就 GET /rooms 寫進 DB；收到 room_added 就新增；新訊息更新預覽
//   這裡：連上就重拉房間列表（api.fetchRooms → store.upsertRooms，再 adoptLegacyMessages）、room_added 新增、任何房間的新訊息更新預覽
//   提示：預覽只能往前走：晚到的舊訊息，不能蓋掉比較新的那一句。
class ChatService {
  ChatService({required this.me, required this.store, HistoryApi? api})
    : api = api ?? HistoryApi(me),
      socket = ChatSocket(wsUrl(me));

  final String me;
  final LocalMessageStore store;
  final HistoryApi api;
  final ChatSocket socket;

  void start() {
    socket.connect();
  }

  void dispose() {
    socket.dispose();
  }
}

/// App 層級唯一的 ChatService：開 DB → 建立連線 → 開始收發。
/// autoDispose：沒人再看（返回暱稱頁）就自動 dispose，連線與計時器一起收乾淨。
final chatServiceProvider = FutureProvider.autoDispose.family<ChatService, String>((ref, me) async {
  ChatService? service;
  ref.onDispose(() => service?.dispose());
  final store = await LocalMessageStore.open(me);
  if (!ref.mounted) throw StateError('已離開，不再建立連線');
  return service = ChatService(me: me, store: store)..start();
});

/// 連線狀態：把 ChatSocket 的 ValueNotifier 接成 Provider，UI 與 Controller 都從這裡 watch / listen
final connectionStatusProvider = NotifierProvider.autoDispose
    .family<ConnectionStatusNotifier, ConnectionStatus, String>(ConnectionStatusNotifier.new);

class ConnectionStatusNotifier extends Notifier<ConnectionStatus> {
  ConnectionStatusNotifier(this.me);

  final String me;

  @override
  ConnectionStatus build() {
    final status = ref.watch(chatServiceProvider(me)).requireValue.socket.status;
    void onChanged() => state = status.value;
    status.addListener(onChanged);
    ref.onDispose(() => status.removeListener(onChanged));
    return status.value;
  }
}

/// 房間列表（依最後一則訊息時間排序）
final roomsProvider = StreamProvider.autoDispose.family<List<Room>, String>((ref, me) {
  return ref.watch(chatServiceProvider(me)).requireValue.store.watchRooms();
});
