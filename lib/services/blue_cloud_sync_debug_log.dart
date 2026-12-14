import 'dart:collection';

import 'event_log.dart';

/// Structured lifecycle entry for Blue Cloud sync & typing-protection forensics.
class BlueCloudSyncLogEntry {
  const BlueCloudSyncLogEntry({
    required this.at,
    required this.trigger,
    required this.stage,
    this.noteId,
    this.revision,
    this.attempt,
    this.localEditEpoch,
    this.syncedEditEpoch,
    this.activeTypingProtected,
    this.editedDuringSync,
    this.shouldApplyToEditor,
    this.needsPush,
    this.baseLen,
    this.localLen,
    this.remoteLen,
    this.mergedLen,
    this.reason,
    this.detail,
  });

  final DateTime at;
  final String trigger;
  final String stage;
  final String? noteId;
  final int? revision;
  final int? attempt;
  final int? localEditEpoch;
  final int? syncedEditEpoch;
  final bool? activeTypingProtected;
  final bool? editedDuringSync;
  final bool? shouldApplyToEditor;
  final bool? needsPush;
  final int? baseLen;
  final int? localLen;
  final int? remoteLen;
  final int? mergedLen;
  final String? reason;
  final String? detail;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'at': at.toUtc().toIso8601String(),
        'trigger': trigger,
        'stage': stage,
        if (noteId != null) 'noteId': noteId,
        if (revision != null) 'revision': revision,
        if (attempt != null) 'attempt': attempt,
        if (localEditEpoch != null) 'localEditEpoch': localEditEpoch,
        if (syncedEditEpoch != null) 'syncedEditEpoch': syncedEditEpoch,
        if (activeTypingProtected != null)
          'activeTypingProtected': activeTypingProtected,
        if (editedDuringSync != null) 'editedDuringSync': editedDuringSync,
        if (shouldApplyToEditor != null)
          'shouldApplyToEditor': shouldApplyToEditor,
        if (needsPush != null) 'needsPush': needsPush,
        if (baseLen != null) 'baseLen': baseLen,
        if (localLen != null) 'localLen': localLen,
        if (remoteLen != null) 'remoteLen': remoteLen,
        if (mergedLen != null) 'mergedLen': mergedLen,
        if (reason != null) 'reason': reason,
        if (detail != null) 'detail': detail,
      };

  String toLine() {
    final buf = StringBuffer()
      ..write(at.toUtc().toIso8601String())
      ..write(' [')
      ..write(trigger)
      ..write('] ')
      ..write(stage);
    if (noteId != null) buf.write(' note=$noteId');
    if (revision != null) buf.write(' rev=$revision');
    if (attempt != null) buf.write(' attempt=$attempt');
    if (localEditEpoch != null || syncedEditEpoch != null) {
      buf.write(' epoch=${localEditEpoch ?? '-'}/${syncedEditEpoch ?? '-'}');
    }
    if (activeTypingProtected != null) {
      buf.write(' typingProtected=$activeTypingProtected');
    }
    if (editedDuringSync != null) buf.write(' editedDuring=$editedDuringSync');
    if (shouldApplyToEditor != null) {
      buf.write(' applyEditor=$shouldApplyToEditor');
    }
    if (needsPush != null) buf.write(' needsPush=$needsPush');
    if (baseLen != null ||
        localLen != null ||
        remoteLen != null ||
        mergedLen != null) {
      buf.write(
        ' len(B/L/R/M)=${baseLen ?? '-'}/${localLen ?? '-'}/${remoteLen ?? '-'}/${mergedLen ?? '-'}',
      );
    }
    if (reason != null && reason!.isNotEmpty) buf.write(' reason=$reason');
    if (detail != null && detail!.isNotEmpty) buf.write(' detail=$detail');
    return buf.toString();
  }
}

/// Bounded in-memory ring buffer capturing Blue Cloud sync triggers, CAS retries,
/// and editor reconcile decisions without leaking full note contents.
class BlueCloudSyncDebugLog {
  BlueCloudSyncDebugLog({
    this.maxEntries = 300,
    this.mirrorToEventLog = true,
  });

  static final BlueCloudSyncDebugLog instance = BlueCloudSyncDebugLog();

  final int maxEntries;
  final bool mirrorToEventLog;
  final Queue<BlueCloudSyncLogEntry> _entries = Queue<BlueCloudSyncLogEntry>();

  void record({
    required String trigger,
    required String stage,
    String? noteId,
    int? revision,
    int? attempt,
    int? localEditEpoch,
    int? syncedEditEpoch,
    bool? activeTypingProtected,
    bool? editedDuringSync,
    bool? shouldApplyToEditor,
    bool? needsPush,
    int? baseLen,
    int? localLen,
    int? remoteLen,
    int? mergedLen,
    String? reason,
    String? detail,
    DateTime? at,
  }) {
    final entry = BlueCloudSyncLogEntry(
      at: (at ?? DateTime.now()).toUtc(),
      trigger: trigger,
      stage: stage,
      noteId: noteId,
      revision: revision,
      attempt: attempt,
      localEditEpoch: localEditEpoch,
      syncedEditEpoch: syncedEditEpoch,
      activeTypingProtected: activeTypingProtected,
      editedDuringSync: editedDuringSync,
      shouldApplyToEditor: shouldApplyToEditor,
      needsPush: needsPush,
      baseLen: baseLen,
      localLen: localLen,
      remoteLen: remoteLen,
      mergedLen: mergedLen,
      reason: reason,
      detail: detail,
    );
    _entries.addLast(entry);
    while (_entries.length > maxEntries) {
      _entries.removeFirst();
    }
    if (mirrorToEventLog) {
      EventLog.instance.log(
        'blue_cloud_sync_$stage',
        where: trigger,
        details: <String, Object?>{
          'noteId': ?noteId,
          'rev': ?revision,
          'attempt': ?attempt,
          'reason': ?reason,
          'apply': ?shouldApplyToEditor,
          'push': ?needsPush,
          'detail': ?detail,
        },
      );
    }
  }

  /// Returns entries newest-first, optionally filtered by [noteId], [stage], or [trigger].
  List<BlueCloudSyncLogEntry> entries({
    String? noteId,
    String? stage,
    String? trigger,
    int limit = 100,
  }) {
    final out = <BlueCloudSyncLogEntry>[];
    for (final entry in _entries.toList(growable: false).reversed) {
      if (noteId != null && entry.noteId != noteId) continue;
      if (stage != null && entry.stage != stage) continue;
      if (trigger != null && entry.trigger != trigger) continue;
      out.add(entry);
      if (out.length >= limit) break;
    }
    return out;
  }

  /// Summarizes sync frequency, contention, typing protection hits, and burst storms.
  Map<String, dynamic> summarize({
    Duration burstWindow = const Duration(seconds: 3),
  }) {
    final stageCounts = <String, int>{};
    final reasonCounts = <String, int>{};
    final triggerCounts = <String, int>{};
    var excessiveSyncBursts = 0;
    var antiResurrectCount = 0;
    final recentTriggers = Queue<DateTime>();

    for (final e in _entries) {
      stageCounts[e.stage] = (stageCounts[e.stage] ?? 0) + 1;
      triggerCounts[e.trigger] = (triggerCounts[e.trigger] ?? 0) + 1;
      if (e.reason != null && e.reason!.isNotEmpty) {
        reasonCounts[e.reason!] = (reasonCounts[e.reason!] ?? 0) + 1;
      }
      if (e.stage == 'reconcile_decision' &&
          e.reason == 'anti_resurrect_deleted_unsynced_local') {
        antiResurrectCount += 1;
      }
      if (e.stage == 'sync_started' || e.stage == 'sync_skipped_in_flight') {
        while (recentTriggers.isNotEmpty &&
            e.at.difference(recentTriggers.first) > burstWindow) {
          recentTriggers.removeFirst();
        }
        recentTriggers.addLast(e.at);
        if (recentTriggers.length >= 3) {
          excessiveSyncBursts += 1;
        }
      }
    }

    return <String, dynamic>{
      'totalEntries': _entries.length,
      'totalSyncStarts': stageCounts['sync_started'] ?? 0,
      'skippedInFlight': stageCounts['sync_skipped_in_flight'] ?? 0,
      'reconcileDecisions': stageCounts['reconcile_decision'] ?? 0,
      'editorApplied': stageCounts['editor_applied'] ?? 0,
      'editorDeferred': stageCounts['editor_deferred'] ?? 0,
      'antiResurrectCount': antiResurrectCount,
      'revisionConflicts': stageCounts['revision_conflict'] ?? 0,
      'syncErrors': stageCounts['sync_failed'] ?? 0,
      'excessiveSyncBursts': excessiveSyncBursts,
      'stageCounts': stageCounts,
      'reasonCounts': reasonCounts,
      'triggerCounts': triggerCounts,
    };
  }

  String formatReport({int limit = 50}) {
    final lines = entries(limit: limit).map((e) => e.toLine()).toList();
    if (lines.isEmpty) return '(Blue Cloud sync debug log is empty)';
    return lines.join('\n');
  }

  void clear() => _entries.clear();
}
