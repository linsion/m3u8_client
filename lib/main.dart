import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import 'services/api_client.dart';
import 'services/desktop_config_backup_service.dart';
import 'services/peer_mesh_service.dart';
import 'services/tv_platform_service.dart';
import 'state/app_state.dart';
import 'ui/main_shell.dart';
import 'ui/theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await DesktopConfigBackupService.ensureRestoredBeforeInit();
  MediaKit.ensureInitialized();
  try {
    await WakelockPlus.enable();
  } catch (_) {}

  final appState = AppState();
  AppHttpOverrides.installFor(() => appState.api);
  await appState.initialize();
  FocusManager.instance.highlightStrategy = appState.tvMode
      ? FocusHighlightStrategy.alwaysTraditional
      : FocusHighlightStrategy.automatic;

  runApp(M3u8VideoClientApp(appState: appState));
}

class AppDesktopScrollBehavior extends MaterialScrollBehavior {
  const AppDesktopScrollBehavior();

  @override
  Set<PointerDeviceKind> get dragDevices => const {
        PointerDeviceKind.touch,
        PointerDeviceKind.mouse,
        PointerDeviceKind.trackpad,
        PointerDeviceKind.stylus,
        PointerDeviceKind.unknown,
      };
}

class M3u8VideoClientApp extends StatelessWidget {
  final AppState appState;

  const M3u8VideoClientApp({
    super.key,
    required this.appState,
  });

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: appState,
      builder: (context, _) {
        return MaterialApp(
          title: '流光视频',
          debugShowCheckedModeBanner: false,
          scrollBehavior: const AppDesktopScrollBehavior(),
          theme: VideoPlatformTheme.buildTheme(appState.themeId),
          // Bind Android TV D-Pad Center (Select), Enter, and Apple TV Siri Remote / Gamepad A to ActivateIntent
          shortcuts: <ShortcutActivator, Intent>{
            ...WidgetsApp.defaultShortcuts,
            const SingleActivator(LogicalKeyboardKey.select):
                const ActivateIntent(),
            const SingleActivator(LogicalKeyboardKey.enter):
                const ActivateIntent(),
            const SingleActivator(LogicalKeyboardKey.numpadEnter):
                const ActivateIntent(),
            const SingleActivator(LogicalKeyboardKey.gameButtonA):
                const ActivateIntent(),
            const SingleActivator(LogicalKeyboardKey.gameButtonSelect):
                const ActivateIntent(),
          },
          builder: (context, child) {
            Widget content = child ?? const SizedBox.shrink();
            content = _TvRemoteKeyInterceptor(
              appState: appState,
              child: content,
            );
            content = RepaintBoundary(
              key: PeerMeshService.instance.rootRepaintBoundaryKey,
              child: content,
            );
            final mq = MediaQuery.of(context);
            return MediaQuery(
              data: mq.copyWith(
                navigationMode: NavigationMode.directional,
                textScaler: appState.tvMode
                    ? const TextScaler.linear(1.06)
                    : mq.textScaler.clamp(
                        minScaleFactor: 0.85,
                        maxScaleFactor: 1.05,
                      ),
              ),
              child: content,
            );
          },
          home: MainShell(appState: appState),
        );
      },
    );
  }
}

/// Global Android TV / Apple TV / D-Pad Remote Key & Focus Interceptor.
/// Solves:
/// 1. Auto-enables `tvMode` on Android TV boxes when any D-Pad key is pressed.
/// 2. Suppresses automatic soft keyboard (IME) popup when D-Pad focus traverses over or switches into a `TextField` (`EditableText`); only opens the IME when the user explicitly presses OK / Enter on the focused input box.
/// 3. Draws a global high-visibility TV focus ring overlay and auto-scrolls focused widgets into view so focus is never lost or hidden.
/// 4. Escapes `TextField` (`EditableText`) directional arrow key focus traps.
/// 5. Ensures OK / Center / Enter (`select`, `enter`, `gameButtonA`) reliably activates focused controls.
class _TvRemoteKeyInterceptor extends StatefulWidget {
  final AppState appState;
  final Widget child;

  const _TvRemoteKeyInterceptor({
    required this.appState,
    required this.child,
  });

  @override
  State<_TvRemoteKeyInterceptor> createState() =>
      _TvRemoteKeyInterceptorState();
}

class _TvRemoteKeyInterceptorState extends State<_TvRemoteKeyInterceptor> {
  FocusNode? _explicitlyActivatedEditableNode;
  bool _focusedIsUnactivatedInput = false;
  bool _hasActiveEditableFocus = false;
  Timer? _imeHideGuardTimer1;
  Timer? _imeHideGuardTimer2;

  @override
  void initState() {
    super.initState();
    FocusManager.instance.addListener(_onGlobalFocusChanged);
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_onGlobalFocusChanged);
    _imeHideGuardTimer1?.cancel();
    _imeHideGuardTimer2?.cancel();
    super.dispose();
  }

  void _suppressImeIfNeeded() {
    if (!widget.appState.tvMode) return;
    final primary = FocusManager.instance.primaryFocus;
    if (primary == null || primary == _explicitlyActivatedEditableNode) return;
    final ctx = primary.context;
    if (ctx == null) return;
    final editable = ctx.findAncestorStateOfType<EditableTextState>();
    if (editable != null) {
      SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
    }
  }

  void _onGlobalFocusChanged() {
    if (!mounted) return;
    final primary = FocusManager.instance.primaryFocus;
    if (primary != _explicitlyActivatedEditableNode) {
      _explicitlyActivatedEditableNode = null;
    }

    bool nextIsUnactivatedInput = false;
    bool nextHasEditableFocus = false;
    if (widget.appState.tvMode && primary != null) {
      final ctx = primary.context;
      final editable = ctx?.findAncestorStateOfType<EditableTextState>();
      if (editable != null) {
        nextHasEditableFocus = true;
        String fieldHint = '';
        ctx?.visitAncestorElements((el) {
          final w = el.widget;
          if (w is TextField) {
            fieldHint = w.decoration?.labelText ??
                w.decoration?.hintText ??
                '';
            return false;
          }
          return true;
        });
        TvLanInputService.instance.bindActiveInput(
          label: fieldHint,
          currentValue: editable.textEditingValue.text,
          onReceive: (text, submit) {
            if (!editable.mounted) return;
            editable.userUpdateTextEditingValue(
              TextEditingValue(
                text: text,
                selection: TextSelection.collapsed(offset: text.length),
              ),
              SelectionChangedCause.keyboard,
            );
            if (submit) {
              try {
                editable.widget.onSubmitted?.call(text);
              } catch (_) {}
            }
          },
        );
      } else {
        TvLanInputService.instance.unbindActiveInput();
      }
      if (editable != null && primary != _explicitlyActivatedEditableNode) {
        nextIsUnactivatedInput = true;
        // Prevent TextField from immediately popping up the soft keyboard when focus lands on it
        SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _suppressImeIfNeeded();
        });
        _imeHideGuardTimer1?.cancel();
        _imeHideGuardTimer2?.cancel();
        _imeHideGuardTimer1 = Timer(
          const Duration(milliseconds: 55),
          _suppressImeIfNeeded,
        );
        _imeHideGuardTimer2 = Timer(
          const Duration(milliseconds: 160),
          _suppressImeIfNeeded,
        );
      }

      // Ensure focused widget is scrolled into view on TV in BOTH directions (Up/Left & Down/Right)
      if (ctx != null && ctx.mounted) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !ctx.mounted) return;
          _ensureFocusedWidgetVisible(ctx);
        });
      }
    } else {
      TvLanInputService.instance.unbindActiveInput();
    }

    if (_focusedIsUnactivatedInput != nextIsUnactivatedInput ||
        _hasActiveEditableFocus != nextHasEditableFocus) {
      setState(() {
        _focusedIsUnactivatedInput = nextIsUnactivatedInput;
        _hasActiveEditableFocus = nextHasEditableFocus;
      });
    }
  }

  /// Ensures [ctx] is scrolled into view across all ancestor vertical and horizontal
  /// [ScrollableState] viewports, supporting BOTH backward (Up/Left) and forward (Down/Right) movement.
  void _ensureFocusedWidgetVisible(BuildContext ctx) {
    try {
      final renderObj = ctx.findRenderObject();
      if (renderObj is! RenderBox || !renderObj.hasSize || !renderObj.attached) {
        return;
      }
      final screenSize = MediaQuery.maybeSizeOf(ctx);
      if (screenSize != null &&
          renderObj.size.height >= screenSize.height * 0.65 &&
          renderObj.size.width >= screenSize.width * 0.65) {
        return;
      }

      final itemTopLeft = renderObj.localToGlobal(Offset.zero);
      final itemRect = itemTopLeft & renderObj.size;
      bool handledAnyScrollable = false;

      ctx.visitAncestorElements((ancestor) {
        if (ancestor is StatefulElement && ancestor.state is ScrollableState) {
          final scrollable = ancestor.state as ScrollableState;
          final scrollRender = scrollable.context.findRenderObject();
          if (scrollRender is RenderBox &&
              scrollRender.hasSize &&
              scrollRender.attached &&
              scrollable.position.hasPixels &&
              scrollable.position.hasContentDimensions) {
            final vpRect =
                scrollRender.localToGlobal(Offset.zero) & scrollRender.size;
            final axis = axisDirectionToAxis(scrollable.axisDirection);

            if (axis == Axis.vertical &&
                renderObj.size.height < vpRect.height * 0.85) {
              handledAnyScrollable = true;
              final peekMargin = math.min(
                math.max(58.0, renderObj.size.height * 1.15),
                vpRect.height * 0.28,
              );
              final pos = scrollable.position;
              if (itemRect.top < vpRect.top + peekMargin &&
                  pos.pixels > pos.minScrollExtent) {
                final delta = (vpRect.top + peekMargin) - itemRect.top;
                final target = (pos.pixels - delta).clamp(
                  pos.minScrollExtent,
                  pos.maxScrollExtent,
                );
                pos.jumpTo(target);
              } else if (itemRect.bottom > vpRect.bottom - peekMargin &&
                  pos.pixels < pos.maxScrollExtent) {
                final delta = itemRect.bottom - (vpRect.bottom - peekMargin);
                final target = (pos.pixels + delta).clamp(
                  pos.minScrollExtent,
                  pos.maxScrollExtent,
                );
                pos.jumpTo(target);
              }
            } else if (axis == Axis.horizontal &&
                renderObj.size.width < vpRect.width * 0.85) {
              handledAnyScrollable = true;
              final peekMargin = math.min(
                math.max(64.0, renderObj.size.width * 0.9),
                vpRect.width * 0.25,
              );
              final pos = scrollable.position;
              if (itemRect.left < vpRect.left + peekMargin &&
                  pos.pixels > pos.minScrollExtent) {
                final delta = (vpRect.left + peekMargin) - itemRect.left;
                final target = (pos.pixels - delta).clamp(
                  pos.minScrollExtent,
                  pos.maxScrollExtent,
                );
                pos.jumpTo(target);
              } else if (itemRect.right > vpRect.right - peekMargin &&
                  pos.pixels < pos.maxScrollExtent) {
                final delta = itemRect.right - (vpRect.right - peekMargin);
                final target = (pos.pixels + delta).clamp(
                  pos.minScrollExtent,
                  pos.maxScrollExtent,
                );
                pos.jumpTo(target);
              }
            }
          }
        }
        return true;
      });

      if (!handledAnyScrollable) {
        Scrollable.ensureVisible(
          ctx,
          duration: const Duration(milliseconds: 140),
          curve: Curves.easeOutCubic,
          alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
        );
      }
    } catch (_) {}
  }

  Rect? _globalRectForFocusNode(FocusNode node) {
    final ctx = node.context;
    if (ctx == null || !ctx.mounted) return null;
    try {
      final ro = ctx.findRenderObject();
      if (ro is! RenderBox || !ro.hasSize || !ro.attached) return null;
      final sz = ro.size;
      if (sz.width <= 1 || sz.height <= 1) return null;
      final topLeft = ro.localToGlobal(Offset.zero);
      if (!topLeft.dx.isFinite || !topLeft.dy.isFinite) return null;
      return topLeft & sz;
    } catch (_) {
      return null;
    }
  }

  ScrollableState? _nearestScrollableOfAxis(BuildContext? ctx, Axis targetAxis) {
    if (ctx == null || !ctx.mounted) return null;
    ScrollableState? found;
    ctx.visitAncestorElements((ancestor) {
      if (ancestor is StatefulElement && ancestor.state is ScrollableState) {
        final s = ancestor.state as ScrollableState;
        if (axisDirectionToAxis(s.axisDirection) == targetAxis) {
          found = s;
          return false;
        }
      }
      return true;
    });
    return found;
  }

  /// Checks whether [node]'s center is visibly inside all of its ancestor [ScrollableState] viewports,
  /// optionally allowing [exemptScrollable] to extend up to [exemptAllowance] past its scroll edge
  /// so D-Pad stepping inside a scrollable list/ribbon smoothly reveals the next item.
  bool _isNodeVisiblyUnclipped(
    FocusNode node,
    Rect rect, {
    ScrollableState? exemptScrollable,
    double exemptAllowance = 260.0,
  }) {
    final ctx = node.context;
    if (ctx == null || !ctx.mounted) return false;
    bool visible = true;
    final c = rect.center;
    ctx.visitAncestorElements((ancestor) {
      if (ancestor is StatefulElement && ancestor.state is ScrollableState) {
        final s = ancestor.state as ScrollableState;
        final ro = s.context.findRenderObject();
        if (ro is RenderBox && ro.hasSize && ro.attached) {
          final vp = ro.localToGlobal(Offset.zero) & ro.size;
          final pad = (s == exemptScrollable) ? exemptAllowance : 6.0;
          final inflated = vp.inflate(pad);
          if (!inflated.contains(c)) {
            visible = false;
            return false;
          }
        }
      }
      return true;
    });
    return visible;
  }

  bool _isAncestorOrDescendant(FocusNode a, FocusNode b) {
    FocusNode? cur = a.parent;
    while (cur != null) {
      if (cur == b) return true;
      cur = cur.parent;
    }
    cur = b.parent;
    while (cur != null) {
      if (cur == a) return true;
      cur = cur.parent;
    }
    return false;
  }

  double? _scoreDirectionalCandidate({
    required Rect origin,
    required Rect candidate,
    required TraversalDirection dir,
  }) {
    const epsilon = 2.0;
    final oc = origin.center;
    final cc = candidate.center;

    switch (dir) {
      case TraversalDirection.up:
        if (cc.dy >= oc.dy - epsilon) return null;
        if (candidate.top >= origin.top - 1.0 &&
            candidate.bottom >= origin.bottom - 1.0) {
          return null;
        }
        final primaryGap =
            candidate.bottom <= origin.top + epsilon
                ? math.max(0.0, origin.top - candidate.bottom)
                : (oc.dy - cc.dy) * 0.85;
        final crossOverlap =
            math.min(origin.right, candidate.right) -
            math.max(origin.left, candidate.left);
        final crossGap = crossOverlap > 0 ? 0.0 : -crossOverlap;
        final centerDx = (cc.dx - oc.dx).abs();
        final alignBonus =
            (crossOverlap > 4.0 && primaryGap < 260.0) ? -18.0 : 0.0;
        return primaryGap * 2.45 +
            crossGap * 1.15 +
            centerDx * 0.24 +
            alignBonus;

      case TraversalDirection.down:
        if (cc.dy <= oc.dy + epsilon) return null;
        if (candidate.bottom <= origin.bottom + 1.0 &&
            candidate.top <= origin.top + 1.0) {
          return null;
        }
        final primaryGap =
            candidate.top >= origin.bottom - epsilon
                ? math.max(0.0, candidate.top - origin.bottom)
                : (cc.dy - oc.dy) * 0.85;
        final crossOverlap =
            math.min(origin.right, candidate.right) -
            math.max(origin.left, candidate.left);
        final crossGap = crossOverlap > 0 ? 0.0 : -crossOverlap;
        final centerDx = (cc.dx - oc.dx).abs();
        final alignBonus =
            (crossOverlap > 4.0 && primaryGap < 260.0) ? -18.0 : 0.0;
        return primaryGap * 2.45 +
            crossGap * 1.15 +
            centerDx * 0.24 +
            alignBonus;

      case TraversalDirection.left:
        if (cc.dx >= oc.dx - epsilon) return null;
        if (candidate.left >= origin.left - 1.0 &&
            candidate.right >= origin.right - 1.0) {
          return null;
        }
        final primaryGap =
            candidate.right <= origin.left + epsilon
                ? math.max(0.0, origin.left - candidate.right)
                : (oc.dx - cc.dx) * 0.85;
        final crossOverlap =
            math.min(origin.bottom, candidate.bottom) -
            math.max(origin.top, candidate.top);
        final crossGap = crossOverlap > 0 ? 0.0 : -crossOverlap;
        final centerDy = (cc.dy - oc.dy).abs();
        final rowBonus =
            (crossOverlap > 4.0 && primaryGap < 320.0) ? -24.0 : 0.0;
        return primaryGap * 1.95 +
            crossGap * 3.60 +
            centerDy * 0.45 +
            rowBonus;

      case TraversalDirection.right:
        if (cc.dx <= oc.dx + epsilon) return null;
        if (candidate.right <= origin.right + 1.0 &&
            candidate.left <= origin.left + 1.0) {
          return null;
        }
        final primaryGap =
            candidate.left >= origin.right - epsilon
                ? math.max(0.0, candidate.left - origin.right)
                : (cc.dx - oc.dx) * 0.85;
        final crossOverlap =
            math.min(origin.bottom, candidate.bottom) -
            math.max(origin.top, candidate.top);
        final crossGap = crossOverlap > 0 ? 0.0 : -crossOverlap;
        final centerDy = (cc.dy - oc.dy).abs();
        final rowBonus =
            (crossOverlap > 4.0 && primaryGap < 320.0) ? -24.0 : 0.0;
        return primaryGap * 1.95 +
            crossGap * 3.60 +
            centerDy * 0.45 +
            rowBonus;
    }
  }

  /// Spatial 2D D-Pad focus mover for TV mode that eliminates cross-FocusTraversalGroup
  /// corner jumps, stale column history jumps, and clipped horizontal ScrollView focus leaks.
  bool _moveTvFocusSpatially(FocusNode primary, TraversalDirection dir) {
    final originRect = _globalRectForFocusNode(primary);
    final scope = primary.enclosingScope ?? FocusManager.instance.rootScope;
    if (originRect == null) {
      return primary.focusInDirection(dir);
    }

    final moveAxis =
        (dir == TraversalDirection.left || dir == TraversalDirection.right)
            ? Axis.horizontal
            : Axis.vertical;
    final activeAxisScrollable = _nearestScrollableOfAxis(
      primary.context,
      moveAxis,
    );

    final candidates = scope.traversalDescendants.toList();

    // Pass 1: If currently inside a Scrollable matching the movement axis (e.g. horizontal tab ribbon
    // or vertical song/channel list), first try stepping to the adjacent item inside that SAME Scrollable
    // so horizontal ribbons & vertical lists never prematurely jump out to sibling sidebars/pills.
    if (activeAxisScrollable != null) {
      FocusNode? bestInScroll;
      double bestInScrollScore = double.infinity;
      for (final c in candidates) {
        if (c == primary ||
            !c.canRequestFocus ||
            c.skipTraversal ||
            c is FocusScopeNode ||
            _isAncestorOrDescendant(primary, c)) {
          continue;
        }
        if (_nearestScrollableOfAxis(c.context, moveAxis) !=
            activeAxisScrollable) {
          continue;
        }
        final rect = _globalRectForFocusNode(c);
        if (rect == null) continue;
        if (!_isNodeVisiblyUnclipped(
          c,
          rect,
          exemptScrollable: activeAxisScrollable,
          exemptAllowance: 320.0,
        )) {
          continue;
        }
        final score = _scoreDirectionalCandidate(
          origin: originRect,
          candidate: rect,
          dir: dir,
        );
        if (score != null && score < bestInScrollScore) {
          bestInScrollScore = score;
          bestInScroll = c;
        }
      }
      // Only stay in the same scrollable if the best candidate is reasonably aligned on the cross axis
      if (bestInScroll != null && bestInScrollScore < 720.0) {
        bestInScroll.requestFocus();
        return true;
      }

      // If no painted candidate was found in activeAxisScrollable (e.g. lazy SliverList / SliverGrid
      // marks 0-paintExtent off-screen children unfocusable during rapid D-Pad repeat), scroll the
      // viewport forward/backward when primary is near that edge and scroll extent remains!
      final pos = activeAxisScrollable.position;
      final scrollRo = activeAxisScrollable.context.findRenderObject();
      if (pos.hasPixels &&
          pos.hasContentDimensions &&
          scrollRo is RenderBox &&
          scrollRo.hasSize &&
          scrollRo.attached) {
        final vp = scrollRo.localToGlobal(Offset.zero) & scrollRo.size;
        final isForward =
            dir == TraversalDirection.down || dir == TraversalDirection.right;
        final nearTargetEdge = switch (dir) {
          TraversalDirection.down =>
            originRect.bottom >= vp.bottom - originRect.height * 1.35 - 24.0,
          TraversalDirection.up =>
            originRect.top <= vp.top + originRect.height * 1.35 + 24.0,
          TraversalDirection.right =>
            originRect.right >= vp.right - originRect.width * 1.35 - 24.0,
          TraversalDirection.left =>
            originRect.left <= vp.left + originRect.width * 1.35 + 24.0,
        };
        final canScrollFurther =
            isForward
                ? pos.pixels < pos.maxScrollExtent - 2.0
                : pos.pixels > pos.minScrollExtent + 2.0;
        if (nearTargetEdge && canScrollFurther) {
          final step =
              moveAxis == Axis.vertical
                  ? math.max(originRect.height * 1.5, vp.height * 0.28)
                  : math.max(originRect.width * 1.5, vp.width * 0.28);
          final target = (pos.pixels + (isForward ? step : -step)).clamp(
            pos.minScrollExtent,
            pos.maxScrollExtent,
          );
          pos.jumpTo(target);
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted || !primary.hasPrimaryFocus) return;
            _moveTvFocusSpatially(primary, dir);
            WidgetsBinding.instance.ensureVisualUpdate();
          });
          return true;
        }
      }
    }

    // Pass 2: Full-scope 2D spatial search across all visibly unclipped focusable controls
    FocusNode? bestGlobal;
    double bestGlobalScore = double.infinity;
    for (final c in candidates) {
      if (c == primary ||
          !c.canRequestFocus ||
          c.skipTraversal ||
          c is FocusScopeNode ||
          _isAncestorOrDescendant(primary, c)) {
        continue;
      }
      final rect = _globalRectForFocusNode(c);
      if (rect == null) continue;
      if (!_isNodeVisiblyUnclipped(c, rect)) {
        continue;
      }
      final score = _scoreDirectionalCandidate(
        origin: originRect,
        candidate: rect,
        dir: dir,
      );
      if (score != null && score < bestGlobalScore) {
        bestGlobalScore = score;
        bestGlobal = c;
      }
    }

    if (bestGlobal != null) {
      bestGlobal.requestFocus();
      return true;
    }

    // Fallback if all candidates in a lazy list were slightly beyond clip bounds
    return primary.focusInDirection(dir);
  }

  bool _isDpadOrTvKey(LogicalKeyboardKey key) {
    return key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.arrowDown ||
        key == LogicalKeyboardKey.arrowLeft ||
        key == LogicalKeyboardKey.arrowRight ||
        key == LogicalKeyboardKey.select ||
        key == LogicalKeyboardKey.channelUp ||
        key == LogicalKeyboardKey.channelDown ||
        key == LogicalKeyboardKey.gameButtonA ||
        key == LogicalKeyboardKey.gameButtonSelect;
  }

  TraversalDirection? _directionForKey(LogicalKeyboardKey key) {
    if (key == LogicalKeyboardKey.arrowUp) return TraversalDirection.up;
    if (key == LogicalKeyboardKey.arrowDown) return TraversalDirection.down;
    if (key == LogicalKeyboardKey.arrowLeft) return TraversalDirection.left;
    if (key == LogicalKeyboardKey.arrowRight) return TraversalDirection.right;
    return null;
  }

  bool _isActivateKey(LogicalKeyboardKey key) {
    return key == LogicalKeyboardKey.select ||
        key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter ||
        key == LogicalKeyboardKey.gameButtonA ||
        key == LogicalKeyboardKey.gameButtonSelect;
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }

    final key = event.logicalKey;
    final primary = FocusManager.instance.primaryFocus;
    final focusedCtx = primary?.context;
    final editableState = focusedCtx != null
        ? (focusedCtx.findAncestorStateOfType<EditableTextState>())
        : null;

    if (Platform.isAndroid &&
        !widget.appState.tvMode &&
        editableState == null &&
        _isDpadOrTvKey(key)) {
      final mqSize = MediaQuery.maybeSizeOf(context);
      final isExplicitTvRemoteKey = key == LogicalKeyboardKey.select ||
          key == LogicalKeyboardKey.channelUp ||
          key == LogicalKeyboardKey.channelDown ||
          key == LogicalKeyboardKey.gameButtonSelect;
      final isLandscapeTvScreen = mqSize != null &&
          mqSize.width >= 560 &&
          mqSize.width > mqSize.height &&
          (mqSize.shortestSide >= 480 || isExplicitTvRemoteKey);
      if (widget.appState.isHardwareTv || isLandscapeTvScreen) {
        FocusManager.instance.highlightStrategy =
            FocusHighlightStrategy.alwaysTraditional;
        widget.appState.setTvMode(true);
      }
    }

    final dir = _directionForKey(key);
    if (dir != null) {
      // 1. If focused on a TextField (EditableText):
      //    - If IME has NOT been explicitly opened yet on TV, allow ALL 4 directional arrows to move focus freely!
      //    - Even if IME is open, allow Up/Down (or Left/Right at text edges) to move focus out!
      if (editableState != null && primary != null) {
        final imeNotOpenOnTv = widget.appState.tvMode &&
            _explicitlyActivatedEditableNode != primary;
        final value = editableState.textEditingValue;
        final textLen = value.text.length;
        final cursorOffset = value.selection.baseOffset;
        final shouldEscape = imeNotOpenOnTv ||
            dir == TraversalDirection.up ||
            dir == TraversalDirection.down ||
            textLen == 0 ||
            (dir == TraversalDirection.left && cursorOffset <= 0) ||
            (dir == TraversalDirection.right && cursorOffset >= textLen);
        if (shouldEscape) {
          _explicitlyActivatedEditableNode = null;
          SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
          final moved = widget.appState.tvMode
              ? _moveTvFocusSpatially(primary, dir)
              : primary.focusInDirection(dir);
          if (!moved) {
            if (dir == TraversalDirection.down ||
                dir == TraversalDirection.right) {
              primary.enclosingScope?.nextFocus();
            } else {
              primary.enclosingScope?.previousFocus();
            }
          }
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      }

      // 2. If no focusable leaf widget has primary focus yet, focus the first visible widget in the active scope.
      if (primary == null ||
          primary == FocusManager.instance.rootScope ||
          primary is FocusScopeNode) {
        final scope = primary is FocusScopeNode
            ? primary
            : FocusManager.instance.rootScope;
        final descendants = scope.traversalDescendants
            .where((n) => n.canRequestFocus && !n.skipTraversal && n is! FocusScopeNode)
            .toList();
        if (descendants.isNotEmpty) {
          final visibleFirst = descendants.firstWhere(
            (n) {
              final r = _globalRectForFocusNode(n);
              return r != null && _isNodeVisiblyUnclipped(n, r);
            },
            orElse: () => descendants.first,
          );
          visibleFirst.requestFocus();
          return KeyEventResult.handled;
        }
        return KeyEventResult.ignored;
      }

      // 3. In TV mode, use scroll-clip-aware 2D spatial focus traversal so D-Pad navigation
      //    never jumps to far corners across FocusTraversalGroups or gets hijacked by clipped off-screen items.
      if (widget.appState.tvMode) {
        _moveTvFocusSpatially(primary, dir);
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }

    // 3. On TV mode, if focused on an EditableText where the soft keyboard was suppressed,
    //    pressing OK / Enter explicitly opens the soft keyboard!
    if (event is KeyDownEvent &&
        widget.appState.tvMode &&
        _isActivateKey(key) &&
        editableState != null &&
        primary != null &&
        _explicitlyActivatedEditableNode != primary) {
      _explicitlyActivatedEditableNode = primary;
      editableState.requestKeyboard();
      SystemChannels.textInput.invokeMethod<void>('TextInput.show');
      if (_focusedIsUnactivatedInput) {
        setState(() => _focusedIsUnactivatedInput = false);
      }
      return KeyEventResult.handled;
    }

    // 4. Handle OK / Center / Enter activation fallback for widgets that only use GestureDetector, PopupMenuButton, or ButtonActivateIntent
    if (event is KeyDownEvent &&
        _isActivateKey(key) &&
        editableState == null &&
        focusedCtx != null) {
      final popupState = focusedCtx.findAncestorStateOfType<PopupMenuButtonState>();
      if (popupState != null && popupState.mounted) {
        popupState.showButtonMenu();
        return KeyEventResult.handled;
      }
      final activateAction = Actions.maybeFind<ActivateIntent>(focusedCtx);
      if (activateAction != null &&
          activateAction.isEnabled(const ActivateIntent())) {
        // Standard Flutter Shortcuts will invoke ActivateIntent
        return KeyEventResult.ignored;
      }
      final buttonAction =
          Actions.maybeFind<ButtonActivateIntent>(focusedCtx);
      if (buttonAction != null &&
          buttonAction.isEnabled(const ButtonActivateIntent())) {
        Actions.invoke(focusedCtx, const ButtonActivateIntent());
        return KeyEventResult.handled;
      }
      // Fallback: inspect focused widget or immediate ancestors for GestureDetector / InkResponse / ButtonStyleButton
      bool triggered = false;
      void tryTriggerWidget(Widget w) {
        if (triggered) return;
        if (w is InkResponse && w.onTap != null) {
          triggered = true;
          w.onTap!();
        } else if (w is GestureDetector && w.onTap != null) {
          triggered = true;
          w.onTap!();
        } else if (w is ButtonStyleButton && w.onPressed != null) {
          triggered = true;
          w.onPressed!();
        } else if (w is IconButton && w.onPressed != null) {
          triggered = true;
          w.onPressed!();
        } else if (w is ListTile && w.onTap != null) {
          triggered = true;
          w.onTap!();
        }
      }

      tryTriggerWidget(focusedCtx.widget);
      if (!triggered) {
        int depth = 0;
        focusedCtx.visitAncestorElements((el) {
          if (depth++ > 5 || triggered) return false;
          tryTriggerWidget(el.widget);
          return !triggered;
        });
      }
      if (triggered) {
        return KeyEventResult.handled;
      }
    }

    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (event) {
        if (event.kind == PointerDeviceKind.touch &&
            widget.appState.tvMode &&
            !widget.appState.isHardwareTv) {
          final mqSize = MediaQuery.maybeSizeOf(context);
          if (mqSize != null && mqSize.shortestSide < 600) {
            widget.appState.setTvMode(false);
          }
        }
      },
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: _handleKeyEvent,
        child: Stack(
          children: [
            widget.child,
            if (widget.appState.tvMode && _hasActiveEditableFocus)
              Positioned(
                right: 20,
                bottom: 20,
                child: ExcludeFocus(
                  child: ListenableBuilder(
                    listenable: TvLanInputService.instance,
                    builder: (context, _) {
                      final svc = TvLanInputService.instance;
                      final qrBytes = svc.qrPngBytes;
                      final url = svc.lanUrl;
                      if (url.isEmpty) return const SizedBox.shrink();
                      return Material(
                        color: Colors.transparent,
                        child: Container(
                          width: 240,
                          padding: const EdgeInsets.all(12),
                          decoration: BoxDecoration(
                            color: VideoPlatformTheme.bgElevated
                                .withValues(alpha: 0.96),
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(
                              color: const Color(0xFFFFE066),
                              width: 2,
                            ),
                            boxShadow: [
                              BoxShadow(
                                color: Colors.black.withValues(alpha: 0.65),
                                blurRadius: 24,
                                offset: const Offset(0, 8),
                              ),
                            ],
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Row(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Icon(
                                    Icons.qr_code_scanner_rounded,
                                    size: 16,
                                    color: VideoPlatformTheme.accent,
                                  ),
                                  const SizedBox(width: 6),
                                  const Flexible(
                                    child: Text(
                                      '手机扫码快捷输入',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w800,
                                        color: Colors.white,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                              const SizedBox(height: 4),
                              Text(
                                svc.activeFieldLabel,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  color: VideoPlatformTheme.accent,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              const SizedBox(height: 8),
                              if (qrBytes != null && qrBytes.isNotEmpty)
                                Container(
                                  padding: const EdgeInsets.all(6),
                                  decoration: BoxDecoration(
                                    color: Colors.white,
                                    borderRadius: BorderRadius.circular(10),
                                  ),
                                  child: Image.memory(
                                    qrBytes,
                                    width: 118,
                                    height: 118,
                                    fit: BoxFit.contain,
                                  ),
                                ),
                              const SizedBox(height: 6),
                              Text(
                                url,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w700,
                                  color: Color(0xFFFFE066),
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                '按确定键弹出软键盘 · 扫码免打字',
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: 10,
                                  color: VideoPlatformTheme.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}
