part of 'astra_providers.dart';

/// RoyalCams 弹幕（跟随 V5 的 `royal` 弹幕实现，单独的弹幕文件）。
///
/// 协议：
/// 1. `POST /tools/amf.php?t=<ms>`（`method=getRoomData`，三个 `args[]`）拿到
///    `localData.dataKey` 与 `userData` 游客信息；
/// 2. `wss://chatNN.bcccdn.com/websocket`，`origin` 为站点本身；
/// 3. `{"id":1,"name":"joinRoom","args":[<房间>,<userData>,<dataKey>]}`，
///    应答带 `result.status` 即已加入；
/// 4. `ChatModule.connect` 的 `result.history` 是历史弹幕，之后是推送；
/// 5. 推送为 `{"type":"ServerMessageEvent:<NAME>","body":…,"ts":…}`。
///
/// 在线人数不推送，来自 `ChatModule.syncUserList` 的 `totalUsers + totalGuests`，
/// 每次心跳再读一次。
class RoyalChat implements BroadcastChat {
  RoyalChat(this.site, this.socket);
  final Royal site;
  final Sockets socket;

  static const String _chatUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36';

  /// 弹幕后端：chat06 TLS 失败，chat01/02/09+ 不解析，按 V5 的顺序试。
  static const List<String> hosts = ['chat03', 'chat04', 'chat05', 'chat07', 'chat08'];

  static List<Uri> get endpoints => [
    for (final host in hosts) Uri.parse('wss://$host.bcccdn.com/websocket'),
  ];

  @override
  ChatBroadcast address(Room playback) => (
    room: playback.chatRoom,
    channel: playback.chatRoom.value,
    anchor: playback.userId,
    occurrence: '',
    started: playback.started,
    replay: false,
  );

  @override
  Stream<ChatEvent> listen(RoomId id) => _listen(id);

  @override
  Stream<ChatEvent> listenFor(ChatBroadcast broadcast) => _listen(broadcast.room);

  Stream<ChatEvent> _listen(RoomId id) {
    var guest = <String, Object?>{};
    var key = '';
    var room = '';
    var nextId = 3;
    final pictures = <String, String>{};
    final missing = <String>{};
    return _textEvents(
      connect: (ensureSubscribed) async {
        final slug = id.value.trim();
        if (!Royal.isSlug(slug)) throw const Failure(Problem.unavailable, '房间标识无效');
        final data = await site._roomData(slug);
        final local = _map(data['localData']);
        final user = _map(data['userData']);
        key = _str(local['dataKey']);
        final username = _str(user['username']);
        if (key.isEmpty || username.isEmpty) {
          throw const Failure(Problem.unavailable, '该房间未开放弹幕');
        }
        room = _str(user['chathost']);
        guest = _guest(user);
        ensureSubscribed();
        Object? last;
        for (final endpoint in endpoints) {
          try {
            return await socket.dial(endpoint, headers: {'origin': Royal.mirror, 'user-agent': _chatUa});
          } on Object catch (error) {
            last = error;
          }
        }
        throw Failure(Problem.transport, '弹幕服务器无法连接${last == null ? '' : '（$last）'}');
      },
      // 加入房间的应答才算连上，不在打开时自报。
      start: (wire) => wire.sendText(jsonEncode({
        'id': 1,
        'name': 'joinRoom',
        'args': [room.isEmpty ? id.value : room, guest, key],
      })),
      interval: const Duration(seconds: 30),
      // 心跳顺便刷新在线人数：服务端不推送人数。
      tick: (wire) {
        wire.sendText(jsonEncode({'id': nextId++, 'name': 'ping', 'args': <Object>[]}));
        wire.sendText(jsonEncode({'id': nextId++, 'name': 'ChatModule.syncUserList', 'args': ['public-chat']}));
      },
      silent: const Duration(seconds: 120),
      decode: (wire, text) sync* {
        if (text.length > 262144) return;
        final Object? body;
        try {
          body = jsonDecode(text);
        } on FormatException {
          return;
        }
        final frame = _map(body);
        if (frame.isEmpty) return;
        // 站点自带表没有的短码（用户上传的表情）按名字问一次图，问到的
        // 图从下一帧起生效，本帧先按文本显示。
        for (final code in _openCodes(text)) {
          if (pictures.containsKey(code) || missing.contains(code)) continue;
          unawaited(_ask(site, code, pictures, missing));
        }
        final result = _map(frame['result']);
        if (result.isNotEmpty) {
          if (result.containsKey('status')) {
            // 已加入：订阅公开聊天，并读一次在线人数。
            wire.sendText(jsonEncode({'id': 2, 'name': 'ChatModule.connect', 'args': ['public-chat']}));
            wire.sendText(jsonEncode({'id': nextId++, 'name': 'ChatModule.syncUserList', 'args': ['public-chat']}));
            yield const ChatEvent(ChatKind.connected, '已连接');
            return;
          }
          final viewers = _viewers(result);
          if (viewers != null) {
            yield ChatEvent(ChatKind.audience, '在线观众', amount: viewers);
            return;
          }
          for (final entry in _rows(result['history'])) {
            final event = _chat(entry, pictures);
            if (event != null) yield event;
          }
          return;
        }
        final type = _str(frame['type']);
        if (!type.startsWith('ServerMessageEvent:')) return;
        final payload = _map(frame['body']);
        if (payload.isEmpty) return;
        final sentAt = _time(frame['ts']);
        switch (type.substring('ServerMessageEvent:'.length)) {
          case 'CHAT_INCOMING_MESSAGE':
            final event = _chat(payload, pictures, sentAt: sentAt);
            if (event != null) yield event;
          case 'INCOMING_TIP':
            final event = _tip(payload, sentAt);
            if (event != null) yield event;
          case 'INCOMING_NOTICE':
            final event = _notice(payload, pictures, sentAt);
            if (event != null) yield event;
          case 'COUNTDOWN_GOAL_UPDATE':
            yield* _goals(payload, sentAt);
          case 'MODEL_OF_HOUR_WINNER':
            final event = _winner(payload, sentAt);
            if (event != null) yield event;
        }
      },
    );
  }

  /// 加入房间时回传给后端的游客对象：后端按它认会话，缺的 `false`/`public`
  /// 字段要补上。不要声明 `isMobile`（只靠 amf.php 引导的游客会被静默忽略）。
  static Map<String, Object?> _guest(Json user) {
    final ts = _number(user['ts']);
    return {
      'username': _str(user['username']),
      'displayName': _str(user['displayName']),
      'location': _str(user['location']).isEmpty ? 'China' : _str(user['location']),
      'chathost': _str(user['chathost']),
      'isRu': user['isRu'] == true,
      'nc': user['nc'] != false,
      'ts': ts > 0 ? ts : DateTime.now().millisecondsSinceEpoch ~/ 1000,
      'isPerformer': false,
      'hasStream': false,
      'isLogged': false,
      'isPayable': false,
      'showType': 'public',
    };
  }

  static int? _viewers(Json reply) {
    final members = _number(reply['totalUsers']);
    final guests = _number(reply['totalGuests']);
    if (members == 0 && guests == 0) return null;
    return members + guests;
  }

  /// 一条聊天：作者、等级、正文与表情。
  static ChatEvent? _chat(Json row, Map<String, String> pictures, {DateTime? sentAt}) {
    final author = _map(row['author']);
    final user = _user(author);
    final text = _html(_str(row['message']));
    final type = _str(row['type']);
    if (text.isEmpty || (type.isNotEmpty && type != 'public-chat')) return null;
    return ChatEvent(
      ChatKind.text,
      text,
      author: user.$2,
      senderId: user.$1,
      id: _str(row['id']),
      sentAt: sentAt,
      badge: user.$5,
      userLevel: user.$3,
      emotes: _emotes(text, pictures),
    );
  }

  /// 打赏：代币数量按元显示（站点不报礼物名）。
  static ChatEvent? _tip(Json body, DateTime? sentAt) {
    final amount = _number(body['a']);
    final user = _user(_map(body['f']));
    if (user.$2.isEmpty || amount <= 0) return null;
    final gift = GiftDetail(count: amount, unitPrice: 1, currency: '代币', name: '代币');
    return ChatEvent(
      ChatKind.gift,
      gift.name,
      author: user.$2,
      senderId: user.$1,
      sentAt: sentAt,
      amount: amount,
      gift: gift,
      badge: user.$5,
      userLevel: user.$3,
    );
  }

  /// 通知：站点原文，或机器通知里的 `m`（去掉 `#LN#`、`#P-API#` 标记）。
  static ChatEvent? _notice(Json body, Map<String, String> pictures, DateTime? sentAt) {
    final raw = _str(body['message']);
    final text = _html(raw.startsWith('{') ? _machine(raw) : raw).trim();
    if (text.isEmpty) return null;
    return ChatEvent(
      ChatKind.system,
      text,
      author: _html(_str(body['u'])),
      sentAt: sentAt,
      emotes: _emotes(text, pictures),
    );
  }

  static String _machine(String raw) {
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return '';
    }
    final body = _map(decoded);
    final kind = _str(body['t']);
    // 关注/好友只是人物通告，不是聊天行。
    if (kind == 'cb:activity') return '';
    var text = _str(body['m']);
    if (text.isEmpty) return '';
    if (text.startsWith('#LN#')) text = text.substring('#LN#'.length);
    text = text.replaceAll('#P-API#', '');
    return text.replaceFirst(RegExp('^-+'), '').trim();
  }

  /// 代币目标进度与本小时榜。
  static Iterable<ChatEvent> _goals(Json body, DateTime? sentAt) sync* {
    for (final entry in _rows(body['completedGoals'])) {
      final title = _html(_str(entry['description']));
      final total = _number(entry['total']) > 0 ? _number(entry['total']) : _number(entry['raised']);
      yield ChatEvent(ChatKind.system, '目标「$title」已达成，共 $total 元', sentAt: sentAt);
    }
    final current = _map(body['currentGoal']);
    if (current.isEmpty || current['isActive'] == false) return;
    final raised = _number(current['raised']);
    final total = _number(current['total']);
    if (total <= 0) return;
    final remain = _number(current['remain']);
    final title = _html(_str(current['description']));
    final name = title.isEmpty ? '' : '「$title」';
    final left = remain > 0 ? '，还差 $remain 元' : '';
    yield ChatEvent(ChatKind.system, '代币目标$name $raised / $total 元$left', sentAt: sentAt);
  }

  static ChatEvent? _winner(Json body, DateTime? sentAt) {
    final place = _number(body['place']);
    if (place <= 0) return null;
    final viewers = _number(body['viewersCount']);
    final seen = viewers <= 0 ? '' : '，$viewers 人正在看';
    return ChatEvent(ChatKind.system, '本小时榜第 $place 名$seen', sentAt: sentAt);
  }

  /// `(id, 名字, 等级, 等级数, 粉丝牌)`。
  static (String, String, int?, int?, String) _user(Json author) {
    final username = _str(author['username']);
    final display = _html(_str(author['displayName']));
    final role = _str(author['role']);
    final access = _number(author['accessLevel']);
    return (
      username,
      display.isEmpty ? _html(username) : display,
      access > 0 ? access : null,
      access > 0 ? access : null,
      role == 'model' ? '主播本人' : '',
    );
  }

  /// 正文里的表情：站点自带表（`royalEmotes`）与按名字问到的图（[pictures]）。
  static List<ChatEmote> _emotes(String text, Map<String, String> pictures) {
    if (!text.contains(':')) return const [];
    final found = <(int, int, Uri)>[];
    for (final match in _tablePattern.allMatches(text)) {
      final code = match.group(0)!;
      final path = royalEmotes[code];
      if (path == null) continue;
      found.add((match.start, match.end, Uri.parse('$royalSmilesBase$path')));
    }
    for (final entry in pictures.entries) {
      final at = _indexOfCode(text, entry.key);
      if (at < 0) continue;
      found.add((at, at + entry.key.length, Uri.parse(entry.value)));
    }
    if (found.isEmpty) return const [];
    found.sort((a, b) => a.$1.compareTo(b.$1));
    final out = <ChatEmote>[];
    var end = 0;
    for (final item in found) {
      if (item.$1 < end) continue;
      end = item.$2;
      out.add(ChatEmote(item.$1, item.$2, item.$3));
    }
    return out;
  }

  /// 正文里站点表之外的短码（`:neznost`、`:open_dk`）。
  static Set<String> _openCodes(String text) {
    if (!text.contains(':')) return const {};
    final codes = <String>{};
    for (final match in _codePattern.allMatches(text)) {
      final code = match.group(0)!;
      // 名字里有字母：`12:05` 是时间，不是表情。
      if (!_letter.hasMatch(code) || royalEmotes.containsKey(code)) continue;
      codes.add(code);
    }
    return codes;
  }

  static final RegExp _letter = RegExp('[A-Za-z]');

  static final RegExp _codePattern = RegExp(r':[A-Za-z0-9_\-]{2,24}(?![A-Za-z0-9_])');

  static int _indexOfCode(String text, String code) {
    final pattern = RegExp('${RegExp.escape(code)}(?![A-Za-z0-9_])');
    return pattern.firstMatch(text)?.start ?? -1;
  }

  /// 站点自带表，长码优先，避免 `:big_130` 被读成 `:big_13`。
  static final RegExp _tablePattern = RegExp(
    [
      for (final code in royalEmotes.keys.toList()..sort((a, b) => b.length.compareTo(a.length)))
        '${RegExp.escape(code)}(?![A-Za-z0-9_])',
    ].join('|'),
  );

  /// 站点自己的表情搜索（用户上传的 `:neznost` 之类不在表里）。
  static Future<void> _ask(Royal site, String code, Map<String, String> pictures, Set<String> missing) async {
    try {
      final body = await site.http.read(
        Uri.https('cn.royalcams.com', '/smile-autocompleter', {
          'q': code.startsWith(':') ? code.substring(1) : code,
          'onlyGraphics': '1',
        }),
        headers: {
          'User-Agent': Royal._desktopUa,
          'X-Requested-With': 'XMLHttpRequest',
          'Accept': 'application/json, text/javascript, */*; q=0.01',
        },
        maxBytes: 262144,
      ).timeout(const Duration(seconds: 5));
      final picture = _pictureOf(code, body);
      if (picture == null) {
        missing.add(code);
        return;
      }
      pictures[code] = picture;
    } on Object {
      missing.add(code);
    }
  }

  /// 表情搜索的答案里 `sh` 与 code 完全相同的那条的图（搜索是前缀匹配）。
  static String? _pictureOf(String code, String body) {
    final Object? decoded;
    try {
      decoded = jsonDecode(body);
    } on FormatException {
      return null;
    }
    if (decoded is! List) return null;
    for (final entry in decoded) {
      final row = _map(entry);
      if (_str(row['sh']) != code) continue;
      final path = _str(row['ur']);
      if (path.isEmpty) continue;
      final uri = Uri.tryParse(path);
      if (uri == null) continue;
      if (uri.hasScheme) return uri.toString();
      return '${Royal.mediaBase}${path.startsWith('/') ? '' : '/'}$path';
    }
    return null;
  }

  /// 站点转义了正文（`&#39;`、`&amp;`），含表情前的空格。
  static String _html(String text) {
    if (!text.contains('&')) return text;
    return text
        .replaceAllMapped(RegExp('&#(x?)([0-9a-fA-F]+);'), (match) {
          final code = int.tryParse(match[2]!, radix: match[1]!.isEmpty ? 10 : 16);
          return code == null || code < 1 || code > 0x10FFFF ? match[0]! : String.fromCharCode(code);
        })
        .replaceAll('&quot;', '"')
        .replaceAll('&apos;', "'")
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&');
  }
}
