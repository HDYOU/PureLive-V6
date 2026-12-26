part of 'astra_adapters.dart';

mixin _SystemJournal implements LocalDiagnostics {
  Database get _db;
  Object? preference(String key);
  void setPreference(String key,Object? value);
  void _write(void Function() op);
  final _opened=DateTime.now().millisecondsSinceEpoch;

  static const _windowKey='localDiagnosticWindow';
  bool _exitRequested=false;

  void _resetDiagnosticWindow(bool enabled) {
    if (!Platform.isAndroid) return;
    if (enabled) {
      setPreference(_windowKey,DateTime.now().millisecondsSinceEpoch);
    } else {
      _db.execute('DELETE FROM preferences WHERE name=?',[_windowKey]);
    }
  }

  /// Consume at most the preceding session. No retrospective lookup for a
  /// fresh opt-in, after a log clear, or when the local clock moves backwards.
  Future<void> previousAndroidExit(Future<Json?> Function(int since) query) async {
    if (_exitRequested || !Platform.isAndroid) return;
    _exitRequested=true;
    try {
      if(preference('enableLocalLog')!=true) return;
      int? since;
      _write(() {
        if (preference('enableLocalLog')!=true) return;
        final prior=preference(_windowKey);
        if (prior is int && prior>0 && prior<_opened) since=prior;
        setPreference(_windowKey,_opened);
      });
      final start=since;
      if(start==null) return;
      final record=await query(start).timeout(const Duration(seconds:3));
      final stamp=record?['at'];
      if(stamp is! int || stamp<start || stamp>=_opened ||
          stamp<DateTime.now().subtract(const Duration(days:7)).millisecondsSinceEpoch) return;
      final event=switch(record?['kind']) {
        'anr'=>SystemEvent.androidAnr,
        'crash'=>SystemEvent.androidCrash,
        'nativeCrash'=>SystemEvent.androidNativeCrash,
        'lowMemory'=>SystemEvent.androidLowMemory,
        _=>null,
      };
      if(event==null) return;
      _write(() {
        final minimum=ReportLevel.read(preference('logLevel'));
        if(preference('enableLocalLog')!=true || preference(_windowKey)!=_opened ||
            event.level.index<minimum.index) return;
        _insertLog(stamp,event.name,null);
      });
    } catch (_) {
      // System history is optional. Never delay or retry client startup for it.
    }
  }

  static const _reportMark='|v1|';
  static const _detailMark='|d|';

  void _insertLog(int stamp,String key,int? code) {
    _db.execute('INSERT INTO runtime_log(at,event,status) VALUES(?,?,?)',[stamp,key,code]);
    _db.execute('DELETE FROM runtime_log WHERE at<? OR rowid <= '
        '(SELECT rowid FROM runtime_log ORDER BY rowid DESC LIMIT 1 OFFSET 500)',
        [DateTime.now().subtract(const Duration(days:7)).millisecondsSinceEpoch]);
  }

  /// A chat note is a few fixed tokens (`chatno=703 port=8000`). Anything
  /// outside that alphabet, or longer, is dropped rather than stored. `=` and
  /// `&` are part of the alphabet: the note is written as `key=value` pairs,
  /// and rejecting them silently dropped every chat self-check line.
  static String? _detail(String? raw) {
    if (raw==null) return null;
    final text=raw.trim();
    if (text.isEmpty || text.length>120) return null;
    return RegExp(r'^[A-Za-z0-9 ._:=/&-]+$').hasMatch(text)?text:null;
  }

  void report(SystemEvent event,{int? status,PlaybackReport? playback,String? detail}) {
    try {
      if (preference('enableLocalLog')!=true ||
          event.level.index<ReportLevel.read(preference('logLevel')).index) return;
      final now=DateTime.now().millisecondsSinceEpoch;
      // Playback failures carry codes far above the HTTP space (4001 and up),
      // and dropping them left the warning row with no number to chase.
      final code=status!=null && status>=100 && status<=9999?status:null;
      // Every event that carries a report keeps it, not only the terminal one:
      // a decoder warning is exactly where the detail is needed. A chat note
      // rides after it as `name|v1|<report>|d|<note>`, or alone as
      // `name|d|<note>` when there is no report.
      final note=_detail(detail);
      final tail=playback!=null?_reportMark+playback.encoded:'';
      final key=note==null?event.name+tail:event.name+tail+_detailMark+note;
      _write(()=>_insertLog(now,key,code));
    } catch (_) {
      // A busy disk must not turn logging into a playback error.
    }
  }

  @override
  List<SystemRow> entries({required bool session}) {
    final since=session?_opened:DateTime.now().subtract(const Duration(days:7)).millisecondsSinceEpoch;
    final list=<SystemRow>[];
    for (final row in _db.select(
        'SELECT at,event,status FROM runtime_log WHERE at>=? ORDER BY at DESC,rowid DESC LIMIT 500',[since])) {
      final raw=row['event'];
      if (raw is! String || raw.length>640) continue;
      // Every event may carry a report now, so split on the marker instead of
      // testing one hard-coded event name: rows written as `decoder|v1|...` were
      // read back as unknown events and dropped, which made the warning vanish.
      // A trailing `|d|<note>` from a chat self-check is cut off first.
      final noteAt=raw.indexOf(_detailMark);
      final head=noteAt<0?raw:raw.substring(0,noteAt);
      final mark=head.indexOf(_reportMark);
      final name=mark<0?head:head.substring(0,mark);
      final event=SystemEvent.values.where((e)=>e.name==name).firstOrNull;
      if (event==null) continue;
      final playback=mark<0?null:PlaybackReport.decode(head.substring(mark+_reportMark.length));
      final note=noteAt<0?null:_detail(raw.substring(noteAt+_detailMark.length));
      final status=row['status'];
      list.add((at:DateTime.fromMillisecondsSinceEpoch(row['at'] as int),event:event,
          status:status is int && status>=100 && status<=9999?status:null,playback:playback,detail:note));
    }
    return list;
  }

  @override
  void erase()=>_write(() {
    _db.execute('DELETE FROM runtime_log');
    _resetDiagnosticWindow(preference('enableLocalLog')==true);
  });

  @override
  void setEndpoint(RouteScope scope,ProxyEndpoint? value,{required bool enabled}) {
    if (enabled && value==null) throw const Failure(Problem.malformed,'请填写有效的代理地址和端口');
    final app=scope==RouteScope.app;
    _write((){
      if (value!=null) {
        setPreference(app?'appProxyHost':'proxyHost',value.host);
        setPreference(app?'appProxyPort':'proxyPort',value.port);
      }
      setPreference(app?'enableAppProxy':'enableProxy',enabled);
    });
    report(SystemEvent.proxy);
  }

  /// Use the declared schema, never dump arbitrary user-maintained values.
  @override
  Json preview() {
    final rows={for (final row in _db.select('SELECT name,data FROM preferences'))
        row['name'] as String:row['data'] as String};
    final safe=<String,Object?>{};
    for (final pair in preferenceRules.entries) {
      final rule=pair.value;
      if (rule.scope==PreferenceScope.internal || !rule.portable) continue;
      if (TranslationSyncIsolation.isBlockedKey(pair.key)) continue;
      final raw=rows[rule.client??pair.key]??rows[pair.key];
      if (raw==null) continue;
      try {
        final value=rule.read(jsonDecode(raw));
        if (value==null) continue;
        if (pair.key.startsWith('translation') &&
            TranslationSyncIsolation.isBlockedValue(value)) {
          continue;
        }
        safe[pair.key]=switch (value) {
          bool b=>b,
          num n=>n,
          String text when rule.choices?.contains(text)==true=>
            redactDiagnosticText(text),
          List items=>'共 '+items.length.toString()+' 项',
          Map items=>'共 '+items.length.toString()+' 项',
          _=>'已设置（内容已隐藏）',
        };
      } catch (_) { safe[pair.key]='无效值'; }
    }
    return safe;
  }

  /// Centralized diagnostic output redactor (P1-54): uses `replaceAllMapped` so
  /// header/key prefixes are preserved (never literal `$1`), strips explicit
  /// secrets, and redacts BEFORE applying optional [maxLength] truncation.
  String redactDiagnosticText(
    String text, {
    int? maxLength,
    Iterable<String> extraSecrets = const [],
  }) => _redactSensitiveDiagnostic(
    text,
    maxLength: maxLength,
    extraSecrets: extraSecrets,
  );
}

/// Shared centralized redactor for all adapter diagnostic & secret sinks (P1-54).
String _redactSensitiveDiagnostic(
  String input, {
  int? maxLength,
  Iterable<String> extraSecrets = const [],
}) {
  var result = input;
  // Redact explicit known secrets first before pattern masking or truncation.
  for (final secret in extraSecrets) {
    final clean = secret.trim();
    if (clean.length >= 4) {
      result = result.replaceAll(clean, '[REDACTED]');
    }
  }
  result = result.replaceAll(
    RegExp(r'sk-[A-Za-z0-9_-]{8,}'),
    'sk-••••[REDACTED]',
  );
  result = result.replaceAllMapped(
    RegExp(r'(Bearer\s+)[A-Za-z0-9._~+/-]+=*', caseSensitive: false),
    (m) => '${m.group(1)}[REDACTED]',
  );
  result = result.replaceAllMapped(
    RegExp(r'(https?://)([^/\s@:]+:[^/\s@]+@)', caseSensitive: false),
    (m) => '${m.group(1)}[REDACTED]@',
  );
  result = result.replaceAllMapped(
    RegExp(
      r'((?:authorization|x-api-key|api[_-]?key|token|secret|password|pair[_-]?code|tls[_-]?fingerprint)\s*[:=]\s*)[^\s,;"}]+',
      caseSensitive: false,
    ),
    (m) => '${m.group(1)}[REDACTED]',
  );
  if (maxLength != null && maxLength > 0 && result.length > maxLength) {
    return result.substring(0, maxLength);
  }
  return result;
}
