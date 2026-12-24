part of '../astra_presentation.dart';

/// Flight danmaku on a platform layer while the video runs through SurfaceView.
///
/// The video keeps its own layer, so the Flutter surface only needs a frame when
/// the user interacts. Scrolling danmaku inside that surface forces a full-screen
/// RGBA submission on every frame and makes the compositor blend it over the
/// video. Drawing the same text below the Flutter surface keeps it still.
abstract final class FlightLayerHost {
  static const MethodChannel _channel = MethodChannel('astra/flights');
  static bool _supported = true;
  static bool _attached = false;
  static int _stamp = 0;
  static int _attemptAt = 0;
  static const int _retryMs = 1200;

  static bool get supported => _supported;
  static bool get attached => _attached;

  /// "ok" or the platform's reason, shown once so a failed attach does not
  /// need a logcat session.
  static String lastResult = '';

  /// One line for the player info panel: why the layer is on or off.
  static String status = '未尝试';

  /// A new room may find the same SurfaceView again after an earlier failure.
  static void reset() {
    _supported = true;
    _attemptAt = 0;
  }

  static Future<bool> attach({
    required double font,
    required double speed,
    required double opacity,
    required double area,
    required double border,
    required bool stroke,
    required int weight,
    required int rows,
    required int fps,
  }) async {
    if (!_supported) return false;
    final now = DateTime.now().millisecondsSinceEpoch;
    if (_attached) return true;
    if (now - _attemptAt < _retryMs) return false;
    _attemptAt = now;
    final stamp = ++_stamp;
    try {
      final result = await _channel.invokeMethod<String>('attach', <String, Object?>{
        'font': font, 'speed': speed, 'opacity': opacity, 'area': area,
        'border': border, 'stroke': stroke, 'weight': weight,
        'rows': rows, 'fps': fps,
      });
      lastResult = result ?? 'null';
      final ok = lastResult == 'ok' || lastResult.startsWith('ok-');
      status = !ok
          ? '未挂载：$lastResult'
          : (lastResult == 'ok' ? '已接管' : '已接管（${lastResult.substring(3)}）');
      if (stamp != _stamp) return _attached;
      // A missing SurfaceView is a temporary state; the caller keeps using the
      // Flutter canvas and asks again after the retry window.
      _attached = ok;
      return ok;
    } catch (_) {
      if (stamp == _stamp) {
        _attached = false;
        _supported = false;
      }
      return false;
    }
  }

  static Future<void> configure({
    required double font,
    required double speed,
    required double opacity,
    required double area,
    required double border,
    required bool stroke,
    required int weight,
    required int rows,
    required int fps,
  }) async {
    if (!_attached) return;
    final stamp = _stamp;
    try {
      await _channel.invokeMethod<void>('configure', <String, Object?>{
        'font': font, 'speed': speed, 'opacity': opacity, 'area': area,
        'border': border, 'stroke': stroke, 'weight': weight,
        'rows': rows, 'fps': fps,
      });
    } catch (_) {
      if (stamp == _stamp) _attached = false;
    }
  }

  static void feed(String text, int tint, {int delayMs = 0}) =>
      _fire('feed', <String, Object?>{
        'text': text,
        'color': tint & 0xffffff,
        'delay': delayMs,
      });

  static void clear() => _fire('clear');

  static void _fire(String method, [Map<String, Object?>? args]) {
    if (!_attached) return;
    final stamp = _stamp;
    unawaited(() async {
      try {
        await _channel.invokeMethod<void>(method, args);
      } catch (_) {
        if (stamp == _stamp) _attached = false;
      }
    }());
  }

  static Future<void> detach() async {
    if (!_attached) return;
    _attached = false;
    _stamp++;
    try {
      await _channel.invokeMethod<void>('detach');
    } catch (_) {
      // A detached engine already released the layer.
    }
  }
}
