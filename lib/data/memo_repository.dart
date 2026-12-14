import 'dart:async';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../services/memo_data_guardian.dart';
import '../services/memo_persist_tracer.dart';
import 'memo_safety_net.dart';
export 'memo_safety_net.dart' show RecoveryOffer, TimedSnapshotSummary;

import 'models.dart';

/// Result of loading memo list from preferences (see [MemoRepository.loadMemosWithOutcome]).
class MemoLoadOutcome {
  const MemoLoadOutcome({
    required this.memos,
    required this.memoV2StorageKeyPresent,
    required this.localDataCorrupted,
  });

  final List<MemoSquare> memos;

  /// True after the user (or migration) has ever written the v2 memo list key.
  /// Distinct from "list is empty": `[]` still counts as present.
  final bool memoV2StorageKeyPresent;
  final bool localDataCorrupted;
}

class MemoRepository {
  MemoRepository._();

  static const String dataSchemaVersionKey = 'memo_squares_data_schema_v1';
  static const int currentDataSchemaVersion = 1;

  static const String memoKeyV2 = 'memo_squares_v2';
  static const String memoKeyV1 = 'memo_squares_v1';
  static const String windowStatesKey = 'memo_window_states_v1';
  static const String windowOrderKey = 'memo_window_order_v1';
  static const String settingsKeyV2 = 'memo_ui_settings_v2';
  static const String settingsKeyV1 = 'memo_ui_settings_v1';

  /// When true, home grid uses [_memos] list order; when false, sorts by
  /// [MemoSquare.updatedAtIso] (most recently edited first).
  static const String boardSortManualKey = 'memo_board_sort_manual_v1';

  static Future<bool> loadBoardSortManual() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(boardSortManualKey) ?? false;
  }

  static Future<void> saveBoardSortManual(bool manual) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(boardSortManualKey, manual);
  }

  /// Runs before reads: copies legacy v1 prefs into v2 without deleting v1.
  static Future<void> runStartupMigrations() async {
    final prefs = await SharedPreferences.getInstance();
    var version = prefs.getInt(dataSchemaVersionKey) ?? 0;
    if (version < 1) {
      await _migrateToSchema1(prefs);
      version = 1;
      await prefs.setInt(dataSchemaVersionKey, currentDataSchemaVersion);
    }
  }

  static Future<void> _migrateToSchema1(SharedPreferences prefs) async {
    if (!prefs.containsKey(memoKeyV2)) {
      final v1 = prefs.getStringList(memoKeyV1);
      if (v1 != null && v1.isNotEmpty) {
        await prefs.setStringList(memoKeyV2, v1);
      }
    }
    if (!prefs.containsKey(settingsKeyV2)) {
      final s1 = prefs.getString(settingsKeyV1);
      if (s1 != null && s1.isNotEmpty) {
        await prefs.setString(settingsKeyV2, s1);
      }
    }
  }

  static Future<MemoLoadOutcome> loadMemosWithOutcome() async {
    final prefs = await SharedPreferences.getInstance();
    var corrupted = false;
    var memos = <MemoSquare>[];
    try {
      memos = await loadMemos();
    } catch (_) {
      corrupted = true;
    }
    final v2Present = prefs.containsKey(memoKeyV2);
    return MemoLoadOutcome(
      memos: memos,
      memoV2StorageKeyPresent: v2Present,
      localDataCorrupted: corrupted,
    );
  }

  static Future<List<MemoSquare>> loadMemos() async {
    final prefs = await SharedPreferences.getInstance();
    var raw = prefs.getStringList(memoKeyV2);
    if (raw == null || raw.isEmpty) {
      raw = prefs.getStringList(memoKeyV1);
      if (raw != null && raw.isNotEmpty) {
        await prefs.setStringList(memoKeyV2, raw);
      }
    }
    raw ??= <String>[];
    return raw
        .map(
          (item) =>
              MemoSquare.fromJson(jsonDecode(item) as Map<String, dynamic>),
        )
        .toList();
  }

  /// Latest safety-net backup on disk (autosave + rotating snapshots + legacy paths).
  static Future<RecoveryOffer?> tryFindRecoveryOffer() =>
      MemoSafetyNet.findBestRecoveryOffer();

  static Future<String?> persistSafetyNetPayload(
    String jsonPayload, {
    bool allowEmptyOverwrite = false,
  }) =>
      MemoSafetyNet.writeAutosaveAndRotateSnapshots(
        jsonPayload,
        allowEmptyOverwrite: allowEmptyOverwrite,
      );

  /// Prefer [tryFindRecoveryOffer] when you need metadata for UX.
  static Future<List<MemoSquare>?> tryLoadRecoverySnapshot() async {
    final offer = await tryFindRecoveryOffer();
    return offer?.memos;
  }

  /// Persists memo list. When [memos] is empty, refuses to wipe prefs if a
  /// non-empty safety-net backup still exists (unless [allowEmptyOverwrite]).
  static Future<bool> saveMemos(
    List<MemoSquare> memos, {
    bool allowEmptyOverwrite = false,
  }) async {
    unawaited(
      MemoPersistTracer.trace(
        'saveMemos',
        memoCount: memos.length,
        allowEmpty: allowEmptyOverwrite,
      ),
    );
    if (!allowEmptyOverwrite && memos.isEmpty) {
      final offer = await tryFindRecoveryOffer();
      if (offer != null && offer.memos.isNotEmpty) {
        await MemoDataGuardian.audit(
          'prefs_save_blocked',
          details: <String, Object?>{
            'reason': 'empty_list_would_wipe_nonempty_backup',
            'backupMemos': offer.memos.length,
            'source': offer.sourceLabel,
          },
        );
        return false;
      }
    }
    final prefs = await SharedPreferences.getInstance();
    final encoded = memos.map((m) => jsonEncode(m.toJson())).toList();
    await prefs.setStringList(memoKeyV2, encoded);
    await MemoDataGuardian.audit(
      'prefs_saved',
      details: <String, Object?>{'memoCount': memos.length},
    );
    return true;
  }

  static Future<Map<String, MemoWindowState>> loadWindowStates() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(windowStatesKey);
    if (raw == null || raw.isEmpty) {
      return <String, MemoWindowState>{};
    }
    try {
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      final out = <String, MemoWindowState>{};
      decoded.forEach((key, value) {
        if (value is Map<String, dynamic>) {
          out[key] = MemoWindowState.fromJson(value);
        }
      });
      return out;
    } catch (_) {
      return <String, MemoWindowState>{};
    }
  }

  static Future<void> saveWindowStates(
    Map<String, MemoWindowState> states,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final map = <String, dynamic>{};
    states.forEach((id, state) {
      map[id] = state.toJson();
    });
    await prefs.setString(windowStatesKey, jsonEncode(map));
  }

  static Future<List<String>> loadWindowOrder() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getStringList(windowOrderKey) ?? <String>[];
  }

  static Future<void> saveWindowOrder(List<String> ids) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setStringList(windowOrderKey, ids);
  }

  static Future<MemoUiSettings> loadSettings() async {
    final prefs = await SharedPreferences.getInstance();
    final rawV2 = prefs.getString(settingsKeyV2);
    if (rawV2 != null && rawV2.isNotEmpty) {
      try {
        return MemoUiSettings.fromJson(
          jsonDecode(rawV2) as Map<String, dynamic>,
        );
      } catch (_) {}
    }
    final rawV1 = prefs.getString(settingsKeyV1);
    if (rawV1 != null && rawV1.isNotEmpty) {
      try {
        final s = MemoUiSettings.fromJson(
          jsonDecode(rawV1) as Map<String, dynamic>,
        );
        await saveSettings(s);
        return s;
      } catch (_) {}
    }
    return MemoUiSettings.defaults();
  }

  static Future<void> saveSettings(MemoUiSettings settings) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(settingsKeyV2, jsonEncode(settings.toJson()));
  }
}
