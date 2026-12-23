part of 'astra_providers.dart';

/// RoyalCams 房间卡片（列表页/批量接口的一行）。
final class _RoyalCard {
  const _RoyalCard(this.slug, this.name, this.avatar, this.live, this.viewers);
  final String slug, name;
  final Uri? avatar;
  final bool live;
  final int? viewers;
}

/// RoyalCams（royalcamslive.com，BongaCams 白标站；中文镜像 cn.royalcams.com）。
///
/// 全部参考 V5 的 `sites/royal` 实现：
/// - 目录：站点自己的 `tools/listing_v3.php`（JSON，72 一页，`offset`/`limit`），
///   按分类或按兴趣过滤，每张卡都带在线人数；
/// - 分区：女孩（分类）/ 情侣 / 兴趣（带站点图标的标签）；
/// - 搜索：`/search/performer?q=` 的服务端渲染页；
/// - 房间：`POST /tools/amf.php` 的 `getRoomData`（不读页面），`localData`
///   给边缘节点与视频服务器，`performerData` 给在线状态、场次类型与头像；
///   master 为 `<videoServerUrl>/hls/stream_<slug>/playlist.m3u8`；
/// - 批量：同一个 listing 接口按名字批量取（`h=`，十条一批）；
/// - 装饰：`/get-member-chat-data` 给房间标签、国旗与年龄，失败不影响房间。
final class Royal extends _DirectorySite
    implements AreaSource, PagedRoomSearch, BatchStatusSource {
  /// 创建站点。
  Royal(Transport http) : super(http, 'royal', 'ROYAL直播', 'cn.royalcams.com');

  @override
  Set<Capability> get capabilities => {...super.capabilities, Capability.categories, Capability.chat};

  /// 白标站主域。
  static const String web = 'https://royalcamslive.com';

  /// 中文镜像（与白标站同一后端，应用里打开的地址）。
  static const String mirror = 'https://cn.royalcams.com';

  /// 图片 CDN。
  static const String mediaBase = 'https://i.bgicdn.com';

  /// 批量接口一次最多回答的房间数。
  static const int batchLimit = 10;

  /// 一页的房间数（站点自己的页大小）。
  static const int pageSize = 72;

  static const String _ua =
      'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 (KHTML, like Gecko) '
      'Chrome/120.0.0.0 Mobile Safari/537.36';

  static const String _desktopUa =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) '
      'Chrome/120.0.0.0 Safari/537.36';

  static final RegExp _slug = RegExp(r'^[A-Za-z0-9_-]{1,64}$');

  static bool isSlug(String text) => _slug.hasMatch(text);

  @override
  bool valid(String value) => _slug.hasMatch(value);

  @override
  Map<String, String> get headers => const {
    'User-Agent': _ua,
    'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
    'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
    'Referer': 'https://cn.royalcams.com/',
  };

  Map<String, String> get _json => {
    ...headers,
    'X-Requested-With': 'XMLHttpRequest',
    'Accept': 'application/json, text/javascript, */*; q=0.01',
  };

  Map<String, String> _listingHeaders(String tab, String? tag) => {
    ..._json,
    'Referer': tag == null ? '$mirror/$tab' : '$mirror/$tab/tags/${Uri.encodeComponent(tag)}',
  };

  Map<String, String> _mediaHeaders(String slug) => {
    'User-Agent': _ua,
    'Referer': '$mirror/${Uri.encodeComponent(slug)}',
  };

  // 目录与分区 ----------------------------------------------------------------

  /// 分类（女孩 tab 的精选分类，与情侣 tab）。
  static const List<({String id, String name, String tab, String? category, String? tag})> catalog = [
    (id: 'c:all', name: '全部', tab: 'female', category: null, tag: null),
    (id: 'c:teen', name: '青年', tab: 'female', category: 'teens-18', tag: null),
    (id: 'c:mature', name: '熟女', tab: 'female', category: 'mature', tag: null),
    (id: 'c:asian', name: '亚洲', tab: 'female', category: 'asian', tag: null),
    (id: 'c:latina', name: '拉丁', tab: 'female', category: 'latina', tag: null),
    (id: 'c:ebony', name: '黑人', tab: 'female', category: 'ebony', tag: null),
    (id: 'c:indian', name: '印度', tab: 'female', category: 'indian', tag: null),
    (id: 'c:big-tits', name: '大胸', tab: 'female', category: 'big-tits', tag: null),
    (id: 'c:huge-tits', name: '超大', tab: 'female', category: 'huge-tits', tag: null),
    (id: 'c:blonde', name: '金发', tab: 'female', category: 'blonde', tag: null),
    (id: 'c:brunette', name: '棕发', tab: 'female', category: 'brunette', tag: null),
    (id: 'c:redhead', name: '红发', tab: 'female', category: 'redhead', tag: null),
    (id: 'c:lesbian', name: '女同', tab: 'female', category: 'lesbian', tag: null),
    (id: 'c:ukrainian', name: '乌克兰', tab: 'female', category: null, tag: 'ukrainian'),
    (id: 'x:couples', name: '情侣', tab: 'couples', category: null, tag: null),
  ];

  /// 站点只给英文标签名，这里给中文；未列出的沿用站点文字。
  static const Map<String, String> tagNames = {
    'anal-play': '肛交',
    'ass-fucking': '后庭',
    'blowjob': '口交',
    'camshow': '摄像头秀',
    'chatting': '聊天',
    'cock-sucking': '吮吸',
    'cumming': '高潮',
    'cunnilingus': '舔阴',
    'dancing': '跳舞',
    'deepthroat': '深喉',
    'dildo-play': '假阳具',
    'dildofucking': '假阳具插',
    'dildoing': '假阳具自慰',
    'dreaming': '睡梦',
    'enjoying': '享受',
    'feet-fuck': '足交',
    'female-domination': '女支配',
    'fingering': '指交',
    'fisting': '拳交',
    'flashing': '露出',
    'foot-fetish': '足恋',
    'fucking': '性交',
    'fucking-hard': '猛干',
    'girl-on-girl': '女女',
    'group-sex': '群交',
    'handjob': '手活',
    'hd-plus': '高清频道',
    'jerking': '撸动',
    'kissing': '接吻',
    'licking': '舔',
    'love-making': '做爱',
    'lovense': '玩具互动',
    'massage': '按摩',
    'masturbation': '自慰',
    'mobile-live': '手机直播',
    'new-teens': '新少女',
    'no-fucking': '不插入',
    'pussyrubbing': '摩擦',
    'recordable': '可录制',
    'rubbing': '蹭',
    'smoking': '抽烟',
    'squirt': '潮吹',
    'stripping': '脱衣',
    'striptease': '脱衣秀',
    'sucking': '吸吮',
    'teasing': '挑逗',
    'toys': '玩具',
  };

  /// 站点自带图标（16px，2x 为 32px）的兴趣标签：各成一个分区。
  static const List<String> interests = [
    'anal-play',
    'camshow',
    'chatting',
    'cumming',
    'dancing',
    'dildo-play',
    'dildofucking',
    'dildoing',
    'dreaming',
    'enjoying',
    'feet-fuck',
    'female-domination',
    'fingering',
    'fisting',
    'flashing',
    'foot-fetish',
    'fucking',
    'fucking-hard',
    'handjob',
    'kissing',
    'licking',
    'lovense',
    'massage',
    'masturbation',
    'no-fucking',
    'pussyrubbing',
    'squirt',
    'stripping',
    'sucking',
  ];

  static String tagName(String code, {String fallback = ''}) =>
      tagNames[code] ?? (fallback.isEmpty ? code : fallback);

  /// 兴趣图标的地址（站点的模板，`-` 在图标里写作 `_`）。
  static String tagIconUrl(String code) =>
      '$mediaBase/images/tags/default/$code/16/2x/img.webp';

  @override
  Future<Map<String, String>> categories() async {
    final names = <String, String>{};
    final pictures = <String, Uri>{};
    final parents = <String, String>{};
    for (final entry in catalog) {
      final group = entry.tab == 'couples' ? '情侣' : '女孩';
      names[entry.id] = '$group · ${entry.name}';
      parents[entry.id] = entry.tab == 'couples' ? 'couples' : 'girls';
    }
    for (final code in interests) {
      final id = 't:female:$code';
      names[id] = '兴趣 · ${tagName(code)}';
      parents[id] = 'interests';
      pictures[id] = Uri.parse(tagIconUrl(code.replaceAll('-', '_')));
    }
    return AreaLabels(names, pictures, parents: parents);
  }

  @override
  Future<List<Room>> area(String area, int page) => _listing(_target(area), page);

  @override
  Future<List<Room>> directory(int page) => _listing((tab: 'female', category: null, tag: null), page);

  /// 一个分区指向的列表参数：tab 与唯一的过滤值。
  static ({String tab, String? category, String? tag}) _target(String area) {
    if (area.startsWith('t:')) {
      final parts = area.split(':');
      if (parts.length == 3 && parts[1].isNotEmpty && parts[2].isNotEmpty) {
        return (tab: parts[1], category: null, tag: parts[2]);
      }
      return (tab: 'female', category: null, tag: null);
    }
    for (final entry in catalog) {
      if (entry.id != area) continue;
      return (tab: entry.tab, category: entry.category, tag: entry.tag);
    }
    return (tab: 'female', category: null, tag: null);
  }

  /// 一页列表：`tools/listing_v3.php` 直接回答卡片、在线人数与总数。
  Future<List<Room>> _listing(({String tab, String? category, String? tag}) target, int page) async {
    final number = page < 1 ? 1 : page;
    final offset = (number - 1) * pageSize;
    final uri = Uri.https('cn.royalcams.com', '/tools/listing_v3.php', {
      'livetab': target.tab,
      if (target.category != null) 'category': target.category!,
      if (target.tag != null) 'tag': target.tag!,
      'offset': '$offset',
      'limit': '$pageSize',
    });
    final body = await http.read(
      uri,
      headers: _listingHeaders(target.tab, target.tag),
      maxBytes: 4194304,
    );
    return [for (final card in _parseListing(body)) _room(card)];
  }

  /// listing 的 JSON：`{"status":"success","models":[...],"total_count":N}`。
  static List<_RoyalCard> _parseListing(String body) {
    final Object? decoded;
    try {
      decoded = jsonDecode(body);
    } on FormatException {
      throw const Failure(Problem.malformed, 'ROYAL 列表格式异常');
    }
    final root = _map(decoded);
    if (_str(root['status']) != 'success') return const [];
    final cards = <_RoyalCard>[];
    final seen = <String>{};
    for (final row in _rows(root['models'])) {
      final slug = _str(row['username']);
      if (!isSlug(slug) || !seen.add(slug)) continue;
      final name = _clean(_str(row['display_name']));
      final thumb = _str(row['thumb_image']);
      cards.add(_RoyalCard(
        slug,
        name.isEmpty ? slug : name,
        _absolute(thumb.isEmpty ? '' : thumb.replaceAll('{ext}', 'jpg')),
        _live(row),
        _intOf(row['viewers']),
      ));
    }
    return cards;
  }

  /// 一行是否在播：接口没有单独的在播位，在线人数与 `f` 的低位任一成立即可。
  static bool _live(Json row) {
    if (_str(row['room']) == 'offline') return false;
    final viewers = _intOf(row['viewers']);
    final flags = _intOf(row['f']);
    if (viewers == null && flags == null) return true;
    return (viewers ?? 0) > 0 || ((flags ?? 0) & 1) == 1;
  }

  Room _room(_RoyalCard card, {String areaId = ''}) => Room(
    RoomId(id, card.slug),
    name: card.name,
    title: 'ROYAL直播',
    avatar: card.avatar,
    cover: card.avatar,
    link: Uri.parse('$mirror/${Uri.encodeComponent(card.slug)}'),
    status: card.live ? Broadcast.live : Broadcast.offline,
    online: card.viewers,
    areaId: areaId,
    group: 'royal',
  );

  // 搜索 ----------------------------------------------------------------------

  @override
  RoomQuery openRoomSearch(String keyword) {
    final text = keyword.trim();
    return (page) async {
      if (page > 1 || text.isEmpty) return (rooms: <Room>[], more: false);
      final body = await http.read(
        Uri.https('royalcamslive.com', '/search/performer', {'q': text}),
        headers: headers,
        maxBytes: 4194304,
      );
      return (rooms: [for (final card in _parseCards(body)) _room(card)], more: false);
    };
  }

  // 批量 ----------------------------------------------------------------------

  /// 关注列表的批量状态：同一 listing 接口按名字取（`h=`，十条一批）。
  @override
  Future<Map<RoomId, Room>> statusBatch(List<Room> rooms) async {
    final bySlug = <String, Room>{};
    for (final room in rooms) {
      if (room.id.source != id) continue;
      final slug = room.id.value.trim();
      if (!isSlug(slug)) continue;
      bySlug.putIfAbsent(slug.toLowerCase(), () => room);
    }
    if (bySlug.isEmpty) return const {};
    final slugs = [for (final room in bySlug.values) room.id.value];
    final confirmed = <RoomId, Room>{};
    for (var start = 0; start < slugs.length; start += batchLimit) {
      final chunk = slugs.sublist(start, min(start + batchLimit, slugs.length));
      try {
        final uri = Uri.https('cn.royalcams.com', '/tools/listing_v3.php', {
          'offset': '0',
          'limit': '$batchLimit',
          'h': chunk.join(','),
        });
        final body = await http.read(uri, headers: _listingHeaders('female', null), maxBytes: 4194304);
        for (final card in _parseListing(body)) {
          final room = bySlug[card.slug.toLowerCase()];
          if (room == null) continue;
          confirmed[room.id] = _room(card, areaId: room.areaId);
        }
      } on Object {
        continue;
      }
    }
    return confirmed;
  }

  // 房间 ----------------------------------------------------------------------

  /// `getRoomData` 的 JSON（`status`、`performerData`、`localData`）。
  ///
  /// `args[]` 必须重复三次（房间、`1` 公开房、空第三项），表单 Map 会合并
  /// 重复键，所以这三个参数写在原始 query 里（实测与 POST 同效）。
  Future<Json> _roomData(String slug) async {
    final stamped = DateTime.now().millisecondsSinceEpoch;
    final query = 't=$stamped&method=getRoomData'
        '&args%5B%5D=${Uri.encodeQueryComponent(slug)}&args%5B%5D=1&args%5B%5D=';
    final body = await http.read(
      Uri.https('cn.royalcams.com', '/tools/amf.php').replace(query: query),
      headers: {
        'User-Agent': _ua,
        'X-Requested-With': 'XMLHttpRequest',
        'Referer': '$mirror/${Uri.encodeComponent(slug)}',
      },
      maxBytes: 1048576,
    );
    final Object? decoded;
    try {
      decoded = jsonDecode(body);
    } on FormatException {
      throw const Failure(Problem.malformed, 'ROYAL 房间数据格式异常');
    }
    final root = _map(decoded);
    if (_str(root['status']) != 'success') throw const Failure(Problem.offline, '主播未开播');
    return root;
  }

  /// 房间标签、国旗与年龄：只是装饰，失败时留空。
  Future<Json> _chatData(String slug) async {
    try {
      final body = await http.read(
        Uri.https('cn.royalcams.com', '/get-member-chat-data', {
          'username': slug,
          'withMiniProfile': '1',
          'liveTab': 'all',
        }),
        headers: {
          'User-Agent': _desktopUa,
          'X-Requested-With': 'XMLHttpRequest',
          'Accept': 'application/json, text/javascript, */*; q=0.01',
          'Referer': '$mirror/${Uri.encodeComponent(slug)}',
        },
        maxBytes: 1048576,
      );
      return _map(jsonDecode(body));
    } on Object {
      return const {};
    }
  }

  @override
  Future<StreamInfo> detail(Room room) async {
    final slug = room.id.value.trim();
    if (!isSlug(slug)) throw const Failure(Problem.malformed, '房间标识无效');
    final data = await _roomData(slug);
    final performer = _map(data['performerData']);
    final local = _map(data['localData']);
    if (performer.isEmpty) throw const Failure(Problem.unavailable, '未找到该主播');
    if (performer['isOnline'] != true) throw const Failure(Problem.offline, '主播已下播');
    final show = _str(performer['showType']);
    if (show == 'private' || show == 'group') {
      throw const Failure(Problem.login, '该主播当前为私密房间');
    }
    final server = _str(local['videoServerUrl']);
    final master = _masterUrl(server, slug);
    if (master == null) throw const Failure(Problem.unavailable, '本场没有公开线路');
    final name = _clean(_str(performer['displayName']));
    final avatar = _absolute(_str(performer['avatarUrl']));
    final vsid = _intOf(local['vsid']);
    final chat = await _chatData(slug);
    final tag = _tagLink(chat);
    final profile = _profile(chat);
    final current = Room(
      RoomId(id, slug),
      name: name.isEmpty ? slug : name,
      title: _title(name.isEmpty ? slug : name, profile),
      avatar: avatar,
      cover: vsid == null || vsid <= 0
          ? avatar
          : Uri.parse(
              'https://mobile-edge$vsid.bcvcdn.com/stream_${Uri.encodeComponent(slug)}.jpg'
              '?t=${DateTime.now().millisecondsSinceEpoch ~/ 1000}',
            ),
      link: Uri.parse('$mirror/${Uri.encodeComponent(slug)}'),
      status: Broadcast.live,
      userId: slug,
      areaId: tag == null ? '' : tag.$1,
      group: 'royal',
    );
    final lines = await _lines(master, slug);
    if (lines.isEmpty) throw const Failure(Problem.unavailable, '本场没有公开线路');
    final levels = <String, List<Line>>{};
    for (final line in lines) {
      levels.putIfAbsent(line.qualityId ?? 'auto', () => []).add(line);
    }
    return StreamInfo.renditions(current, levels, levels.keys.first, current: () => true);
  }

  /// 房间标题：国旗、名字与年龄（`🇬🇧 MaddieBryggs 24岁`）。
  static String _title(String name, ({int? age, String flag}) profile) {
    return [
      if (profile.flag.isNotEmpty) profile.flag,
      name,
      if (profile.age != null) '${profile.age}岁',
    ].join(' ');
  }

  /// 房间的 master，按变体清单解析成各清晰度；读不到清单时退回 master 本身。
  Future<List<Line>> _lines(Uri master, String slug) async {
    final headers = _mediaHeaders(slug);
    String body = '';
    try {
      body = await http.read(master, headers: headers, maxBytes: 524288)
          .timeout(const Duration(seconds: 8));
    } on Object {
      body = '';
    }
    final variants = _variants(body, master);
    if (variants.isEmpty) {
      return [
        Line(master, quality: '自动', qualityId: 'auto', headers: headers, formatId: 'hls', label: 'hls'),
      ];
    }
    return [
      for (final variant in variants)
        Line(
          variant.$1,
          quality: '${variant.$2}p',
          qualityId: 'h${variant.$2}',
          headers: headers,
          formatId: 'hls',
          label: 'hls',
          codec: variant.$4,
          declaredSize: (width: variant.$3, height: variant.$2),
        ),
    ];
  }

  /// `CODECS="avc1.640c28,mp4a.40.2"` → 视频编码标记，与其它站点一致用
  /// `avc`/`hevc`/`av1`；识别不出时留空。
  static String _codecOf(String attributes) {
    final match = RegExp(r'CODECS="([^"]*)"').firstMatch(attributes);
    final list = match == null ? null : match.group(1);
    if (list == null) return '';
    for (final raw in list.split(',')) {
      final code = raw.trim().toLowerCase();
      if (code.startsWith('avc1') || code.startsWith('avc3')) return 'avc';
      if (code.startsWith('hvc1') || code.startsWith('hev1')) return 'hevc';
      if (code.startsWith('av01')) return 'av1';
      if (code.startsWith('vp09')) return 'vp9';
      if (code.startsWith('vp8')) return 'vp8';
    }
    return '';
  }

  /// master 的变体，按高度降序：`(uri, height, width, codec)`。
  static List<(Uri, int, int, String)> _variants(String master, Uri source) {
    if (master.isEmpty) return const [];
    final variants = <(Uri, int, int, String)>[];
    final lines = const LineSplitter().convert(master);
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i].trim();
      if (!line.startsWith('#EXT-X-STREAM-INF:')) continue;
      final attributes = line.substring('#EXT-X-STREAM-INF:'.length);
      String? next;
      for (var j = i + 1; j < lines.length; j++) {
        final candidate = lines[j].trim();
        if (candidate.isEmpty || candidate.startsWith('#')) continue;
        next = candidate;
        break;
      }
      if (next == null) continue;
      final resolution = RegExp(r'RESOLUTION=(\d+)x(\d+)').firstMatch(attributes);
      if (resolution == null) continue;
      final width = int.tryParse(resolution.group(1)!);
      final height = int.tryParse(resolution.group(2)!);
      if (width == null || height == null || height <= 0) continue;
      // 变体行是相对路径（`public-aac/stream_X_480/chunks.m3u8`），必须先
      // 相对 master 解析成绝对地址再判断，否则 scheme 为空会被整条丢掉，
      // 清晰度表就只剩「自动」。
      final Uri resolved;
      try {
        resolved = source.resolve(next);
      } on FormatException {
        continue;
      }
      if (resolved.scheme != 'https' || resolved.host.isEmpty) continue;
      if (variants.any((item) => item.$2 == height)) continue;
      variants.add((resolved, height, width, _codecOf(attributes)));
    }
    variants.sort((a, b) => b.$2.compareTo(a.$2));
    return variants;
  }

  /// 视频服务器上的 master（`//live-edge68-rn.bcvcdn.com` → https）。
  static Uri? _masterUrl(String server, String slug) {
    if (server.isEmpty) return null;
    final base = server.startsWith('//') ? 'https:$server' : server;
    final trimmed = base.endsWith('/') ? base.substring(0, base.length - 1) : base;
    return Uri.tryParse('$trimmed/hls/stream_${Uri.encodeComponent(slug)}/playlist.m3u8');
  }

  // 解析 ----------------------------------------------------------------------

  /// 一个 HTML 页面的模型卡（`/cam/<slug>` 链接）。
  static List<_RoyalCard> _parseCards(String html) {
    final document = htmlParser.parse(html);
    final cards = <_RoyalCard>[];
    final seen = <String>{};
    for (final anchor in document.getElementsByTagName('a')) {
      final href = anchor.attributes['href'] ?? '';
      if (!href.startsWith('/cam/')) continue;
      final slug = href.substring('/cam/'.length).split(RegExp('[?#/]')).first;
      if (!isSlug(slug) || !seen.add(slug)) continue;
      final image = anchor.querySelector('img');
      final src = image?.attributes['src'] ?? '';
      var live = false;
      htmlDom.Element? node = anchor.parent;
      for (var depth = 0; depth < 3 && node != null; depth++) {
        if (node.querySelector('[data-testid="live-indicator"]') != null) {
          live = true;
          break;
        }
        node = node.parent;
      }
      cards.add(_RoyalCard(slug, _clean(anchor.text), _absolute(src), live, null));
    }
    return cards;
  }

  /// 房间聊天数据里的第一个标签：`(areaId, 中文名)`。
  static (String, String)? _tagLink(Json chat) {
    final result = _map(chat['result']);
    final profile = _map(result['miniProfile']);
    final tags = _map(profile['tags']);
    for (final entry in _rows(tags['tags'])) {
      final link = _map(entry['link']);
      final url = _str(link['url']);
      final segments = Uri.tryParse(url)?.pathSegments ?? const <String>[];
      if (segments.length < 3 || segments[1] != 'tags') continue;
      final code = segments[2];
      if (!isSlug(code)) continue;
      return ('t:${segments[0]}:$code', tagName(code, fallback: _clean(_str(link['text']))));
    }
    return null;
  }

  /// 主播的年龄与国旗（`result.miniProfile.profileDetails`）。
  static ({int? age, String flag}) _profile(Json chat) {
    final result = _map(chat['result']);
    final mini = _map(result['miniProfile']);
    final details = _map(mini['profileDetails']);
    final ageText = _str(_map(_map(details['age'])['value'])['text']);
    final age = int.tryParse(RegExp(r'\d{1,3}').firstMatch(ageText)?.group(0) ?? '');
    var flag = '';
    final languages = _map(details['languages']);
    for (final item in _rows(languages['items'])) {
      final code = _str(_map(item['countryFlag'])['code']).toLowerCase();
      if (RegExp(r'^[a-z]{2}$').hasMatch(code)) {
        flag = _flag(code);
        break;
      }
    }
    return (age: age, flag: flag);
  }

  /// `gb` → 🇬🇧。
  static String _flag(String country) {
    if (!RegExp(r'^[a-z]{2}$').hasMatch(country)) return '';
    const base = 0x1F1E6 - 0x61;
    return String.fromCharCodes([for (final unit in country.codeUnits) base + unit]);
  }

  static Uri? _absolute(String url) {
    if (url.isEmpty) return null;
    final absolute = url.startsWith('http') ? url : '$mediaBase$url';
    final uri = Uri.tryParse(absolute);
    return uri != null && uri.host.isNotEmpty ? uri : null;
  }

  static int? _intOf(Object? value) => switch (value) {
    final int number => number,
    final double number => number.round(),
    final String text => int.tryParse(text.trim()),
    _ => null,
  };

  static String _clean(String text) => text.replaceAll(RegExp(r'\s+'), ' ').trim();

  // 链接 ----------------------------------------------------------------------

  @override
  String? pathId(Uri uri) {
    final host = uri.host.toLowerCase();
    final segments = uri.pathSegments;
    final String? slug;
    if (host == 'cn.royalcams.com') {
      slug = segments.isEmpty ? null : segments.first;
    } else if (host == 'royalcamslive.com' || host.endsWith('.royalcamslive.com')) {
      if (segments.length < 2 || segments.first != 'cam') return null;
      slug = segments[1];
    } else {
      return null;
    }
    return slug != null && isSlug(slug) ? slug : null;
  }
}
