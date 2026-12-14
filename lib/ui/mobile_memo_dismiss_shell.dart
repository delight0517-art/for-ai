import 'package:flutter/material.dart';

import '../debug/agent_debug_log.dart';
import '../services/memo_keyboard_guard.dart';

/// iPhone memo editor chrome: drag down from the top handle or swipe right from
/// the left edge to dismiss — scoped so the body [TextField] keeps focus.
class MobileMemoDismissShell extends StatefulWidget {
  const MobileMemoDismissShell({
    required this.child,
    required this.onDismiss,
    this.dismissThreshold = 120,
    this.dragSlopPx = 20,
    super.key,
  });

  final Widget child;
  final VoidCallback onDismiss;
  final double dismissThreshold;
  final double dragSlopPx;

  @override
  State<MobileMemoDismissShell> createState() => _MobileMemoDismissShellState();
}

class _MobileMemoDismissShellState extends State<MobileMemoDismissShell> {
  Offset _drag = Offset.zero;
  bool _dragActive = false;

  void _resetDrag() {
    if (_drag == Offset.zero) {
      return;
    }
    setState(() {
      _drag = Offset.zero;
      _dragActive = false;
    });
  }

  void _onDragUpdate(Offset delta) {
    if (!_dragActive) {
      final moved = delta.dx.abs() + delta.dy.abs();
      if (moved < widget.dragSlopPx) {
        return;
      }
      _dragActive = true;
    }
    final next = _drag + delta;
    final dx = next.dx < 0 ? 0.0 : next.dx;
    final dy = next.dy < 0 ? 0.0 : next.dy;
    setState(() => _drag = Offset(dx, dy));
  }

  void _onDragEnd() {
    if (!_dragActive) {
      _resetDrag();
      return;
    }
    if (MemoKeyboardGuard.instance.shouldBlockEditorClose()) {
      _resetDrag();
      return;
    }
    if (_drag.dy >= widget.dismissThreshold ||
        _drag.dx >= widget.dismissThreshold) {
      // #region agent log
      agentDebugLog(
        hypothesisId: 'B',
        location: 'mobile_memo_dismiss_shell.dart:_onDragEnd',
        message: 'dismiss threshold reached',
        data: <String, Object?>{
          'dx': _drag.dx.round(),
          'dy': _drag.dy.round(),
          'threshold': widget.dismissThreshold.round(),
        },
      );
      // #endregion
      widget.onDismiss();
      _resetDrag();
      return;
    }
    _resetDrag();
  }

  @override
  Widget build(BuildContext context) {
    final dragging = _drag != Offset.zero;
    return Transform.translate(
      offset: _drag,
      child: ClipRRect(
        borderRadius: dragging
            ? const BorderRadius.all(Radius.circular(20))
            : BorderRadius.zero,
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            widget.child,
            Positioned(
              left: 0,
              top: 0,
              height: 72,
              width: 22,
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onHorizontalDragStart: (_) => _dragActive = false,
                onHorizontalDragUpdate: (DragUpdateDetails d) {
                  if (d.delta.dx > 0) {
                    _onDragUpdate(Offset(d.delta.dx, 0));
                  }
                },
                onHorizontalDragEnd: (_) => _onDragEnd(),
                onHorizontalDragCancel: _resetDrag,
              ),
            ),
            Positioned(
              left: 0,
              right: 0,
              top: 0,
              height: 44,
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onVerticalDragStart: (_) => _dragActive = false,
                onVerticalDragUpdate: (DragUpdateDetails d) {
                  if (d.delta.dy > 0) {
                    _onDragUpdate(Offset(0, d.delta.dy));
                  }
                },
                onVerticalDragEnd: (_) => _onDragEnd(),
                onVerticalDragCancel: _resetDrag,
                child: Align(
                  alignment: Alignment.topCenter,
                  child: Padding(
                    padding: EdgeInsets.only(
                      top: MediaQuery.paddingOf(context).top + 6,
                    ),
                    child: Container(
                      width: 40,
                      height: 5,
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: 0.22),
                        borderRadius: BorderRadius.circular(3),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Shared [Hero] tag for board card ↔ full-screen editor.
String memoHeroTag(String memoId) => 'memo_square_hero_$memoId';
