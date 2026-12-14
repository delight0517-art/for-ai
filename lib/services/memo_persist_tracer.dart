import 'memo_data_guardian.dart';

/// Records *who* triggered each persist/save path (for data-loss forensics).
class MemoPersistTracer {
  MemoPersistTracer._();

  static String _shortStack() {
    final lines = StackTrace.current.toString().split('\n');
    final useful = lines
        .where((l) => l.contains('package:memo_squares'))
        .take(4)
        .toList();
    if (useful.isEmpty && lines.length > 1) {
      return lines.sublist(1, 4).join(' ← ');
    }
    return useful.join(' ← ');
  }

  static Future<void> trace(
    String operation, {
    int? memoCount,
    int? sessionPeak,
    bool? allowEmpty,
    String? extra,
  }) async {
    final details = <String, Object?>{
      'op': operation,
      'stack': _shortStack(),
    };
    if (memoCount != null) {
      details['memos'] = memoCount;
    }
    if (sessionPeak != null) {
      details['peak'] = sessionPeak;
    }
    if (allowEmpty != null) {
      details['allowEmpty'] = allowEmpty;
    }
    if (extra != null && extra.isNotEmpty) {
      details['note'] = extra;
    }
    await MemoDataGuardian.audit('persist_trace', details: details);
  }
}
