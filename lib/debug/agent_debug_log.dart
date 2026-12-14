import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../data/memo_safety_net.dart';

/// Debug-session NDJSON (Cursor) + device-visible [MemoSafetyNet] lines.
final String kAgentDebugLogPath =
    Platform.environment['FOR_AI_DEBUG_LOG_PATH'] ??
    '${Directory.systemTemp.path}/for-ai-debug-630001.log';
const String kAgentDebugSessionId = '630001';

void agentDebugLog({
  required String hypothesisId,
  required String location,
  required String message,
  Map<String, Object?> data = const <String, Object?>{},
  String runId = 'pre-fix',
}) {
  final payload = <String, Object?>{
    'sessionId': kAgentDebugSessionId,
    'hypothesisId': hypothesisId,
    'location': location,
    'message': message,
    'data': data,
    'timestamp': DateTime.now().millisecondsSinceEpoch,
    'runId': runId,
  };
  final line = jsonEncode(payload);
  unawaited(MemoSafetyNet.appendLog('debug630: $line'));
  try {
    File(kAgentDebugLogPath).writeAsStringSync(
      '$line\n',
      mode: FileMode.append,
    );
  } catch (_) {
    // iPhone cannot write Mac workspace path — MemoSafetyNet line is enough.
  }
}
