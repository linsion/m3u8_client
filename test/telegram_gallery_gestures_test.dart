import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:m3u8_client/ui/widgets/mobile_edge_swipe_back.dart';
import 'package:m3u8_client/ui/widgets/telegram_gallery_gestures.dart';

void main() {
  const center = Offset(400, 300);

  testWidgets(
    'inline seek keeps a narrower back edge than the rest of the chat',
    (tester) async {
      var backs = 0;
      var seeks = 0;
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: MobileEdgeSwipeBack(
            onBack: () => backs++,
            child: Align(
              alignment: Alignment.topLeft,
              child: Builder(
                builder: (context) {
                  return Listener(
                    onPointerDown:
                        (event) => MobileEdgeSwipeBack.markMediaPointer(
                          context,
                          event,
                        ),
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      dragStartBehavior: DragStartBehavior.down,
                      onHorizontalDragStart: (start) {
                        if (!MobileEdgeSwipeBack.reservesMediaEdge(
                          context,
                          start.globalPosition,
                          start.kind,
                        )) {
                          seeks++;
                        }
                      },
                      child: const SizedBox(width: 300, height: 200),
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.dragFrom(const Offset(24, 100), const Offset(160, 5));
      expect(seeks, 1);
      expect(backs, 0);
      await tester.dragFrom(const Offset(12, 100), const Offset(160, 5));
      expect(seeks, 1);
      expect(backs, 1);
      await tester.dragFrom(const Offset(24, 300), const Offset(160, 5));
      expect(backs, 2);
    },
  );

  testWidgets(
    'video swipes keep seeking, paging and side adjustments separate',
    (tester) async {
      final steps = <int>[];
      final adjustments = <bool>[];
      var seeks = 0;
      var adjusted = 0.0;
      var presses = 0;
      var backs = 0;
      Widget video({bool single = false}) => Directionality(
        textDirection: TextDirection.ltr,
        child: MobileEdgeSwipeBack(
          mediaMode: true,
          onBack: () => backs++,
          child: TelegramVideoVerticalDrag(
            onStep: single ? null : steps.add,
            onAdjustStart: adjustments.add,
            onAdjustUpdate: (dy) => adjusted += dy,
            onAdjustEnd: () {},
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              dragStartBehavior: DragStartBehavior.down,
              onHorizontalDragStart: (start) {
                if (!MobileEdgeSwipeBack.isMediaEdge(
                  start.globalPosition,
                  start.kind,
                )) {
                  seeks++;
                }
              },
              onLongPress: () => presses++,
              child: const SizedBox.expand(),
            ),
          ),
        ),
      );
      await tester.pumpWidget(video());
      final hold = await tester.startGesture(const Offset(8, 300));
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      await hold.moveBy(
        const Offset(120, 0),
        timeStamp: const Duration(milliseconds: 560),
      );
      await hold.up();
      expect(presses, 1);
      expect(backs, 0);
      await tester.dragFrom(const Offset(8, 300), const Offset(55, 0));
      await tester.dragFrom(const Offset(8, 300), const Offset(120, 90));
      expect(backs, 0);
      await tester.dragFrom(const Offset(8, 300), const Offset(115, 9));
      expect(backs, 1);
      expect(seeks, 0);
      await tester.dragFrom(const Offset(20, 300), const Offset(280, 20));
      expect(backs, 1);
      await tester.dragFrom(center, const Offset(-125, 5));
      expect(seeks, 2);
      expect(steps, isEmpty);
      await tester.dragFrom(center, const Offset(0, -150));
      await tester.dragFrom(center, const Offset(0, 130));
      expect(steps, [1, -1]);
      expect(adjustments, isEmpty);

      await tester.dragFrom(center, const Offset(0, 42));
      await tester.dragFrom(center, const Offset(80, 100));
      final reversed = await tester.startGesture(center);
      await reversed.moveBy(const Offset(0, -120));
      await reversed.moveBy(const Offset(0, 100));
      await reversed.up();
      final cancelled = await tester.startGesture(center);
      await cancelled.moveBy(const Offset(0, -120));
      await cancelled.cancel();
      expect(steps, [1, -1]);
      final held = await tester.startGesture(center);
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      await held.moveBy(const Offset(0, 140));
      await held.up();
      expect(presses, 2);
      expect(steps, [1, -1]);

      await tester.dragFrom(const Offset(120, 300), const Offset(0, -110));
      await tester.dragFrom(const Offset(680, 300), const Offset(0, -110));
      expect(adjustments, [true, false]);
      expect(adjusted, lessThan(0));
      await tester.pumpWidget(video(single: true));
      await tester.dragFrom(center, const Offset(0, -110));
      expect(adjustments, [true, false, false]);
      expect(steps, [1, -1]);
    },
  );

  testWidgets(
    'photo paging ignores pinch, zoomed pan, diagonal and cancelled swipes',
    (tester) async {
      final controller = TransformationController();
      addTearDown(controller.dispose);
      final steps = <int>[];
      var backs = 0;
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: MobileEdgeSwipeBack(
            mediaMode: true,
            onBack: () => backs++,
            child: TelegramPhotoSwipe(
              controller: controller,
              onStep: steps.add,
              child: InteractiveViewer(
                transformationController: controller,
                child: const SizedBox.expand(),
              ),
            ),
          ),
        ),
      );
      await tester.dragFrom(const Offset(12, 300), const Offset(120, 0));
      expect(steps, isEmpty);
      expect(backs, 1);
      await tester.dragFrom(center, const Offset(-180, 2));
      await tester.dragFrom(const Offset(24, 300), const Offset(120, 0));
      await tester.dragFrom(center, const Offset(0, -140));
      await tester.dragFrom(center, const Offset(2, 150));
      expect(steps, [1, -1, 1, -1]);
      steps.clear();
      await tester.dragFrom(center, const Offset(50, 0));
      await tester.dragFrom(center, const Offset(90, 90));
      final cancelled = await tester.startGesture(center);
      await cancelled.moveBy(const Offset(100, 0));
      await cancelled.cancel();
      final first = await tester.startGesture(center);
      final second = await tester.startGesture(const Offset(12, 300));
      await second.moveBy(const Offset(120, 0));
      await second.up();
      expect(backs, 1);
      await first.moveBy(const Offset(-160, 0));
      await first.up();
      controller.value = Matrix4.identity()..scaleByDouble(2, 2, 1, 1);
      await tester.pump();
      await tester.dragFrom(center, const Offset(-140, 0));
      expect(steps, isEmpty);
    },
  );
}
