import 'dart:math';

/// Per-viewer flow control for independently encoded JPEG/PNG frames.
class DesktopStreamFlow {
  final _outstanding = <int, int>{};
  int _pressure = 0;
  int _slow = 0;
  int _fast = 0;
  int? _bestDelay;
  int _samples = 0;
  int? _recentBest;
  int? _motionDigest;
  int? _lastMotionMs;
  int? _lastSentMs;
  bool _unchanged = false;
  bool _sharpened = false;

  bool get full => _outstanding.length >= 2;

  void sent(int seq, int nowMs) => _outstanding[seq] = nowMs;

  // Only the corresponding frame releases a slot. WAN lease heartbeats use -1.
  bool acknowledge(int seq, int nowMs) {
    final start = _outstanding.remove(seq);
    if (start == null) return false;
    final delay = max(0, nowMs - start);
    // Age out the minimum when a session changes network paths.
    _recentBest = min(_recentBest ?? delay, delay);
    if (++_samples == 24) {
      _bestDelay = _recentBest;
      _samples = 0;
      _recentBest = null;
    }
    final baseline = _bestDelay = min(_bestDelay ?? delay, delay);
    if (delay > baseline + 100 || delay > 240) {
      _fast = 0;
      if (++_slow >= 3) _backOff();
    } else {
      _slow = 0;
      if (delay <= baseline + 45 && delay < 180) {
        if (++_fast >= 12) {
          _pressure = max(0, _pressure - 1);
          _fast = 0;
        }
      } else {
        _fast = 0;
      }
    }
    return true;
  }

  bool expire(int nowMs) {
    final timeout = ((_bestDelay ?? 100) * 3).clamp(300, 1500);
    final count = _outstanding.length;
    _outstanding.removeWhere((_, start) => nowMs - start >= timeout);
    if (count == _outstanding.length) return false;
    _backOff();
    return true;
  }

  void _backOff() {
    _pressure = min(4, _pressure + 1);
    _slow = _fast = 0;
  }

  int quality(int requested) =>
      min(requested, max(45, requested - 7 * _pressure));

  int intervalMs(int fps, int nowMs) {
    // Reduce JPEG bytes first, then reduce capture rate on persistent overload.
    final interval = (1000 ~/ fps) * max<int>(1, _pressure);
    final idle = _lastMotionMs != null && nowMs - _lastMotionMs! >= 650;
    return idle ? max(100, interval) : interval;
  }

  void interaction(int nowMs) {
    _lastMotionMs = nowMs;
    _unchanged = false;
  }

  bool shouldSharpen(int nowMs) =>
      _unchanged &&
      nowMs - _lastMotionMs! >= 160 &&
      (!_sharpened || nowMs - _lastSentMs! >= 2500);

  bool shouldSend({
    required int digest,
    required int nowMs,
    required bool sharpen,
    required bool force,
  }) {
    // A high-quality capture has different compressed bytes even when every
    // pixel is unchanged. Keep the motion-quality digest as the baseline.
    if (sharpen) {
      _sharpened = true;
    } else if (_motionDigest != digest || force) {
      _motionDigest = digest;
      _sharpened = false;
      interaction(nowMs);
    } else {
      _unchanged = true;
      // Refresh occasionally in case an independent UDP frame was lost.
      if (nowMs - _lastSentMs! < 2500) return false;
      _sharpened = false;
    }
    _lastSentMs = nowMs;
    return true;
  }
}

/// LGF1 has a wrapping 16-bit sequence number. A packet from a slower path
/// can arrive after its successor when switching between UDP and relay.
class DesktopFrameOrder {
  int? _last;
  int? _receivedMs;

  bool accept(int seq, int nowMs) {
    final last = _last;
    if (last != null && nowMs - _receivedMs! < 5000) {
      final step = (seq - last) & 0xffff;
      if (step == 0 || step >= 0x8000) return false;
    }
    _last = seq;
    _receivedMs = nowMs;
    return true;
  }
}
