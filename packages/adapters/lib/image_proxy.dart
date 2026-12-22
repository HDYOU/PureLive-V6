import 'package:astra_contracts/astra_contracts.dart';

/// The image CDN fronts a cover or an avatar may be fetched through when the
/// platform's own image host is unreachable. Only the transport address
/// changes: the picture keeps its own URL as cache key, request identity and
/// widget URL, so a rewritten picture is still one request and one cached file.
///
/// Same list as V5's `00-mini-image-proxy`, settings keys included.
enum ImageProxyProvider {
  /// Load the image direct, no CDN rewrite.
  none,

  /// Baidu gimg front.
  baidu,

  /// Sogou image CDN.
  sougou,

  /// wsrv.nl image CDN.
  wsrv,

  /// i2.wp.com image CDN.
  wp,
}

/// The provider id as stored in `imageProxyGlobal` / `imageProxySites`.
extension ImageProxyProviderId on ImageProxyProvider {
  /// The id string.
  String get id => switch (this) {
    ImageProxyProvider.none => 'none',
    ImageProxyProvider.baidu => 'baidu',
    ImageProxyProvider.sougou => 'sougou',
    ImageProxyProvider.wsrv => 'wsrv',
    ImageProxyProvider.wp => 'wp',
  };

  /// Parses [id]; unknown ids fall back to [ImageProxyProvider.none].
  static ImageProxyProvider fromId(String id) => switch (id) {
    'baidu' => ImageProxyProvider.baidu,
    'sougou' => ImageProxyProvider.sougou,
    'wsrv' => ImageProxyProvider.wsrv,
    'wp' => ImageProxyProvider.wp,
    _ => ImageProxyProvider.none,
  };
}

/// The display name of each CDN front.
extension ImageProxyProviderName on ImageProxyProvider {
  /// The Chinese display name.
  String get name => switch (this) {
    ImageProxyProvider.none => '直连',
    ImageProxyProvider.baidu => '百度',
    ImageProxyProvider.sougou => '搜狗',
    ImageProxyProvider.wsrv => 'wsrv.nl',
    ImageProxyProvider.wp => 'i2.wp.com',
  };
}

/// Maps an image URL's host to the platform id it belongs to, so a per-site
/// choice can apply without an explicit site parameter.
String? siteFromImageUrl(String url) {
  final host = Uri.tryParse(url)?.host.toLowerCase() ?? '';
  if (host.isEmpty) return null;
  if (host.contains('hdslb.com') || host.contains('bilibili.com')) return 'bilibili';
  if (host.contains('douyu.tv') || host.contains('douyucdn.cn')) return 'douyu';
  if (host.contains('huya.com') || host.contains('huajiao.com')) return 'huya';
  if (host.contains('snssdk.com') || host.contains('douyin.com')) return 'douyin';
  if (host.contains('kwai') || host.contains('kuaishou')) return 'kuaishou';
  if (host.contains('twitch.tv') || host.contains('ttvnw.net')) return 'twitch';
  if (host.contains('soop') || host.contains('afreeca')) return 'soop';
  if (host.contains('yy.com') || host.contains('duopa.com')) return 'yy';
  if (host.contains('acfun.cn')) return 'acfun';
  if (host.contains('picarto.tv')) return 'picarto';
  if (host.contains('twitcasting.tv')) return 'twitcasting';
  if (host.contains('missevan')) return 'missevan';
  if (host.contains('inke')) return 'inke';
  if (host.contains('kila')) return 'kilakila';
  if (host.contains('xiaohongshu') || host.contains('xhscdn')) return 'xiaohongshu';
  if (host.contains('niconico') || host.contains('nicosee')) return 'niconico';
  if (host.contains('weibo') || host.contains('sinaimg')) return 'weibo';
  if (host.contains('showroom-live.com')) return 'showroom';
  if (host.contains('chzzk')) return 'chzzk';
  if (host.contains('kick.com')) return 'kick';
  if (host.contains('liveme') || host.contains('bigolive')) return 'liveMe';
  if (host.contains('tiktok') || host.contains('muscdn')) return 'tiktok';
  if (host.contains('youtube') || host.contains('ytimg')) return 'youtube';
  if (host.contains('bigo') || host.contains('livecdn')) return 'bigo';
  if (host.contains('pandalive') || host.contains('panda')) return 'pandaLive';
  if (host.contains('fc2') || host.contains('fc2live')) return 'fc2Live';
  if (host.contains('steam')) return 'steamBroadcast';
  if (host.contains('jd') || host.contains('jdlive')) return 'jdLive';
  if (host.contains('kugou')) return 'kugouLive';
  if (host.contains('baidu') || host.contains('bytedance')) return 'baiduLive';
  if (host.contains('sixroom')) return 'sixRoom';
  if (host.contains('looklive')) return 'lookLive';
  if (host.contains('seventeen')) return 'seventeenLive';
  // ROYAL serves covers from `bgicdn.com`, Stripchat from `strpst.com` and
  // `doppiocdn`; neither sits on the site's own domain.
  if (host.contains('bgicdn')) return 'royal';
  if (host.contains('strpst') || host.contains('doppiocdn')) return 'stripchat';
  return null;
}

/// Rewrites [url] through [provider]; [ImageProxyProvider.none] keeps it.
String applyImageProxyUrl(ImageProxyProvider provider, String url) {
  final encoded = Uri.encodeComponent(url);
  final hostPath = url.startsWith('https://')
      ? url.substring(8)
      : url.startsWith('http://')
      ? url.substring(7)
      : url;
  return switch (provider) {
    ImageProxyProvider.none => url,
    ImageProxyProvider.baidu =>
      'https://gimg0.baidu.com/gimg/src=$encoded&app=2001&n=0&g=0n&q=80&fmt=webp',
    ImageProxyProvider.sougou =>
      'https://img02.sogoucdn.com/v2/thumb/retype/ext/webp/q/80/crop/xy/ai/t/0/?appid=122&url=$encoded',
    ImageProxyProvider.wsrv => 'https://wsrv.nl/?url=$encoded&output=webp&q=80',
    ImageProxyProvider.wp => 'https://i2.wp.com/$hostPath',
  };
}

/// The address [url] is actually fetched from: the user's CDN front when the
/// switch is on, else [url] itself. A per-site choice in `imageProxySites`
/// wins over the global fallback `imageProxyGlobal`.
String imageProxyUrl(Library? settings, String url, {String? site}) {
  if (settings == null) return url;
  if (settings.preference('enableImageProxy') != true) return url;
  final effectiveSite = site ?? siteFromImageUrl(url);
  String? providerId;
  if (effectiveSite != null && effectiveSite.isNotEmpty) {
    final listed = settings.preference('imageProxySites');
    if (listed is Map) {
      final picked = listed[effectiveSite];
      if (picked is String) providerId = picked;
    }
  }
  final fallback = settings.preference('imageProxyGlobal');
  providerId ??= fallback is String ? fallback : '';
  if (providerId.isEmpty) return url;
  return applyImageProxyUrl(ImageProxyProviderId.fromId(providerId), url);
}
