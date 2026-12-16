import 'package:flutter/material.dart';

import '../theme.dart';

/// Drop-in replacement for Flutter's [InkWell] that guarantees a crisp,
/// zero-layout-shift foreground focus highlight (`#FFE066` bright gold ring +
/// subtle warm sheen in TV mode) even when [child] is an opaque [Container],
/// and automatically scrolls focused buttons into view during D-Pad navigation.
class TvInkWell extends StatefulWidget {
  final Widget? child;
  final GestureTapCallback? onTap;
  final GestureTapDownCallback? onTapDown;
  final GestureTapUpCallback? onTapUp;
  final GestureTapCallback? onTapCancel;
  final GestureTapCallback? onDoubleTap;
  final GestureLongPressCallback? onLongPress;
  final GestureTapCallback? onSecondaryTap;
  final GestureTapUpCallback? onSecondaryTapUp;
  final GestureTapDownCallback? onSecondaryTapDown;
  final GestureTapCallback? onSecondaryTapCancel;
  final ValueChanged<bool>? onHighlightChanged;
  final ValueChanged<bool>? onHover;
  final MouseCursor? mouseCursor;
  final Color? focusColor;
  final Color? hoverColor;
  final Color? highlightColor;
  final WidgetStateProperty<Color?>? overlayColor;
  final Color? splashColor;
  final InteractiveInkFeatureFactory? splashFactory;
  final double? radius;
  final BorderRadius? borderRadius;
  final ShapeBorder? customBorder;
  final bool enableFeedback;
  final bool excludeFromSemantics;
  final FocusNode? focusNode;
  final bool canRequestFocus;
  final ValueChanged<bool>? onFocusChange;
  final bool autofocus;
  final WidgetStatesController? statesController;
  final bool showFocusOverlay;

  const TvInkWell({
    super.key,
    this.child,
    this.onTap,
    this.onTapDown,
    this.onTapUp,
    this.onTapCancel,
    this.onDoubleTap,
    this.onLongPress,
    this.onSecondaryTap,
    this.onSecondaryTapUp,
    this.onSecondaryTapDown,
    this.onSecondaryTapCancel,
    this.onHighlightChanged,
    this.onHover,
    this.mouseCursor,
    this.focusColor,
    this.hoverColor,
    this.highlightColor,
    this.overlayColor,
    this.splashColor,
    this.splashFactory,
    this.radius,
    this.borderRadius,
    this.customBorder,
    this.enableFeedback = true,
    this.excludeFromSemantics = false,
    this.focusNode,
    this.canRequestFocus = true,
    this.onFocusChange,
    this.autofocus = false,
    this.statesController,
    this.showFocusOverlay = true,
  });

  @override
  State<TvInkWell> createState() => _TvInkWellState();
}

class _TvInkWellState extends State<TvInkWell> {
  FocusNode? _internalFocusNode;
  bool _hasPrimaryFocus = false;

  FocusNode get _effectiveFocusNode =>
      widget.focusNode ?? (_internalFocusNode ??= FocusNode());

  @override
  void initState() {
    super.initState();
    _effectiveFocusNode.addListener(_handleFocusNodeChanged);
    _hasPrimaryFocus = _effectiveFocusNode.hasPrimaryFocus;
  }

  @override
  void didUpdateWidget(covariant TvInkWell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusNode != widget.focusNode) {
      oldWidget.focusNode?.removeListener(_handleFocusNodeChanged);
      if (widget.focusNode != null && _internalFocusNode != null) {
        _internalFocusNode!.removeListener(_handleFocusNodeChanged);
        _internalFocusNode!.dispose();
        _internalFocusNode = null;
      }
      _effectiveFocusNode.addListener(_handleFocusNodeChanged);
      _hasPrimaryFocus = _effectiveFocusNode.hasPrimaryFocus;
    }
  }

  @override
  void dispose() {
    widget.focusNode?.removeListener(_handleFocusNodeChanged);
    _internalFocusNode?.removeListener(_handleFocusNodeChanged);
    _internalFocusNode?.dispose();
    super.dispose();
  }

  void _handleFocusNodeChanged() {
    if (!mounted) return;
    final nextFocused = _effectiveFocusNode.hasPrimaryFocus;
    if (_hasPrimaryFocus != nextFocused) {
      setState(() => _hasPrimaryFocus = nextFocused);
    }
    if (nextFocused && VideoPlatformTheme.isTvMode) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || !_effectiveFocusNode.hasPrimaryFocus) return;
        try {
          Scrollable.ensureVisible(
            context,
            alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
            duration: const Duration(milliseconds: 110),
          );
          Scrollable.ensureVisible(
            context,
            alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart,
            duration: const Duration(milliseconds: 110),
          );
        } catch (_) {}
      });
    }
  }

  BorderRadius _resolveEffectiveBorderRadius(BuildContext context) {
    if (widget.borderRadius != null) {
      return widget.borderRadius!;
    }
    final custom = widget.customBorder;
    if (custom is RoundedRectangleBorder) {
      return custom.borderRadius.resolve(Directionality.of(context));
    }
    return BorderRadius.circular(8);
  }

  @override
  Widget build(BuildContext context) {
    final isInteractive = widget.onTap != null ||
        widget.onDoubleTap != null ||
        widget.onLongPress != null ||
        widget.onSecondaryTap != null ||
        widget.onTapDown != null;
    final showFocusRing = widget.showFocusOverlay &&
        _hasPrimaryFocus &&
        widget.canRequestFocus &&
        isInteractive;
    final tvMode = VideoPlatformTheme.isTvMode;
    final effectiveRadius = _resolveEffectiveBorderRadius(context);

    Widget? content = widget.child;
    if (content != null && showFocusRing) {
      content = DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          color: tvMode
              ? const Color(0x22FFE066)
              : VideoPlatformTheme.accent.withValues(alpha: 0.12),
          borderRadius: effectiveRadius,
          border: Border.all(
            color: tvMode
                ? VideoPlatformTheme.tvFocusBorderColor
                : VideoPlatformTheme.accent,
            width: tvMode ? 2.4 : 1.6,
          ),
        ),
        child: content,
      );
    }

    final inkWell = InkWell(
      onTap: widget.onTap,
      onTapDown: widget.onTapDown,
      onTapUp: widget.onTapUp,
      onTapCancel: widget.onTapCancel,
      onDoubleTap: widget.onDoubleTap,
      onLongPress: widget.onLongPress,
      onSecondaryTap: widget.onSecondaryTap,
      onSecondaryTapUp: widget.onSecondaryTapUp,
      onSecondaryTapDown: widget.onSecondaryTapDown,
      onSecondaryTapCancel: widget.onSecondaryTapCancel,
      onHighlightChanged: widget.onHighlightChanged,
      onHover: widget.onHover,
      mouseCursor: widget.mouseCursor,
      focusColor: widget.focusColor,
      hoverColor: widget.hoverColor,
      highlightColor: widget.highlightColor,
      overlayColor: widget.overlayColor,
      splashColor: widget.splashColor,
      splashFactory: widget.splashFactory,
      radius: widget.radius,
      borderRadius: widget.borderRadius,
      customBorder: widget.customBorder,
      enableFeedback: widget.enableFeedback,
      excludeFromSemantics: widget.excludeFromSemantics,
      focusNode: widget.canRequestFocus ? _effectiveFocusNode : null,
      canRequestFocus: widget.canRequestFocus,
      onFocusChange: (focused) {
        final nextPrimary = _effectiveFocusNode.hasPrimaryFocus;
        if (mounted && _hasPrimaryFocus != nextPrimary) {
          setState(() => _hasPrimaryFocus = nextPrimary);
        }
        widget.onFocusChange?.call(focused);
      },
      autofocus: widget.canRequestFocus && widget.autofocus,
      statesController: widget.statesController,
      child: content,
    );

    // Flutter's InkWell hardcodes `_canRequestFocus => true` when
    // `MediaQuery.navigationMode == NavigationMode.directional` (Android TV),
    // ignoring `canRequestFocus: false`! Wrap in ExcludeFocus so outer Focus
    // wrappers never lose primaryFocus to the inner InkWell on Android TV.
    if (!widget.canRequestFocus) {
      return ExcludeFocus(
        excluding: true,
        child: inkWell,
      );
    }
    return inkWell;
  }
}

/// Zero-extra-focus-stop wrapper around a [PopupMenuButton] (with a custom
/// `child:`) that paints a foreground TV focus highlight ring whenever the
/// popup button's internal [InkWell] receives D-Pad or keyboard focus.
class TvFocusablePopupWrapper extends StatefulWidget {
  final Widget child;
  final BorderRadius? borderRadius;

  const TvFocusablePopupWrapper({
    super.key,
    required this.child,
    this.borderRadius,
  });

  @override
  State<TvFocusablePopupWrapper> createState() =>
      _TvFocusablePopupWrapperState();
}

class _TvFocusablePopupWrapperState extends State<TvFocusablePopupWrapper> {
  bool _hasFocus = false;

  @override
  Widget build(BuildContext context) {
    final tvMode = VideoPlatformTheme.isTvMode;
    final radius = widget.borderRadius ?? BorderRadius.circular(6);
    return Focus(
      canRequestFocus: false,
      onFocusChange: (focused) {
        if (mounted && _hasFocus != focused) {
          setState(() => _hasFocus = focused);
        }
        if (focused && tvMode) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted || !_hasFocus) return;
            try {
              Scrollable.ensureVisible(
                context,
                alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
                duration: const Duration(milliseconds: 110),
              );
              Scrollable.ensureVisible(
                context,
                alignmentPolicy:
                    ScrollPositionAlignmentPolicy.keepVisibleAtStart,
                duration: const Duration(milliseconds: 110),
              );
            } catch (_) {}
          });
        }
      },
      child: DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: _hasFocus
            ? BoxDecoration(
                color: tvMode
                    ? const Color(0x22FFE066)
                    : VideoPlatformTheme.accent.withValues(alpha: 0.12),
                borderRadius: radius,
                border: Border.all(
                  color: tvMode
                      ? VideoPlatformTheme.tvFocusBorderColor
                      : VideoPlatformTheme.accent,
                  width: tvMode ? 2.4 : 1.6,
                ),
              )
            : const BoxDecoration(),
        child: widget.child,
      ),
    );
  }
}

/// Marks a logical TV D-Pad navigation region (e.g. Sub-Tab Bar, Filter Bar,
/// Left Sidebar, Content Grid) and remembers the last focused [FocusNode]
/// inside [zoneKey] so pressing Back can step focus up level-by-level.
class TvFocusZone extends StatefulWidget {
  final GlobalKey zoneKey;
  final Widget child;

  const TvFocusZone({
    super.key,
    required this.zoneKey,
    required this.child,
  });

  @override
  State<TvFocusZone> createState() => _TvFocusZoneState();
}

class _TvFocusZoneState extends State<TvFocusZone> {
  @override
  void initState() {
    super.initState();
    FocusManager.instance.addListener(_handleGlobalFocusChanged);
  }

  @override
  void didUpdateWidget(covariant TvFocusZone oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.zoneKey != widget.zoneKey) {
      TvFocusZoneHelper._lastFocusedNodeByZone.remove(oldWidget.zoneKey);
    }
  }

  @override
  void dispose() {
    FocusManager.instance.removeListener(_handleGlobalFocusChanged);
    TvFocusZoneHelper._lastFocusedNodeByZone.remove(widget.zoneKey);
    super.dispose();
  }

  void _handleGlobalFocusChanged() {
    if (!mounted) return;
    final primary = FocusManager.instance.primaryFocus;
    if (primary != null &&
        TvFocusZoneHelper.isNodeInside(primary, widget.zoneKey)) {
      TvFocusZoneHelper._lastFocusedNodeByZone[widget.zoneKey] = primary;
    }
  }

  @override
  Widget build(BuildContext context) {
    return KeyedSubtree(
      key: widget.zoneKey,
      child: widget.child,
    );
  }
}

/// Utilities for level-by-level TV remote Back navigation across focus zones.
class TvFocusZoneHelper {
  TvFocusZoneHelper._();

  static final Map<GlobalKey, FocusNode> _lastFocusedNodeByZone =
      <GlobalKey, FocusNode>{};

  static bool isNodeFocusable(FocusNode? node) {
    if (node == null || !node.canRequestFocus || node.skipTraversal) {
      return false;
    }
    final ctx = node.context;
    if (ctx == null || !ctx.mounted) return false;
    final renderObj = ctx.findRenderObject();
    if (renderObj is RenderBox) {
      if (!renderObj.attached || !renderObj.hasSize || renderObj.size.isEmpty) {
        return false;
      }
    }
    return true;
  }

  static bool isNodeInside(FocusNode? node, GlobalKey zoneKey) {
    if (node == null) return false;
    final zoneCtx = zoneKey.currentContext;
    final nodeCtx = node.context;
    if (zoneCtx == null ||
        nodeCtx == null ||
        !zoneCtx.mounted ||
        !nodeCtx.mounted) {
      return false;
    }
    if (nodeCtx == zoneCtx) return true;
    var inside = false;
    nodeCtx.visitAncestorElements((ancestor) {
      if (ancestor == zoneCtx) {
        inside = true;
        return false;
      }
      return true;
    });
    return inside;
  }

  static bool isFocusInside(GlobalKey zoneKey) {
    return isNodeInside(FocusManager.instance.primaryFocus, zoneKey);
  }

  static FocusNode? findFirstFocusableInZone(GlobalKey zoneKey) {
    final zoneCtx = zoneKey.currentContext;
    if (zoneCtx == null || !zoneCtx.mounted) return null;
    final scope =
        Focus.maybeOf(zoneCtx, createDependency: false)?.enclosingScope ??
        FocusManager.instance.rootScope;
    final viewportSize = MediaQuery.maybeSizeOf(zoneCtx);
    final candidates = <({FocusNode node, Offset offset, bool inViewport})>[];
    for (final node in scope.traversalDescendants) {
      if (!isNodeFocusable(node) || !isNodeInside(node, zoneKey)) continue;
      Offset globalOffset = Offset.zero;
      var inViewport = true;
      final ro = node.context?.findRenderObject();
      if (ro is RenderBox && ro.hasSize) {
        try {
          globalOffset = ro.localToGlobal(Offset.zero);
          if (viewportSize != null) {
            final center = globalOffset + ro.size.center(Offset.zero);
            inViewport =
                center.dx >= -8 &&
                center.dx <= viewportSize.width + 8 &&
                center.dy >= -8 &&
                center.dy <= viewportSize.height + 8;
          }
        } catch (_) {}
      }
      candidates.add((
        node: node,
        offset: globalOffset,
        inViewport: inViewport,
      ));
    }
    if (candidates.isEmpty) return null;
    candidates.sort((a, b) {
      if (a.inViewport != b.inViewport) {
        return a.inViewport ? -1 : 1;
      }
      final rowDiff = (a.offset.dy ~/ 14) - (b.offset.dy ~/ 14);
      if (rowDiff != 0) return rowDiff;
      return a.offset.dx.compareTo(b.offset.dx);
    });
    return candidates.first.node;
  }

  static bool focusFirstInZone(GlobalKey zoneKey) {
    final target = findFirstFocusableInZone(zoneKey);
    if (target == null) return false;
    target.requestFocus();
    return true;
  }

  /// Moves primary focus to [zoneKey] if focus is not already inside [zoneKey].
  /// Returns `true` when focus moved into [zoneKey].
  static bool stepFocusToZone(
    GlobalKey zoneKey, {
    FocusNode? preferredNode,
    bool preferFirst = false,
  }) {
    if (isFocusInside(zoneKey)) return false;

    FocusNode? target;
    if (isNodeFocusable(preferredNode) &&
        isNodeInside(preferredNode, zoneKey)) {
      target = preferredNode;
    } else if (isNodeFocusable(preferredNode) &&
        zoneKey.currentContext == null) {
      target = preferredNode;
    }
    if (target == null && !preferFirst) {
      final saved = _lastFocusedNodeByZone[zoneKey];
      if (isNodeFocusable(saved) && isNodeInside(saved, zoneKey)) {
        target = saved;
      }
    }
    target ??= findFirstFocusableInZone(zoneKey);
    if (target == null) return false;
    target.requestFocus();
    return true;
  }

  /// Scrolls a scrolled vertical [controller] (or the nearest vertical
  /// [Scrollable] enclosing the currently focused widget) back to `0.0` and,
  /// in TV mode, focuses the top item of [zoneKeyToFocusTop].
  static bool scrollToTopIfScrolled({
    ScrollController? controller,
    double threshold = 120.0,
    GlobalKey? zoneKeyToFocusTop,
  }) {
    if (controller != null && controller.hasClients) {
      for (final pos in controller.positions) {
        if (pos.axis == Axis.vertical && pos.pixels > threshold) {
          if (VideoPlatformTheme.isTvMode) {
            pos.jumpTo(0.0);
            if (zoneKeyToFocusTop != null) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                focusFirstInZone(zoneKeyToFocusTop);
              });
            }
          } else {
            pos.animateTo(
              0.0,
              duration: const Duration(milliseconds: 240),
              curve: Curves.easeOutCubic,
            );
          }
          return true;
        }
      }
    }

    final primaryCtx = FocusManager.instance.primaryFocus?.context;
    if (primaryCtx != null && primaryCtx.mounted) {
      ScrollableState? verticalScrollable;
      primaryCtx.visitAncestorElements((ancestor) {
        if (ancestor is StatefulElement && ancestor.state is ScrollableState) {
          final st = ancestor.state as ScrollableState;
          if (st.position.axis == Axis.vertical &&
              st.position.pixels > threshold) {
            verticalScrollable = st;
            return false;
          }
        }
        return true;
      });
      if (verticalScrollable != null) {
        if (VideoPlatformTheme.isTvMode) {
          verticalScrollable!.position.jumpTo(0.0);
          if (zoneKeyToFocusTop != null) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              focusFirstInZone(zoneKeyToFocusTop);
            });
          }
        } else {
          verticalScrollable!.position.animateTo(
            0.0,
            duration: const Duration(milliseconds: 240),
            curve: Curves.easeOutCubic,
          );
        }
        return true;
      }
    }
    return false;
  }
}
