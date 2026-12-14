import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import 'models.dart';

/// Soft-deleted memo; kept at least 30 days before user can erase forever.
class MemoTrashEntry {
  MemoTrashEntry({
    required this.memoJson,
    required this.deletedAtIso,
    String? expiresAtIso,
  }) : expiresAtIso = expiresAtIso ?? _defaultExpiresAtIso(deletedAtIso);

  static String _defaultExpiresAtIso(String deletedAtIso) {
    final deletedAt =
        DateTime.tryParse(deletedAtIso) ??
        DateTime.fromMillisecondsSinceEpoch(0);
    return deletedAt.add(MemoTrashStore.retention).toIso8601String();
  }

  final String memoJson;
  final String deletedAtIso;
  final String expiresAtIso;

  MemoSquare get memo =>
      MemoSquare.fromJson(jsonDecode(memoJson) as Map<String, dynamic>);

  DateTime get deletedAt =>
      DateTime.tryParse(deletedAtIso) ?? DateTime.fromMillisecondsSinceEpoch(0);

  DateTime get expiresAt =>
      DateTime.tryParse(expiresAtIso) ??
      deletedAt.add(MemoTrashStore.retention);

  bool isExpired({DateTime? now}) => !expiresAt.isAfter(now ?? DateTime.now());

  int remainingDays({DateTime? now}) {
    final remaining = expiresAt.difference(now ?? DateTime.now());
    if (remaining.isNegative) {
      return 0;
    }
    final wholeDays = remaining.inDays;
    return remaining.inHours % 24 == 0 ? wholeDays : wholeDays + 1;
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'memoJson': memoJson,
    'deletedAtIso': deletedAtIso,
    'expiresAtIso': expiresAtIso,
  };

  static MemoTrashEntry fromJson(Map<String, dynamic> json) {
    final deletedAtIso =
        json['deletedAtIso'] as String? ?? DateTime.now().toIso8601String();
    return MemoTrashEntry(
      memoJson: json['memoJson'] as String? ?? '{}',
      deletedAtIso: deletedAtIso,
      expiresAtIso: json['expiresAtIso'] as String?,
    );
  }
}

class MemoTrashStore {
  MemoTrashStore._();

  static const String _prefsKey = 'memo_squares_trash_v1';
  static const int retentionDays = 30;
  static const Duration retention = Duration(days: retentionDays);

  static Future<List<MemoTrashEntry>> load() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefsKey);
    if (raw == null || raw.isEmpty) {
      return <MemoTrashEntry>[];
    }
    try {
      final list = jsonDecode(raw) as List<dynamic>;
      return list
          .whereType<Map>()
          .map((m) => MemoTrashEntry.fromJson(Map<String, dynamic>.from(m)))
          .toList();
    } catch (_) {
      return <MemoTrashEntry>[];
    }
  }

  static Future<void> save(List<MemoTrashEntry> entries) async {
    final prefs = await SharedPreferences.getInstance();
    final encoded = jsonEncode(
      entries.map((e) => e.toJson()).toList(growable: false),
    );
    await prefs.setString(_prefsKey, encoded);
  }

  static Future<void> add(MemoSquare memo, {DateTime? now}) async {
    final deletedAt = now ?? DateTime.now();
    final list = await load();
    list.removeWhere((e) => e.memo.id == memo.id);
    list.insert(
      0,
      MemoTrashEntry(
        memoJson: jsonEncode(memo.toJson()),
        deletedAtIso: deletedAt.toIso8601String(),
        expiresAtIso: deletedAt.add(retention).toIso8601String(),
      ),
    );
    await save(list);
  }

  static Future<void> removeByMemoId(String id) async {
    final list = await load()
      ..removeWhere((e) => e.memo.id == id);
    await save(list);
  }

  static Future<int> purgeExpired({DateTime? now}) async {
    final cutoff = now ?? DateTime.now();
    final all = await load();
    final next = all.where((e) => !e.isExpired(now: cutoff)).toList();
    final removed = all.length - next.length;
    if (removed > 0) {
      await save(next);
    }
    return removed;
  }

  /// Entries in trash for at least [days] days (legacy compatibility).
  static List<MemoTrashEntry> entriesOlderThan(
    List<MemoTrashEntry> all,
    int days,
  ) {
    final cutoff = DateTime.now().subtract(Duration(days: days));
    return all.where((e) => e.deletedAt.isBefore(cutoff)).toList();
  }

  static List<MemoTrashEntry> expiredEntries(
    List<MemoTrashEntry> all, {
    DateTime? now,
  }) {
    final cutoff = now ?? DateTime.now();
    return all.where((e) => e.isExpired(now: cutoff)).toList();
  }
}
