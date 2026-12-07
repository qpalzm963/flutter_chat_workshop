// 工作坊共用聊天室 Server + 講師儀表板（純 dart:io，零依賴）
//
//   dart run server.dart [--admin=Vince] [--data=state.json | --no-data] [--port=8080] [--level=raw|echo|ack]
//   --data：狀態存檔（訊息、房間、分房、水位線、行為等級、講師名字），重啟後 seq 接續。
//           預設是 server.dart 旁邊的 state.json；--no-data 只放記憶體
//   --admin：講師名字，給過一次就記在存檔裡，之後不用再帶
//   儀表板與講師指令都只接受 Server 這台電腦（localhost）
//   儀表板：http://localhost:8080/admin
//
// ── 連線 ──
//   ws://host:8080/ws?user=Amy        一條 WS 承載所有房間
//   缺 user → 400；同名已在線 → 409；被 /drop 或儀表板暫時拒絕 → 503
//   （同名的舊連線若已被 /zombie，視為死線，新連線直接取代它）
//
// ── 行為等級（儀表板切換，或啟動參數 --level）──
//   raw   第 1 堂前半：收到什麼就把「純文字」廣播給房間所有人（含發送者）
//   echo  第 1～3 堂：廣播 JSON message 給房間所有人（含發送者），不回 ACK
//   ack   第 4 堂起：message 只廣播給「其他人」，發送者收到 ack（拿 seq）
//
// ── client → server ──
//   純字串 "hi"                                         視為一則訊息（第 1 堂）
//   {"type":"send","text":"hi","client_msg_id":"uuid","room_id":"pair:Amy:Bob"}
//      type 也接受 "message"；sender 一律以連線的 user 為準
//      沒帶 client_msg_id（第 1～3 堂）→ Server 自動補
//      沒帶 room_id（第 1～7 堂）→ 送到講師分配給你的房間；第 8 堂起以 room_id 為準
//      room_id 為 dm:A:B（名字排序）且房間不存在 → 自動建立 2 人私聊房
//   {"type":"read","room_id":"...","seq":42}             已讀水位線（只會前進）
//   {"type":"ping"}
//
// ── server → client（JSON 等級）──
//   {"type":"message","room_id","seq","client_msg_id","sender","text","ts"}
//   {"type":"ack","room_id","seq","client_msg_id","ts"}          （ack 等級才有）
//   {"type":"read","room_id","user","seq"}                        有人的水位線前進
//   {"type":"room_added","room":{...同 GET /rooms 的一筆}}        被拉進新房間
//   {"type":"pong"}   {"type":"error","message":"..."}
//
// ── REST（訊息一律依 seq 由小到大；seq 以房間為單位）──
//   GET /rooms?user=Amy
//       {"assigned_room_id":"...","rooms":[{id,name,kind,members,last_seq,
//         last_message,last_read_seq,reads:{user:seq}}]}
//   GET /rooms/{id}/messages?before_seq=X | after_seq=X | around_seq=X  [&limit=50]
//       不帶 cursor → 最新一頁；limit 預設 50、上限 200
//   GET /users                     {"online":[...]}  在線學員（第 8 堂私聊選人）
//   GET /messages?user=Amy&...     同上，房間＝講師分配給 Amy 的房間（第 6～7 堂用，還沒有 room_id）
//
// ── 現場搞破壞指令（直接在聊天室輸入；訊息照常儲存與 ACK，之後才生效）──
//   /delay            發送者 3 秒後才收到 ack（echo 等級：3 秒後才收到自己的回音）
//   /fail             照存照廣播，但「回條弄丟」：不回 ack／不回音給發送者；重試同一則的回條也弄丟
//                     → 紅點會留著、夥伴只收到一則（測冪等）
//   /drop [名字|@all] 踢斷連線、5 秒內拒絕「被踢者」重連，2 秒後機器人在被踢者房間發 3 句
//   /zombie [名字|@all] 連線不關，但 Server 不再理那條連線（不回 pong / ack / 訊息）
//   指定對象只開放講師（--admin=名字，且要從 Server 這台電腦連線）；不帶對象一律只影響自己
import 'dart:async';
import 'dart:convert';
import 'dart:io';

// ───────────────────────── 狀態 ─────────────────────────

enum Level { raw, echo, ack }

class Room {
  Room(this.id, this.name, this.kind);
  final String id;
  final String name;
  final String kind; // private | pair | lobby | group | dm
  final members = <String>{};
  final messages = <Map<String, dynamic>>[]; // messages[i]['seq'] == i + 1
  final reads = <String, int>{}; // user → last_read_seq
  int get lastSeq => messages.length;
}

class Conn {
  Conn(this.user, this.ws, {required this.local});
  final String user;
  final WebSocket ws;
  final bool local; // 從 Server 這台電腦連進來（講師的模擬器）
  bool zombie = false;
}

String? admin;
var level = Level.raw;
var delayMs = 0;
var serverPort = 8080;
var lanIps = <String>[];

final rooms = <String, Room>{};
final conns = <String, Conn>{}; // user → 目前的連線（同名只允許一條）
final assigned = <String, String>{}; // user → 講師分配的房間（不帶 room_id 的訊息送這裡）
final blockedUntil = <String, DateTime>{};
final byClientId = <String, Map<String, dynamic>>{}; // 冪等去重表
final attempts = <Map<String, dynamic>>[]; // 連線嘗試紀錄（重連時間軸）
final drops = <Map<String, dynamic>>[]; // /drop 事件（重連時間軸的 t=0）
final events = <Map<String, dynamic>>[]; // 儀表板的事件紀錄（最近 100 筆）
File? dataFile;
var _autoId = 0;
var _groupId = 0;

const dropRejectFor = Duration(seconds: 5);
const botDelay = Duration(seconds: 2);
const slowAck = Duration(seconds: 3);

Future<List<String>> _detectLanIps() async {
  try {
    final ifs = await NetworkInterface.list(type: InternetAddressType.IPv4, includeLoopback: false);
    final ips = <String>{};
    bool isVirtualIf(String name) =>
        RegExp(r'^(utun|awdl|llw|bridge|lo|docker|veth|vmnet|vboxnet|tailscale)').hasMatch(name);
    for (final i in ifs) {
      if (isVirtualIf(i.name)) continue;
      for (final a in i.addresses) {
        final ip = a.address;
        if (a.isLoopback || ip.startsWith('169.254.') || ip.startsWith('198.18.') || ip.startsWith('198.19.')) continue;
        ips.add(ip);
      }
    }
    final list = ips.toList();
    list.sort((a, b) {
      int rank(String s) => s.startsWith('192.168.') ? 0 : s.startsWith('10.') ? 1 : s.startsWith('172.') ? 2 : 3;
      return rank(a).compareTo(rank(b));
    });
    return list;
  } catch (_) {
    return const [];
  }
}

Future<void> main(List<String> args) async {
  var port = 8080;
  String? dataPath = Platform.script.resolve('state.json').toFilePath();
  String? adminArg;
  for (final a in args) {
    if (a.startsWith('--admin=')) adminArg = a.substring(8);
    if (a.startsWith('--port=')) port = int.parse(a.substring(7));
    if (a.startsWith('--level=')) level = Level.values.byName(a.substring(8));
    if (a.startsWith('--data=')) dataPath = a.substring(7);
    if (a == '--no-data') dataPath = null;
  }
  serverPort = port;
  lanIps = await _detectLanIps();
  if (dataPath != null) _startPersistence(File(dataPath));
  if (adminArg != null) admin = adminArg; // 這次有帶就以這次為準（也會存進存檔）
  _dirty = true;
  final server = await HttpServer.bind(InternetAddress.anyIPv4, port);
  final ipHint = lanIps.isEmpty ? 'localhost' : lanIps.join(', ');
  _log('listening on :$port (LAN: $ipHint)  ws=/ws?user=  dashboard=http://localhost:$port/admin  '
      'admin=${admin ?? '(未設定)'}  level=${level.name}  data=${dataPath ?? '(只放記憶體)'}');
  await for (final req in server) {
    _handle(req).catchError((Object e) async {
      _log('error: $e');
      // 回一個錯誤，不要讓瀏覽器 / App 一直等（回應已經送出的話就算了）
      try {
        await _json(req, {'error': '$e'}, status: 500);
      } catch (_) {}
    });
  }
}

Future<void> _handle(HttpRequest req) async {
  final seg = req.uri.pathSegments;
  final path = req.uri.path;
  if (path == '/ws') return _handleWs(req);
  // 儀表板只給講師：只接受 Server 這台電腦自己（localhost）連進來；學員在同網段打開也不能操作
  if (path == '/' || path.startsWith('/admin')) {
    final local = req.connectionInfo?.remoteAddress.isLoopback ?? false;
    if (!local) {
      _log('denied dashboard from ${req.connectionInfo?.remoteAddress.address}');
      return _json(req, {'error': '儀表板只開放 Server 本機（localhost）使用'}, status: 403);
    }
  }
  if (req.method == 'GET' && (path == '/' || path == '/admin')) {
    return _servePage(req, 'dashboard.html');
  }
  if (req.method == 'GET' && path == '/ws-test') {
    return _servePage(req, 'ws-test.html');
  }
  if (req.method == 'GET' && path == '/admin/state') return _json(req, _adminState(req.uri.queryParameters['room']));
  if (req.method == 'POST' && path == '/admin/action') return _adminAction(req);
  if (req.method == 'GET' && path == '/rooms') return _getRooms(req);
  if (req.method == 'GET' && path == '/users') return _json(req, {'online': conns.keys.toList()..sort()});
  if (req.method == 'GET' && path == '/messages') {
    final room = rooms[assigned[req.uri.queryParameters['user']]];
    if (room == null) return _json(req, {'error': 'unknown user'}, status: 404);
    return _json(req, {'messages': _page(room, req.uri.queryParameters)});
  }
  if (req.method == 'GET' && seg.length == 3 && seg[0] == 'rooms' && seg[2] == 'messages') {
    final room = rooms[seg[1]];
    if (room == null) return _json(req, {'error': 'unknown room'}, status: 404);
    return _json(req, {'messages': _page(room, req.uri.queryParameters)});
  }
  return _json(req, {'error': 'not found'}, status: 404);
}

// ───────────────────────── WebSocket ─────────────────────────

Future<void> _handleWs(HttpRequest req) async {
  final user = req.uri.queryParameters['user']?.trim() ?? '';
  Future<void> reject(int status, String result, String reason) async {
    _attempt(user, result);
    _event('拒絕連線 ${user.isEmpty ? '(沒有名字)' : user}：$reason', kind: 'warn');
    req.response
      ..statusCode = status
      ..headers.contentType = ContentType('text', 'plain', charset: 'utf-8')
      ..write(reason);
    await req.response.close();
  }

  if (user.isEmpty) return reject(HttpStatus.badRequest, 'bad', '缺少 ?user=名字');
  if (!WebSocketTransformer.isUpgradeRequest(req)) return reject(HttpStatus.badRequest, 'bad', '不是 WebSocket 握手');
  final until = blockedUntil[user];
  if (until != null && DateTime.now().isBefore(until)) {
    return reject(HttpStatus.serviceUnavailable, 'blocked', '暫時拒絕連線（剩 ${until.difference(DateTime.now()).inSeconds + 1} 秒）');
  }
  final old = conns[user];
  if (old != null) {
    if (!old.zombie) return reject(HttpStatus.conflict, 'duplicate', '同名「$user」已在線');
    conns.remove(user);
    old.ws.close(WebSocketStatus.goingAway, 'replaced');
  }

  final ws = await WebSocketTransformer.upgrade(req);
  ws.pingInterval = const Duration(seconds: 5); // 協議層 ping：清掉 hot restart 留下的死線，與 App 心跳無關
  final conn = Conn(user, ws, local: req.connectionInfo?.remoteAddress.isLoopback ?? false);
  conns[user] = conn;
  _attempt(user, 'ok');
  _event('$user 連上（在線 ${conns.length} 人）', kind: 'ok');
  if (!assigned.containsKey(user)) _assign([user], _privateRoom(user));
  ws.listen(
    (data) => _onData(conn, data),
    onDone: () {
      if (conns[user] == conn) conns.remove(user);
      _event('$user 斷線（在線 ${conns.length} 人）');
    },
    onError: (_) {},
  );
}

void _onData(Conn c, dynamic data) {
  if (c.zombie || data is! String) return;
  Object? decoded;
  try {
    decoded = jsonDecode(data);
  } catch (_) {}
  if (decoded is! Map<String, dynamic>) {
    _onSend(c, {'text': data}); // 第 1 堂：純字串
    return;
  }
  switch (decoded['type']) {
    case 'ping':
      _sendJson(c, {'type': 'pong'});
    case 'send' || 'message':
      _onSend(c, decoded);
    case 'read':
      final room = _roomFor(c, decoded['room_id']);
      final seq = decoded['seq'];
      if (room != null && seq is int) _setRead(room, c.user, seq);
    default:
      _error(c, '不認得的 type: ${decoded['type']}');
  }
}

Future<void> _onSend(Conn c, Map<String, dynamic> json) async {
  if (delayMs > 0) await Future<void>.delayed(Duration(milliseconds: delayMs));
  final text = (json['text'] ?? '').toString().trim();
  if (text.isEmpty) return;
  final roomId = json['room_id'];
  if (roomId is String && roomId.startsWith('dm:') && !rooms.containsKey(roomId)) {
    if (!_createDm(c, roomId)) return;
  }
  final room = _roomFor(c, roomId);
  if (room == null) return;

  var cid = json['client_msg_id'];
  if (cid is! String || cid.isEmpty) cid = 'srv-${++_autoId}';

  // 冪等：同一個 client_msg_id 重送 → 回同一筆，不重複存、不重複廣播
  final existing = byClientId[cid];
  if (existing != null) {
    if (_isFail(existing['text'] as String)) {
      _log('duplicate $cid (/fail) → receipt dropped again');
      return; // 簡報的設定：/fail 這一則連重試的回條也弄丟 → 紅點留著，夥伴仍只收到一則
    }
    _log('duplicate $cid → re-ack seq=${existing['seq']}');
    if (level == Level.ack) _sendJson(c, _ack(existing));
    if (level == Level.echo) _sendJson(c, {'type': 'message', ...existing});
    return;
  }

  final msg = _store(room, cid, c.user, text);
  final parts = text.split(RegExp(r'\s+'));
  final cmd = parts.first;
  final target = parts.length > 1 ? parts[1] : null;
  _deliver(
    room,
    msg,
    sender: c,
    skipSender: _isFail(text),
    senderDelay: cmd == '/delay' ? slowAck : Duration.zero,
  );
  if (cmd == '/fail') _event('${c.user} /fail：${room.id}#${msg['seq']} 已存，回條弄丟');
  if (cmd == '/drop') _drop(_targets(c, target), by: c.user);
  if (cmd == '/zombie') _zombie(_targets(c, target));
}

bool _isFail(String text) => text.split(RegExp(r'\s+')).first == '/fail';

/// 把訊息送給房間內所有在線成員；發送者依行為等級拿到「回音」或「ack」
void _deliver(Room room, Map<String, dynamic> msg,
    {Conn? sender, bool skipSender = false, Duration senderDelay = Duration.zero}) {
  for (final m in room.members) {
    final c = conns[m];
    if (c == null) continue;
    if (c != sender) {
      _sendMsg(c, msg);
      continue;
    }
    if (skipSender) continue;
    void receipt() => level == Level.ack ? _sendJson(c, _ack(msg)) : _sendMsg(c, msg);
    senderDelay == Duration.zero ? receipt() : Timer(senderDelay, receipt);
  }
}

List<String> _targets(Conn c, String? arg) {
  if (arg == null) return [c.user];
  if (c.user != admin) {
    _error(c, '指定對象只開放講師');
    return const [];
  }
  if (!c.local) {
    // 講師沒上線時別人也能用講師名字登入：指定對象的指令只接受 Server 這台電腦上的模擬器
    _error(c, '指定對象的指令只接受從 Server 這台電腦連線；請改用儀表板的按鈕');
    _event('${c.user}（非本機）想下指定對象的指令，已拒絕', kind: 'warn');
    return const [];
  }
  if (arg == '@all') return conns.keys.where((u) => u != c.user).toList();
  if (!conns.containsKey(arg)) {
    _error(c, '$arg 不在線');
    return const [];
  }
  return [arg];
}

void _drop(List<String> users, {required String by}) {
  if (users.isEmpty) return;
  _event('/drop（$by）→ ${users.join('、')}', kind: 'warn');
  final now = DateTime.now();
  drops.add({'t': now.millisecondsSinceEpoch, 'by': by, 'users': users});
  if (drops.length > 10) drops.removeAt(0);
  final affected = <Room>{};
  for (final u in users) {
    blockedUntil[u] = now.add(dropRejectFor);
    final room = rooms[assigned[u]];
    if (room != null) affected.add(room);
    conns[u]?.ws.close(WebSocketStatus.goingAway, 'dropped');
  }
  Timer(botDelay, () {
    for (final room in affected) {
      for (final t in ['你剛剛斷線了吧？', '這三句是你斷線時我偷偷講的', '有自動補回來就代表 Delta Sync 成功 🎉']) {
        _deliver(room, _store(room, 'bot-${++_autoId}', '🤖 Bot', t));
      }
    }
  });
}

void _zombie(List<String> users) {
  for (final u in users) {
    conns[u]?.zombie = true;
  }
  if (users.isNotEmpty) _event('/zombie → ${users.join('、')}', kind: 'warn');
}

void _reject(String user, int seconds) {
  blockedUntil[user] = DateTime.now().add(Duration(seconds: seconds));
  conns[user]?.ws.close(WebSocketStatus.goingAway, 'rejected');
  _event('拒絕 $user 連線 $seconds 秒', kind: 'warn');
}

// ───────────────────────── 房間 ─────────────────────────

Room _room(String id, String name, String kind) => rooms.putIfAbsent(id, () => Room(id, name, kind));

String _base(String user) => user.split('-').first; // Amy 與 Amy-2（第二台模擬器）同一間私人房

Room _privateRoom(String user) => _room('private:${_base(user)}', '${_base(user)} 的私人房', 'private');

/// 分房（私人房 / 兩兩一組 / 大廳）＝搬家：離開舊的分配房、加入新房（整批加完才推 room_added）
void _assign(Iterable<String> users, Room room) {
  for (final user in users) {
    final old = assigned[user];
    final oldRoom = rooms[old];
    if (oldRoom != null && old != room.id) _leave(oldRoom, user);
    assigned[user] = room.id;
  }
  _dirty = true;
  _addMembers(room, users);
}

/// 離開房間：連已讀一起拿掉，並告訴還在房裡的人「他的已讀歸零」，免得已讀 N 還算到他
void _leave(Room room, String user) {
  final wasMember = room.members.remove(user);
  final hadRead = room.reads.remove(user) != null;
  if (wasMember || hadRead) _dirty = true;
  if (!hadRead) return;
  final ev = {'type': 'read', 'room_id': room.id, 'user': user, 'seq': 0};
  for (final m in room.members) {
    final c = conns[m];
    if (c != null) _sendJson(c, ev);
  }
}

/// 先全部加完再推 room_added，每個人拿到的成員名單才完整
void _addMembers(Room room, Iterable<String> users) {
  final added = users.where(room.members.add).toList();
  if (added.isEmpty) return;
  _dirty = true;
  for (final u in added) {
    final c = conns[u];
    if (c != null) _sendJson(c, {'type': 'room_added', 'room': _summary(room, u)});
  }
}

bool _createDm(Conn c, String id) {
  final p = id.split(':');
  if (p.length != 3 || p[1].isEmpty || p[1].compareTo(p[2]) >= 0 || !(p[1] == c.user || p[2] == c.user)) {
    _error(c, '私聊房 ID 要是 dm:A:B（名字排序、包含自己）');
    return false;
  }
  final room = _room(id, '${p[1]} & ${p[2]}', 'dm');
  _addMembers(room, [p[1], p[2]]);
  _event('私聊建立 $id');
  return true;
}

Room? _roomFor(Conn c, Object? roomId) {
  final id = roomId is String ? roomId : assigned[c.user];
  final room = rooms[id];
  if (room == null) {
    _error(c, '房間 $id 不存在');
    return null;
  }
  if (!room.members.contains(c.user)) {
    _error(c, '你不在房間 $id');
    return null;
  }
  return room;
}

Map<String, dynamic> _store(Room room, String cid, String sender, String text) {
  final msg = <String, dynamic>{
    'room_id': room.id,
    'seq': room.lastSeq + 1,
    'client_msg_id': cid,
    'sender': sender,
    'text': text,
    'ts': DateTime.now().millisecondsSinceEpoch,
  };
  room.messages.add(msg);
  _dirty = true;
  byClientId[cid] = msg;
  return msg;
}

/// 水位線：學員回報只能前進；講師（force）可以設回去
void _setRead(Room room, String user, int seq, {bool force = false}) {
  seq = seq.clamp(0, room.lastSeq);
  final old = room.reads[user] ?? 0;
  if (!force && seq <= old) return;
  room.reads[user] = seq;
  _dirty = true;
  final ev = {'type': 'read', 'room_id': room.id, 'user': user, 'seq': seq};
  for (final m in room.members) {
    final c = conns[m];
    if (c != null) _sendJson(c, ev);
  }
}

Map<String, dynamic> _summary(Room r, String user) => {
      'id': r.id,
      'name': r.name,
      'kind': r.kind,
      'members': r.members.toList()..sort(),
      'last_seq': r.lastSeq,
      'last_message': r.messages.isEmpty ? null : r.messages.last,
      'last_read_seq': r.reads[user] ?? 0,
      'reads': r.reads,
    };

// ───────────────────────── REST ─────────────────────────

Future<void> _getRooms(HttpRequest req) async {
  final user = req.uri.queryParameters['user'];
  if (user == null || user.isEmpty) return _json(req, {'error': '缺少 ?user='}, status: 400);
  final mine = rooms.values.where((r) => r.members.contains(user)).map((r) => _summary(r, user)).toList();
  return _json(req, {'assigned_room_id': assigned[user], 'rooms': mine});
}

List<Map<String, dynamic>> _page(Room room, Map<String, String> q) {
  final limit = (int.tryParse(q['limit'] ?? '') ?? 50).clamp(1, 200);
  final before = int.tryParse(q['before_seq'] ?? '');
  final after = int.tryParse(q['after_seq'] ?? '');
  final around = int.tryParse(q['around_seq'] ?? '');
  final all = room.messages; // all[i].seq == i + 1，可以直接用 index 切
  int start, end; // [start, end) 的 index
  if (after != null) {
    start = after.clamp(0, all.length);
    end = (start + limit).clamp(0, all.length);
  } else if (around != null) {
    start = (around - 1 - limit ~/ 2).clamp(0, all.length);
    end = (start + limit).clamp(0, all.length);
  } else {
    end = (before == null ? all.length : before - 1).clamp(0, all.length);
    start = (end - limit).clamp(0, end);
  }
  return all.sublist(start, end);
}

// ───────────────────────── 講師儀表板 API ─────────────────────────

Map<String, dynamic> _adminState(String? selected) {
  final now = DateTime.now();
  final users = {...assigned.keys, ...conns.keys}.toList()..sort();
  return {
    'admin': admin,
    'port': serverPort,
    'data': dataFile?.path,
    'events': events.reversed.take(60).toList(),
    'snapshots': _snapshots(),
    'ips': lanIps,
    'level': level.name,
    'delay_ms': delayMs,
    'users': [
      for (final u in users)
        {
          'name': u,
          'online': conns.containsKey(u),
          'zombie': conns[u]?.zombie ?? false,
          'blocked_s': blockedUntil[u] != null && now.isBefore(blockedUntil[u]!)
              ? blockedUntil[u]!.difference(now).inSeconds + 1
              : 0,
          'room': assigned[u],
        }
    ],
    'rooms': [
      for (final r in rooms.values)
        {
          'id': r.id,
          'name': r.name,
          'kind': r.kind,
          'members': r.members.toList()..sort(),
          'last_seq': r.lastSeq,
          'reads': r.reads,
        }
    ],
    'messages': rooms[selected] == null
        ? []
        : rooms[selected]!.messages.sublist((rooms[selected]!.lastSeq - 50).clamp(0, rooms[selected]!.lastSeq)),
    'timeline': [
      // 每一輪：從這次 /drop 到 40 秒後或下一次 /drop（不混到下一輪）
      for (var i = drops.length - 1; i >= 0 && i >= drops.length - 3; i--)
        {
          ...drops[i],
          'attempts': [
            for (final a in attempts)
              if ((drops[i]['users'] as List).contains(a['user']) &&
                  (a['t'] as int) >= (drops[i]['t'] as int) &&
                  (a['t'] as int) <= (drops[i]['t'] as int) + 40000 &&
                  (i == drops.length - 1 || (a['t'] as int) < (drops[i + 1]['t'] as int)))
                {'user': a['user'], 'dt': (a['t'] as int) - (drops[i]['t'] as int), 'result': a['result']}
          ]
        }
    ],
  };
}

/// 儀表板按鈕失敗時回 400 + 看得懂的原因，儀表板會跳紅色提示
class _AdminError implements Exception {
  _AdminError(this.message);
  final String message;
  @override
  String toString() => message;
}

Future<void> _adminAction(HttpRequest req) async {
  final Map<String, dynamic> body;
  try {
    body = jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>;
  } catch (_) {
    return _json(req, {'error': '看不懂的請求內容（不是 JSON）'}, status: 400);
  }
  _log('admin: $body');
  try {
    _runAdminAction(body);
  } on _AdminError catch (e) {
    _event('儀表板操作失敗：$e', kind: 'err');
    return _json(req, {'error': e.message}, status: 400);
  } on TypeError catch (e) {
    _event('儀表板操作失敗：參數不對（$e）', kind: 'err');
    return _json(req, {'error': '參數不完整或格式不對：${jsonEncode(body)}'}, status: 400);
  }
  _dirty = true;
  return _json(req, {'ok': true});
}

void _runAdminAction(Map<String, dynamic> body) {
  final online = conns.keys.toList();
  List<String> who() => body['user'] == '@all' ? online : [body['user'] as String];
  Room room() {
    final id = body['room'];
    if (id == null || id == '') throw _AdminError('請先在「房間列表」點選一間房間');
    return rooms[id] ?? (throw _AdminError('找不到房間「$id」（可能已被刪除，請重新整理）'));
  }

  switch (body['action']) {
    case 'level':
      final name = body['level'];
      level = Level.values.firstWhere((l) => l.name == name, orElse: () => throw _AdminError('沒有「$name」這個等級'));
    case 'delay':
      delayMs = body['ms'] as int;
    case 'drop':
      _drop(who(), by: 'dashboard');
    case 'zombie':
      _zombie(who());
    case 'reject':
      _reject(body['user'] as String, body['seconds'] as int);
    case 'assign':
      switch (body['mode']) {
        case 'private':
          final byRoom = <Room, List<String>>{};
          for (final u in online) {
            byRoom.putIfAbsent(_privateRoom(u), () => []).add(u);
          }
          byRoom.forEach((r, users) => _assign(users, r));
        case 'lobby':
          final lobby = _room('lobby', '大廳', 'lobby');
          _assign(online, lobby);
        case 'pairs':
          // 以「人」為單位兩兩一組（Amy 與 Amy-2 算同一人）；奇數時最後一組 3 人
          final groups = <String, List<String>>{};
          for (final u in online) {
            groups.putIfAbsent(_base(u), () => []).add(u);
          }
          final bases = groups.keys.toList()..sort();
          for (var i = 0; i < bases.length; i += 2) {
            final take = (bases.length - i == 3) ? 3 : 2;
            final chunk = bases.sublist(i, (i + take).clamp(0, bases.length));
            final r = _room('pair:${chunk.join(':')}', chunk.join(' & '), 'pair');
            _assign([for (final b in chunk) ...groups[b]!], r);
            if (take == 3) break;
          }
      }
    case 'group':
      final r = _room('group:${++_groupId}', body['name'] as String, 'group');
      _addMembers(r, (body['users'] as List).cast<String>());
    case 'say':
      final r = room();
      _deliver(r, _store(r, 'admin-${++_autoId}', admin ?? '📢 講師', body['text'] as String));
    case 'flood':
      final r = room();
      for (var i = 1; i <= (body['n'] as int); i++) {
        _deliver(r, _store(r, 'flood-${++_autoId}', '🤖 Bot', '灌水訊息 #$i'));
      }
    case 'read':
      _setRead(room(), body['user'] as String, body['seq'] as int, force: true);
    case 'remove':
      final target = body['user'] as String;
      final list = target == '@offline'
          ? {...assigned.keys, ...conns.keys}.where((u) => !conns.containsKey(u)).toList()
          : [target];
      for (final u in list) {
        conns.remove(u)?.ws.close(WebSocketStatus.goingAway, 'removed');
        blockedUntil.remove(u);
        assigned.remove(u);
        for (final r in rooms.values) {
          _leave(r, u);
        }
      }
      rooms.removeWhere((_, r) => r.kind == 'private' && r.members.isEmpty);
    case 'snapshot_save':
      final f = _snapshotFile(body['name']);
      f.parent.createSync(recursive: true);
      f.writeAsStringSync(jsonEncode(_dump()));
      _event('存檔點「${body['name']}」已儲存', kind: 'ok');
    case 'snapshot_restore':
      final f = _snapshotFile(body['name']);
      if (!f.existsSync()) throw _AdminError('還沒有「${body['name']}」這個存檔點');
      _load(jsonDecode(f.readAsStringSync()) as Map<String, dynamic>);
      // 狀態整個換掉了：把大家踢下線，重連時重新拉資料
      for (final c in conns.values.toList()) {
        c.ws.close(WebSocketStatus.goingAway, 'restored');
      }
      conns.clear();
      blockedUntil.clear();
      _event('已還原到存檔點「${body['name']}」（所有人會重連）', kind: 'warn');
    default:
      throw _AdminError('不認得的操作：${body['action']}');
  }
}

// ───────────────────────── 存檔（--data=state.json）─────────────────────────
// 課程分好幾週上，Server 重啟後 seq 必須接續，否則學員本地 DB 會跟 Server 對不上。
// 每 2 秒若有變動就整份寫檔（先寫暫存檔再 rename，避免寫到一半當機留下壞檔）；Ctrl+C 時再存一次。
// 連線狀態（在線、zombie、拒絕中）不存：重啟後大家本來就要重連。

var _dirty = false;

Map<String, dynamic> _dump() => {
      'admin': admin,
      'level': level.name,
      'delay_ms': delayMs,
      'auto_id': _autoId,
      'group_id': _groupId,
      'assigned': assigned,
      'rooms': [
        for (final r in rooms.values)
          {'id': r.id, 'name': r.name, 'kind': r.kind, 'members': r.members.toList(), 'reads': r.reads, 'messages': r.messages}
      ],
    };

/// 整份換掉（啟動讀檔、還原存檔點都走這裡）
void _load(Map<String, dynamic> j) {
  admin = j['admin'] as String? ?? admin;
  level = Level.values.byName(j['level'] as String);
  delayMs = j['delay_ms'] as int;
  _autoId = j['auto_id'] as int;
  _groupId = j['group_id'] as int;
  assigned
    ..clear()
    ..addAll((j['assigned'] as Map).cast<String, String>());
  rooms.clear();
  byClientId.clear();
  for (final r in (j['rooms'] as List).cast<Map<String, dynamic>>()) {
    final room = _room(r['id'] as String, r['name'] as String, r['kind'] as String);
    room.members.addAll((r['members'] as List).cast<String>());
    room.reads.addAll((r['reads'] as Map).cast<String, int>());
    for (final m in (r['messages'] as List).cast<Map<String, dynamic>>()) {
      room.messages.add(m);
      byClientId[m['client_msg_id'] as String] = m;
    }
  }
  _dirty = true;
}

// ── 存檔點：每堂開場存一份，排練或弄亂時一鍵還原（放在 server.dart 旁邊的 snapshots/）
File _snapshotFile(Object? name) {
  if (name is! String || !RegExp(r'^[\w-]{1,40}$').hasMatch(name)) throw _AdminError('存檔點名稱不合法：$name');
  return File.fromUri(Platform.script.resolve('snapshots/$name.json'));
}

Map<String, int> _snapshots() {
  final dir = Directory.fromUri(Platform.script.resolve('snapshots/'));
  if (!dir.existsSync()) return {};
  return {
    for (final f in dir.listSync().whereType<File>().where((f) => f.path.endsWith('.json')))
      f.uri.pathSegments.last.replaceAll('.json', ''): f.lastModifiedSync().millisecondsSinceEpoch,
  };
}

void _startPersistence(File file) {
  dataFile = file;
  if (file.existsSync()) {
    _load(jsonDecode(file.readAsStringSync()) as Map<String, dynamic>);
    _log('loaded ${file.path}: ${rooms.length} rooms, ${byClientId.length} messages');
  }
  void save() {
    if (!_dirty) return;
    _dirty = false;
    final tmp = File('${file.path}.tmp');
    tmp.writeAsStringSync(jsonEncode(_dump()));
    tmp.renameSync(file.path);
  }

  Timer.periodic(const Duration(seconds: 2), (_) => save());
  ProcessSignal.sigint.watch().listen((_) {
    save();
    exit(0);
  });
}

// ───────────────────────── helpers ─────────────────────────

Map<String, dynamic> _ack(Map<String, dynamic> m) =>
    {'type': 'ack', 'room_id': m['room_id'], 'seq': m['seq'], 'client_msg_id': m['client_msg_id'], 'ts': m['ts']};

void _sendMsg(Conn c, Map<String, dynamic> msg) {
  if (c.zombie) return;
  c.ws.add(level == Level.raw ? msg['text'] as String : jsonEncode({'type': 'message', ...msg}));
}

/// 控制事件（pong / ack / read / room_added / error）：raw 等級的學員還不會解析 JSON，pong 以外都不送
void _sendJson(Conn c, Map<String, dynamic> json) {
  if (c.zombie) return;
  if (level == Level.raw && json['type'] != 'pong') return;
  c.ws.add(jsonEncode(json));
}

void _error(Conn c, String message) {
  _event('回錯誤給 ${c.user}：$message', kind: 'err');
  _sendJson(c, {'type': 'error', 'message': message});
}

void _attempt(String user, String result) {
  attempts.add({'user': user, 't': DateTime.now().millisecondsSinceEpoch, 'result': result});
  if (attempts.length > 3000) attempts.removeRange(0, 1000);
}

Future<void> _json(HttpRequest req, Object body, {int status = 200}) async {
  req.response
    ..statusCode = status
    ..headers.contentType = ContentType.json
    ..write(jsonEncode(body));
  await req.response.close();
}

/// 頁面放在 server.dart 旁邊的 .html：每次請求重讀，改完重新整理瀏覽器就看得到，不用重開 Server
Future<void> _servePage(HttpRequest req, String name) async {
  req.response.headers.contentType = ContentType.html;
  req.response.write(await File.fromUri(Platform.script.resolve(name)).readAsString());
  await req.response.close();
}

/// 印到終端機，同時記到儀表板的事件紀錄
void _event(String text, {String kind = 'info'}) {
  _log(text);
  events.add({'t': DateTime.now().millisecondsSinceEpoch, 'text': text, 'kind': kind});
  if (events.length > 100) events.removeAt(0);
}

void _log(String s) => stdout.writeln('[${DateTime.now().toIso8601String().substring(11, 19)}] $s');
