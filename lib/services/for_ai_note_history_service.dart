import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

class ForAiNoteSnapshot {
  final String id;
  final String noteId;
  final String title;
  final String body;
  final String sha256;
  final String reason;
  final DateTime createdAt;
  final int charCount;
  final String preview;

  const ForAiNoteSnapshot({
    required this.id,
    required this.noteId,
    required this.title,
    required this.body,
    required this.sha256,
    required this.reason,
    required this.createdAt,
    required this.charCount,
    required this.preview,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'noteId': noteId,
        'title': title,
        'body': body,
        'sha256': sha256,
        'reason': reason,
        'createdAt': createdAt.toUtc().toIso8601String(),
        'charCount': charCount,
        'preview': preview,
      };

  factory ForAiNoteSnapshot.fromJson(Map<String, dynamic> json) {
    final bodyText = json['body']?.toString() ?? '';
    return ForAiNoteSnapshot(
      id: json['id']?.toString() ?? '',
      noteId: json['noteId']?.toString() ?? '',
      title: json['title']?.toString() ?? '',
      body: bodyText,
      sha256: json['sha256']?.toString() ?? '',
      reason: json['reason']?.toString() ?? 'auto',
      createdAt: DateTime.tryParse(json['createdAt']?.toString() ?? '')?.toUtc() ??
          DateTime.now().toUtc(),
      charCount: (json['charCount'] as num?)?.toInt() ?? bodyText.length,
      preview: json['preview']?.toString() ?? '',
    );
  }
}

/// Cross-platform (Windows & macOS) rolling 7-day / max-5-snapshot backup
/// manager per For AI note.
class ForAiNoteHistoryService {
  static const int kMaxSnapshotsPerNote = 5;
  static const int kRetentionDays = 7;
  static const String _prefsKey = 'for_ai_note_history_v1';

  static String computeDigest(String title, String body) {
    return sha256.convert(utf8.encode('$title\n---\n$body')).toString();
  }

  static List<ForAiNoteSnapshot> pruneExpired(
    List<ForAiNoteSnapshot> snapshots, {
    DateTime? now,
  }) {
    final ref = (now ?? DateTime.now()).toUtc();
    final cutoff = ref.subtract(const Duration(days: kRetentionDays));
    return snapshots
        .where((s) => !s.createdAt.toUtc().isBefore(cutoff))
        .toList();
  }

  Future<Map<String, List<ForAiNoteSnapshot>>> _loadAll({DateTime? now}) async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefsKey);
    if (raw == null || raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return {};
      final map = <String, List<ForAiNoteSnapshot>>{};
      var changed = false;
      for (final entry in decoded.entries) {
        final noteId = entry.key.toString();
        if (entry.value is! List) continue;
        final list = (entry.value as List)
            .whereType<Map>()
            .map((m) => ForAiNoteSnapshot.fromJson(Map<String, dynamic>.from(m)))
            .where((s) => s.id.isNotEmpty)
            .toList();
        list.sort((a, b) => b.createdAt.compareTo(a.createdAt));
        final pruned = pruneExpired(list, now: now).take(kMaxSnapshotsPerNote).toList();
        if (pruned.length != list.length) changed = true;
        if (pruned.isNotEmpty) {
          map[noteId] = pruned;
        } else if (list.isNotEmpty) {
          changed = true;
        }
      }
      if (changed) {
        await _saveAll(map);
      }
      return map;
    } catch (_) {
      return {};
    }
  }

  Future<void> _saveAll(Map<String, List<ForAiNoteSnapshot>> data) async {
    final prefs = await SharedPreferences.getInstance();
    final encoded = <String, dynamic>{};
    for (final entry in data.entries) {
      encoded[entry.key] = entry.value.map((s) => s.toJson()).toList();
    }
    await prefs.setString(_prefsKey, jsonEncode(encoded));
  }

  Future<List<ForAiNoteSnapshot>> listSnapshots(
    String noteId, {
    DateTime? now,
  }) async {
    final all = await _loadAll(now: now);
    final list = all[noteId] ?? const <ForAiNoteSnapshot>[];
    return List<ForAiNoteSnapshot>.unmodifiable(list);
  }

  Future<ForAiNoteSnapshot?> recordSnapshot({
    required String noteId,
    required String title,
    required String body,
    String reason = 'auto',
    DateTime? now,
  }) async {
    final cleanNoteId = noteId.trim();
    if (cleanNoteId.isEmpty) return null;
    if (title.trim().isEmpty && body.trim().isEmpty) return null;

    final stamp = (now ?? DateTime.now()).toUtc();
    final digest = computeDigest(title, body);
    final all = await _loadAll(now: stamp);
    final current = List<ForAiNoteSnapshot>.from(all[cleanNoteId] ?? const []);

    if (current.isNotEmpty && current.first.sha256 == digest) {
      return current.first;
    }

    final compact = body.replaceAll(RegExp(r'\s+'), ' ').trim();
    final preview = compact.length > 90 ? '${compact.substring(0, 90)}…' : compact;
    final snap = ForAiNoteSnapshot(
      id: 'snap_${stamp.millisecondsSinceEpoch}_${digest.substring(0, 8)}',
      noteId: cleanNoteId,
      title: title,
      body: body,
      sha256: digest,
      reason: reason,
      createdAt: stamp,
      charCount: body.length,
      preview: preview,
    );

    final next = <ForAiNoteSnapshot>[snap, ...current]
        .take(kMaxSnapshotsPerNote)
        .toList();
    all[cleanNoteId] = next;
    await _saveAll(all);
    return snap;
  }

  Future<ForAiNoteSnapshot?> restoreSnapshot({
    required String noteId,
    required String snapshotId,
    required String currentTitle,
    required String currentBody,
    DateTime? now,
  }) async {
    final stamp = (now ?? DateTime.now()).toUtc();
    final all = await _loadAll(now: stamp);
    final list = all[noteId];
    if (list == null || list.isEmpty) return null;
    final idx = list.indexWhere((s) => s.id == snapshotId);
    if (idx < 0) return null;
    final target = list[idx];

    final currentDigest = computeDigest(currentTitle, currentBody);
    if (currentDigest != target.sha256) {
      await recordSnapshot(
        noteId: noteId,
        title: currentTitle,
        body: currentBody,
        reason: 'before_restore',
        now: stamp,
      );
    }
    return target;
  }
}
