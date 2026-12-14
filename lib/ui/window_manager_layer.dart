import 'package:flutter/material.dart';

import '../data/models.dart';
import 'memo_window_panel.dart';
import 'mobile_memo_editor.dart';
import 'platform_copy.dart';

/// Overlays draggable simulated windows + minimized dock (desktop) and a
/// single full-screen iPhone editor (mobile).
class WindowManagerLayer extends StatelessWidget {
  const WindowManagerLayer({
    required this.bounds,
    required this.memosById,
    required this.windowStackIds,
    required this.windowStates,
    required this.settings,
    required this.onMemoChanged,
    required this.onWindowStateChanged,
    required this.onBringToFront,
    required this.onCloseWindow,
    this.onMobileBackToBoard,
    this.onMobileSwitchMemo,
    this.onMobilePickMemo,
    this.boardMemos = const <MemoSquare>[],
    this.onSafetyPulse,
    super.key,
  });

  final Size bounds;
  final Map<String, MemoSquare> memosById;
  final List<String> windowStackIds;
  final Map<String, MemoWindowState> windowStates;
  final MemoUiSettings settings;
  final ValueChanged<MemoSquare> onMemoChanged;
  final void Function(String id, MemoWindowState state) onWindowStateChanged;
  final ValueChanged<String> onBringToFront;
  final ValueChanged<String> onCloseWindow;

  /// iPhone-only: called when the user wants to dismiss every open window
  /// (Back button, swipe down, or tapping outside the panel).
  final VoidCallback? onMobileBackToBoard;

  /// iPhone-only: swipe left/right on the top bar to move to the adjacent
  /// memo on the board (delta = +1 next, -1 previous).
  final ValueChanged<int>? onMobileSwitchMemo;

  final ValueChanged<String>? onMobilePickMemo;

  final List<MemoSquare> boardMemos;

  final VoidCallback? onSafetyPulse;

  MemoWindowState _clamp(MemoWindowState s) {
    if (PlatformCopy.isAppleMobile) {
      return s.copyWith(
        offsetX: 0,
        offsetY: 0,
        width: bounds.width.clamp(300.0, double.infinity),
        height: bounds.height.clamp(360.0, double.infinity),
        maximized: true,
        minimized: false,
      );
    }
    if (s.maximized) {
      return s.copyWith(
        offsetX: 10,
        offsetY: 10,
        width: (bounds.width - 20).clamp(280.0, double.infinity),
        height: (bounds.height - 20).clamp(220.0, double.infinity),
      );
    }
    final minBar = 52.0;
    final h = s.minimized ? minBar : s.height;
    final maxX = (bounds.width - s.width).clamp(0.0, double.infinity);
    final maxY = (bounds.height - h).clamp(0.0, double.infinity);
    return s.copyWith(
      offsetX: s.offsetX.clamp(0.0, maxX),
      offsetY: s.offsetY.clamp(0.0, maxY),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (PlatformCopy.isAppleMobile) {
      if (windowStackIds.isEmpty) {
        return const SizedBox.shrink();
      }
      // Mobile: only render the top of the stack as a single full-screen panel.
      final topId = windowStackIds.last;
      if (windowStates[topId] == null || memosById[topId] == null) {
        return const SizedBox.shrink();
      }
      return _buildMobileWindow(topId);
    }

    final minimizedIds = windowStackIds
        .where((id) => windowStates[id]?.minimized == true)
        .toList();

    return Stack(
      clipBehavior: Clip.none,
      children: <Widget>[
        for (final id in windowStackIds)
          if (windowStates[id] != null && windowStates[id]!.minimized == false)
            _buildDesktopWindow(id),
        if (minimizedIds.isNotEmpty)
          Positioned(
            left: 12,
            right: 12,
            bottom: 12,
            child: Material(
              elevation: 6,
              borderRadius: BorderRadius.circular(14),
              color: Colors.white.withValues(alpha: 0.94),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: minimizedIds.map((id) {
                    final memo = memosById[id];
                    if (memo == null) {
                      return const SizedBox.shrink();
                    }
                    return ActionChip(
                      avatar: Icon(
                        Icons.note_alt_outlined,
                        size: 18,
                        color: settings.accentColor,
                      ),
                      label: Text(memo.name, overflow: TextOverflow.ellipsis),
                      onPressed: () {
                        final st = windowStates[id];
                        if (st == null) {
                          return;
                        }
                        onWindowStateChanged(id, st.copyWith(minimized: false));
                        onBringToFront(id);
                      },
                    );
                  }).toList(),
                ),
              ),
            ),
          ),
      ],
    );
  }

  Widget _buildMobileWindow(String id) {
    final memo = memosById[id]!;
    return Positioned.fill(
      child: MobileMemoEditor(
        key: ValueKey<String>('mobile_editor_${memo.id}'),
        memo: memo,
        settings: settings,
        onMemoChanged: onMemoChanged,
        onBackToBoard: onMobileBackToBoard,
        onSwitchMemo: onMobileSwitchMemo,
        onPickMemo: onMobilePickMemo,
        boardMemos: boardMemos,
        onSafetyPulse: onSafetyPulse,
      ),
    );
  }

  Widget _buildDesktopWindow(String id) {
    final memo = memosById[id];
    final rawState = windowStates[id];
    if (memo == null || rawState == null) {
      return const SizedBox.shrink();
    }
    final state = _clamp(rawState);

    return Positioned(
      left: state.offsetX,
      top: state.offsetY,
      width: state.width,
      height: state.height,
      child: MemoWindowPanel(
        memo: memo,
        settings: settings,
        onMemoChanged: onMemoChanged,
        onTitleBarPanUpdate: (details) {
          final current = windowStates[id] ?? rawState;
          final next = current.copyWith(
            maximized: false,
            offsetX: current.offsetX + details.delta.dx,
            offsetY: current.offsetY + details.delta.dy,
          );
          onWindowStateChanged(id, _clamp(next));
        },
        onResizeDragUpdate: (details) {
          final current = windowStates[id] ?? rawState;
          final next = current.copyWith(
            maximized: false,
            width: (current.width + details.delta.dx).clamp(
              360.0,
              bounds.width - 12,
            ),
            height: (current.height + details.delta.dy).clamp(
              260.0,
              bounds.height - 12,
            ),
          );
          onWindowStateChanged(id, _clamp(next));
        },
        onMinimize: () {
          final cur = windowStates[id] ?? rawState;
          onWindowStateChanged(id, cur.copyWith(minimized: true));
        },
        onToggleMaximize: () {
          final cur = windowStates[id] ?? rawState;
          if (cur.maximized) {
            onWindowStateChanged(
              id,
              cur.copyWith(
                maximized: false,
                offsetX: cur.restoreOffsetX ?? 80,
                offsetY: cur.restoreOffsetY ?? 80,
                width: cur.restoreWidth ?? 620,
                height: cur.restoreHeight ?? 460,
              ),
            );
          } else {
            onWindowStateChanged(
              id,
              _clamp(
                cur.copyWith(
                  maximized: true,
                  minimized: false,
                  restoreOffsetX: cur.offsetX,
                  restoreOffsetY: cur.offsetY,
                  restoreWidth: cur.width,
                  restoreHeight: cur.height,
                ),
              ),
            );
          }
        },
        onClose: () => onCloseWindow(id),
        onFocus: () => onBringToFront(id),
        onSafetyPulse: onSafetyPulse,
      ),
    );
  }
}
