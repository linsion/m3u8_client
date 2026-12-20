import 'package:flutter_test/flutter_test.dart';
import 'package:m3u8_client/services/desktop_stream_flow.dart';

void main() {
  test('only real ACKs release slots, including during sequence wrap', () {
    final flow = DesktopStreamFlow();
    flow.sent(65535, 0);
    flow.sent(0, 20);
    expect(flow.acknowledge(-1, 30), isFalse);
    expect(flow.acknowledge(1, 31), isFalse);
    expect(flow.full, isTrue);
    expect(flow.acknowledge(0, 40), isTrue);
    expect(flow.full, isFalse);
    flow.sent(1, 50);
    expect(flow.acknowledge(0, 55), isFalse);
    expect(flow.full, isTrue);
    expect(flow.expire(299), isFalse);
    expect(flow.expire(301), isTrue);
    expect(flow.acknowledge(65535, 302), isFalse);
    expect(flow.acknowledge(1, 303), isTrue);
  });

  test('congestion lowers quality before FPS and recovers gradually', () {
    final flow = DesktopStreamFlow();
    int now = 0;
    void sample(int delay) {
      flow.sent(1, now);
      now += delay;
      expect(flow.acknowledge(1, now), isTrue);
    }

    sample(20);
    sample(170);
    sample(170);
    expect(flow.quality(78), 78);
    sample(170);
    expect(flow.quality(78), lessThan(78));
    expect(flow.intervalMs(30, now), 33);
    for (var i = 0; i < 3; i++) {
      sample(170);
    }
    expect(flow.intervalMs(30, now), greaterThan(33));
    for (var i = 0; i < 24; i++) {
      sample(20);
    }
    expect(flow.quality(78), 78);
    expect(flow.intervalMs(30, now), 33);
  });

  test('a sharpened still does not generate a new motion frame', () {
    final flow = DesktopStreamFlow();
    bool send(int digest, int ms, {bool sharpen = false}) => flow.shouldSend(
      digest: digest,
      nowMs: ms,
      sharpen: sharpen,
      force: false,
    );
    expect(send(11, 0), isTrue);
    expect(send(11, 50), isFalse);
    expect(flow.shouldSharpen(100), isFalse);
    expect(flow.shouldSharpen(170), isTrue);
    expect(send(22, 170, sharpen: true), isTrue);
    for (int ms = 200; ms < 2500; ms += 30) {
      expect(send(11, ms), isFalse);
      expect(flow.shouldSharpen(ms), isFalse);
    }
    expect(flow.intervalMs(60, 2500), 100);
    expect(flow.shouldSharpen(2700), isTrue);
    flow.interaction(2701);
    expect(flow.intervalMs(60, 2702), 16);
    expect(flow.shouldSharpen(2702), isFalse);
    expect(send(33, 2703), isTrue);
  });

  test('out-of-order frames never rewind the canvas across UDP/relay', () {
    final order = DesktopFrameOrder();
    expect(order.accept(65534, 0), isTrue);
    expect(order.accept(0, 20), isTrue);
    expect(order.accept(65535, 22), isFalse);
    expect(order.accept(0, 30), isFalse);
    expect(order.accept(5, 50), isTrue);
    expect(order.accept(4, 100), isFalse);
    expect(order.accept(1, 6000), isTrue);
  });
}
