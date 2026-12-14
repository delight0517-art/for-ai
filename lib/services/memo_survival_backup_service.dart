import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../data/memo_backup_code.dart';
import '../data/memo_safety_net.dart';
import 'memo_data_guardian.dart';

/// Mirrors app state to a user-chosen folder outside the sandbox (Isle-style).
/// Default on Mac: `~/Documents/MemoSquare Backup/current.json`.
/// Pick iCloud Drive on iPhone so reinstalls can auto-restore.
class MemoSurvivalBackupService {
  MemoSurvivalBackupService._();

  static const int snapshotVersion = 3;
  static const String folderPrefKey = 'memo_survival_backup_folder_v1';
  static const String lastSyncPrefKey = 'memo_survival_last_sync_v1';
  static const String pendingRestoreNoticeKey =
      'memo_survival_pending_restore_notice_v1';
  static const String _currentFileName = 'current.json';
  static const String _tmpFileName = 'current.json.tmp';

  static bool _safeToSync = false;
  static Timer? _debounce;
  static DateTime? lastSyncAt;
  static bool _snapshotsSubdirOk = true;

  /// iOS File Provider / App Group paths reject subfolders — never crash boot.
  static bool isRestrictedBackupPath(String path) {
    final p = path.toLowerCase();
    return p.contains('file provider storage') ||
        (p.contains('appgroup') && p.contains('containers/shared'));
  }

  static Future<bool> canWriteBackupFolder(Directory dir) async {
    if (isRestrictedBackupPath(dir.path)) {
      return false;
    }
    try {
      if (!await dir.exists()) {
        await dir.create(recursive: true);
      }
      final probe = File('${dir.path}/.memosquare_write_probe');
      await probe.writeAsString('ok', flush: true);
      await probe.delete();
      _snapshotsSubdirOk = true;
      try {
        final snapDir = Directory('${dir.path}/snapshots');
        if (!await snapDir.exists()) {
          await snapDir.create(recursive: true);
        }
      } catch (e) {
        _snapshotsSubdirOk = false;
        unawaited(
          MemoSafetyNet.appendLog(
            'survival: snapshots subdir unavailable (${dir.path}): $e',
          ),
        );
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Drops a broken custom folder (e.g. iCloud File Provider) and uses app-local default.
  static Future<void> resetToDefaultFolderIfBroken() async {
    final prefs = await SharedPreferences.getInstance();
    final custom = prefs.getString(folderPrefKey);
    if (custom == null || custom.trim().isEmpty) {
      return;
    }
    final dir = Directory(custom.trim());
    if (!await canWriteBackupFolder(dir)) {
      await prefs.remove(folderPrefKey);
      unawaited(
        MemoSafetyNet.appendLog(
          'survival: cleared unusable folder pref → ${custom.trim()}',
        ),
      );
    }
  }

  static Future<void> ensureBootstrapped() async {
    await _ensureAndroidDefaultFolderIfNeeded();
    await resetToDefaultFolderIfBroken();
    var dir = await backupDirectory();
    if (!await canWriteBackupFolder(dir)) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(folderPrefKey);
      dir = await defaultBackupDirectory();
      if (!await canWriteBackupFolder(dir)) {
        unawaited(
          MemoSafetyNet.appendLog(
            'survival: bootstrap — no writable folder (continuing without folder backup)',
          ),
        );
        return;
      }
    }
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(lastSyncPrefKey);
    if (raw != null) {
      lastSyncAt = DateTime.tryParse(raw);
    }
  }

  /// Call after [MemoRepository.runStartupMigrations], before UI shows data.
  static Future<MemoBackupPack?> tryAutoRestoreIfLocalEmpty({
    required bool memoV2KeyPresent,
    required int localMemoCount,
  }) async {
    await ensureBootstrapped();
    if (localMemoCount > 0) {
      return null;
    }
    if (memoV2KeyPresent) {
      // User cleared board intentionally — still offer survival if file exists?
      // Isle only auto-restores when local looks "fresh". Treat empty v2 as fresh.
    }
    final file = await _currentFile();
    if (file == null) {
      return null;
    }
    if (!await _snapshotHasMeaningfulData(file)) {
      return null;
    }
    try {
      final raw = await file.readAsString();
      final pack = MemoBackupPack.fromJson(
        jsonDecode(raw) as Map<String, dynamic>,
      );
      if (pack.memos.isEmpty) {
        return null;
      }
      await MemoSafetyNet.appendLog(
        'survival:auto-restore from ${file.path} memos=${pack.memos.length}',
      );
      await MemoDataGuardian.audit(
        'survival_auto_restore',
        details: <String, Object?>{
          'path': file.path,
          'memos': pack.memos.length,
        },
      );
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(pendingRestoreNoticeKey, 'folder');
      return pack;
    } catch (e, st) {
      unawaited(MemoSafetyNet.appendLog('survival:auto-restore failed $e\n$st'));
      return null;
    }
  }

  static Future<bool> consumePendingRestoreNotice() async {
    final prefs = await SharedPreferences.getInstance();
    final flag = prefs.getString(pendingRestoreNoticeKey);
    if (flag == null || flag.isEmpty) {
      return false;
    }
    await prefs.remove(pendingRestoreNoticeKey);
    return true;
  }

  static Future<Directory> defaultBackupDirectory() async {
    if (Platform.isMacOS || Platform.isLinux) {
      final home = Platform.environment['HOME'];
      if (home != null && home.isNotEmpty) {
        return Directory('$home/Documents/MemoSquare Backup');
      }
    }
    if (Platform.isWindows) {
      final profile = Platform.environment['USERPROFILE'];
      if (profile != null && profile.isNotEmpty) {
        return Directory('$profile\\Documents\\MemoSquare Backup');
      }
    }
    if (Platform.isAndroid) {
      final ext = await getExternalStorageDirectory();
      if (ext != null) {
        return Directory('${ext.path}/MemoSquare Backup');
      }
    }
    final docs = await getApplicationDocumentsDirectory();
    return Directory('${docs.path}/MemoSquare Backup');
  }

  static Future<Directory> backupDirectory() async {
    final prefs = await SharedPreferences.getInstance();
    final custom = prefs.getString(folderPrefKey);
    if (custom != null && custom.trim().isNotEmpty) {
      return Directory(custom.trim());
    }
    return defaultBackupDirectory();
  }

  static Future<void> setBackupFolder(String path) async {
    final trimmed = path.trim();
    if (isRestrictedBackupPath(trimmed)) {
      throw StateError(
        'That folder is read-only on iPhone. In Files, open iCloud Drive '
        'and choose or create a MemoSquare folder there.',
      );
    }
    final dir = Directory(trimmed);
    if (!await canWriteBackupFolder(dir)) {
      throw StateError(
        'MemoSquare cannot write to that folder. Pick iCloud Drive → MemoSquare '
        '(not File Provider Storage/Backup).',
      );
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(folderPrefKey, trimmed);
    await syncNow();
  }

  static Future<String?> pickBackupFolder() async {
    final picked = await FilePicker.platform.getDirectoryPath(
      dialogTitle:
          'MemoSquare backup (iCloud Drive/MemoSquare — not File Provider Storage)',
    );
    if (picked == null || picked.isEmpty) {
      return null;
    }
    await setBackupFolder(picked);
    return picked;
  }

  static Future<void> openBackupFolderInFinder() async {
    final dir = await backupDirectory();
    await ensureBootstrapped();
    if (Platform.isMacOS) {
      await Process.run('open', <String>[dir.path]);
    } else if (Platform.isWindows) {
      await Process.run('explorer', <String>[dir.path]);
    } else if (Platform.isLinux) {
      await Process.run('xdg-open', <String>[dir.path]);
    }
  }

  static String get platformSurvivalHint {
    if (Platform.isMacOS || Platform.isWindows || Platform.isLinux) {
      return 'Mac/PC: default backup lives in Documents/MemoSquare Backup and '
          'survives app deletion. Use “Change folder” to point at iCloud Drive '
          'for the same file on iPhone and Mac.';
    }
    if (Platform.isAndroid) {
      return 'Android: default is app external storage. For reinstall survival, '
          'use “Change folder” and pick Downloads or Google Drive.';
    }
    return 'iPhone: deleting the app clears the sandbox. Use “Change folder” and '
        'pick an iCloud Drive folder — the same path on Mac syncs via iCloud.';
  }

  static void markReadyForSync() {
    _safeToSync = true;
  }

  static void onDataChanged() {
    if (!_safeToSync) {
      return;
    }
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 800), () {
      unawaited(syncNow());
    });
  }

  static Future<void> syncNow({String? jsonPayload}) async {
    if (!_safeToSync && jsonPayload == null) {
      return;
    }
    final payload = jsonPayload ?? _pendingPayload;
    if (payload == null || payload.trim().isEmpty) {
      return;
    }
    final incomingCount = MemoDataGuardian.memoCountInPayload(payload);
    if (incomingCount == 0) {
      final existing = await _currentFile();
      if (existing != null && await _snapshotHasMeaningfulData(existing)) {
        await MemoDataGuardian.audit(
          'survival_sync_blocked',
          details: <String, Object?>{
            'reason': 'empty_would_clobber_nonempty_folder_backup',
          },
        );
        unawaited(
          MemoSafetyNet.appendLog(
            'survival:sync skipped (would overwrite folder backup with empty)',
          ),
        );
        return;
      }
    }
    try {
      await ensureBootstrapped();
      final dir = await backupDirectory();
      final current = File('${dir.path}/$_currentFileName');
      final tmp = File('${dir.path}/$_tmpFileName');
      final map = jsonDecode(payload) as Map<String, dynamic>;
      map['snapshot_version'] = snapshotVersion;
      map['backup_app'] = 'memo_square';
      final encoded = const JsonEncoder.withIndent('  ').convert(map);
      await tmp.writeAsString(encoded);
      if (await current.exists()) {
        await current.delete();
      }
      await tmp.rename(current.path);
      lastSyncAt = DateTime.now();
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(lastSyncPrefKey, lastSyncAt!.toIso8601String());
      await _writeDailySnapshotIfNeeded(encoded, dir);
      unawaited(
        MemoSafetyNet.appendLog('survival:synced → ${current.path}'),
      );
    } catch (e, st) {
      unawaited(
        MemoSafetyNet.appendLog('survival:sync failed $e\n$st'),
      );
    }
  }

  static String? _pendingPayload;

  /// Latest board JSON from [MemoSquaresHome] — set before [syncNow].
  static void stagePayload(String jsonPayload) {
    _pendingPayload = jsonPayload;
  }

  static Future<File?> _currentFile() async {
    final dir = await backupDirectory();
    final f = File('${dir.path}/$_currentFileName');
    if (await f.exists()) {
      return f;
    }
    return null;
  }

  static Future<Directory> snapshotsDirectory() async {
    final dir = await backupDirectory();
    return Directory('${dir.path}/snapshots');
  }

  static Future<bool> _snapshotHasMeaningfulData(File file) async {
    try {
      final m = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      final memos = m['memos'];
      if (memos is List && memos.isNotEmpty) {
        return true;
      }
      final trash = m['trash'];
      return trash is List && trash.isNotEmpty;
    } catch (_) {
      return false;
    }
  }

  static Future<void> _writeDailySnapshotIfNeeded(
    String encoded,
    Directory dir,
  ) async {
    if (!_snapshotsSubdirOk) {
      return;
    }
    final snapDir = Directory('${dir.path}/snapshots');
    try {
      if (!await snapDir.exists()) {
        await snapDir.create(recursive: true);
      }
    } catch (e) {
      _snapshotsSubdirOk = false;
      unawaited(
        MemoSafetyNet.appendLog('survival: daily snapshot skipped: $e'),
      );
      return;
    }
    final day = DateTime.now();
    final name =
        'snapshot_${day.year}-${day.month.toString().padLeft(2, '0')}-${day.day.toString().padLeft(2, '0')}.json';
    final file = File('${snapDir.path}/$name');
    if (!await file.exists()) {
      await file.writeAsString(encoded);
    }
  }

  static Future<MemoBackupPack> restorePackFromFolder() async {
    final file = await _currentFile();
    if (file == null) {
      throw StateError('No current.json in the backup folder.');
    }
    final raw = await file.readAsString();
    return MemoBackupPack.fromJson(jsonDecode(raw) as Map<String, dynamic>);
  }

  static Future<String> backupFolderLabel() async {
    final dir = await backupDirectory();
    return dir.path;
  }

  static const _androidDefaultFolderKey = 'memo_survival_android_default_v1';

  static Future<void> _ensureAndroidDefaultFolderIfNeeded() async {
    if (!Platform.isAndroid) {
      return;
    }
    final prefs = await SharedPreferences.getInstance();
    if (prefs.getString(folderPrefKey)?.trim().isNotEmpty == true) {
      return;
    }
    if (prefs.getString(_androidDefaultFolderKey) == '1') {
      return;
    }
    final ext = await getExternalStorageDirectory();
    if (ext == null) {
      return;
    }
    final dir = Directory('${ext.path}/MemoSquare Backup');
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    await prefs.setString(folderPrefKey, dir.path);
    await prefs.setString(_androidDefaultFolderKey, '1');
    unawaited(MemoSafetyNet.appendLog('survival:android default → ${dir.path}'));
  }

  @visibleForTesting
  static void resetForTests() {
    _safeToSync = false;
    _debounce?.cancel();
    _debounce = null;
    _pendingPayload = null;
    lastSyncAt = null;
  }
}
