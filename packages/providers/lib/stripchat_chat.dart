part of 'astra_providers.dart';

/// Stripchat 弹幕：匿名 WebSocket，token 来自接口 config。
///
/// 协议（与 V5 一致，实测于 websocket-v6.sc-apps.com）：连接 URL 不带 token →
/// 首帧 `{"connect":{"token":...}}` → 订阅 `newChatMessage@<模型id>`。服务器
/// 分别回 `{"id":1,"connect":{...}}` 与 `{"id":2,"subscribe":{}}`，没有
/// `subscribed` 字段，所以打开即视为已连接。服务端发 `{}` 保活与
/// `{"ping":...}`，客户端分别回 `{}` 与 `{"pong":...}`；推送在
/// `push.pub.data.message`。
class StripchatChat implements BroadcastChat {
  StripchatChat(this.site,this.socket);
  final Stripchat site;
  final Sockets socket;

  @override
  ChatBroadcast address(Room playback) {
    final room=playback.chatRoom;
    return (room:room,channel:room.value,anchor:playback.userId,occurrence:'',
        started:playback.started,replay:false);
  }

  @override
  Stream<ChatEvent> listen(RoomId id)=>_listen(id,null);

  @override
  Stream<ChatEvent> listenFor(ChatBroadcast broadcast)=>_listen(broadcast.room,broadcast);

  Stream<ChatEvent> _listen(RoomId id,ChatBroadcast? expected) {
    var model=0;
    var token='';
    var host=site.home;
    return _textEvents(
      connect:(ensureSubscribed) async {
        final (name,linked)=Stripchat._split(id.value);
        // 订阅只需要 `newChatMessage@<数字 id>`：播放房间自带 anchor 就用它，
        // 分享链接自带 uid 就用 uid，两者都没有才读一次 cam 反查。
        // 在播与否、场次是否变化属于房间详情，弹幕侧不重复读 cam（V5 同样
        // 只带 modelId 就订阅）。
        final anchor=int.tryParse(expected?.anchor??'');
        final direct=anchor!=null && anchor>0?anchor:linked;
        if (direct!=null && direct>0) {
          model=direct;
        } else {
          final data=await site._cam(name,null);
          if (data==null) throw const Failure(Problem.unavailable,'未找到该主播');
          if (!data.live) throw const Failure(Problem.offline,'主播已下播');
          model=data.id;
        }
        final config=await site.chatConfig();
        if (config==null || config.websocket.isEmpty) {
          throw const Failure(Problem.unavailable,'该房间未开放弹幕');
        }
        final uri=Uri.tryParse(config.websocket);
        if (uri==null || uri.scheme!='wss' || uri.host.isEmpty) {
          throw const Failure(Problem.unavailable,'该房间未开放弹幕');
        }
        token=config.token;
        host=config.host;
        ensureSubscribed();
        return socket.dial(uri,headers:{
          'origin':'https://$host',
          'referer':'https://$host/',
          'user-agent':site.headers['User-Agent']!,
        });
      },
      // 与 V5 一致：连接一开就发 connect 与 subscribe，不等任何应答帧。
      // 服务器回的是 {"id":2,"subscribe":{}}，没有 `subscribed` 字段，按
      // 应答字段判断会把正常订阅当成超时。
      connectedOnOpen:true,
      start:(wire) {
        wire.sendText(jsonEncode({'connect':{'token':token},'id':1}));
        wire.sendText(jsonEncode({'subscribe':{'channel':'newChatMessage@$model'},'id':2}));
      },
      // 服务器每 30 秒左右发一次 `{}`，由 decode 回 `{}` 保活；这里只兜底
      // 长时间完全静默的连接，避免自己发未知帧被对端断开。
      silent:const Duration(seconds:150),
      decode:(wire,text) sync* {
        if (text.length>262144) return;
        for (final raw in text.split('\n')) {
          final line=raw.trim();
          if (line.isEmpty) continue;
          if (line=='{}') {
            wire.sendText('{}');
            continue;
          }
          Object? parsed;
          try {
            parsed=_looseJson(line);
          } catch (_) {
            continue;
          }
          final frame=_map(parsed);
          if (frame.isEmpty) continue;
          if (frame.containsKey('ping')) {
            wire.sendText(jsonEncode({'pong':frame['ping']}));
            continue;
          }
          if (frame['push']==null) {
            // connect / subscribe 的应答与心跳，都不产生可见事件。
            continue;
          }
          yield* _events(frame);
        }
      },
    );
  }

  /// 正文取值：新版接口 `details.body` 就是字符串（纯文本或含 `<img>` 的
  /// 片段），旧版给的是 `{"text": ...}`；两者都接。
  static Object? _bodySource(Json details) {
    final body=details['body'];
    if (body is String) return body;
    final nested=_str(_map(body)['text']);
    if (nested.isNotEmpty) return nested;
    return details['text'];
  }

  /// 弹幕正文：内联 `<img alt=":code:" src="...">` 变成表情图（文字里保留
  /// 短码以便定位区间），其余 `:code:` 按短码表展开成 Unicode 表情。
  ///
  /// 与 V5 一致：图片与短码互不干扰，非表情的 `:word:` 原样保留。
  static ({String text,List<ChatEmote> emotes}) _body(Object? value) {
    final raw=value is String?value:'';
    if (raw.isEmpty || raw.length>8192) return (text:'',emotes:const []);
    final pieces=<(String,String?)>[];
    var at=0;
    for (final match in _imgTag.allMatches(raw)) {
      if (match.start>at) pieces.add((raw.substring(at,match.start),null));
      final tag=match[0]!;
      final code=(_attr(tag,'alt')??_attr(tag,'title')??'').trim();
      final picture=_https(_attr(tag,'src'));
      pieces.add(code.isNotEmpty && picture!=null?(code,picture.toString()):('',null));
      at=match.end;
    }
    if (at<raw.length) pieces.add((raw.substring(at),null));
    final buffer=StringBuffer();
    final emotes=<ChatEmote>[];
    for (final (piece,picture) in pieces) {
      final plain=_expandShortcodes(_plainText(piece));
      final start=buffer.length;
      buffer.write(plain);
      if (picture!=null && plain.isNotEmpty) {
        emotes.add(ChatEmote(start,start+plain.length,Uri.parse(picture)));
      }
    }
    return (text:buffer.toString(),emotes:emotes);
  }

  static String _plainText(String raw)=>raw
      .replaceAll(_htmlTag,'')
      .replaceAll('&nbsp;',' ').replaceAll('&lt;','<').replaceAll('&gt;','>')
      .replaceAll('&quot;','"').replaceAll('&#39;',"'").replaceAll('&apos;',"'")
      .replaceAll('&amp;','&');

  static String _expandShortcodes(String text) {
    if (!text.contains(':')) return text;
    return text.replaceAllMapped(_shortcode,(match){
      final name=match[3]!;
      final emoji=stripchatShortcodes[name]??stripchatShortcodes[name.toLowerCase()];
      return emoji==null?match[0]!:'${match[1]}$emoji';
    });
  }

  static final RegExp _shortcode=RegExp(r'(^|[^A-Za-z0-9_/])(:([A-Za-z0-9_+-]+):)');
  static final RegExp _imgTag=RegExp(r'<img\b[^>]*>',caseSensitive:false);
  static final RegExp _htmlTag=RegExp('<[^>]*>');

  static String? _attr(String tag,String name)=>
      RegExp('$name'+r'''\s*=\s*(["'])(.*?)\1''',caseSensitive:false,dotAll:true)
          .firstMatch(tag)?.group(2);

  static Uri? _https(String? value) {
    if (value==null || value.isEmpty) return null;
    final uri=Uri.tryParse(value.startsWith('//')?'https:$value':value);
    return uri!=null && uri.scheme=='https' && uri.host.isNotEmpty?uri:null;
  }

  /// 粉丝团等级名，与 V5 的 tier1/2/3 对应。
  static String _fanLabel(String tier)=>switch(tier){
    'tier1'=>'士兵','tier2'=>'领主','tier3'=>'王子',_ => tier.isEmpty?'':'粉丝团',
  };

  /// 一条推送里的可见事件；同一条 tip 会给出金额与附带文字两条。
  Iterable<ChatEvent> _events(Json frame) sync* {
    final data=_map(_map(_map(frame['push'])['pub'])['data']);
    if (data.isEmpty) return;
    final message=_map(data['message']);
    final row=message.isNotEmpty?message:data;
    final type=_str(row['type']);
    if (type.isEmpty) return;
    final user=_map(row['userData']);
    final details=_map(row['details']);
    final name=_firstLabel([user['username'],user['name']]);
    final uid=_number(user['id'])>0?'${_number(user['id'])}':_str(user['id']);
    final key=_str(row['id']);
    final at=_time(row['createdAt']);
    final level=_number(_map(user['userRanking'])['level']);
    final fanTier=_str(details['fanClubTier']);
    final fanMonths=_number(details['fanClubNumberMonthsOfSubscribed']);
    final badge=_fanLabel(fanTier);
    final fansLevel=fanMonths>0?fanMonths:(fanTier.isEmpty?null:1);
    switch (type) {
      case 'text':
        final content=_body(_bodySource(details));
        if (content.text.isEmpty || content.text.length>8192) return;
        yield ChatEvent(ChatKind.text,content.text,author:name,id:key,senderId:uid,sentAt:at,
            emotes:content.emotes,userLevel:level>0?level:null,badge:badge,fansLevel:fansLevel);
      case 'tip'||'offlineTip'||'privateTip'||'pmPublicTip'||'pmPrivateTip'||'pmPrivateTipVr':
        final amount=_number(details['amount'])>0?_number(details['amount']):
            _number(row['amount'])>0?_number(row['amount']):_number(details['tokens']);
        if (amount<=0) return;
        final gift=GiftDetail(count:amount,unitPrice:1,currency:'代币',name:'代币');
        yield ChatEvent(ChatKind.gift,gift.name,author:name,id:key,senderId:uid,sentAt:at,gift:gift,
            userLevel:level>0?level:null,badge:badge,fansLevel:fansLevel);
        final words=_body(_bodySource(details));
        if (words.text.isEmpty || words.text.length>8192) return;
        yield ChatEvent(ChatKind.text,words.text,author:name,id:key.isEmpty?'':'$key:words',senderId:uid,
            sentAt:at,emotes:words.emotes,userLevel:level>0?level:null,badge:badge,fansLevel:fansLevel);
      case 'voucherGift':
        final nested=_map([
          details['voucher'],details['giftVoucher'],details['gift'],row['voucher'],row['gift'],
        ].whereType<Json>().firstOrNull);
        final label=_firstLabel([
          details['giftName'],details['voucherName'],details['name'],
          nested['voucherName'],nested['name'],nested['title'],'礼物',
        ]);
        final count=_number(details['count'])>0?_number(details['count']):_number(nested['count']);
        final gift=GiftDetail(count:count>0?count:1,name:label,currency:'个',
            icon:_webUrl(_firstLabel([details['giftImage'],details['iconUrl'],nested['image'],nested['iconUrl']])));
        yield ChatEvent(ChatKind.gift,gift.name,author:name,id:key,senderId:uid,sentAt:at,gift:gift,
            userLevel:level>0?level:null,badge:badge,fansLevel:fansLevel);
      case 'userSubscribedOnFanClub':
        final tier=_firstLabel([details['fanClubTier'],details['tier'],user['fanClubTier']]);
        final months=_number(details['months'])>0?_number(details['months']):1;
        final gift=GiftDetail(count:months,name:tier.isEmpty?'粉丝团':'粉丝团 $tier',currency:'月');
        yield ChatEvent(ChatKind.gift,gift.name,author:name,id:key,senderId:uid,sentAt:at,gift:gift,
            membership:true,userLevel:level>0?level:null,badge:badge,fansLevel:fansLevel);
      case 'newKing'||'knightAdded':
        final tier=_firstLabel([details['tier'],details['name']]);
        final gift=GiftDetail(count:1,name:tier.isEmpty?'骑士':'骑士 $tier');
        yield ChatEvent(ChatKind.gift,gift.name,author:name,id:key,senderId:uid,sentAt:at,gift:gift,
            membership:true,userLevel:level>0?level:null,badge:badge,fansLevel:fansLevel);
      case 'system'||'console':
        final content=_firstLabel([_bodySource(details),row['body']]);
        if (content.isEmpty || content.length>8192) return;
        yield ChatEvent(ChatKind.system,content,sentAt:at);
      case 'clearChat':
        yield const ChatEvent(ChatKind.deletion,'',clearRoom:true);
    }
  }
}
