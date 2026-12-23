import 'dart:io';
import 'package:astra_contracts/astra_contracts.dart';

HttpClient routed(Library? store,{RouteScope scope=RouteScope.app}) {
  final client=HttpClient();
  if (store!=null) {
    client.findProxy=(uri) {
      final endpoint=store.route(scope,uri);
      return endpoint==null ? 'DIRECT':'PROXY '+endpoint.authority;
    };
  }
  // 站点 API 转发代理：站点表默认为空，未配置时原样透传。
  return store==null ? client : ApiProxyHttpClient(client,store);
}

/// User-initiated connectivity check, using an HTTPS handshake with the
/// public catalogue. A listening port alone doesn't prove forwarding works.
Future<void> checkEndpoint(ProxyEndpoint endpoint) async {
  final client=HttpClient()
    ..connectionTimeout=const Duration(seconds:6)
    ..findProxy=(_)=>'PROXY '+endpoint.authority;
  try {
    final req=await client.headUrl(Uri.https('github.com','/wzgrx/PureLive'))
        .timeout(const Duration(seconds:8));
    req.followRedirects=false;
    final response=await req.close().timeout(const Duration(seconds:8));
    if (response.statusCode<200 || response.statusCode>=400) {
      throw const Failure(Problem.transport,'代理可连接，但目标站点未返回成功响应');
    }
  } finally {
    client.close(force:true);
  }
}

/// Which API forward proxy scheme is in use.
///
/// The keys match V5's `00-mini-image-proxy` settings, so a database carried
/// over keeps working.
enum ApiProxyMode {
  /// moonchan-style forward proxy: the host is replaced and `proxy_host` /
  /// `proxy_referer` are added as query parameters.
  moonchan,

  /// Cloudflare Workers reverse proxy: the whole original URL is appended as
  /// a path segment on the worker host.
  cloudflare,
}

/// The platform id an API URL belongs to, for the site allow-list.
///
/// Only hosts that are unmistakably one platform are mapped; anything unknown
/// returns null, which keeps it off the proxy.
String? siteFromApiUrl(Uri url) {
  final host = url.host.toLowerCase();
  if (host.isEmpty) return null;
  if (host.endsWith('bilibili.com') || host.endsWith('hdslb.com')) return 'bilibili';
  if (host.endsWith('douyu.com') || host.endsWith('douyucdn.cn')) return 'douyu';
  if (host.endsWith('huya.com') || host.endsWith('huya.com.cn')) return 'huya';
  if (host.endsWith('douyin.com') || host.endsWith('snssdk.com')) return 'douyin';
  if (host.endsWith('kuaishou.com') || host.endsWith('kwai.com')) return 'kuaishou';
  if (host.endsWith('twitch.tv')) return 'twitch';
  if (host.endsWith('sooplive.com') || host.endsWith('afreecatv.com')) return 'soop';
  if (host.endsWith('yy.com')) return 'yy';
  if (host.endsWith('xiaohongshu.com') || host.endsWith('xhscdn.com')) return 'xiaohongshu';
  if (host.endsWith('acfun.cn')) return 'acfun';
  if (host.endsWith('chzzk.naver.com')) return 'chzzk';
  if (host.endsWith('kick.com')) return 'kick';
  if (host.endsWith('tiktok.com') || host.endsWith('tiktokv.com')) return 'tiktok';
  if (host.endsWith('pandalive.co.kr')) return 'pandalive';
  if (host.endsWith('bigo.tv')) return 'bigo';
  if (host.endsWith('niconico.com') || host.endsWith('nicovideo.jp')) return 'niconico';
  if (host.endsWith('showroom-live.com')) return 'showroom';
  if (host.endsWith('picarto.tv')) return 'picarto';
  if (host.endsWith('twitcasting.tv')) return 'twitcasting';
  if (host.endsWith('missevan.com')) return 'missevan';
  return null;
}

/// The configured proxy site list, tolerating both a decoded list and a single
/// comma-separated string.
Set<String> _siteList(Object? raw) {
  if (raw is List) {
    return {for (final item in raw) if (item is String && item.isNotEmpty) item};
  }
  if (raw is String) {
    return {for (final item in raw.split(RegExp(r'[,，\s]+'))) if (item.isNotEmpty) item};
  }
  return const {};
}

/// Clamps a stored port to 1..65535, falling back to [fallback].
int _port(Object? raw, int fallback) {
  final value = raw is int ? raw : int.tryParse('${raw ?? ''}');
  if (value == null || value < 1 || value > 65535) return fallback;
  return value;
}

String _text(Object? raw) => raw is String ? raw.trim() : '';

/// Default proxy hosts, same as V5's settings defaults.
const defaultApiProxyHost = 'proxy.moonchan.xyz';

/// Default Cloudflare Workers host for both API and socket proxying.
const defaultCfProxyHost = 'proxy.hyou.kdns.fr';

String _host(Object? raw, String fallback) {
  final value = _text(raw);
  return value.isEmpty ? fallback : value;
}

/// The `apiProxyMode` setting as an enum.
ApiProxyMode apiProxyModeOf(Library? store) =>
    _text(store?.preference('apiProxyMode')) == 'cloudflare'
    ? ApiProxyMode.cloudflare
    : ApiProxyMode.moonchan;

/// Rewrites [url] when its platform is in `apiProxySites` and a proxy host is
/// configured, else returns [url] unchanged. Nothing is set by default, so an
/// untouched install behaves exactly as before.
///
/// [site] overrides the platform guess from the URL's host.
Uri apiProxyUri(Library? store, Uri url, {String? site}) {
  if (store == null) return url;
  final sites = _siteList(store.preference('apiProxySites'));
  if (sites.isEmpty) return url;
  final id = site ?? siteFromApiUrl(url);
  if (id == null || !sites.contains(id)) return url;
  if (url.scheme != 'https' && url.scheme != 'http') return url;
  if (apiProxyModeOf(store) == ApiProxyMode.cloudflare) {
    final host = _host(store.preference('apiCfProxyHost'), defaultCfProxyHost);
    if (host.isEmpty) return url;
    final port = _port(store.preference('apiProxyPort'), 443);
    return Uri(scheme: 'https', host: host, port: port, path: '/${url.toString()}');
  }
  final host = _host(store.preference('apiProxyHost'), defaultApiProxyHost);
  if (host.isEmpty) return url;
  final port = _port(store.preference('apiProxyPort'), 443);
  final originalHost = url.host;
  var query = url.query;
  query += '${query.isEmpty ? '' : '&'}proxy_host=${Uri.encodeQueryComponent(originalHost)}';
  query += '&proxy_referer=${Uri.encodeQueryComponent('https://$originalHost/')}';
  return Uri(
    scheme: 'https',
    host: host,
    port: port,
    path: url.path.isEmpty ? '/' : url.path,
    query: query,
  );
}

/// Rewrites a danmaku WebSocket [url] to the Cloudflare Workers proxy when its
/// platform is in `socketProxySites`, else returns it unchanged.
Uri socketProxyUri(Library? store, Uri url, {String? site}) {
  if (store == null) return url;
  final sites = _siteList(store.preference('socketProxySites'));
  if (sites.isEmpty) return url;
  final id = site ?? siteFromApiUrl(url);
  if (id == null || !sites.contains(id)) return url;
  final host = _host(store.preference('socketCfProxyHost'), defaultCfProxyHost);
  if (host.isEmpty) return url;
  final port = _port(store.preference('socketCfProxyPort'), 443);
  // wss://worker/<original full url>
  return Uri(scheme: 'wss', host: host, port: port, path: '/${url.toString()}');
}

/// A [HttpClient] that rewrites the request URL through [apiProxyUri] before
/// handing it to the wrapped client. Every other member is forwarded as is,
/// so proxy selection, TLS handling and timeouts keep working.
final class ApiProxyHttpClient implements HttpClient {
  ApiProxyHttpClient(this.inner, this.store);

  /// The client that actually performs the request.
  final HttpClient inner;

  /// The store the proxy settings are read from on every request.
  final Library store;

  Uri _rewrite(Uri url) => apiProxyUri(store, url);

  @override
  bool get autoUncompress => inner.autoUncompress;
  @override
  set autoUncompress(bool value) => inner.autoUncompress = value;

  @override
  Duration? get connectionTimeout => inner.connectionTimeout;
  @override
  set connectionTimeout(Duration? value) => inner.connectionTimeout = value;

  @override
  Duration get idleTimeout => inner.idleTimeout;
  @override
  set idleTimeout(Duration value) => inner.idleTimeout = value;

  @override
  int? get maxConnectionsPerHost => inner.maxConnectionsPerHost;
  @override
  set maxConnectionsPerHost(int? value) => inner.maxConnectionsPerHost = value;

  @override
  String? get userAgent => inner.userAgent;
  @override
  set userAgent(String? value) => inner.userAgent = value;

  @override
  set findProxy(String Function(Uri url)? f) => inner.findProxy = f;

  @override
  set authenticate(Future<bool> Function(Uri url, String scheme, String? realm)? f) =>
      inner.authenticate = f;

  @override
  set authenticateProxy(
    Future<bool> Function(String host, int port, String scheme, String? realm)? f,
  ) => inner.authenticateProxy = f;

  @override
  set badCertificateCallback(
    bool Function(X509Certificate cert, String host, int port)? callback,
  ) => inner.badCertificateCallback = callback;

  @override
  set connectionFactory(
    Future<ConnectionTask<Socket>> Function(Uri url, String? proxyHost, int? proxyPort)?
    f,
  ) => inner.connectionFactory = f;

  @override
  set keyLog(void Function(String line)? callback) => inner.keyLog = callback;

  @override
  void addCredentials(Uri url, String realm, HttpClientCredentials credentials) =>
      inner.addCredentials(url, realm, credentials);

  @override
  void addProxyCredentials(
    String host,
    int port,
    String realm,
    HttpClientCredentials credentials,
  ) => inner.addProxyCredentials(host, port, realm, credentials);

  @override
  void close({bool force = false}) => inner.close(force: force);

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      inner.openUrl(method, _rewrite(url));

  @override
  Future<HttpClientRequest> open(
    String method,
    String host,
    int port,
    String path,
  ) => inner.open(method, host, port, path);

  @override
  Future<HttpClientRequest> getUrl(Uri url) => openUrl('get', url);

  @override
  Future<HttpClientRequest> get(String host, int port, String path) =>
      inner.get(host, port, path);

  @override
  Future<HttpClientRequest> postUrl(Uri url) => openUrl('post', url);

  @override
  Future<HttpClientRequest> post(String host, int port, String path) =>
      inner.post(host, port, path);

  @override
  Future<HttpClientRequest> putUrl(Uri url) => openUrl('put', url);

  @override
  Future<HttpClientRequest> put(String host, int port, String path) =>
      inner.put(host, port, path);

  @override
  Future<HttpClientRequest> patchUrl(Uri url) => openUrl('patch', url);

  @override
  Future<HttpClientRequest> patch(String host, int port, String path) =>
      inner.patch(host, port, path);

  @override
  Future<HttpClientRequest> deleteUrl(Uri url) => openUrl('delete', url);

  @override
  Future<HttpClientRequest> delete(String host, int port, String path) =>
      inner.delete(host, port, path);

  @override
  Future<HttpClientRequest> headUrl(Uri url) => openUrl('head', url);

  @override
  Future<HttpClientRequest> head(String host, int port, String path) =>
      inner.head(host, port, path);
}
