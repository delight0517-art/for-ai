import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../services/app_build_identity.dart';
import '../services/memo_data_guardian.dart';
import 'models.dart';

/// Local rotating snapshots + autosave (independent of SharedPreferences flush).
class RecoveryOffer {
  RecoveryOffer({
    required this.memos,
    required this.sourceLabel,
    this.modified,
  });

  final List<MemoSquare> memos;
  final String sourceLabel;
  final DateTime? modified;
}

/// One rotating snapshot file on disk (newest first in [listTimedSnapshots]).
class TimedSnapshotSummary {
  TimedSnapshotSummary({
    required this.absolutePath,
    required this.modified,
    required this.displayName,
  });

  final String absolutePath;
  final DateTime modified;
  final String displayName;
}

/// Disk safety net under application support (`memo_data/`).
class MemoSafetyNet {
  MemoSafetyNet._();

  static const int maxRotatingSnapshots = 5;
  static const String dataFolderName = 'memo_data';
  static const String snapshotsSubdir = 'snapshots';
  static const String logFileName = 'backup_recovery.log';

  /// Tests only: redirect [ _memoDataDir] to a temp folder.
  @visibleForTesting
  static Directory? debugMemoDataRoot;

  /// Serializes all disk writes — concurrent lifecycle + pulse + flush caused
  /// PathNotFoundException races on iOS (delete/rename interleaving).
  static Future<void> _writeQueue = Future<void>.value();

  static Future<T> _runSerialized<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _writeQueue = _writeQueue.then((_) async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  static Future<Directory> _memoDataDir() async {
    final Directory base;
    if (debugMemoDataRoot != null) {
      base = debugMemoDataRoot!;
    } else {
      base = await getApplicationSupportDirectory();
    }
    final dir = Directory('${base.path}/$dataFolderName');
    if (!dir.existsSync()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  /// Writes [autosave_latest.json] and a timestamped snapshot; keeps last
  /// [maxRotatingSnapshots] snapshot files by modification time.
  ///
  /// Returns `null` when an **empty** payload would overwrite a non-empty
  /// on-disk backup (data-loss guard).
  static Future<String?> writeAutosaveAndRotateSnapshots(
    String jsonPayload, {
    bool allowEmptyOverwrite = false,
  }) {
    return _runSerialized(() async {
      final incomingCount = MemoDataGuardian.memoCountInPayload(jsonPayload);
      if (!allowEmptyOverwrite && incomingCount == 0) {
        final existing = await findBestRecoveryOffer();
        if (existing != null && existing.memos.isNotEmpty) {
          await MemoDataGuardian.audit(
            'snapshot_blocked',
            details: <String, Object?>{
              'reason': 'empty_would_clobber_nonempty_backup',
              'existingMemos': existing.memos.length,
              'source': existing.sourceLabel,
            },
          );
          return File(
            '${(await _memoDataDir()).path}/autosave_latest.json',
          ).path;
        }
      }

      final root = await _memoDataDir();
      final autosave = File('${root.path}/autosave_latest.json');
      await _writeTextAtomicallyImpl(autosave, jsonPayload);

      final snapDir = Directory('${root.path}/$snapshotsSubdir');
      if (!snapDir.existsSync()) {
        await snapDir.create(recursive: true);
      }
      // Only rotate a new snapshot when there is real content — empty boards
      // should not consume a precious rotating slot.
      if (incomingCount > 0) {
        final stamp = DateTime.now().toIso8601String().replaceAll(':', '-');
        final snap = File('${snapDir.path}/snapshot_$stamp.json');
        await _writeTextAtomicallyImpl(snap, jsonPayload);

        final snaps =
            snapDir
                .listSync()
                .whereType<File>()
                .where((f) => f.path.endsWith('.json'))
                .toList()
              ..sort(
                (a, b) => b.statSync().modified.compareTo(a.statSync().modified),
              );
        while (snaps.length > maxRotatingSnapshots) {
          try {
            final f = snaps.removeLast();
            await f.delete();
          } catch (_) {
            break;
          }
        }
      }

      await MemoDataGuardian.audit(
        'snapshot_written',
        details: <String, Object?>{
          'memoCount': incomingCount,
          'path': autosave.path,
        },
      );
      return autosave.path;
    });
  }

  static Future<void> writeTextAtomically(File file, String contents) =>
      _runSerialized(() => _writeTextAtomicallyImpl(file, contents));

  /// Caller must hold the write queue ([writeAutosaveAndRotateSnapshots]) or
  /// invoke via [writeTextAtomically].
  static Future<void> _writeTextAtomicallyImpl(File file, String contents) async {
    final parent = file.parent;
    if (!parent.existsSync()) {
      await parent.create(recursive: true);
    }
    final uniqueTmp = File(
      '${file.path}.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    try {
      await uniqueTmp.writeAsString(contents, flush: true);
      if (!uniqueTmp.existsSync() || uniqueTmp.lengthSync() == 0) {
        throw StateError('temp write empty for ${file.path}');
      }
      if (file.existsSync()) {
        try {
          await file.delete();
        } on FileSystemException catch (e) {
          // ENOENT on delete is fine — target already absent.
          if (e.osError?.errorCode != 2) {
            rethrow;
          }
        }
      }
      await uniqueTmp.rename(file.path);
    } catch (e, st) {
      await MemoDataGuardian.audit(
        'atomic_write_fail',
        details: <String, Object?>{
          'path': file.path,
          'error': e.toString(),
        },
      );
      // Last resort: direct write so we do not leave the user with nothing.
      try {
        await file.writeAsString(contents, flush: true);
      } catch (e2, st2) {
        await appendLog('atomic_write failed $e\n$st\nfallback $e2\n$st2');
        rethrow;
      }
    } finally {
      if (uniqueTmp.existsSync()) {
        try {
          await uniqueTmp.delete();
        } catch (_) {}
      }
      final staleFixed = File('${file.path}.tmp');
      if (staleFixed.existsSync()) {
        try {
          await staleFixed.delete();
        } catch (_) {}
      }
    }
  }

  static Future<void> appendLog(String message) async {
    try {
      final root = await _memoDataDir();
      final log = File('${root.path}/$logFileName');
      final stamp = DateTime.now().toIso8601String();
      final tag = AppBuildIdentity.instance.logTag;
      await log.writeAsString(
        '[$stamp] $tag $message\n',
        mode: FileMode.append,
        flush: true,
      );
    } catch (_) {}
  }

  static Future<String> logFilePath() async {
    final root = await _memoDataDir();
    return '${root.path}/$logFileName';
  }

  static Future<String> readLogTail({int maxChars = 12000}) async {
    try {
      final log = File(await logFilePath());
      if (!log.existsSync()) {
        return 'No performance log has been written yet.';
      }
      final raw = await log.readAsString();
      if (raw.length <= maxChars) {
        return raw;
      }
      return raw.substring(raw.length - maxChars);
    } catch (e) {
      return 'Could not read performance log: $e';
    }
  }

  /// Picks the newest readable backup (autosave, rotating snapshots, then
  /// legacy macOS paths from older builds).
  static Future<RecoveryOffer?> findBestRecoveryOffer() async {
    final candidates = <_Candidate>[];

    void addIfValid(File file, String label) {
      try {
        if (!file.existsSync()) {
          return;
        }
        final stat = file.statSync();
        final raw = file.readAsStringSync();
        final memos = _tryParseMemos(raw);
        if (memos == null || memos.isEmpty) {
          return;
        }
        candidates.add(
          _Candidate(memos: memos, modified: stat.modified, label: label),
        );
      } catch (_) {}
    }

    try {
      final root = await _memoDataDir();
      addIfValid(
        File('${root.path}/autosave_latest.json'),
        'autosave (latest)',
      );
      final snapDir = Directory('${root.path}/$snapshotsSubdir');
      if (snapDir.existsSync()) {
        for (final entity in snapDir.listSync().whereType<File>()) {
          if (entity.path.endsWith('.json')) {
            final name = entity.uri.pathSegments.isNotEmpty
                ? entity.uri.pathSegments.last
                : entity.path;
            addIfValid(entity, name);
          }
        }
      }
    } catch (_) {}

    if (Platform.isMacOS) {
      final home = Platform.environment['HOME'];
      if (home != null && home.isNotEmpty) {
        const legacy = <String>[
          'MemoSquare/autosave_latest.json',
          'MemoSky/autosave_latest.json',
        ];
        for (final rel in legacy) {
          addIfValid(
            File('$home/Library/Application Support/$rel'),
            'legacy backup ($rel)',
          );
        }
      }
    }

    if (candidates.isEmpty) {
      return null;
    }
    candidates.sort((a, b) => b.modified.compareTo(a.modified));
    final best = candidates.first;
    return RecoveryOffer(
      memos: best.memos,
      modified: best.modified,
      sourceLabel: best.label,
    );
  }

  /// Newest timed snapshots (same five kept by [writeAutosaveAndRotateSnapshots]).
  static Future<List<TimedSnapshotSummary>> listTimedSnapshots({
    int limit = 5,
  }) async {
    final out = <TimedSnapshotSummary>[];
    try {
      final root = await _memoDataDir();
      final snapDir = Directory('${root.path}/$snapshotsSubdir');
      if (!snapDir.existsSync()) {
        return out;
      }
      final files =
          snapDir
              .listSync()
              .whereType<File>()
              .where((File f) => f.path.endsWith('.json'))
              .toList()
            ..sort(
              (a, b) => b.statSync().modified.compareTo(a.statSync().modified),
            );
      for (final f in files.take(limit)) {
        final stat = f.statSync();
        final name = f.uri.pathSegments.isNotEmpty
            ? f.uri.pathSegments.last
            : f.path;
        out.add(
          TimedSnapshotSummary(
            absolutePath: f.path,
            modified: stat.modified,
            displayName: name,
          ),
        );
      }
    } catch (_) {}
    return out;
  }

  static Future<String> readSnapshotPayload(String absolutePath) async {
    return File(absolutePath).readAsString();
  }

  static List<MemoSquare>? _tryParseMemos(String raw) {
    try {
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      final memosRaw = decoded['memos'];
      if (memosRaw is! List || memosRaw.isEmpty) {
        return null;
      }
      return memosRaw
          .whereType<Map>()
          .map((m) => MemoSquare.fromJson(Map<String, dynamic>.from(m)))
          .toList();
    } catch (_) {
      return null;
    }
  }
}

class _Candidate {
  _Candidate({
    required this.memos,
    required this.modified,
    required this.label,
  });

  final List<MemoSquare> memos;
  final DateTime modified;
  final String label;
}
