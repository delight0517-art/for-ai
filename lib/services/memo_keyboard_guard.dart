import 'dart:async';

import '../data/memo_safety_net.dart';

/// Detects keyboard show→hide within a short window (accidental memo close,
/// pull handle, Board tap) and writes `keyboard:ANOMALY` to the performance log.
class MemoKeyboardGuard {
  MemoKeyboardGuard._();

  static final MemoKeyboardGuard instance = MemoKeyboardGuard._();

  static const Duration instantDismissThreshold = Duration(milliseconds: 1200);
  static const Duration blockCloseAfterShow = Duration(seconds: 2);

  DateTime? _lastShowAt;
  String? _lastShowTarget;
  int _sessionAnomalyCount = 0;
  String? _lastAnomalySummary;

  int get sessionAnomalyCount => _sessionAnomalyCount;
  String? get lastAnomalySummary => _lastAnomalySummary;

  void recordShow({required String target, String? memoId}) {
    _lastShowAt = DateTime.now();
    _lastShowTarget = target;
    unawaited(
      MemoSafetyNet.appendLog(
        'keyboard:show target=$target memo=${memoId ?? "?"}',
      ),
    );
  }

  void recordHide({required String reason, String? memoId, String? caller}) {
    final now = DateTime.now();
    if (_lastShowAt != null) {
      final ms = now.difference(_lastShowAt!).inMilliseconds;
      if (ms < instantDismissThreshold.inMilliseconds) {
        _sessionAnomalyCount++;
        _lastAnomalySummary =
            'Keyboard dismissed ${ms}ms after opening ($_lastShowTarget) '
            '→ reason=$reason';
        unawaited(
          MemoSafetyNet.appendLog(
            'keyboard:ANOMALY instantDismiss ms=$ms target=$_lastShowTarget '
            'reason=$reason memo=${memoId ?? "?"} caller=${caller ?? "?"}',
          ),
        );
      }
    }
    unawaited(
      MemoSafetyNet.appendLog(
        'keyboard:hide reason=$reason memo=${memoId ?? "?"}',
      ),
    );
  }

  /// Blocks leaving the memo editor right after the keyboard was shown.
  bool shouldBlockEditorClose({bool forced = false}) {
    if (forced) {
      return false;
    }
    if (_lastShowAt == null) {
      return false;
    }
    return DateTime.now().difference(_lastShowAt!) < blockCloseAfterShow;
  }

  List<String> anomalyLinesFromLogTail(String tail) {
    return tail
        .split('\n')
        .where((line) => line.contains('keyboard:ANOMALY'))
        .toList();
  }
}

/// Survives short widget rebuilds while renaming a memo title on iPhone.
class MemoEditorSession {
  MemoEditorSession._();

  static String? titleEditMemoId;
  static bool consumeTitleEdit(String memoId) {
    if (titleEditMemoId == memoId) {
      titleEditMemoId = null;
      return true;
    }
    return false;
  }

  static void markTitleEditing(String memoId) {
    titleEditMemoId = memoId;
  }

  static void clearTitleEditing(String memoId) {
    if (titleEditMemoId == memoId) {
      titleEditMemoId = null;
    }
  }
}
