import 'dart:math';

/// Filters asynchronous mpv position events while HTTP ranges change.
class TelegramSeekGuard {
  static const holdTimeout = Duration(seconds: 6);
  static const _bufferTimeout = Duration(seconds: 25);
  static const _settleWindow = Duration(milliseconds: 2500);
  static const _keyframeGrace = Duration(milliseconds: 1200);

  Duration? _origin;
  Duration? _target;
  Duration? _superseded;
  DateTime? _startedAt;
  Duration? _lastPosition;
  DateTime? _landedAt;
  DateTime? _lastTickAt;
  bool _opening = false;

  Duration? get activeTarget => _target;

  static Duration clampTarget(Duration target, Duration maxDuration) {
    if (target < Duration.zero) return Duration.zero;
    if (maxDuration <= Duration.zero) return target;
    final end =
        maxDuration > const Duration(seconds: 2)
            ? maxDuration - const Duration(seconds: 1)
            : maxDuration;
    return target > end ? end : target;
  }

  /// During open, remember only the most recent drag. Sending a seek to the
  /// previous demuxer would lose it when the new media starts at zero.
  void opening() {
    clear();
    _opening = true;
  }

  Duration? opened({Duration resumeFrom = Duration.zero}) {
    _opening = false;
    final queued = _target;
    if (queued != null || resumeFrom > Duration.zero) {
      final target = queued ?? resumeFrom;
      clear();
      begin(
        origin: queued == null ? Duration.zero : resumeFrom,
        target: target,
      );
    }
    return queued;
  }

  bool get isOpening => _opening;

  void begin({
    required Duration origin,
    required Duration target,
    DateTime? now,
  }) {
    _origin ??= origin;
    _superseded = _target;
    _target = target;
    _startedAt = now ?? DateTime.now();
    _landedAt = null;
  }

  void clear() {
    _origin = _target = _superseded = _lastPosition = null;
    _startedAt = _landedAt = _lastTickAt = null;
    _opening = false;
  }

  bool shouldIgnorePosition(
    Duration incoming, {
    DateTime? now,
    bool buffering = false,
  }) {
    if (_opening) return true;
    final time = now ?? DateTime.now();
    final target = _target;
    final landed = _landedAt;
    if (landed != null) {
      // A target tick may precede old buffered ticks, even after a reverse
      // seek. Follow plausible playback (including 3x fast-forward) only.
      final window = buffering ? _bufferTimeout : _settleWindow;
      if (time.difference(landed) >= window) {
        clear();
        return false;
      }
      final step = incoming - _lastPosition!;
      if ((buffering && step.abs() > const Duration(milliseconds: 500)) ||
          step < const Duration(milliseconds: -200) ||
          step >
              time.difference(_lastTickAt!) * 3 +
                  const Duration(milliseconds: 500)) {
        return true;
      }
    } else if (target != null) {
      final elapsed = time.difference(_startedAt!);
      if (elapsed >= (buffering ? _bufferTimeout : holdTimeout)) {
        clear();
        return false;
      }
      if (incoming <= Duration.zero && target > Duration.zero) return true;
      final distance = (incoming - target).abs();
      var movement = (target - _origin!).abs();
      if (_superseded != null && _superseded != target) {
        final previous = (target - _superseded!).abs();
        if (previous < movement) movement = previous;
      }
      // A fixed tolerance would accept the old position on short drags.
      final tolerance = Duration(
        milliseconds:
            movement == Duration.zero
                ? 500
                : (movement.inMilliseconds ~/ 3).clamp(100, 1500),
      );
      if (distance > tolerance) {
        // Some containers land on a nearby keyframe. Never accept a distant
        // intermediate seek just because it crossed the midpoint.
        final snap = Duration(
          milliseconds: min(6000, movement.inMilliseconds ~/ 3),
        );
        if (buffering || elapsed < _keyframeGrace || distance > snap) {
          return true;
        }
      }
      clear();
      _landedAt = time;
    } else {
      return false;
    }
    _lastPosition = incoming;
    _lastTickAt = time;
    return false;
  }

  int effectiveResumeSeconds(int fallbackSeconds, {DateTime? now}) {
    if (_target != null &&
        (now ?? DateTime.now()).difference(_startedAt!) <
            const Duration(seconds: 10)) {
      return _target!.inSeconds;
    }
    return fallbackSeconds;
  }
}
