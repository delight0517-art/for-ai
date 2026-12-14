import 'dart:io';

import '../data/for_ai_note_store.dart';
import '../services/for_ai_rust_core_ffi.dart';

class _ForAiLineChanges {
  const _ForAiLineChanges({
    required this.insertedAtGap,
    required this.deletedBaseLines,
  });

  final List<List<String>> insertedAtGap;
  final List<bool> deletedBaseLines;
}

/// Merges edits against the last successful Blue Cloud snapshot.
class ForAiThreeWayNoteMerge {
  ForAiThreeWayNoteMerge._();

  static const int _maxLineDiffCells = 4000000;
  static final ForAiRustCoreFfi? _rustCore = ForAiRustCoreFfi.openBundled();

  static String mergeText({
    required String base,
    required String local,
    required String remote,
  }) {
    if (Platform.isMacOS && _rustCore != null) {
      return _rustCore!.mergeThreeWay(base: base, local: local, remote: remote);
    }
    return mergeTextDart(base: base, local: local, remote: remote);
  }

  static String mergeTextDart({
    required String base,
    required String local,
    required String remote,
  }) => _sanitizeMergedText(
    _mergeTextDartRaw(base: base, local: local, remote: remote),
  );

  static String _mergeTextDartRaw({
    required String base,
    required String local,
    required String remote,
  }) {
    if (local == remote) return local;
    if (base.isEmpty) return _mergeWithoutBase(local, remote);
    if (local == base) return remote;
    if (remote == base) return local;

    final baseLines = _lines(base);
    final localChanges = _lineChanges(baseLines, _lines(local));
    final remoteChanges = _lineChanges(baseLines, _lines(remote));
    if (localChanges == null || remoteChanges == null) {
      // Bound CPU/memory for unusually large notes; preserve both versions.
      return _mergeWithoutBase(local, remote);
    }

    final result = <String>[];
    for (var gap = 0; gap <= baseLines.length; gap++) {
      final localInsertions = localChanges.insertedAtGap[gap];
      final remoteInsertions = remoteChanges.insertedAtGap[gap];
      result.addAll(_mergeInsertions(localInsertions, remoteInsertions));

      if (gap < baseLines.length &&
          !localChanges.deletedBaseLines[gap] &&
          !remoteChanges.deletedBaseLines[gap]) {
        result.add(baseLines[gap]);
      }
    }
    return result.join('\n');
  }

  static _ForAiLineChanges? _lineChanges(
    List<String> base,
    List<String> edited,
  ) {
    final columns = edited.length + 1;
    final cellCount = (base.length + 1) * columns;
    if (cellCount > _maxLineDiffCells) return null;

    final lcs = List<int>.filled(cellCount, 0);
    for (var baseIndex = base.length - 1; baseIndex >= 0; baseIndex--) {
      for (var editedIndex = edited.length - 1;
          editedIndex >= 0;
          editedIndex--) {
        final index = baseIndex * columns + editedIndex;
        if (base[baseIndex] == edited[editedIndex]) {
          lcs[index] = 1 + lcs[index + columns + 1];
        } else {
          final skipBase = lcs[index + columns];
          final skipEdited = lcs[index + 1];
          lcs[index] = skipBase > skipEdited ? skipBase : skipEdited;
        }
      }
    }

    final insertedAtGap = List<List<String>>.generate(
      base.length + 1,
      (_) => <String>[],
    );
    final deletedBaseLines = List<bool>.filled(base.length, false);
    var baseIndex = 0;
    var editedIndex = 0;
    while (baseIndex < base.length || editedIndex < edited.length) {
      if (baseIndex < base.length &&
          editedIndex < edited.length &&
          base[baseIndex] == edited[editedIndex]) {
        baseIndex++;
        editedIndex++;
      } else if (editedIndex < edited.length &&
          (baseIndex == base.length ||
              lcs[baseIndex * columns + editedIndex + 1] >=
                  lcs[(baseIndex + 1) * columns + editedIndex])) {
        insertedAtGap[baseIndex].add(edited[editedIndex]);
        editedIndex++;
      } else {
        deletedBaseLines[baseIndex] = true;
        baseIndex++;
      }
    }
    return _ForAiLineChanges(
      insertedAtGap: insertedAtGap,
      deletedBaseLines: deletedBaseLines,
    );
  }

  static bool _sameLines(List<String> left, List<String> right) {
    if (left.length != right.length) return false;
    for (var index = 0; index < left.length; index++) {
      if (left[index] != right[index]) return false;
    }
    return true;
  }

  static List<String> _mergeInsertions(
    List<String> local,
    List<String> remote,
  ) {
    if (_sameLines(local, remote)) return List<String>.from(local);
    final result = List<String>.from(local);
    final localCounts = <String, int>{};
    final remoteCounts = <String, int>{};
    for (final line in local) {
      localCounts.update(line, (count) => count + 1, ifAbsent: () => 1);
    }
    for (final line in remote) {
      final count = remoteCounts.update(
        line,
        (count) => count + 1,
        ifAbsent: () => 1,
      );
      if (count > (localCounts[line] ?? 0)) result.add(line);
    }
    return result;
  }

  static List<ForAiNote> mergeNotes({
    required List<ForAiNote> baseNotes,
    required List<ForAiNote> localNotes,
    required List<ForAiNote> remoteNotes,
    List<ForAiTombstone> tombstones = const [],
  }) {
    final merged = ForAiNoteStore.mergeNotes(
      localNotes: localNotes,
      remoteNotes: remoteNotes,
      tombstones: tombstones,
    );
    final baseById = <String, ForAiNote>{
      for (final note in baseNotes) note.id: note,
    };
    final localById = <String, ForAiNote>{
      for (final note in localNotes) note.id: note,
    };
    final remoteById = <String, ForAiNote>{
      for (final note in remoteNotes) note.id: note,
    };

    for (final note in merged) {
      final local = localById[note.id];
      final remote = remoteById[note.id];
      if (local == null || remote == null) continue;
      final base = baseById[note.id];
      final mergedTitle = mergeText(
        base: base?.title ?? '',
        local: local.title,
        remote: remote.title,
      );
      final mergedBody = mergeText(
        base: base?.body ?? '',
        local: local.body,
        remote: remote.body,
      );
      final mergedImages = _mergeImagePaths(
        base?.imagePaths ?? const <String>[],
        local.imagePaths,
        remote.imagePaths,
      );
      if (mergedTitle != local.title ||
          mergedTitle != remote.title ||
          mergedBody != local.body ||
          mergedBody != remote.body ||
          !_samePaths(mergedImages, local.imagePaths) ||
          !_samePaths(mergedImages, remote.imagePaths)) {
        note.updatedAt = DateTime.now();
      }
      note
        ..title = mergedTitle
        ..body = mergedBody
        ..imagePaths = mergedImages;
    }
    return merged;
  }

  static List<String> _mergeImagePaths(
    List<String> base,
    List<String> local,
    List<String> remote,
  ) {
    if (_samePaths(local, remote)) return List<String>.from(local);
    if (_samePaths(local, base)) return List<String>.from(remote);
    if (_samePaths(remote, base)) return List<String>.from(local);
    final result = <String>[];
    final seenNames = <String>{};
    for (final path in [...local, ...remote]) {
      final name = path.split(RegExp(r'[/\\]')).last;
      if (seenNames.add(name)) result.add(path);
    }
    return result;
  }

  // Keep the non-macOS merge path aligned with the bundled Rust sanitizer.
  static String _sanitizeMergedText(String raw) {
    final output = <String>[];
    final seenChecklists = <String>{};
    final seenProse = <String>{};
    var section = '_root';
    var sawStart = false;
    var sawEnd = false;
    var consecutiveBlanks = 0;
    String? lastNonEmpty;

    for (final line in raw.replaceAll('\r\n', '\n').split('\n')) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) {
        if (output.isEmpty || consecutiveBlanks >= 1) continue;
        consecutiveBlanks = 1;
        output.add('');
        continue;
      }
      consecutiveBlanks = 0;
      final lower = trimmed.toLowerCase();
      if (lower.startsWith('<!--') &&
          lower.contains('for_ai_stage1_structured:v1')) {
        if (sawStart) continue;
        sawStart = true;
        output.add(trimmed);
        lastNonEmpty = trimmed;
        continue;
      }
      if (lower.startsWith('<!--') && lower.contains('for_ai_stage1_end')) {
        sawEnd = true;
        continue;
      }
      if (trimmed.startsWith('#')) {
        section = trimmed;
        if (lastNonEmpty == trimmed) continue;
        output.add(line);
        lastNonEmpty = trimmed;
        continue;
      }
      if (trimmed == '---' ||
          trimmed.startsWith('```') ||
          trimmed.startsWith("'''") ||
          trimmed.startsWith('───') ||
          trimmed.startsWith('────')) {
        if (trimmed == '---' && lastNonEmpty == '---') continue;
        output.add(line);
        lastNonEmpty = trimmed;
        continue;
      }
      if (lastNonEmpty == trimmed) continue;

      final marker = trimmed.startsWith('-') || trimmed.startsWith('*')
          ? trimmed.substring(1).trimLeft()
          : '';
      if (marker.startsWith('[ ] ') ||
          marker.startsWith('[x] ') ||
          marker.startsWith('[X] ')) {
        if (!seenChecklists.add('$section\u0000$trimmed')) continue;
        output.add(line);
        lastNonEmpty = trimmed;
        continue;
      }
      if (trimmed.runes.length >= 5 && !seenProse.add(trimmed)) continue;
      output.add(line);
      lastNonEmpty = trimmed;
    }

    while (output.isNotEmpty && output.last.isEmpty) {
      output.removeLast();
    }
    if (sawEnd) output.add('<!-- for_ai_stage1_end -->');
    return output.join('\n');
  }

  static bool _samePaths(List<String> left, List<String> right) {
    if (left.length != right.length) return false;
    for (var i = 0; i < left.length; i++) {
      final leftName = left[i].split(RegExp(r'[/\\]')).last;
      final rightName = right[i].split(RegExp(r'[/\\]')).last;
      if (leftName != rightName) return false;
    }
    return true;
  }

  static List<String> _lines(String value) {
    final normalized = value.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    if (normalized.isEmpty) return const <String>[];
    final lines = normalized.split('\n');
    if (lines.isNotEmpty && lines.last.isEmpty) lines.removeLast();
    return lines;
  }

  static String _mergeWithoutBase(String local, String remote) {
    final localNormalized = local
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n');
    final remoteNormalized = remote
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n');
    if (localNormalized.isEmpty) return remoteNormalized;
    if (remoteNormalized.isEmpty) return localNormalized;
    if (localNormalized.contains(remoteNormalized)) return localNormalized;
    if (remoteNormalized.contains(localNormalized)) return remoteNormalized;
    final result = _lines(localNormalized);
    final seen = result.toSet();
    for (final line in _lines(remoteNormalized)) {
      if (line.trim().isNotEmpty && seen.add(line)) result.add(line);
    }
    return result.join('\n');
  }
}
