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

    return InkWell(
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
      focusNode: _effectiveFocusNode,
      canRequestFocus: widget.canRequestFocus,
      onFocusChange: (focused) {
        final nextPrimary = _effectiveFocusNode.hasPrimaryFocus;
        if (mounted && _hasPrimaryFocus != nextPrimary) {
          setState(() => _hasPrimaryFocus = nextPrimary);
        }
        widget.onFocusChange?.call(focused);
      },
      autofocus: widget.autofocus,
      statesController: widget.statesController,
      child: content,
    );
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
