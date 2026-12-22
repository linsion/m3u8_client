import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

import 'mobile_edge_swipe_back.dart';

// Require a deliberate swipe along one axis. Commit once, on release, so
// dragging back to the starting point cancels the switch.
int _swipeStep(Offset travel, {required bool verticalOnly}) {
  final horizontal = !verticalOnly && travel.dx.abs() > travel.dy.abs();
  final distance = horizontal ? travel.dx : travel.dy;
  final cross = horizontal ? travel.dy : travel.dx;
  if (distance.abs() < 64 || distance.abs() < cross.abs() * 1.5) return 0;
  return distance < 0 ? 1 : -1;
}

/// Observe single-pointer swipes without competing with InteractiveViewer's
/// scale recognizer. A pinch stays disqualified even after one finger lifts.
class TelegramPhotoSwipe extends StatefulWidget {
  const TelegramPhotoSwipe({
    super.key,
    required this.controller,
    required this.onStep,
    this.onPointerSignal,
    required this.child,
  });

  final TransformationController controller;
  final ValueChanged<int> onStep;
  final ValueChanged<PointerSignalEvent>? onPointerSignal;
  final Widget child;

  @override
  State<TelegramPhotoSwipe> createState() => _TelegramPhotoSwipeState();
}

class _TelegramPhotoSwipeState extends State<TelegramPhotoSwipe> {
  final _pointers = <int>{};
  Offset? _start;

  bool get _zoomed => widget.controller.value.getMaxScaleOnAxis() > 1.01;

  @override
  Widget build(BuildContext context) {
    return Listener(
      onPointerSignal: widget.onPointerSignal,
      behavior: HitTestBehavior.opaque,
      onPointerDown: (event) {
        _pointers.add(event.pointer);
        _start =
            _pointers.length == 1 &&
                    !_zoomed &&
                    event.buttons == kPrimaryButton &&
                    !MobileEdgeSwipeBack.reservesMediaEdge(
                      context,
                      event.position,
                      event.kind,
                    )
                ? event.position
                : null;
      },
      onPointerCancel: (event) {
        _pointers.remove(event.pointer);
        _start = null;
      },
      onPointerUp: (event) {
        _pointers.remove(event.pointer);
        final start = _start;
        _start = null;
        if (start == null || _zoomed) return;
        final step = _swipeStep(event.position - start, verticalOnly: false);
        if (step != 0) widget.onStep(step);
      },
      child: widget.child,
    );
  }
}

/// Competes in Flutter's gesture arena with the child's horizontal seek and
/// long press. Lock the vertical action to the zone where the drag started.
class TelegramVideoVerticalDrag extends StatefulWidget {
  const TelegramVideoVerticalDrag({
    super.key,
    required this.onStep,
    required this.onAdjustStart,
    required this.onAdjustUpdate,
    required this.onAdjustEnd,
    this.onPointerSignal,
    required this.child,
  });

  final ValueChanged<int>? onStep;
  final ValueChanged<bool> onAdjustStart;
  final ValueChanged<double> onAdjustUpdate;
  final VoidCallback onAdjustEnd;
  final ValueChanged<PointerSignalEvent>? onPointerSignal;
  final Widget child;

  @override
  State<TelegramVideoVerticalDrag> createState() =>
      _TelegramVideoVerticalDragState();
}

class _TelegramVideoVerticalDragState extends State<TelegramVideoVerticalDrag> {
  Offset? _swipeStart;

  @override
  Widget build(BuildContext context) {
    // Flutter can report an accepted drag as ended on pointer cancellation.
    return Listener(
      onPointerSignal: widget.onPointerSignal,
      onPointerCancel: (_) => _swipeStart = null,
      child: GestureDetector(
        dragStartBehavior: DragStartBehavior.down,
        onVerticalDragStart: (details) {
          final x = details.localPosition.dx / context.size!.width;
          if (widget.onStep != null && x >= 0.3 && x <= 0.7) {
            _swipeStart = details.globalPosition;
          } else {
            widget.onAdjustStart(x < 0.5);
          }
        },
        onVerticalDragUpdate: (details) {
          if (_swipeStart == null) widget.onAdjustUpdate(details.delta.dy);
        },
        onVerticalDragEnd: (details) {
          final start = _swipeStart;
          _swipeStart = null;
          if (start == null) {
            widget.onAdjustEnd();
            return;
          }
          final step = _swipeStep(
            details.globalPosition - start,
            verticalOnly: true,
          );
          if (step != 0) widget.onStep?.call(step);
        },
        onVerticalDragCancel: () {
          _swipeStart = null;
          widget.onAdjustEnd();
        },
        child: widget.child,
      ),
    );
  }
}
