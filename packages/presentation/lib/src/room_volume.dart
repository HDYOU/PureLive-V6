part of '../astra_presentation.dart';

/// Transport speaker button. The wide desktop fader never exists on a phone,
/// so this sheet is the only place to reach level, silence and room gain.
extension _RoomVolumeSheet on _Playing {
  Future<void> _openVolumeSheet() async {
    final id = room.id;
    final visit = remoteGeneration;
    _hide?.cancel();
    await showModalBottomSheet<void>(
      context: context,
      useSafeArea: true,
      showDragHandle: true,
      builder: (sheet) => StatefulBuilder(
        builder: (ctx, redraw) {
          bool alive() => mounted && !leaving && !locked && id == room.id && visit == remoteGeneration;
          void paint(VoidCallback op) {
            if (!alive()) return;
            setState(op);
            redraw(() {});
          }
          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(ClientWords.of(ctx, '音量'), style: Theme.of(ctx).textTheme.titleLarge),
                const SizedBox(height: 6),
                Row(children: [
                  IconButton(
                    tooltip: ClientWords.of(ctx, muted ? '取消静音' : '静音'),
                    icon: Icon(muted ? AstraIcons.sound : AstraIcons.soundActive),
                    onPressed: () {
                      if (!alive()) return;
                      _toggleSilence();
                      redraw(() {});
                    },
                  ),
                  Expanded(
                    child: Slider(
                      value: _effectiveLevel,
                      max: 100,
                      onChangeEnd: (_) {
                        if (alive()) rememberVolume();
                      },
                      onChanged: (v) {
                        if (!alive()) return;
                        paint(() => _changeLevel(v));
                        queueVolume();
                        unawaited(applyVolume());
                      },
                    ),
                  ),
                  SizedBox(
                    width: 68,
                    child: TextButton(
                      onPressed: () async {
                        if (!alive()) return;
                        final level = await enterVolume(ctx);
                        if (level == null || !alive() || !ctx.mounted) return;
                        paint(() => _changeLevel(level.toDouble()));
                        rememberVolume();
                        await applyVolume();
                        if (ctx.mounted) redraw(() {});
                      },
                      child: Text(_effectiveLevel.round().toString() + '%'),
                    ),
                  ),
                ]),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.equalizer),
                  title: const AstraText('本房间音量增益'),
                  subtitle: const AstraText('整体响度不够时提升这一路输出'),
                  trailing: Text(_decibels(_trim)),
                  onTap: () async {
                    if (!alive()) return;
                    await _editTrim();
                    if (ctx.mounted) redraw(() {});
                  },
                ),
              ],
            ),
          );
        },
      ),
    );
    if (mounted && !leaving) _reveal();
  }
}
