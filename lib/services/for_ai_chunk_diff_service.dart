import 'dart:convert';
import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// A deterministic ~1000-character / heading-aware chunk inside a For AI note.
class ForAiTextChunk {
  final int index;
  final int startOffset;
  final int endOffset;
  final String heading;
  final String sha256;
  final int charCount;
  final String preview;
  final String status; // 'unchanged' | 'added' | 'modified'
  final DateTime updatedAt;
  final String? updatedByPlatform;

  const ForAiTextChunk({
    required this.index,
    required this.startOffset,
    required this.endOffset,
    required this.heading,
    required this.sha256,
    required this.charCount,
    required this.preview,
    this.status = 'unchanged',
    required this.updatedAt,
    this.updatedByPlatform,
  });

  bool get isChanged => status != 'unchanged';

  Map<String, dynamic> toJson() => {
        'index': index,
        'start': startOffset,
        'end': endOffset,
        'heading': heading,
        'sha256': sha256,
        'charCount': charCount,
        'preview': preview,
        'status': status,
        'updatedAt': updatedAt.millisecondsSinceEpoch,
        if (updatedByPlatform != null && updatedByPlatform!.isNotEmpty)
          'updatedByPlatform': updatedByPlatform,
      };

  factory ForAiTextChunk.fromJson(Map<String, dynamic> json) {
    final ts = json['updatedAt'];
    final dt = ts is int
        ? DateTime.fromMillisecondsSinceEpoch(ts, isUtc: true)
        : DateTime.tryParse(ts?.toString() ?? '') ?? DateTime.now().toUtc();
    return ForAiTextChunk(
      index: (json['index'] as num?)?.toInt() ?? 0,
      startOffset: (json['start'] as num?)?.toInt() ?? 0,
      endOffset: (json['end'] as num?)?.toInt() ?? 0,
      heading: json['heading']?.toString() ?? '',
      sha256: json['sha256']?.toString() ?? '',
      charCount: (json['charCount'] as num?)?.toInt() ?? 0,
      preview: json['preview']?.toString() ?? '',
      status: json['status']?.toString() ?? 'unchanged',
      updatedAt: dt,
      updatedByPlatform: json['updatedByPlatform']?.toString(),
    );
  }
}

class ForAiChunkDiffResult {
  final String noteId;
  final List<ForAiTextChunk> chunks;
  final List<ForAiTextChunk> changedChunks;
  final List<ForAiTextChunk> unchangedChunks;
  final int changedCharDelta;
  final String summary;

  const ForAiChunkDiffResult({
    required this.noteId,
    required this.chunks,
    required this.changedChunks,
    required this.unchangedChunks,
    required this.changedCharDelta,
    required this.summary,
  });

  bool isMeaningfulChange({int minChars = 20}) {
    return changedCharDelta >= minChars;
  }
}

/// Splits long notes into ~1000-character sections so AI agents only inspect
/// modified segments and timestamps without re-reading unchanged history.
class ForAiChunkDiffService {
  static const String _prefsKey = 'for_ai_chunk_snapshots_v1';

  static String changedTextForAgent(String body, ForAiChunkDiffResult diff) {
    final normalized = body.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    return diff.changedChunks.map((chunk) {
      final start = chunk.startOffset.clamp(0, normalized.length);
      final end = chunk.endOffset.clamp(start, normalized.length);
      if (start >= end) return '';
      final text = normalized.substring(start, end).trim();
      if (text.isEmpty) return '';
      return '§${chunk.index + 1} · ${chunk.heading}\n$text';
    }).where((text) => text.isNotEmpty).join('\n\n');
  }

  static String _hashText(String text) =>
      sha256.convert(utf8.encode(text)).toString();

  static List<ForAiTextChunk> splitText(
    String body, {
    int chunkSize = 1000,
    DateTime? timestamp,
    String? platform,
  }) {
    final normalized = body.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    if (normalized.trim().isEmpty) return const [];

    final limit = chunkSize.clamp(200, 4000);
    final stamp = (timestamp ?? DateTime.now()).toUtc();
    final chunks = <ForAiTextChunk>[];

    var cursor = 0;
    var index = 0;
    while (cursor < normalized.length) {
      var end = (cursor + limit) < normalized.length
          ? cursor + limit
          : normalized.length;
      if (end < normalized.length) {
        final slice = normalized.substring(cursor, end);
        final headingIdx = slice.lastIndexOf('\n#');
        final paraIdx = slice.lastIndexOf('\n\n');
        final lineIdx = slice.lastIndexOf('\n');
        if (headingIdx > (limit * 0.45).floor()) {
          end = cursor + headingIdx;
        } else if (paraIdx > (limit * 0.45).floor()) {
          end = cursor + paraIdx + 2;
        } else if (lineIdx > (limit * 0.55).floor()) {
          end = cursor + lineIdx + 1;
        }
      }

      final content = normalized.substring(cursor, end);
      final headingMatch =
          RegExp(r'^\s{0,3}#{1,4}\s+(.+)$', multiLine: true).firstMatch(content);
      final firstLine = content.trim().split('\n').first;
      final heading = (headingMatch?.group(1) ?? firstLine).trim();
      final compactPreview =
          content.replaceAll(RegExp(r'\s+'), ' ').trim();

      chunks.add(
        ForAiTextChunk(
          index: index,
          startOffset: cursor,
          endOffset: end,
          heading: heading.length > 80 ? heading.substring(0, 80) : heading,
          sha256: _hashText(content),
          charCount: content.length,
          preview: compactPreview.length > 120
              ? compactPreview.substring(0, 120)
              : compactPreview,
          status: 'unchanged',
          updatedAt: stamp,
          updatedByPlatform: platform,
        ),
      );
      cursor = end;
      index += 1;
    }
    return chunks;
  }

  static ForAiChunkDiffResult diffNoteBody({
    required String noteId,
    required String newBody,
    List<ForAiTextChunk> previousChunks = const [],
    DateTime? now,
    String? platform,
    int chunkSize = 1000,
  }) {
    final stamp = (now ?? DateTime.now()).toUtc();
    final prevByIndex = {for (final c in previousChunks) c.index: c};
    final prevByHash = {for (final c in previousChunks) c.sha256: c};
    final nextRaw = splitText(
      newBody,
      chunkSize: chunkSize,
      timestamp: stamp,
      platform: platform,
    );

    final chunks = <ForAiTextChunk>[];
    final changed = <ForAiTextChunk>[];
    final unchanged = <ForAiTextChunk>[];
    var delta = 0;

    for (final chunk in nextRaw) {
      final samePos = prevByIndex[chunk.index];
      final matched = (samePos != null && samePos.sha256 == chunk.sha256)
          ? samePos
          : prevByHash[chunk.sha256];

      if (matched != null) {
        final kept = ForAiTextChunk(
          index: chunk.index,
          startOffset: chunk.startOffset,
          endOffset: chunk.endOffset,
          heading: chunk.heading,
          sha256: chunk.sha256,
          charCount: chunk.charCount,
          preview: chunk.preview,
          status: 'unchanged',
          updatedAt: matched.updatedAt,
          updatedByPlatform: matched.updatedByPlatform ?? platform,
        );
        chunks.add(kept);
        unchanged.add(kept);
      } else {
        final prevChars = samePos?.charCount ?? 0;
        final diffSize = (chunk.charCount - prevChars).abs();
        delta += diffSize > 0 ? diffSize : chunk.charCount;
        final mod = ForAiTextChunk(
          index: chunk.index,
          startOffset: chunk.startOffset,
          endOffset: chunk.endOffset,
          heading: chunk.heading,
          sha256: chunk.sha256,
          charCount: chunk.charCount,
          preview: chunk.preview,
          status: samePos != null ? 'modified' : 'added',
          updatedAt: stamp,
          updatedByPlatform: platform,
        );
        chunks.add(mod);
        changed.add(mod);
      }
    }

    if (previousChunks.length > nextRaw.length) {
      for (var i = nextRaw.length; i < previousChunks.length; i++) {
        delta += previousChunks[i].charCount;
      }
    }

    final summary = chunks.isEmpty
        ? 'empty'
        : chunks
            .map((c) {
              final mm = c.updatedAt.month.toString().padLeft(2, '0');
              final dd = c.updatedAt.day.toString().padLeft(2, '0');
              final label = c.status == 'unchanged' ? '유지' : '최근 변경';
              return '[§${c.index + 1} ${c.startOffset}~${c.endOffset} · $label ($mm/$dd)]';
            })
            .join(' / ');

    return ForAiChunkDiffResult(
      noteId: noteId,
      chunks: chunks,
      changedChunks: changed,
      unchangedChunks: unchanged,
      changedCharDelta: delta,
      summary: summary,
    );
  }

  Future<Map<String, List<ForAiTextChunk>>> loadAllSnapshots() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefsKey);
    if (raw == null || raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw) as Map<String, dynamic>;
      final out = <String, List<ForAiTextChunk>>{};
      decoded.forEach((noteId, list) {
        if (list is List) {
          out[noteId] = list
              .whereType<Map>()
              .map((e) => ForAiTextChunk.fromJson(Map<String, dynamic>.from(e)))
              .toList();
        }
      });
      return out;
    } catch (_) {
      return {};
    }
  }

  Future<ForAiChunkDiffResult> trackNoteUpdate({
    required String noteId,
    required String body,
    required String platform,
    DateTime? now,
  }) async {
    final all = await loadAllSnapshots();
    final previous = all[noteId] ?? const <ForAiTextChunk>[];
    final result = diffNoteBody(
      noteId: noteId,
      newBody: body,
      previousChunks: previous,
      now: now,
      platform: platform,
    );
    all[noteId] = result.chunks;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _prefsKey,
      jsonEncode(
        all.map((k, v) => MapEntry(k, v.map((c) => c.toJson()).toList())),
      ),
    );
    return result;
  }
}
