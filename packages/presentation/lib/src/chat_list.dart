part of '../astra_presentation.dart';

/// Owned by the playing room, since resizing, opening a highlight tab or
/// going fullscreen can temporarily unmount the transcript.
final class _ChatReadingPosition {
  ChatScrollback? held;
  double pixels=0;
  ChatScrollback? forSession(ChatSession session) {
    final view=held;
    if (view!=null && !view.belongsTo(session)) clear();
    return held;
  }
  void clear() {
    held?.release();
    held=null;
    pixels=0;
  }
}

String _latestLabel(BuildContext context,int unseen)=>unseen>0
    ? ClientWords.of(context,'{count} 条新消息',args:{'count':unseen})
    : ClientWords.of(context,'回到最新');

/// Only rebuild the visible transcript. The session can keep receiving
/// while hidden (audio playback, another route, or a minimized window).
class _ChatSurface extends StatefulWidget {
  const _ChatSurface({super.key,required this.revision,required this.builder});
  final ValueNotifier<int> revision;
  final WidgetBuilder builder;
  @override State<_ChatSurface> createState()=>_ChatSurfaceState();
}

class _ChatSurfaceState extends State<_ChatSurface> with WidgetsBindingObserver {
  bool _onstage=false;
  ValueNotifier<int>? _listening;

  // A busy room can report an arrival every frame. The first one paints at
  // once; the rest fold into one rebuild per [_interval] so the transcript
  // does not own the whole frame budget while the flying layer animates.
  static const _interval=Duration(milliseconds:48);
  final _clock=Stopwatch()..start();
  Duration _painted=Duration.zero;
  Timer? _pending;
  void _changed() {
    if (!mounted) return;
    final now=_clock.elapsed;
    final since=now-_painted;
    if (since>=_interval) {
      _painted=now;
      setState((){});
      return;
    }
    _pending ??= Timer(_interval-since,() {
      _pending=null;
      if (!mounted) return;
      _painted=_clock.elapsed;
      setState((){});
    });
  }
  void _sync() {
    final state=WidgetsBinding.instance.lifecycleState;
    final active=_onstage && state!=AppLifecycleState.hidden &&
        state!=AppLifecycleState.paused && state!=AppLifecycleState.detached;
    final next=active?widget.revision:null;
    if (identical(next,_listening)) return;
    _listening?.removeListener(_changed);
    _listening=next;
    next?.addListener(_changed);
  }
  @override void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }
  @override void didChangeDependencies() {
    super.didChangeDependencies();
    _onstage=TickerMode.valuesOf(context).enabled;
    _sync();
  }
  @override void didUpdateWidget(_ChatSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }
  @override void didChangeAppLifecycleState(AppLifecycleState state) {
    final wasVisible=_listening!=null;
    _sync();
    if (!wasVisible && _listening!=null) _changed();
  }
  @override void dispose() {
    _pending?.cancel();
    _pending=null;
    WidgetsBinding.instance.removeObserver(this);
    _listening?.removeListener(_changed);
    super.dispose();
  }
  @override Widget build(BuildContext context)=>widget.builder(context);
}

/// Keep the scrolling surface isolated from the video, controls and IME.
/// Only a live transcript follows new messages. Timed video comments and
/// highlighted messages retain their own seeking/expiry behaviour.
class _ChatLines extends StatefulWidget {
  const _ChatLines({super.key,required this.position,required this.session,
    required this.lines,required this.refresh,required this.visible,required this.row,
    this.rowEpoch,this.onViewport});
  final void Function(ChatSession, List<ChatEvent>)? onViewport;
  final _ChatReadingPosition? position;
  final ChatSession session;
  final List<ChatEvent> lines;
  final VoidCallback refresh;
  final bool Function(ChatEvent) visible;
  final Widget Function(ChatEvent) row;
  /// Everything a row's widget tree depends on besides the event itself
  /// (theme, text scale, viewport, appearance and gift preferences). Rows are
  /// reused while this stays identical, so an arrival only builds its own row.
  final Object? rowEpoch;
  @override State<_ChatLines> createState()=>_ChatLinesState();
}

class _ChatLinesState extends State<_ChatLines> with WidgetsBindingObserver {
  late final ScrollController _scroll;
  static const _bottom=24.0;
  bool _queued=false;
  ChatScrollback? get _held=>widget.position?.forSession(widget.session);
  final _rows = <_ViewportChatRowState>{};
  List<ChatEvent> _reported = const [];
  bool _measuring = false;
  bool _onstage = false;

  // A live transcript grows at the head of this reverse list. Without row
  // identity every arrival re-slots all visible rows, so the whole screen is
  // rebuilt while the flying overlay is animating. Keep one identity table
  // per source list and let the sliver reuse the elements it already has.
  List<ChatEvent>? _indexed;
  int _indexedCount = 0;
  final _positionOf = <Object, int>{};
  final _repeated = <Object>{};

  /// A held scrollback never inserts, so only the live transcript pays for
  /// the identity table. It is rebuilt only when the source list is replaced.
  void _index(List<ChatEvent>? rows) {
    if (identical(rows, _indexed)) return;
    final previous = _indexed;
    final before = _indexedCount;
    _indexed = rows;
    _indexedCount = rows?.length ?? 0;
    if (rows == null) {
      _positionOf.clear();
      _repeated.clear();
      return;
    }
    // A transcript that only appended keeps every earlier position, so the
    // common arrival costs one lookup instead of a full rebuild of the table.
    // Anything else (a replacement, an eviction, a filter change) re-reads
    // the whole list; a stale position would hand the sliver the wrong row.
    if (previous != null && before > 0 && rows.length > before &&
        identical(rows[0], previous[0]) &&
        identical(rows[before - 1], previous[before - 1])) {
      for (var i = before; i < rows.length; i++) {
        _remember(rows[i], i);
      }
      return;
    }
    _positionOf.clear();
    _repeated.clear();
    for (var i = 0; i < rows.length; i++) {
      _remember(rows[i], i);
    }
  }

  void _remember(ChatEvent item, int at) {
    if (_positionOf.containsKey(item)) {
      _repeated.add(item);
    } else {
      _positionOf[item] = at;
    }
  }

  int? _childIndexOf(Key key) {
    final item = key is ObjectKey ? key.value : null;
    if (item is! ChatEvent) return null;
    final at = _positionOf[item];
    return at == null ? null : _indexedCount - 1 - at;
  }

  /// A row keeps its own element while new messages arrive above it, and it
  /// paints on its own layer so a scrolling or arriving transcript never
  /// repaints the rows that did not change. The key stays outside the
  /// boundary so a row that moves keeps its layer instead of handing it to
  /// whichever row lands on that slot. Events repeated in one transcript fall
  /// back to positional slots so keys never collide.
  Widget _rowOf(Object? item, Widget Function() build) {
    if (!identical(_rowEpoch, widget.rowEpoch)) {
      _rowEpoch = widget.rowEpoch;
      _rowWidgets.clear();
    }
    if (item is ChatEvent) {
      final hit = _rowWidgets[item];
      if (hit != null) return hit;
    }
    final isolated = RepaintBoundary(child: build());
    final row = item is ChatEvent && _positionOf.containsKey(item) &&
            !_repeated.contains(item)
        ? KeyedSubtree(key: ObjectKey(item), child: isolated)
        : isolated;
    if (item is ChatEvent) {
      // One transcript never holds more than a few hundred rows; clearing is
      // cheaper than evicting one by one when the capacity is exceeded.
      if (_rowWidgets.length >= 600) _rowWidgets.clear();
      _rowWidgets[item] = row;
    }
    return row;
  }

  Object? _rowEpoch;
  final _rowWidgets = <ChatEvent, Widget>{};

  void _report(List<ChatEvent> rows) {
    if (listEquals(rows, _reported)) return;
    _reported = rows;
    widget.onViewport?.call(widget.session, rows);
  }

  void _measureViewport() {
    if (_measuring || widget.onViewport == null) return;
    _measuring = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _measuring = false;
      if (!mounted || widget.onViewport == null) return;
      final clip = context.findRenderObject();
      if (!_onstage || !_foreground || clip is! RenderBox || !clip.attached ||
          !clip.hasSize || clip.size.isEmpty) {
        _report(const []);
        return;
      }
      // The reverse list can cache rows above and below a frozen scrollback.
      // Mounted children alone are not evidence of visibility.
      final visible = <ChatEvent>[];
      for (final row in _rows) {
        final box = row.context.findRenderObject();
        if (box is! RenderBox || !box.attached || !box.hasSize || box.size.isEmpty) continue;
        final top = box.localToGlobal(Offset.zero, ancestor: clip).dy;
        if (top < clip.size.height && top + box.size.height > 0) {
          visible.add(row.widget.event);
        }
      }
      _report(visible);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void didUpdateWidget(_ChatLines oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.onViewport == null && _reported.isNotEmpty) {
      _reported = const [];
      oldWidget.onViewport?.call(oldWidget.session, const []);
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final offset=_held==null?0.0:widget.position!.pixels;
    _scroll=ScrollController(initialScrollOffset:offset,keepScrollOffset:false)
      ..addListener(_moved);
  }

  bool get _foreground {
    final state = WidgetsBinding.instance.lifecycleState;
    return state != AppLifecycleState.hidden && state != AppLifecycleState.paused &&
        state != AppLifecycleState.detached;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_foreground) {
      _measureViewport();
    } else {
      _report(const []);
    }
  }

  void _refreshAfterLayout() {
    if (_queued) return;
    _queued=true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _queued=false;
      if (mounted) widget.refresh();
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _hold() {
    final position=widget.position;
    if (position==null || _held!=null || widget.lines.isEmpty) return;
    position.held=widget.session.holdList(widget.lines);
    _refreshAfterLayout();
  }

  void _moved() {
    _measureViewport();
    if (!_scroll.hasClients || widget.position==null) return;
    final offset=math.max(0.0,_scroll.offset);
    if (offset>_bottom) _hold();
    if (_held!=null) widget.position!.pixels=offset;
  }

  bool _scrolling(ScrollNotification n) {
    if (widget.position==null || n.depth!=0) return false;
    if (n is ScrollStartNotification && n.dragDetails!=null) _hold();
    if (n is ScrollEndNotification && n.metrics.pixels<=_bottom && _held!=null) {
      widget.position!.clear();
      _refreshAfterLayout();
    }
    return false;
  }

  void _follow() {
    if (_held==null) return;
    if (_scroll.hasClients) _scroll.jumpTo(0);
    widget.position!.clear();
    widget.refresh();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _report(const []);
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.onViewport != null) {
      _onstage = TickerMode.valuesOf(context).enabled && ModalRoute.isCurrentOf(context) != false;
      _measureViewport();
    }
    final held=_held;
    final lines=widget.lines;
    final count=held?.length??lines.length;
    _index(held==null?lines:null);
    final list=NotificationListener<ScrollNotification>(onNotification:_scrolling,
      child:CustomScrollView(reverse:true,controller:_scroll,primary:false,
        scrollCacheExtent:held==null?const ScrollCacheExtent.pixels(0):null,
        slivers:[SliverPadding(
          padding:const EdgeInsets.symmetric(vertical:7,horizontal:12),
          sliver:SliverList(delegate:SliverChildBuilderDelegate(
            (ctx,index) {
              final i=count-index-1;
              final item=held==null?lines[i]:held[i];
              if (item==null || held!=null && !widget.visible(item)) {
                return _rowOf(item,()=>Padding(padding:const EdgeInsets.symmetric(vertical:4),
                  child:AstraText('消息已移除',style:TextStyle(color:Theme.of(ctx).colorScheme.onSurfaceVariant))));
              }
              return _rowOf(item,() {
                final child = widget.row(item);
                if (widget.onViewport == null || item.kind != ChatKind.text ||
                    item.interfaceNotice || item.replayed) return child;
                return _ViewportChatRow(owner: this, event: item, child: child);
              });
            },
            childCount:count,
            findChildIndexCallback:_indexed==null?null:_childIndexOf,
            // This list isolates rows itself, inside the keyed slot.
            addRepaintBoundaries:false,
            addAutomaticKeepAlives:false,
          )),
        )]));
    return RepaintBoundary(child:Stack(fit:StackFit.expand,children:[
      NotificationListener<ScrollMetricsNotification>(
        onNotification: (_) {
          _measureViewport();
          return false;
        },
        child: NotificationListener<SizeChangedLayoutNotification>(
          onNotification: (_) {
            _measureViewport();
            return false;
          },
          child: list,
        ),
      ),
      if (held!=null) PositionedDirectional(bottom:6,start:12,end:12,
        child:Center(child:Tooltip(message:ClientWords.of(context,'回到最新'),
          child:FilledButton.tonalIcon(onPressed:_follow,
            style:FilledButton.styleFrom(visualDensity:VisualDensity.compact,
                shape:const StadiumBorder(),elevation:2),
            icon:const Icon(Icons.arrow_downward_rounded,size:17),
            label:Text(_latestLabel(context,held.unseen),maxLines:1,overflow:TextOverflow.ellipsis)))))
    ]));
  }
}

/// Track only materialized, eligible rows without allocating a global key for
/// every message in history. The owner is the enclosing list for this lifetime.
class _ViewportChatRow extends StatefulWidget {
  const _ViewportChatRow({required this.owner, required this.event, required this.child});
  final _ChatLinesState owner;
  final ChatEvent event;
  final Widget child;

  @override
  State<_ViewportChatRow> createState() => _ViewportChatRowState();
}

class _ViewportChatRowState extends State<_ViewportChatRow> {
  @override
  void initState() {
    super.initState();
    widget.owner._rows.add(this);
    widget.owner._measureViewport();
  }

  @override
  void dispose() {
    widget.owner._rows.remove(this);
    widget.owner._measureViewport();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SizeChangedLayoutNotifier(child: widget.child);
}

/// Reuses one band's widget while [cacheKey] holds. The builder is skipped on
/// an identical key, so a new message rebuilds the transcript and leaves the
/// tool row and the composer untouched.
class _PanelSlot extends StatefulWidget {
  const _PanelSlot({required this.cacheKey, required this.builder});
  final Object? cacheKey;
  final WidgetBuilder builder;
  @override State<_PanelSlot> createState()=>_PanelSlotState();
}

class _PanelSlotState extends State<_PanelSlot> {
  Widget? _built;
  Object? _key;
  @override
  Widget build(BuildContext context) {
    if (_built != null && _key == widget.cacheKey) return _built!;
    _key = widget.cacheKey;
    return _built = widget.builder(context);
  }
}
