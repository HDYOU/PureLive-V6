import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'xhs_sign.dart';

/// The public Xiaohongshu live APIs only answer requests signed by the web
/// client (the `x-s` envelope). This client owns one anonymous guest session
/// and reuses it, so a room or a feed page costs one signed GET.
///
/// It deliberately has no credentials from the user: the session is created
/// by `login/activate` with a throwaway X25519 key pair, exactly like the
/// browser does before it has a cookie to present.
final class XhsClient {
  XhsClient({Random? random, DateTime Function()? now})
    : _random = random ?? Random.secure(),
      _now = now ?? DateTime.now;

  final Random _random;
  final DateTime Function() _now;

  HttpClient? _http;
  XiaohongshuSession? _session;
  Future<XiaohongshuSession>? _sessionFlight;
  DateTime? _sessionAt;
  String? _dsl;
  DateTime? _dslAt;
  Future<String>? _dslFlight;
  String? _acwTc;
  int _generation = 0;
  bool _closed = false;

  /// A signed room answer, or null when the platform says the room is gone.
  ///
  /// Throws [XhsRefused] when the platform refuses the request itself and
  /// [XhsUnavailable] when the network or the response shape fails.
  Future<XhsRoomData?> room(String roomId) async {
    _check();
    if (!RegExp(r'^[1-9][0-9]{0,19}$').hasMatch(roomId)) {
      throw ArgumentError.value(roomId, 'roomId');
    }
    for (var attempt = 0; attempt < 2; attempt++) {
      final session = await _ensureSession();
      final dsl = await _ensureDsl();
      final fields = <String, String>{
        'room_id': roomId,
        'request_user_id': session.userId,
        'source': 'web_live',
        'client_type': '1',
      };
      final query = _encodeQuery(fields);
      final response = await _signed(
        session,
        dsl,
        'https://live-room.xiaohongshu.com',
        _roomPath,
        query,
        rateLimit: 'roomId=$roomId',
      );
      final code = _code(response.text);
      if (code == '-101' && attempt == 0) {
        _retire();
        continue;
      }
      if (_refused(response.status) || code == '-101') {
        throw XhsRefused('小红书拒绝了访客请求（HTTP ${response.status}）');
      }
      if (response.status != 200) {
        throw XhsRefused('小红书接口返回 HTTP ${response.status}');
      }
      final root = _decode(response.text);
      if (root == null) throw const XhsUnavailable('小红书返回了无法解析的直播间数据');
      if (root['success'] != true || _numberText(root['code']) != '0') {
        // -20011 is the platform's own "no such live room" answer.
        if (_numberText(root['code']) == '-20011') return null;
        throw XhsUnavailable('小红书未能确认该直播间');
      }
      final data = root['data'];
      if (data is! Map) return null;
      final info = data['room_info'] ?? data['roomInfo'];
      if (info is! Map) return null;
      final id = info['room_id'] ?? info['roomId'];
      if (id != null && '$id' != roomId) {
        throw const XhsUnavailable('直播间号已变化');
      }
      final host = data['host_info'] ?? data['hostInfo'];
      return XhsRoomData(
        info: Map<String, Object?>.from(info),
        host: host is Map
            ? Map<String, Object?>.from(host)
            : const <String, Object?>{},
      );
    }
    throw XhsRefused('小红书访客会话被拒绝');
  }

  /// The live square's categories, `{id: name}`.
  Future<List<({String id, String name})>> categories() async {
    _check();
    final session = await _ensureSession();
    final dsl = await _ensureDsl();
    final response = await _signed(
      session,
      dsl,
      'https://live-room.xiaohongshu.com',
      '/api/sns/red/live/web/feed/category',
      '',
    );
    if (response.status != 200) {
      throw XhsRefused('小红书分区接口返回 HTTP ${response.status}');
    }
    final root = _decode(response.text);
    final data = root?['data'];
    final rows = data is Map ? data['categories'] : null;
    if (rows is! List) throw const XhsUnavailable('小红书未返回可用分区');
    final result = <({String id, String name})>[];
    for (final row in rows) {
      if (row is! Map) continue;
      final id = _numberText(row['id']);
      final name = '${row['desc'] ?? row['name'] ?? ''}'.trim();
      if (id.isEmpty || !RegExp(r'^\d{1,8}$').hasMatch(id)) continue;
      if (name.isEmpty || name.length > 64) continue;
      result.add((id: id, name: name));
      if (result.length >= 100) break;
    }
    return result;
  }

  /// One page of the live square feed. [cursor] is the platform's opaque
  /// `cursor_score`; the first page asks for `0`.
  Future<XhsFeedPage> feed({required String category, required String cursor}) async {
    _check();
    if (!RegExp(r'^\d{1,8}$').hasMatch(category)) {
      throw ArgumentError.value(category, 'category');
    }
    final session = await _ensureSession();
    final dsl = await _ensureDsl();
    const extra = '{"image_formats":["jpg","webp","avif"]}';
    final query =
        'source=13&category=${Uri.encodeComponent(category)}&pre_source=&'
        'extra_info=${Uri.encodeComponent(extra).replaceAll('%3A', ':').replaceAll('%2C', ',')}&'
        'size=27&cursor_score=${Uri.encodeComponent(cursor)}';
    final response = await _signed(
      session,
      dsl,
      'https://live-room.xiaohongshu.com',
      '/api/sns/red/live/web/feed/v1/squarefeed',
      query,
    );
    if (response.status != 200) {
      throw XhsRefused('小红书直播列表返回 HTTP ${response.status}');
    }
    final root = _decode(response.text);
    final data = root?['data'];
    if (root?['success'] != true || data is! Map) {
      throw const XhsUnavailable('小红书未返回直播列表');
    }
    final rows = data['feeds'];
    if (rows is! List) throw const XhsUnavailable('小红书未返回直播列表');
    return XhsFeedPage(rows: rows.whereType<Map>().toList(growable: false));
  }

  /// Drops the cached session and every pending flight.
  void close() {
    _closed = true;
    _generation++;
    _session = null;
    _sessionAt = null;
    _sessionFlight = null;
    _dsl = null;
    _dslAt = null;
    _dslFlight = null;
    _http?.close(force: true);
    _http = null;
  }

  void _check() {
    if (_closed) throw const XhsUnavailable('小红书客户端已关闭');
  }

  void _retire() {
    _generation++;
    _session = null;
    _sessionAt = null;
    _sessionFlight = null;
  }

  HttpClient get _client {
    final kept = _http;
    if (kept != null) return kept;
    final created = HttpClient()
      ..userAgent = xiaohongshuUserAgent
      ..connectionTimeout = const Duration(seconds: 10)
      ..idleTimeout = const Duration(seconds: 20)
      ..maxConnectionsPerHost = 4;
    return _http = created;
  }

  Future<XiaohongshuSession> _ensureSession() async {
    _check();
    final kept = _session;
    final at = _sessionAt;
    if (kept != null && at != null) {
      final age = _now().difference(at);
      if (!age.isNegative && age < const Duration(minutes: 20)) return kept;
    }
    final running = _sessionFlight;
    if (running != null) return running;
    final generation = _generation;
    final work = _activate(generation);
    _sessionFlight = work;
    void clear() {
      if (identical(_sessionFlight, work)) _sessionFlight = null;
    }

    unawaited(
      work.then<void>((_) => clear(), onError: (Object _, StackTrace _) => clear()),
    );
    return work;
  }

  Future<XiaohongshuSession> _activate(int generation) async {
    final start = _now();
    final identity = xiaohongshuAnonymous(random: _random, now: start);
    final anonymous = _acwTc == null ? identity : identity.withAcwTc(_acwTc!);
    final handshake = await xiaohongshuHandshake();
    final body = xiaohongshuActivateBody(publicKey: handshake.publicKeyBase64);
    final signed = xiaohongshuSignHeaders(
      method: 'POST',
      uri: _activatePath,
      cookies: anonymous.cookies,
      body: body,
      tier: '0101',
      seq: 1,
      envConst: 1335,
      envFpTail: const [249, 82, 103, 103, 201, 181, 131, 99, 94, 7, 68, 250, 132, 21],
      dslPair: 'null;${await _ensureDsl()}',
      b1: '',
      now: _now(),
      random: _random,
    );
    final response = await _exchange(
      method: 'POST',
      url: Uri.parse('$_edith$_activatePath'),
      headers: {
        'sec-ch-ua-platform': '"Windows"',
        'referer': 'https://www.xiaohongshu.com/',
        'sec-ch-ua': _secChUa,
        'x-xray-traceid': signed['x-xray-traceid']!,
        'sec-ch-ua-mobile': '?0',
        'x-t': signed['x-t']!,
        'x-b3-traceid': signed['x-b3-traceid']!,
        'x-s-common': signed['x-s-common']!,
        'user-agent': xiaohongshuUserAgent,
        'accept': 'application/json, text/plain, */*',
        'content-type': 'application/json;charset=UTF-8',
        'x-s': signed['x-s']!,
        'accept-encoding': _acceptEncoding,
        'accept-language': 'zh-CN,zh;q=0.9',
        'cookie': _cookieHeader(anonymous.cookies),
        'origin': 'https://www.xiaohongshu.com',
        'priority': 'u=1, i',
        'sec-fetch-dest': 'empty',
        'sec-fetch-mode': 'cors',
        'sec-fetch-site': 'same-site',
      },
      body: body,
    );
    if (response.status != 200) {
      throw XhsRefused('小红书访客激活失败（HTTP ${response.status}）');
    }
    final encrypted = xiaohongshuActivationSsk(response.text);
    final ssk = encrypted == null ? null : await acceptXiaohongshuSsk(handshake, encrypted);
    final session = xiaohongshuActivated(
      anonymous,
      response.text,
      webSsk: ssk == null ? null : jsonEncode({'xhs-pc-web': ssk}),
    );
    if (session == null) throw const XhsUnavailable('小红书未返回访客会话');
    _check();
    if (generation != _generation) {
      throw const XhsUnavailable('小红书访客会话已被替换');
    }
    _sessionAt = _now();
    return _session = session;
  }

  Future<String> _ensureDsl() async {
    _check();
    final kept = _dsl;
    final at = _dslAt;
    if (kept != null && at != null) {
      final age = _now().difference(at);
      if (!age.isNegative && age < const Duration(minutes: 5)) return kept;
    }
    final running = _dslFlight;
    if (running != null) return running;
    final work = _loadDsl();
    _dslFlight = work;
    void clear() {
      if (identical(_dslFlight, work)) _dslFlight = null;
    }

    unawaited(
      work.then<void>((_) => clear(), onError: (Object _, StackTrace _) => clear()),
    );
    return work;
  }

  Future<String> _loadDsl() async {
    final response = await _exchange(
      method: 'GET',
      url: Uri.parse('$_as$_dsPath?appId=xhs-pc-web'),
      headers: const {
        'user-agent': xiaohongshuUserAgent,
        'referer': 'https://www.xiaohongshu.com/',
        'accept': '*/*',
        'accept-encoding': _acceptEncoding,
      },
    );
    if (response.status != 200) {
      throw XhsRefused('小红书安全程序不可用（HTTP ${response.status}）');
    }
    final match = RegExp(
      r"function\s+getdss\s*\(\s*\)\s*\{\s*return\s+'(\d+)'",
    ).firstMatch(response.text);
    final value = match?.group(1);
    if (value == null) throw const XhsUnavailable('小红书安全程序已变更');
    _dslAt = _now();
    return _dsl = value;
  }

  Future<_XhsResponse> _signed(
    XiaohongshuSession session,
    String dsl,
    String host,
    String path,
    String query, {
    String? rateLimit,
  }) async {
    final cookies = session.cookies;
    final signed = xiaohongshuSignHeaders(
      method: 'GET',
      uri: path,
      cookies: cookies,
      queryString: query,
      dslPair: 'null;$dsl',
      b1: xiaohongshuB1(
        now: _now().millisecondsSinceEpoch,
        loadTs: session.anonymous.loadTs,
      ),
      webSsk: session.webSsk,
      now: _now(),
      random: _random,
    );
    return _exchange(
      method: 'GET',
      url: Uri.parse(query.isEmpty ? '$host$path' : '$host$path?$query'),
      headers: {
        'referer': 'https://www.xiaohongshu.com/',
        'xy-common-params': 'platform=web',
        'x-t': signed['x-t']!,
        'x-s-common': signed['x-s-common']!,
        if (rateLimit != null) 'x-ratelimit-meta': rateLimit,
        'accept': 'application/json, text/plain, */*',
        'x-s': signed['x-s']!,
        'user-agent': xiaohongshuUserAgent,
        'accept-encoding': _acceptEncoding,
        'accept-language': _businessLang,
        'cookie': _cookieHeader(cookies),
        'origin': 'https://www.xiaohongshu.com',
        'priority': 'u=1, i',
        'sec-fetch-dest': 'empty',
        'sec-fetch-mode': 'cors',
        'sec-fetch-site': 'same-site',
      },
    );
  }

  Future<_XhsResponse> _exchange({
    required String method,
    required Uri url,
    required Map<String, String> headers,
    String? body,
  }) async {
    _check();
    try {
      final request = await _client
          .openUrl(method, url)
          .timeout(const Duration(seconds: 12));
      request.followRedirects = false;
      headers.forEach(request.headers.set);
      if (body != null) request.write(body);
      final response = await request.close().timeout(const Duration(seconds: 15));
      final gateway = _gatewayCookie(response.headers['set-cookie']);
      if (gateway != null) _acwTc = gateway;
      final text = await response
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 15));
      return _XhsResponse(status: response.statusCode, text: text);
    } on TimeoutException {
      throw const XhsUnavailable('小红书请求超时');
    } on SocketException {
      throw const XhsUnavailable('小红书网络不可达');
    } on HttpException {
      throw const XhsUnavailable('小红书连接中断');
    } on HandshakeException {
      throw const XhsUnavailable('小红书连接中断');
    }
  }

  static String? _gatewayCookie(List<String>? raw) {
    if (raw == null) return null;
    for (final header in raw) {
      final at = header.indexOf('acw_tc=');
      if (at < 0) continue;
      final tail = header.substring(at + 7);
      final end = tail.indexOf(';');
      final value = end < 0 ? tail : tail.substring(0, end);
      if (value.isNotEmpty && value.length <= 512) return value;
    }
    return null;
  }

  static String _cookieHeader(Map<String, String> cookies) =>
      cookies.entries.map((e) => '${e.key}=${e.value}').join('; ');

  static String _encodeQuery(Map<String, String> fields) => fields.entries
      .map((e) => '${e.key}=${Uri.encodeQueryComponent(e.value)}')
      .join('&');

  static Map<String, Object?>? _decode(String text) {
    if (text.length > 4 * 1024 * 1024) return null;
    try {
      final value = jsonDecode(text);
      return value is Map ? Map<String, Object?>.from(value) : null;
    } on FormatException {
      return null;
    }
  }

  static String? _code(String text) =>
      RegExp(r'"code"\s*:\s*(-?\d+)').firstMatch(text)?.group(1);

  static String _numberText(Object? value) {
    if (value is int) return '$value';
    if (value is num) return value == value.roundToDouble() ? '${value.toInt()}' : '$value';
    if (value is String) return value.trim();
    return '';
  }

  static bool _refused(int status) =>
      const {401, 403, 406, 429, 451, 461}.contains(status);
}

/// The platform's answer for one room: `room_info` and `host_info` verbatim.
final class XhsRoomData {
  const XhsRoomData({required this.info, required this.host});

  /// `data.room_info` — status, pull_config, title, cover, viewer counts.
  final Map<String, Object?> info;

  /// `data.host_info` — nick_name, avatar, user_id.
  final Map<String, Object?> host;
}

/// One page of the live square. Each row is a wrapper around `live`.
final class XhsFeedPage {
  const XhsFeedPage({required this.rows});

  final List<Map> rows;
}

/// A refusal by the platform itself (auth, risk control, rate limit).
final class XhsRefused implements Exception {
  const XhsRefused(this.message);

  final String message;

  @override
  String toString() => message;
}

/// A malformed or unreachable answer.
final class XhsUnavailable implements Exception {
  const XhsUnavailable(this.message);

  final String message;

  @override
  String toString() => message;
}

final class _XhsResponse {
  const _XhsResponse({required this.status, required this.text});

  final int status;
  final String text;
}

const _edith = 'https://edith.xiaohongshu.com';
const _as = 'https://as.xiaohongshu.com';
const _dsPath = '/api/sec/v1/ds';
const _activatePath = '/api/sns/web/v1/login/activate';
const _roomPath = '/api/sns/red/live/web/v1/room/current_room_info';
const _secChUa = '"Google Chrome";v="155", "Chromium";v="155", "Not(A:Brand";v="24"';
const _businessLang = 'zh-CN,zh;q=0.9,en;q=0.8,zh-TW;q=0.7,ja;q=0.6';
const _acceptEncoding = 'gzip, deflate';
