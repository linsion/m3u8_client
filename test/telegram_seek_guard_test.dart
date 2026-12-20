import 'package:flutter_test/flutter_test.dart';
import 'package:m3u8_client/ui/screens/telegram_screen.dart';

void main() {
  group('TelegramSeekGuard', () {
    test('ignores stale pre-seek positions and transient zero after forward seek', () {
      final guard = TelegramSeekGuard();
      final t0 = DateTime(2026, 12, 20, 10, 0, 0);

      guard.begin(
        origin: const Duration(seconds: 12),
        target: const Duration(seconds: 90),
        now: t0,
      );

      expect(
        guard.shouldIgnorePosition(
          Duration.zero,
          now: t0.add(const Duration(milliseconds: 200)),
        ),
        isTrue,
      );
      expect(
        guard.shouldIgnorePosition(
          const Duration(seconds: 12, milliseconds: 400),
          now: t0.add(const Duration(milliseconds: 500)),
        ),
        isTrue,
      );
      expect(
        guard.shouldIgnorePosition(
          const Duration(seconds: 13),
          now: t0.add(const Duration(milliseconds: 1800)),
        ),
        isTrue,
      );
      // Once player lands near target, guard releases immediately.
      expect(
        guard.shouldIgnorePosition(
          const Duration(seconds: 89),
          now: t0.add(const Duration(milliseconds: 1900)),
        ),
        isFalse,
      );
      expect(guard.activeTarget, isNull);
    });

    test('ignores stale positions on short forward seek until near target', () {
      final guard = TelegramSeekGuard();
      final t0 = DateTime(2026, 12, 20, 10, 0, 0);

      guard.begin(
        origin: const Duration(seconds: 10),
        target: const Duration(seconds: 15),
        now: t0,
      );

      expect(
        guard.shouldIgnorePosition(
          const Duration(seconds: 10, milliseconds: 500),
          now: t0.add(const Duration(milliseconds: 1500)),
        ),
        isTrue,
      );
      expect(
        guard.shouldIgnorePosition(
          const Duration(seconds: 14),
          now: t0.add(const Duration(milliseconds: 1600)),
        ),
        isFalse,
      );
      expect(guard.activeTarget, isNull);
    });

    test('ignores stale positions after backward seek and seeking to start', () {
      final guard = TelegramSeekGuard();
      final t0 = DateTime(2026, 12, 20, 10, 0, 0);

      guard.begin(
        origin: const Duration(seconds: 60),
        target: Duration.zero,
        now: t0,
      );

      expect(
        guard.shouldIgnorePosition(
          const Duration(seconds: 59, milliseconds: 500),
          now: t0.add(const Duration(milliseconds: 400)),
        ),
        isTrue,
      );
      expect(
        guard.shouldIgnorePosition(
          Duration.zero,
          now: t0.add(const Duration(milliseconds: 500)),
        ),
        isFalse,
      );
      expect(guard.activeTarget, isNull);
    });

    test('accepts keyframe-snapped position after grace window when clearly moved toward target', () {
      final guard = TelegramSeekGuard();
      final t0 = DateTime(2026, 12, 20, 10, 0, 0);

      guard.begin(
        origin: const Duration(seconds: 10),
        target: const Duration(seconds: 120),
        now: t0,
      );

      // Too early: keep showing exact user target instead of flickering.
      expect(
        guard.shouldIgnorePosition(
          const Duration(seconds: 114),
          now: t0.add(const Duration(milliseconds: 300)),
        ),
        isTrue,
      );
      // After grace window, keyframe snap close to target is accepted smoothly.
      expect(
        guard.shouldIgnorePosition(
          const Duration(seconds: 114),
          now: t0.add(const Duration(milliseconds: 1400)),
        ),
        isFalse,
      );
      expect(guard.activeTarget, isNull);
    });

    test('keeps original origin across rapid consecutive seeks and times out safely', () {
      final guard = TelegramSeekGuard();
      final t0 = DateTime(2026, 12, 20, 10, 0, 0);

      guard.begin(
        origin: const Duration(seconds: 20),
        target: const Duration(seconds: 25),
        now: t0,
      );
      guard.begin(
        origin: const Duration(seconds: 25),
        target: const Duration(seconds: 30),
        now: t0.add(const Duration(milliseconds: 200)),
      );

      // Stale tick near the real pre-seek origin (20s) is still ignored.
      expect(
        guard.shouldIgnorePosition(
          const Duration(seconds: 20, milliseconds: 500),
          now: t0.add(const Duration(milliseconds: 1600)),
        ),
        isTrue,
      );
      expect(guard.activeTarget, const Duration(seconds: 30));

      // Timeout always releases guard so scrubber never gets permanently stuck.
      expect(
        guard.shouldIgnorePosition(
          const Duration(seconds: 21),
          now: t0.add(const Duration(seconds: 7)),
        ),
        isFalse,
      );
      expect(guard.activeTarget, isNull);
    });

    test('rejects late old ticks after a landing in either direction', () {
      final t = DateTime(2026);
      for (final seconds in [10, 100]) {
        final guard = TelegramSeekGuard();
        final origin = Duration(seconds: 110 - seconds);
        final target = Duration(seconds: seconds);
        guard.begin(origin: origin, target: target, now: t);
        bool ignored(Duration value, int ms) => guard.shouldIgnorePosition(
          value,
          now: t.add(Duration(milliseconds: ms)),
        );

        expect(ignored(target, 100), isFalse);
        expect(guard.activeTarget, isNull);
        expect(ignored(origin, 200), isTrue);
        expect(ignored(Duration.zero, 250), isTrue);
        expect(ignored(target + const Duration(seconds: 1), 500), isFalse);
        expect(ignored(origin, 700), isTrue);
        expect(ignored(origin, 3000), isFalse);
      }
    });

    test('short drags and superseded seeks do not accept a stale origin', () {
      final guard = TelegramSeekGuard();
      final t = DateTime(2026);
      const start = Duration(seconds: 10);
      const target = Duration(milliseconds: 10750);
      guard.begin(origin: start, target: target, now: t);
      expect(guard.shouldIgnorePosition(start, now: t), isTrue);
      guard.begin(origin: target, target: const Duration(seconds: 80), now: t);
      guard.begin(
        origin: const Duration(seconds: 80),
        target: const Duration(seconds: 100),
        now: t,
      );
      final later = t.add(const Duration(seconds: 2));
      expect(guard.shouldIgnorePosition(const Duration(seconds: 80), now: later), isTrue);
      expect(guard.shouldIgnorePosition(const Duration(seconds: 100), now: later), isFalse);
    });

    test('slow buffering extends the hold but has a hard timeout', () {
      final guard = TelegramSeekGuard();
      final t = DateTime(2026);
      guard.begin(origin: Duration.zero, target: const Duration(seconds: 90), now: t);
      bool ignored(int seconds) => guard.shouldIgnorePosition(
        Duration.zero,
        now: t.add(Duration(seconds: seconds)),
        buffering: true,
      );
      expect(ignored(9), isTrue);
      expect(ignored(26), isFalse);
    });

    test('a drag during open supersedes the resume position, including zero', () {
      final guard = TelegramSeekGuard()..opening();
      const saved = Duration(seconds: 20);
      guard.begin(origin: saved, target: const Duration(seconds: 80));
      guard.begin(origin: const Duration(seconds: 80), target: Duration.zero);
      expect(guard.shouldIgnorePosition(Duration.zero), isTrue);
      expect(guard.opened(resumeFrom: saved), Duration.zero);
      expect(guard.shouldIgnorePosition(saved), isTrue);
      expect(guard.shouldIgnorePosition(Duration.zero), isFalse);
      guard.opening();
      expect(guard.opened(resumeFrom: saved), isNull);
      expect(guard.shouldIgnorePosition(Duration.zero), isTrue);
      expect(guard.shouldIgnorePosition(saved), isFalse);
    });

    test('late buffered resets cannot undo a confirmed seek', () {
      final t = DateTime(2026);
      const target = Duration(seconds: 90);
      final guard = TelegramSeekGuard();
      guard.begin(origin: Duration.zero, target: target, now: t);
      expect(guard.shouldIgnorePosition(target, now: t), isFalse);
      expect(
        guard.shouldIgnorePosition(
          Duration.zero,
          now: t.add(const Duration(seconds: 4)),
          buffering: true,
        ),
        isTrue,
      );
      expect(
        guard.shouldIgnorePosition(
          target + const Duration(milliseconds: 100),
          now: t.add(const Duration(seconds: 5)),
        ),
        isFalse,
      );
    });

    test('clamps seek target away from exact EOF and reports resume seconds for premature EOF', () {
      expect(
        TelegramSeekGuard.clampTarget(
          const Duration(seconds: 120),
          const Duration(seconds: 120),
        ),
        const Duration(seconds: 119),
      );
      expect(
        TelegramSeekGuard.clampTarget(
          const Duration(seconds: -5),
          const Duration(seconds: 120),
        ),
        Duration.zero,
      );

      final guard = TelegramSeekGuard();
      final t0 = DateTime(2026, 12, 20, 10, 0, 0);
      guard.begin(
        origin: const Duration(seconds: 10),
        target: const Duration(seconds: 85),
        now: t0,
      );
      expect(
        guard.effectiveResumeSeconds(
          10,
          now: t0.add(const Duration(seconds: 2)),
        ),
        85,
      );
      expect(
        guard.effectiveResumeSeconds(
          10,
          now: t0.add(const Duration(seconds: 11)),
        ),
        10,
      );
    });
  });
}
