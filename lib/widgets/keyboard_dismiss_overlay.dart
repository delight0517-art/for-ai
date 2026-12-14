import 'package:flutter/material.dart';

import '../debug/agent_debug_log.dart';

/// Tunable metrics for [KeyboardDismissOverlay] swipe handle (see `KEYBOARD_HANDLE.md`).
class KeyboardDismissMetrics {
  KeyboardDismissMetrics._();

  static const double dismissDistance = 28;
  static const double dismissVelocity = 220;
  static const double maxDragOffset = 96;
  static const double barWidth = 44;
  static const double barHeight = 4;
  static const double touchPaddingV = 6;
}

/// App-wide keyboard dismiss: handle above the keyboard (tap / swipe / flick)
/// plus tap on non-interactive areas.
///
/// Wrap once in [MaterialApp.builder]. Handle sits at `bottom: viewInsets.bottom`.
/// See [Archives/Dev_Logs/KEYBOARD_HANDLE.md].
class KeyboardDismissOverlay extends StatelessWidget {
  const KeyboardDismissOverlay({
    required this.child,
    super.key,
  });

  final Widget child;

  static void dismissKeyboard() {
    final focus = FocusManager.instance.primaryFocus;
    if (focus == null || !focus.hasFocus) {
      return;
    }
    final scope = focus.enclosingScope;
    if (scope != null && !scope.hasPrimaryFocus && scope.hasFocus) {
      focus.unfocus();
      return;
    }
    // #region agent log
    agentDebugLog(
      hypothesisId: 'C',
      location: 'keyboard_dismiss_overlay.dart:dismissKeyboard',
      message: 'unfocus primary',
      data: <String, Object?>{
        'hasFocus': focus.hasFocus,
      },
    );
    // #endregion
    focus.unfocus();
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    final keyboardVisible = bottomInset > 0;

    return Stack(
      clipBehavior: Clip.none,
      fit: StackFit.expand,
      children: <Widget>[
        GestureDetector(
          behavior: HitTestBehavior.translucent,
          onTap: () {
            if (bottomInset <= 0) {
              return;
            }
            dismissKeyboard();
          },
          child: child,
        ),
        Positioned(
          left: 0,
          right: 0,
          bottom: bottomInset,
          child: IgnorePointer(
            ignoring: !keyboardVisible,
            child: AnimatedOpacity(
              opacity: keyboardVisible ? 1 : 0,
              duration: const Duration(milliseconds: 120),
              child: const _SwipeDownHandle(),
            ),
          ),
        ),
      ],
    );
  }
}

/// Horizontal bar on the top edge of the system keyboard.
class _SwipeDownHandle extends StatefulWidget {
  const _SwipeDownHandle();

  @override
  State<_SwipeDownHandle> createState() => _SwipeDownHandleState();
}

class _SwipeDownHandleState extends State<_SwipeDownHandle> {
  double _dragOffset = 0;

  void _resetDrag() {
    if (_dragOffset == 0) {
      return;
    }
    setState(() => _dragOffset = 0);
  }

  void _dismiss() {
    KeyboardDismissOverlay.dismissKeyboard();
    _resetDrag();
  }

  void _onVerticalDragUpdate(DragUpdateDetails details) {
    final delta = details.delta.dy;
    if (delta <= 0 && _dragOffset <= 0) {
      return;
    }
    setState(() {
      _dragOffset = (_dragOffset + delta).clamp(
        0,
        KeyboardDismissMetrics.maxDragOffset,
      );
    });
  }

  void _onVerticalDragEnd(DragEndDetails details) {
    final vy = details.velocity.pixelsPerSecond.dy;
    if (shouldDismissKeyboardDrag(
      dragOffset: _dragOffset,
      flickVelocityY: vy,
    )) {
      _dismiss();
      return;
    }
    _resetDrag();
  }

  @override
  Widget build(BuildContext context) {
    final onSurface = Theme.of(context).colorScheme.onSurface;
    final barColor = onSurface.withValues(alpha: 0.28);

    return Transform.translate(
      offset: Offset(0, _dragOffset),
      child: Semantics(
        button: true,
        label: 'Dismiss keyboard',
        hint: 'Tap or swipe down',
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: _dismiss,
          onVerticalDragStart: (_) {},
          onVerticalDragUpdate: _onVerticalDragUpdate,
          onVerticalDragEnd: _onVerticalDragEnd,
          onVerticalDragCancel: _resetDrag,
          child: Padding(
            padding: const EdgeInsets.symmetric(
              vertical: KeyboardDismissMetrics.touchPaddingV,
            ),
            child: Center(
              child: Container(
                width: KeyboardDismissMetrics.barWidth,
                height: KeyboardDismissMetrics.barHeight,
                decoration: BoxDecoration(
                  color: barColor,
                  borderRadius: BorderRadius.circular(
                    KeyboardDismissMetrics.barHeight / 2,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// True when swipe distance or downward flick should dismiss the keyboard.
@visibleForTesting
bool shouldDismissKeyboardDrag({
  required double dragOffset,
  required double flickVelocityY,
  double dismissDistance = KeyboardDismissMetrics.dismissDistance,
  double dismissVelocity = KeyboardDismissMetrics.dismissVelocity,
}) {
  return dragOffset >= dismissDistance || flickVelocityY > dismissVelocity;
}
