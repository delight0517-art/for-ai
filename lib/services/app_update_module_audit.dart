import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../data/for_ai_note_store.dart';

/// Keep these stable IDs in sync with the user-facing For AI feature modules.
/// Remove an ID when the feature is retired so the next Mac launch records it.
const List<String> kForAiFeatureModuleIds = [
  'for_ai.account_router_settings',
  'for_ai.blue_cloud_sync',
  'for_ai.diagnostic_feedback',
  'for_ai.mac_notes',
  'for_ai.request_editor',
];

const List<String> kForAiBuild204ModuleIds = [
  'for_ai.account_router_settings',
  'for_ai.blue_cloud_sync',
  'for_ai.diagnostic_feedback',
  'for_ai.mac_notes',
  'for_ai.request_editor',
];

class AppUpdateModuleAuditResult {
  final bool upgraded;
  final List<String> removedModuleIds;
  final bool noteWritten;

  const AppUpdateModuleAuditResult({
    required this.upgraded,
    required this.removedModuleIds,
    required this.noteWritten,
  });
}

/// Compares the installed build's feature manifest with its previous launch.
/// Removed features are recorded in a dedicated For AI note; existing notes
/// and TODO completion states are never changed.
class AppUpdateModuleAudit {
  static const _snapshotKey = 'for_ai_feature_module_snapshot_v1';
  static const baselineVersion = '1.2.0';
  static const baselineBuildNumber = '204';
  static const baselineModuleIds = kForAiBuild204ModuleIds;

  static Future<AppUpdateModuleAuditResult> recordMacStartup(
    PackageInfo packageInfo,
  ) async {
    if (!Platform.isMacOS) {
      return const AppUpdateModuleAuditResult(
        upgraded: false,
        removedModuleIds: [],
        noteWritten: false,
      );
    }
    return recordBuildTransition(
      version: packageInfo.version,
      buildNumber: packageInfo.buildNumber,
      currentModuleIds: kForAiFeatureModuleIds,
      now: DateTime.now(),
    );
  }

  @visibleForTesting
  static Future<AppUpdateModuleAuditResult> recordBuildTransition({
    required String version,
    required String buildNumber,
    required List<String> currentModuleIds,
    DateTime? now,
    String seedVersion = baselineVersion,
    String seedBuildNumber = baselineBuildNumber,
    List<String> seedModuleIds = baselineModuleIds,
  }) async {
    final currentBuild = int.tryParse(buildNumber);
    if (version.trim().isEmpty || currentBuild == null || currentBuild < 0) {
      return const AppUpdateModuleAuditResult(
        upgraded: false,
        removedModuleIds: [],
        noteWritten: false,
      );
    }

    final modules = _normalizeModuleIds(currentModuleIds);
    if (modules.isEmpty) {
      return const AppUpdateModuleAuditResult(
        upgraded: false,
        removedModuleIds: [],
        noteWritten: false,
      );
    }

    final prefs = await SharedPreferences.getInstance();
    final rawSnapshot = prefs.getString(_snapshotKey);
    final storedSnapshot = _decodeSnapshot(rawSnapshot);
    final isFirstObservation = storedSnapshot == null;
    final previousVersion =
        storedSnapshot?['version'] as String? ?? seedVersion;
    final previousBuildText =
        storedSnapshot?['buildNumber'] as String? ?? seedBuildNumber;
    final previousBuild = int.tryParse(previousBuildText);
    final previousModules = _normalizeModuleIds(
      (storedSnapshot?['moduleIds'] as List<dynamic>?)
              ?.map((item) => item.toString())
              .toList() ??
          seedModuleIds,
    );

    if (previousBuild == null) {
      return const AppUpdateModuleAuditResult(
        upgraded: false,
        removedModuleIds: [],
        noteWritten: false,
      );
    }

    // Seed the currently installed baseline without inventing an update event.
    if (isFirstObservation && currentBuild <= previousBuild) {
      await _saveSnapshot(
        prefs,
        version,
        buildNumber,
        modules,
        now ?? DateTime.now(),
      );
      return const AppUpdateModuleAuditResult(
        upgraded: false,
        removedModuleIds: [],
        noteWritten: false,
      );
    }

    // A rollback or same-build launch cannot establish a newer feature state.
    if (currentBuild <= previousBuild) {
      return const AppUpdateModuleAuditResult(
        upgraded: false,
        removedModuleIds: [],
        noteWritten: false,
      );
    }

    final removed =
        previousModules.where((id) => !modules.contains(id)).toList()..sort();
    final timestamp = (now ?? DateTime.now()).toLocal();
    var noteWritten = false;
    if (removed.isNotEmpty) {
      final eventId = '$previousBuildText->$buildNumber';
      final entry = [
        '<!-- for-ai-update:$eventId -->',
        '## For AI 업데이트 모듈 검토 · ${timestamp.toIso8601String()}',
        '- 변경: v$previousVersion+$previousBuildText → v$version+$buildNumber',
        '- 사용 종료된 기능 모듈: ${removed.join(', ')}',
        '- 조치: 관련 작업을 중단·대체 검토 대상으로 남깁니다. 기존 TODO 완료 상태는 자동 변경하지 않았습니다.',
      ].join('\n');
      noteWritten = await ForAiNoteStore.appendUpdateAudit(
        entry: entry,
        now: timestamp,
      );
      if (!noteWritten) {
        return AppUpdateModuleAuditResult(
          upgraded: true,
          removedModuleIds: removed,
          noteWritten: false,
        );
      }
    }

    await _saveSnapshot(prefs, version, buildNumber, modules, timestamp);
    return AppUpdateModuleAuditResult(
      upgraded: true,
      removedModuleIds: removed,
      noteWritten: noteWritten,
    );
  }

  static List<String> _normalizeModuleIds(Iterable<String> ids) =>
      ids.map((id) => id.trim()).where((id) => id.isNotEmpty).toSet().toList()
        ..sort();

  static Map<String, dynamic>? _decodeSnapshot(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      if (decoded['buildNumber'] is! String ||
          decoded['version'] is! String ||
          decoded['moduleIds'] is! List) {
        return null;
      }
      return decoded;
    } on Object {
      return null;
    }
  }

  static Future<void> _saveSnapshot(
    SharedPreferences prefs,
    String version,
    String buildNumber,
    List<String> modules,
    DateTime now,
  ) async {
    await prefs.setString(
      _snapshotKey,
      jsonEncode({
        'version': version,
        'buildNumber': buildNumber,
        'moduleIds': modules,
        'observedAt': now.toUtc().toIso8601String(),
      }),
    );
  }
}
