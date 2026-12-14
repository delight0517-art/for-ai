import '../data/for_ai_note_store.dart';

class ForAiNoteLinkMatch {
  const ForAiNoteLinkMatch({
    required this.rawLink,
    required this.label,
    this.noteId,
    this.titleQuery,
    this.targetNote,
  });

  final String rawLink;
  final String label;
  final String? noteId;
  final String? titleQuery;
  final ForAiNote? targetNote;

  bool get isResolved => targetNote != null;
}

/// Builds, parses, and resolves unique deep links (`forai://note/<id>`) and
/// `[[노트]]` references between For AI notes across Mac, Windows, and iOS.
class ForAiNoteLinkService {
  ForAiNoteLinkService._();

  static const String scheme = 'forai';
  static const String noteHost = 'note';

  static final RegExp _markdownDeepLinkRe = RegExp(
    r'\[([^\]\r\n]+)\]\((forai://notes?/[^\s\)\]]+)\)',
    caseSensitive: false,
  );

  static final RegExp _wikiLinkRe = RegExp(
    r'\[\[([^\]\r\n]+)\]\]',
  );

  static final RegExp _bareDeepLinkRe = RegExp(
    r'forai://notes?/([^\s\)\]\>"\x27]+)',
    caseSensitive: false,
  );

  static String safeDisplayTitle(ForAiNote note) {
    final trimmed = note.title.trim();
    if (trimmed.isNotEmpty) {
      return trimmed;
    }
    return '제목 없음 (${note.id.substring(0, note.id.length > 8 ? 8 : note.id.length)})';
  }

  /// Canonical unique reference link (deep link) for [noteId].
  static String buildDeepLinkUri(String noteId) {
    final trimmed = noteId.trim();
    if (trimmed.isEmpty) {
      throw ArgumentError.value(noteId, 'noteId', 'must not be empty');
    }
    return '$scheme://$noteHost/${Uri.encodeComponent(trimmed)}';
  }

  /// Human-readable Markdown link containing the stable unique deep-link URI.
  static String buildMarkdownNoteLink(ForAiNote note) {
    final cleanLabel = safeDisplayTitle(note)
        .replaceAll('[', '(')
        .replaceAll(']', ')')
        .replaceAll('\n', ' ')
        .trim();
    return '[$cleanLabel](${buildDeepLinkUri(note.id)})';
  }

  /// Extracts a note ID from a bare `forai://note/<id>` URI, Markdown link,
  /// or piped wikilink (`[[title|forai://note/<id>]]` / `[[title|id:<id>]]`).
  static String? parseDeepLinkNoteId(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;

    final mdMatch = _markdownDeepLinkRe.firstMatch(trimmed);
    if (mdMatch != null) {
      return _decodeNoteIdFromUri(mdMatch.group(2)!);
    }

    if (trimmed.startsWith('[[') && trimmed.endsWith(']]')) {
      final inner = trimmed.substring(2, trimmed.length - 2).trim();
      final pipeIdx = inner.indexOf('|');
      if (pipeIdx != -1) {
        final rhs = inner.substring(pipeIdx + 1).trim();
        if (rhs.toLowerCase().startsWith('id:')) {
          final id = rhs.substring(3).trim();
          return id.isEmpty ? null : id;
        }
        return _decodeNoteIdFromUri(rhs);
      }
      return null;
    }

    return _decodeNoteIdFromUri(trimmed);
  }

  static String? _decodeNoteIdFromUri(String candidate) {
    final cleaned = candidate.trim().replaceFirst(RegExp(r'[.,;:!?\)\]]+$'), '');
    final uri = Uri.tryParse(cleaned);
    if (uri == null || uri.scheme.toLowerCase() != scheme) return null;
    final host = uri.host.toLowerCase();
    if (host != 'note' && host != 'notes') return null;
    final segments = uri.pathSegments.where((s) => s.trim().isNotEmpty).toList();
    if (segments.isEmpty) return null;
    final decoded = Uri.decodeComponent(segments.first).trim();
    return decoded.isEmpty ? null : decoded;
  }

  /// Resolves a deep link URI, raw note ID, or `[[title]]` to a [ForAiNote].
  static ForAiNote? resolveNoteByReference(
    String reference,
    List<ForAiNote> notes,
  ) {
    final trimmed = reference.trim();
    if (trimmed.isEmpty || notes.isEmpty) return null;

    final deepLinkId = parseDeepLinkNoteId(trimmed);
    if (deepLinkId != null) {
      for (final note in notes) {
        if (note.id == deepLinkId) return note;
      }
      return null;
    }

    for (final note in notes) {
      if (note.id == trimmed) return note;
    }

    var titleQuery = trimmed;
    if (titleQuery.startsWith('[[') && titleQuery.endsWith(']]')) {
      final inner = titleQuery.substring(2, titleQuery.length - 2).trim();
      final pipeIdx = inner.indexOf('|');
      titleQuery = pipeIdx == -1 ? inner : inner.substring(0, pipeIdx).trim();
    }
    if (titleQuery.isEmpty) return null;

    final lowered = titleQuery.toLowerCase();
    for (final note in notes) {
      if (note.title.trim().toLowerCase() == lowered) {
        return note;
      }
    }
    return null;
  }

  /// Extracts unique outgoing note links found inside [sourceNote.body].
  static List<ForAiNoteLinkMatch> extractOutgoingLinks({
    required ForAiNote sourceNote,
    required List<ForAiNote> allNotes,
  }) {
    final body = sourceNote.body;
    if (body.trim().isEmpty) return const [];

    final byId = <String, ForAiNote>{
      for (final note in allNotes) note.id: note,
    };
    final seenTargetIds = <String>{};
    final seenUnresolved = <String>{};
    final results = <ForAiNoteLinkMatch>[];
    final coveredSpans = <({int start, int end})>[];

    bool isCovered(int start, int end) {
      return coveredSpans.any((s) => start >= s.start && end <= s.end);
    }

    void addMatch({
      required String rawLink,
      required String label,
      String? noteId,
      String? titleQuery,
      ForAiNote? target,
    }) {
      if (target != null) {
        if (target.id == sourceNote.id) return;
        if (!seenTargetIds.add(target.id)) return;
        results.add(
          ForAiNoteLinkMatch(
            rawLink: rawLink,
            label: label.trim().isNotEmpty ? label.trim() : safeDisplayTitle(target),
            noteId: target.id,
            titleQuery: titleQuery,
            targetNote: target,
          ),
        );
        return;
      }

      if (noteId != null && noteId == sourceNote.id) return;
      final unresolvedKey = noteId ?? titleQuery?.toLowerCase() ?? rawLink;
      if (!seenUnresolved.add(unresolvedKey)) return;
      results.add(
        ForAiNoteLinkMatch(
          rawLink: rawLink,
          label: label,
          noteId: noteId,
          titleQuery: titleQuery,
          targetNote: null,
        ),
      );
    }

    // 1. Markdown links: [Title](forai://note/<id>)
    for (final m in _markdownDeepLinkRe.allMatches(body)) {
      coveredSpans.add((start: m.start, end: m.end));
      final label = m.group(1)!.trim();
      final uriRaw = m.group(2)!.trim();
      final noteId = _decodeNoteIdFromUri(uriRaw);
      addMatch(
        rawLink: m.group(0)!,
        label: label,
        noteId: noteId,
        target: noteId != null ? byId[noteId] : null,
      );
    }

    // 2. Wikilinks: [[Title]] or [[Title|forai://note/<id>]]
    for (final m in _wikiLinkRe.allMatches(body)) {
      if (isCovered(m.start, m.end)) continue;
      coveredSpans.add((start: m.start, end: m.end));
      final inner = m.group(1)!.trim();
      if (inner.isEmpty) continue;
      final pipeIdx = inner.indexOf('|');
      final titlePart = pipeIdx == -1 ? inner : inner.substring(0, pipeIdx).trim();
      final noteId = parseDeepLinkNoteId(m.group(0)!);
      final target = noteId != null
          ? byId[noteId]
          : resolveNoteByReference(
              '[[$titlePart]]',
              allNotes.where((n) => n.id != sourceNote.id).toList(),
            );
      addMatch(
        rawLink: m.group(0)!,
        label: titlePart.isNotEmpty ? titlePart : (noteId ?? inner),
        noteId: noteId,
        titleQuery: titlePart,
        target: target,
      );
    }

    // 3. Bare URIs: forai://note/<id>
    for (final m in _bareDeepLinkRe.allMatches(body)) {
      if (isCovered(m.start, m.end)) continue;
      final rawUri = m.group(0)!;
      final noteId = _decodeNoteIdFromUri(rawUri);
      if (noteId == null) continue;
      final target = byId[noteId];
      addMatch(
        rawLink: rawUri,
        label: target != null ? safeDisplayTitle(target) : noteId,
        noteId: noteId,
        target: target,
      );
    }

    return results;
  }

  /// Returns notes that reference [targetNote] via its deep link or `[[title]]`.
  static List<ForAiNote> findBacklinks({
    required ForAiNote targetNote,
    required List<ForAiNote> allNotes,
  }) {
    final backlinks = <ForAiNote>[];
    for (final candidate in allNotes) {
      if (candidate.id == targetNote.id) continue;
      final outgoing = extractOutgoingLinks(
        sourceNote: candidate,
        allNotes: allNotes,
      );
      if (outgoing.any((m) => m.targetNote?.id == targetNote.id)) {
        backlinks.add(candidate);
      }
    }
    return backlinks;
  }

  /// Returns non-overlapping UTF-16 link spans in [text] for editor styling.
  static List<({int start, int end})> findLinkRanges(String text) {
    if (text.isEmpty) return const [];
    final rawRanges = <({int start, int end})>[];
    for (final m in _markdownDeepLinkRe.allMatches(text)) {
      rawRanges.add((start: m.start, end: m.end));
    }
    for (final m in _wikiLinkRe.allMatches(text)) {
      rawRanges.add((start: m.start, end: m.end));
    }
    for (final m in _bareDeepLinkRe.allMatches(text)) {
      rawRanges.add((start: m.start, end: m.end));
    }
    if (rawRanges.isEmpty) return const [];
    rawRanges.sort((a, b) {
      final cmp = a.start.compareTo(b.start);
      return cmp != 0 ? cmp : b.end.compareTo(a.end);
    });
    final merged = <({int start, int end})>[];
    for (final range in rawRanges) {
      if (merged.isEmpty || range.start >= merged.last.end) {
        merged.add(range);
      } else if (range.end > merged.last.end) {
        final prev = merged.removeLast();
        merged.add((start: prev.start, end: range.end));
      }
    }
    return merged;
  }
}
