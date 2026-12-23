part of 'astra_providers.dart';

/// Stripchat 适配：公开目录、搜索、房间与 HLS 线路。
///
/// 平台不需要登录，房间标识是主播用户名，可带 `?uid=` 数字用户 id（来自分享
/// 链接）；缺省时按用户名反查。线路来自多组 edge-hls CDN，每个 CDN 的 master
/// 并发解析，同一分辨率保留每个 CDN 的线路，换线不重新解析整份清单。
class Stripchat extends _DirectorySite
    with _PagedDirectory, _PagedSearch
    implements AreaSource, BatchStatusSource {
  Stripchat(Transport web,{String id='stripchat',String title='Strip直播',String host='virtualtaboo.live'})
    : super(web,id,title,host);

  @override
  Set<Capability> get capabilities=>{...super.capabilities,Capability.categories,Capability.chat};

  /// config 竞速的共享 future：并发只跑一次，成功后固定用最快的主机。
  Future<String>? _hostRace;

  /// 详情与弹幕都要读 cam，同一主播 [_camTtl] 内只请求一次。
  (int,_StripchatRoom,DateTime)? _camCache;
  static const Duration _camTtl=Duration(seconds:30);

  /// 连不上的 CDN 与冷却截止时间；共用的静态表，避免每间房都等同一批
  /// 死域名，这类等待会直接拖慢打开房间。
  static final Map<String,DateTime> _cdnRest={};
  static const Duration _cdnRestFor=Duration(minutes:10);

  /// 同一套接口的镜像域名；第一个是链接、origin 与 referer 的规范域名。
  static const List<String> mirrors=['zh.virtualtaboo.live','zh.xhamsterlive.com'];

  /// 只在分享链接里出现的公开站域名，不参与接口竞速。
  static const Set<String> roomHosts={'stripchat.com','www.stripchat.com','zh.stripchat.com'};

  /// 站点路径里不是主播名的保留段。
  static const Set<String> _reserved={
    'webcam','girls','men','couples','trans','strips','search','tags','tag','favorites',
    'following','followers','profile','settings','notifications','messages','login','signup',
    'premium','token','tips','shop','support','help','terms','privacy','about','contact','blog',
    'apps','api',
  };

  static final _name=RegExp(r'^[a-zA-Z0-9_-]{1,30}$');

  /// 每页主播数，也是搜索与目录的步长。
  static const int pageSize=60;

  /// 配置没有给出可用 CDN 时的兜底域名，保证至少有一条线路。
  static const List<String> fallbackCdns=[
    'doppiocdn.org','doppiocdn.com','doppiocdn1.com','doppiocdn.media','doppiocdn.net','doppiocdn.live',
  ];

  /// 分区：显示名与平台查询参数。id 沿用平台自己的标签名，关注过的分区在
  /// 目录刷新后仍是同一个身份。
  static const Map<String,(String,Map<String,String>)> _areas={
    'girls':('全部女生',{'primaryTag':'girls'}),
    'recommended':('推荐直播',{'primaryTag':'girls','filterGroupTags':'[["recommended"]]'}),
    'mobile':('竖屏直播',{'primaryTag':'girls','filterGroupTags':'[["mobile"]]'}),
    'tagLanguageChinese':('中文直播',{'primaryTag':'girls','filterGroupTags':'[["tagLanguageChinese"]]'}),
    'tagLanguageJapanese':('日本直播',{'primaryTag':'girls','filterGroupTags':'[["tagLanguageJapanese"]]'}),
    'tagLanguageKorean':('韩国直播',{'primaryTag':'girls','filterGroupTags':'[["tagLanguageKorean"]]'}),
    'tagLanguageRussianSpeaking':('俄语直播',{'primaryTag':'girls','filterGroupTags':'[["tagLanguageRussianSpeaking"]]'}),
    'asmr':('ASMR',{'primaryTag':'girls','filterGroupTags':'[["asmr"]]'}),
    'doCosplay':('COS',{'primaryTag':'girls','filterGroupTags':'[["doCosplay"]]'}),
    'doPublicPlace':('户外',{'primaryTag':'girls','filterGroupTags':'[["doPublicPlace"]]'}),
    'autoTagNew':('新人',{'primaryTag':'girls','filterGroupTags':'[["autoTagNew"]]'}),
    'autoTagInteractiveToy':('互动玩具',{'primaryTag':'girls','filterGroupTags':'[["autoTagInteractiveToy"]]'}),
    'men':('男生',{'primaryTag':'men'}),
    'trans':('跨性别',{'primaryTag':'trans'}),
    'couples':('情侣',{'primaryTag':'couples'}),
  };

  @override
  Map<String,String> get headers=>{
    'User-Agent':'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
        '(KHTML, like Gecko) Chrome/138.0.0.0 Safari/537.36',
    'Accept':'application/json, text/plain, */*',
    'Accept-Language':'zh-CN,zh;q=0.9,en;q=0.8',
    'Origin':'https://'+home,
    'Referer':'https://'+home+'/',
  };

  /// 播放地址只带公开媒体头，不转发任何账号状态。
  Map<String,String> _media(String name,{String? origin}){
    final site=origin??home;
    return <String,String>{
      'User-Agent':headers['User-Agent']!,
      'Origin':'https://'+site,
      'Referer':'https://'+site+'/'+name+'/',
    };
  }

  @override
  bool valid(String value)=>_name.hasMatch(value) && !_reserved.contains(value.toLowerCase());

  @override
  String? pathId(Uri uri) {
    if (uri.userInfo.isNotEmpty) return null;
    final host=uri.host.toLowerCase();
    final known=[home,...mirrors,...roomHosts].any((h)=>host==h || host.endsWith('.'+h));
    if (!known) return null;
    final first=uri.pathSegments.where((part)=>part.isNotEmpty).firstOrNull;
    return first==null?null:first;
  }

  @override
  Room? recognize(String input) {
    for (final uri in shareLinks(input.trim())) {
      if (!const {'http','https'}.contains(uri.scheme) || uri.userInfo.isNotEmpty || uri.hasPort) continue;
      final name=pathId(uri);
      if (name==null || !valid(name)) continue;
      return _stub(name,int.tryParse(uri.queryParameters['uid']??''));
    }
    return null;
  }

  /// 房间标识只放主播名：平台自己的路径就是用户名，数字 id 放在 userId。
  Room _stub(String name,int? uid)=>Room(RoomId(id,name),
      name:name,title:title,userId:uid==null||uid<=0?'':'$uid',lookupHint:true);

  /// 房间标识拆成用户名与可选的数字 id。
  static (String,int?) _split(String value) {
    final cut=value.indexOf('?');
    final name=(cut<0?value:value.substring(0,cut)).trim();
    if (cut<0) return (name,null);
    Map<String,String> query;
    try {
      query=Uri.splitQueryString(value.substring(cut+1));
    } on FormatException {
      return (name,null);
    }
    final uid=int.tryParse(query['uid']??'');
    return (name,uid==null||uid<=0?null:uid);
  }

  // 接口 --------------------------------------------------------------------

  String? _resolved;
  ({Map<String,String> hosts,String websocket,String token})? _config;

  /// 竞速过的接口域名；第一个答出 config 的镜像被钉住，后续调用都复用它。
  Future<String> _host() {
    final known=_resolved;
    if (known!=null) return Future.value(known);
    return _hostRace??=_raceHosts();
  }

  /// 所有镜像同时发 config 请求，第一个成功的主机胜出；全部失败才报错，
  /// 失败后清空共享 future 以便下次重试。
  Future<String> _raceHosts() {
    final done=Completer<String>();
    var pending=mirrors.length;
    Failure? last;
    for (final host in mirrors) {
      unawaited(() async {
        try {
          final config=_readConfig(await data(host,'/api/front/v3/config/initial'));
          if (!done.isCompleted) {
            _config=config;
            _resolved=host;
            done.complete(host);
          }
        } on Failure catch (error) {
          last=error;
        } catch (_) {
          // 单个主机失败不影响其他主机。
        } finally {
          pending--;
          if (pending==0 && !done.isCompleted) {
            _hostRace=null;
            done.completeError(last??const Failure(Problem.transport,'Stripchat 接口无响应'));
          }
        }
      }());
    }
    return done.future;
  }

  /// `/api/front/v3/config/initial`：CDN 域名与弹幕 WebSocket 配置。
  static ({Map<String,String> hosts,String websocket,String token}) _readConfig(Json root) {
    final initial=_map(root['initial']);
    final common=_map(initial['common']);
    final hosts=<String,String>{};
    final primary=_str(common['hlsStreamHost']);
    if (primary.isNotEmpty) hosts['primary']=primary;
    for (final entry in _map(common['hlsStreamHosts']).entries) {
      final value=_str(entry.value);
      if (value.isEmpty || hosts.containsValue(value)) continue;
      hosts[entry.key]=value;
    }
    final socket=_map(_map(initial['client'])['websocket']);
    return (hosts:hosts,websocket:_str(socket['url']),token:_str(socket['token']));
  }

  /// 每条线路的主机，按配置顺序；配置缺席时用兜底 CDN。
  Future<List<String>> _cdns() async {
    try {
      await _host();
    } on Failure {
      // 配置拿不到也要给出可尝试的 CDN，房间详情再报具体原因。
    }
    final now=DateTime.now();
    _cdnRest.removeWhere((_,until)=>!until.isAfter(now));
    final cdns=<String>[];
    for (final host in _config?.hosts.values??const <String>[]) {
      if (host.isNotEmpty && !cdns.contains(host)) cdns.add(host);
    }
    for (final host in fallbackCdns) {
      if (!cdns.contains(host)) cdns.add(host);
    }
    // 冷却中的域名排在最后：全部冷却时仍然全部尝试，只有一部分冷却时
    // 直接跳过它们，不再为已知失败的地址等满一次超时。
    final fresh=cdns.where((host)=>!_cdnRest.containsKey(host)).toList();
    return fresh.isEmpty?cdns:fresh;
  }

  // 目录 --------------------------------------------------------------------

  @override
  Future<Map<String,String>> categories() async=>{
    for (final entry in _areas.entries) entry.key:entry.value.$1,
  };

  /// `/api/front/models` 的一页卡片。
  Future<RoomSearchPage> _models(Map<String,String> query,int page) async {
    final host=await _host();
    final root=await data(host,'/api/front/models',{
      ...query,'limit':'$pageSize','offset':'${(page-1)*pageSize}',
    });
    final rooms=<Room>[];
    final seen=<String>{};
    for (final row in _rows(root['models'])) {
      final room=_card(row);
      if (room==null || !seen.add(room.id.value)) continue;
      rooms.add(room);
    }
    return (rooms:rooms,more:root['hasRecommendedModels']==true);
  }

  @override
  Future<List<Room>> area(String area,int page) async {
    final tab=_areas[area];
    if (tab==null) throw const Failure(Problem.unavailable,'分区已变更，请刷新');
    return (await _models(tab.$2,page)).rooms;
  }

  @override
  Future<List<Room>> directory(int page)=>_directoryRooms(null,page);

  @override
  RoomQuery openDirectory({String? area}) {
    final tab=_areas[area??'girls'];
    if (tab==null) throw const Failure(Problem.unavailable,'分区已变更，请刷新');
    final seen=<String>{};
    return _numberedRooms(this,(page) async {
      final result=await _models(tab.$2,page);
      final fresh=[for (final room in result.rooms) if (seen.add(room.id.value)) room];
      return (rooms:fresh,more:result.more);
    },limit:200);
  }

  @override
  RoomQuery openRoomSearch(String keyword) {
    final term=keyword.trim();
    return _numberedRooms(this,(page) async {
      if (term.isEmpty) return _noHits;
      final direct=recognize(term)??(valid(term)?_stub(term,null):null);
      if (direct!=null) return page==1?(rooms:[await status(direct)],more:false):_noHits;
      final host=await _host();
      final root=await data(host,'/api/front/v4/models/search/suggestion',{
        'query':term.length>50?String.fromCharCodes(term.runes.take(50)):term,
        'primaryTag':'girls','limit':'$pageSize','offset':'${(page-1)*pageSize}',
      });
      final rows=root['models'];
      if (rows!=null && rows is! List) throw const Failure(Problem.malformed,'Stripchat 搜索结果格式异常');
      final rooms=<Room>[];
      final seen=<String>{};
      for (final row in _rows(rows)) {
        final room=_card(row,search:true);
        if (room==null || !seen.add(room.id.value)) continue;
        rooms.add(room);
      }
      return (rooms:rooms,more:false);
    },limit:20);
  }

  // 房间 --------------------------------------------------------------------

  /// `/api/front/users/user-ids/<username>`：只有链接没带 id 时才反查。
  Future<int?> _userId(String host,String name) async {
    try {
      final root=await data(host,'/api/front/users/user-ids/$name');
      final uid=_number(root['id']);
      return uid>0?uid:null;
    } on Failure {
      return null;
    }
  }

  /// 线路里的流名：旧版接口给 `cam.streamName`，新版已删除该字段，改用
  /// 数字模型 id（`/hls/<id>/master/<id>_auto.m3u8` 实测 200）。
  static String _streamOf(Json cam,int id) {
    final named=_str(cam['streamName']);
    return named.isNotEmpty?named:'$id';
  }

  /// 房间的当前状态与播放数据；带上 ID 与昵称，供身份校验复用。
  Future<_StripchatRoom?> _cam(String username,int? known) async {
    if (!valid(username)) throw const Failure(Problem.malformed,'房间标识无效');
    final host=await _host();
    final uid=known??await _userId(host,username);
    if (uid==null) throw const Failure(Problem.unavailable,'未找到该主播');
    final cached=_camCache;
    if (cached!=null && cached.$1==uid && DateTime.now().difference(cached.$3)<_camTtl) {
      return cached.$2;
    }
    final root=await data(host,'/api/front/v2/models/$uid/cam',{
      'timezoneOffset':'-480','triggerRequest':'loadCam','withRecentShow':'1',
    });
    final outer=_map(root['user']);
    final user=outer['user'] is Json?_map(outer['user']):outer;
    final cam=_map(root['cam']);
    final id=_number(user['id']);
    final name=_str(user['username']);
    if (id!=uid || name.isEmpty) throw const Failure(Problem.malformed,'Stripchat 主播或房间不一致');
    final status=_str(user['status']);
    final topic=_str(cam['topic']).isNotEmpty?_str(cam['topic']):_str(user['topic']);
    final goal=_str(_map(cam['goal'])['description']);
    final introduction=_str(_map(cam['userFanClub'])['description']);
    final offline=_str(user['offlineStatus']);
    final snapshot=_number(user['snapshotTimestamp'])>0
        ?_number(user['snapshotTimestamp']):_number(user['popularSnapshotTimestamp']);
    final room=_StripchatRoom(
      id:id,name:name,status:status,live:status=='public'||status=='groupShow',
      stream:_streamOf(cam,id),topic:topic,
      title:goal.isNotEmpty?goal:topic,
      introduction:introduction,notice:[goal,offline].where((part)=>part.isNotEmpty).join('\n'),
      viewers:_number(user['viewersCount']),favorited:_number(user['favoritedCount']),
      snapshot:snapshot,avatar:_str(user['avatarUrl']),
      started:_time(user['statusChangedAt']),
      gender:_str(user['gender']).toLowerCase(),
      genderGroup:_str(user['genderGroup']).toUpperCase(),
      broadcastGender:_str(user['broadcastGender']).toLowerCase(),
    );
    _camCache=(uid,room,DateTime.now());
    return room;
  }

  /// 一张主播卡片；登录、性别与开启状态都只作为列表提示。
  Room? _card(Json row,{bool search=false}) {
    final name=_str(row['username']);
    if (!valid(name)) return null;
    final uid=_number(row['id']);
    if (uid<=0) return null;
    final status=_str(row['status']).isEmpty?'public':_str(row['status']);
    final live=row['isLive']==true && (status=='public'||status=='groupShow');
    final room=_StripchatRoom(
      id:uid,name:name,status:status,live:live,stream:'',
      topic:search?_str(row['topic']):_str(row['groupShowTopic']).isNotEmpty?_str(row['groupShowTopic']):_str(row['topic']),
      title:'',
      introduction:_str(row['description']),notice:'',
      viewers:_number(row['viewersCount']),favorited:_number(row['favoritedCount']),
      snapshot:_number(row['popularSnapshotTimestamp']),avatar:_str(row['avatarUrl']),
      started:_time(row['statusChangedAt']??row['startTime']),
      gender:_str(row['gender']).toLowerCase(),
      genderGroup:_str(row['genderGroup']).toUpperCase(),
      broadcastGender:_str(row['broadcastGender']).toLowerCase(),
    );
    return _room(room);
  }

  Room _room(_StripchatRoom data) {
    final section=_section(data);
    final subject=data.title.isNotEmpty?data.title:(data.topic.isNotEmpty?data.topic:data.name);
    return Room(
      RoomId(id,data.name),
      name:data.name,
      title:subject,
      userId:'${data.id}',
      status:data.live?Broadcast.live:Broadcast.offline,
      started:data.live?data.started:null,
      areaId:section?.$1??'',
      group:section?.$2??'',
      online:data.live && data.viewers>0?data.viewers:null,
      avatar:_webUrl(data.avatar),
      cover:data.snapshot>0
          ?Uri.https('img.doppiocdn.live','/thumbs/${data.snapshot}/${data.id}_webp')
          :null,
      facts:LiveRoomFacts(
        channel:data.name,
        anchorId:'${data.id}',
        followers:data.favorited>0?data.favorited:null,
        totalViewers:data.live && data.viewers>0?data.viewers:null,
        introduction:_RegionalSite.bio(data.introduction),
        notice:_RegionalSite.bio(data.notice),
      ),
      listingNotice:switch(data.status) {
        'private'=>ListingNotice.password,
        'groupShow'=>ListingNotice.paid,
        _=>null,
      },
      link:Uri.https(home,'/'+data.name),
    );
  }

  /// 主播所在分区：分组直播算情侣，其余按性别。cam 常缺 `genderGroup`，
  /// 所以 `gender` 是兜底。
  static (String,String)? _section(_StripchatRoom data) {
    final group=data.genderGroup;
    final gender=data.gender;
    final broadcast=data.broadcastGender;
    if (group=='T' || gender=='tranny') return ('trans','跨性别');
    if (group=='M' || gender=='male' || gender=='males') return ('men','男生');
    if (group=='C' || broadcast=='couple' || broadcast=='couples') return ('couples','情侣');
    if (group=='F' || gender=='female' || gender=='females') {
      return broadcast=='group'?('couples','情侣'):('girls','全部女生');
    }
    return null;
  }

  @override
  Future<Room> status(Room room) async {
    final (name,uid)=_split(room.id.value);
    final data=await _cam(name,uid??int.tryParse(room.userId));
    if (data==null) throw const Failure(Problem.unavailable,'未找到该主播');
    return _room(data);
  }

  /// 关注列表的批量刷新：`/api/front/guests/watch-history` 一次问一批
  /// （最多 [batchSize] 个数字 id），多批并行。答案没确认的房间留空，由调用
  /// 方按单间重读；一批失败不会带走其他批的已确认结果。
  @override
  Future<Map<RoomId,Room>> statusBatch(List<Room> rooms) async {
    final byId=<int,Room>{};
    for (final room in rooms) {
      final (_,uid)=_split(room.id.value);
      final id=uid??int.tryParse(room.userId);
      if (id==null || id<=0) continue;
      byId.putIfAbsent(id,()=>room);
    }
    if (byId.length<2) return const {};
    final host=await _host();
    final ids=byId.keys.toList();
    final values=<RoomId,Room>{};
    await Future.wait([
      for (var i=0;i<ids.length;i+=batchSize)
        _confirmBatch(host,ids.sublist(i,i+batchSize>ids.length?ids.length:i+batchSize),byId,values),
    ]);
    return values;
  }

  /// 每个批量请求最多问多少间，由平台的 watch-history 上限决定。
  static const int batchSize=60;

  Future<void> _confirmBatch(String host,List<int> ids,Map<int,Room> byId,
      Map<RoomId,Room> out) async {
    Json root;
    try {
      root=await data(host,'/api/front/guests/watch-history',{
        for (final (index,id) in ids.indexed) 'modelsIds[$index]':'$id',
        'keepSorting':'1','limit':'$batchSize','offset':'0',
      });
    } on Failure {
      return;
    }
    for (final row in _rows(root['models'])) {
      final saved=byId[_number(row['id'])];
      if (saved==null) continue;
      final fresh=_card(row);
      // 只回填身份完全一致的卡片：名字或 id 变了就是另一个房间。
      if (fresh!=null && fresh.id==saved.id) out[saved.id]=fresh;
    }
  }

  /// 弹幕连接需要的三样东西：WebSocket 地址、短期 token 与取 token 的域名。
  /// token 随 config 缓存，过期由重连重新取。
  Future<({String websocket,String token,String host})?> chatConfig() async {
    try {
      await _host();
    } on Failure {
      return null;
    }
    final config=_config;
    if (config==null) return null;
    return (websocket:config.websocket,token:config.token,host:_resolved??home);
  }

  @override
  Future<StreamInfo> detail(Room room) async {
    final (name,uid)=_split(room.id.value);
    final data=await _cam(name,uid??int.tryParse(room.userId));
    if (data==null) throw const Failure(Problem.unavailable,'未找到该主播');
    if (!data.live) throw const Failure(Problem.offline,'主播已下播');
    if (data.status=='private') throw const Failure(Problem.login,'该主播当前为私密房间');
    final current=_room(data);
    if (data.stream.isEmpty) throw const Failure(Problem.unavailable,'本场没有公开线路（接口没有流标识）');
    final masters=await _masters(data);
    if (masters.isEmpty) throw const Failure(Problem.unavailable,'本场没有公开线路');
    // 每个 CDN 的 master 并发解析；一个 CDN 失败不会带走其他线路。
    final probes=await Future.wait([
      for (final master in masters) _probe(master,data.name),
    ]);
    final lists=[for (final probe in probes) probe.$1];
    final groups=<String,List<Line>>{};
    for (final (index,choices) in lists.indexed) {
      final master=masters[index];
      // 同一 CDN 同时给出 AV1 与 H.264 时只要 H.264：AV1 在部分安卓
      // 解码器上只有黑屏，而 V6 的清晰度表不区分编码。
      final hasH264=choices.any((choice)=>!choice.codec.contains('av01'));
      for (final choice in choices) {
        if (choice.audio || choice.height<=0) continue;
        if (hasH264 && choice.codec.contains('av01')) continue;
        final key='h'+choice.height.toString();
        final line=choice.line(master,site:id,
            name:choice.resolution.isEmpty?choice.rate:choice.resolution,key:key,route:'cdn$index');
        groups.putIfAbsent(key,()=>[]).add(line);
      }
    }
    if (groups.isEmpty) {
      final notes={for (final probe in probes) if (probe.$2.isNotEmpty) probe.$2}.take(3).join('，');
      throw Failure(Problem.unavailable,notes.isEmpty?'本场没有公开线路':'本场没有公开线路（$notes）');
    }
    final ordered=<String,List<Line>>{
      for (final key in groups.keys.toList()..sort((a,b)=>int.parse(b.substring(1)).compareTo(int.parse(a.substring(1)))))
        key:List<Line>.unmodifiable(groups[key]!),
    };
    return StreamInfo.renditions(current,ordered,ordered.keys.first,current:()=>true);
  }

  /// 只接受 CDN 自己的 https 变体地址。
  static bool _playable(Uri uri)=>uri.scheme=='https' && !uri.hasPort;

  /// 读一条 master 并按变体清单解析；返回变体与失败原因（成功时为空串）。
  Future<(List<_HlsChoice>,String)> _attempt(Line master) async {
    try {
      final body=await http.read(master.uri,headers:master.headers,maxBytes:524288)
          .timeout(const Duration(seconds:6));
      final choices=_hlsChoices(body,master.uri,allowed:_playable);
      return (choices,choices.isEmpty?'清单内没有可播变体':'');
    } on Failure catch (e) {
      return (const <_HlsChoice>[],e.httpStatus!=null?'HTTP ${e.httpStatus}':e.description);
    } on TimeoutException {
      return (const <_HlsChoice>[],'请求超时');
    } on Exception catch (e) {
      return (const <_HlsChoice>[],e.runtimeType.toString());
    }
  }

  /// CDN 主机名（`edge-hls.<host>` 去掉前缀），用于失败冷却。
  static String _cdnOf(Uri master)=>master.host.startsWith('edge-hls.')
      ?master.host.substring('edge-hls.'.length):master.host;

  /// 先按镜像域名的 Referer 取；只有被来源拒绝（401/403）才换正式站域名
  /// 重试——404 与超时换请求头没有意义，只会多打一次 CDN。两者都失败时把
  /// 原因一起报出来，并把该 CDN 放进短期冷却。
  Future<(List<_HlsChoice>,String)> _probe(Line master,String name) async {
    final cdn=_cdnOf(master.uri);
    final first=await _attempt(master);
    if (first.$1.isNotEmpty) {
      _cdnRest.remove(cdn);
      return first;
    }
    final denied=first.$2.contains('401') || first.$2.contains('403');
    final second=denied?await _attempt(Line(master.uri,
        headers:_media(name,origin:'stripchat.com'),label:master.label,
        formatId:'hls',routeId:master.routeId,validity:master.validity)):null;
    if (second!=null && second.$1.isNotEmpty) {
      _cdnRest.remove(cdn);
      return second;
    }
    _cdnRest[cdn]=DateTime.now().add(_cdnRestFor);
    final notes={first.$2, if (second!=null) second.$2}.where((note)=>note.isNotEmpty).join('/');
    return (const <_HlsChoice>[],notes);
  }

  /// 每个 CDN 一条 master，先配置域名，再兜底域名。
  Future<List<Line>> _masters(_StripchatRoom data) async {
    final cdns=await _cdns();
    final headers=_media(data.name);
    return [
      for (final (index,cdn) in cdns.indexed)
        Line(
          // 平台要求这三个参数，缺 psch/pkey 时 master 直接 404，
          // 所有线路都被吞掉就会显示「本场没有公开线路」。
          Uri.https('edge-hls.$cdn','/hls/${data.stream}/master/${data.stream}_auto.m3u8',
              {'preferredVideoCodec':'av1','psch':'v2','pkey':'bXorqTB5ZhP5FcpX'}),
          headers:headers,label:'hls',formatId:'hls',routeId:'cdn$index',
        ),
    ];
  }
}

/// 房间接口的解析结果，卡片与详情共用。
final class _StripchatRoom {
  const _StripchatRoom({required this.id,required this.name,required this.status,required this.live,
    required this.stream,required this.topic,required this.title,required this.introduction,
    required this.notice,required this.viewers,required this.favorited,required this.snapshot,
    required this.avatar,required this.started,required this.gender,required this.genderGroup,
    required this.broadcastGender});
  final int id;
  final String name,status,stream,topic,title,introduction,notice,avatar,gender,genderGroup,broadcastGender;
  final bool live;
  final int viewers,favorited,snapshot;
  final DateTime? started;
}

/// Stripchat 弹幕：匿名 WebSocket，token 来自接口 config。
///
/// 协议：连接 `args.websocketUrl`（URL 不带 token）→ 首帧
/// `{"connect":{"token":...}}` → 订阅 `newChatMessage@<模型id>` → 服务器回
/// `subscribed`。服务端会发 `{}` 保活与 `{"ping":...}`，客户端分别回 `{}` 与
/// `{"pong":...}`；推送是 `push.pub.data.message`。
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
        final (name,uid)=Stripchat._split(id.value);
        final data=await site._cam(name,uid);
        if (data==null) throw const Failure(Problem.unavailable,'未找到该主播');
        if (!data.live) throw const Failure(Problem.offline,'主播已下播');
        if (expected!=null && expected.anchor.isNotEmpty && expected.anchor!='${data.id}') {
          throw const Failure(Problem.offline,'直播场次已变化，请刷新房间');
        }
        model=data.id;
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
