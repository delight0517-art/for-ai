import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import 'app_build_identity.dart';

/// Structured audit trail for data-loss investigations (Logos / Data Sentinel).
///
/// Every suspicious persist, blocked empty write, cloud merge, and recovery
/// attempt is appended to `memo_data/data_guardian_audit.log` alongside the
/// human-readable [MemoSafetyNet] recovery log.
class MemoDataGuardian {
  MemoDataGuardian._();

  static const String logFileName = 'data_guardian_audit.log';

  /// Tests only: same folder as [MemoSafetyNet.debugMemoDataRoot].
  @visibleForTesting
  static Directory? debugMemoDataRoot;

  static Future<Directory> _guardianDir() async {
    final Directory base;
    if (debugMemoDataRoot != null) {
      base = debugMemoDataRoot!;
    } else {
      base = await getApplicationSupportDirectory();
    }
    final dir = Directory('${base.path}/memo_data');
    if (!dir.existsSync()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  static Future<String> auditLogPath() async {
    final dir = await _guardianDir();
    return '${dir.path}/$logFileName';
  }

  static Future<String> readAuditTail({int maxChars = 12000}) async {
    try {
      final log = File(await auditLogPath());
      if (!log.existsSync()) {
        return 'No data-guardian audit entries yet.';
      }
      final raw = await log.readAsString();
      if (raw.length <= maxChars) {
        return raw;
      }
      return raw.substring(raw.length - maxChars);
    } catch (e) {
      return 'Could not read audit log: $e';
    }
  }

  /// [kind] examples: `persist_blocked`, `snapshot_blocked`, `icloud_pull_skip`,
  /// `icloud_upload_skip`, `recovery_offered`, `merge_applied`, `atomic_write_fail`.
  static Future<void> audit(
    String kind, {
    Map<String, Object?> details = const <String, Object?>{},
  }) async {
    try {
      final file = File(await auditLogPath());
      final stamp = DateTime.now().toIso8601String();
      final tag = AppBuildIdentity.instance.logTag;
      final extras = details.isEmpty
          ? ''
          : ' ${details.entries.map((e) => '${e.key}=${e.value}').join(' ')}';
      await file.writeAsString(
        '[$stamp] $tag [$kind]$extras\n',
        mode: FileMode.append,
        flush: true,
      );
    } catch (_) {}
  }

  /// Parses memo count from a backup JSON payload string.
  static int memoCountInPayload(String jsonPayload) {
    try {
      final decoded = jsonDecode(jsonPayload) as Map<String, dynamic>;
      final memos = decoded['memos'];
      if (memos is! List) {
        return 0;
      }
      return memos.length;
    } catch (_) {
      return -1;
    }
  }
}
