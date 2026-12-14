import 'package:flutter/services.dart';

/// Normalizes large paste chunks so markdown-style emphasis from apps like
/// Gemini survives cleanly in MemoSquare’s `**bold**` plain-text format.
String memoNormalizeExternalMarkdownChunk(String inserted) {
  var s = inserted;
  // Fullwidth asterisk (CJK keyboards / some exports) → ASCII bold marker.
  s = s.replaceAll('＊', '*');
  // Some assistants use __segments__ for emphasis; map to MemoSquare **bold**.
  s = s.replaceAllMapped(RegExp(r'__([^_\n]+)__'), (Match m) => '**${m[1]}**');
  // Normalize Windows newlines (already fine for memo, keeps `**` pairs aligned).
  s = s.replaceAll('\r\n', '\n');
  return s;
}

/// Detects a single contiguous insertion (typical paste) and normalizes it
/// when the inserted slice is “large enough” to be a paste, not a keystroke.
class MemoPasteMarkdownNormalizer extends TextInputFormatter {
  static const int _minPasteChars = 6;

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    if (identical(oldValue.text, newValue.text)) {
      return newValue;
    }
    final oldSelection = oldValue.selection;
    final newSelection = newValue.selection;
    final composingCommit =
        oldValue.composing.isValid &&
        !oldValue.composing.isCollapsed &&
        newValue.composing.isCollapsed;
    if (oldSelection.isValid &&
        oldSelection.isCollapsed &&
        newSelection.isValid &&
        newSelection.isCollapsed &&
        !composingCommit) {
      final lengthGrowth = newValue.text.length - oldValue.text.length;
      final caretAdvance =
          newSelection.extentOffset - oldSelection.extentOffset;
      if (lengthGrowth < _minPasteChars && caretAdvance < _minPasteChars) {
        return newValue;
      }
    }
    if (oldValue.text == newValue.text) {
      return newValue;
    }
    final bounds = _singleInsertionBounds(oldValue.text, newValue.text);
    if (bounds == null) {
      return newValue;
    }
    final (int start, int endOld, String inserted) = bounds;
    if (inserted.length < _minPasteChars) {
      return newValue;
    }
    final normalized = memoNormalizeExternalMarkdownChunk(inserted);
    if (normalized == inserted) {
      return newValue;
    }
    final rebuilt =
        '${newValue.text.substring(0, start)}$normalized${newValue.text.substring(start + inserted.length)}';
    var sel = newValue.selection;
    if (sel.isValid) {
      final delta = normalized.length - inserted.length;
      final base = sel.baseOffset + delta;
      final ext = sel.extentOffset + delta;
      sel = TextSelection(
        baseOffset: base.clamp(0, rebuilt.length),
        extentOffset: ext.clamp(0, rebuilt.length),
      );
    }
    return TextEditingValue(text: rebuilt, selection: sel);
  }
}

/// Returns `(insertStartInNew, endExclusiveInOld, insertedText)` if [neu] is
/// [old] with one replacement of a contiguous slice; otherwise null.
(int, int, String)? _singleInsertionBounds(String old, String neu) {
  if (neu.length < old.length) {
    return null;
  }
  var i = 0;
  final minLen = old.length < neu.length ? old.length : neu.length;
  while (i < minLen &&
      i < old.length &&
      i < neu.length &&
      old.codeUnitAt(i) == neu.codeUnitAt(i)) {
    i++;
  }
  var j = 0;
  while (j < old.length - i &&
      j < neu.length - i &&
      old.codeUnitAt(old.length - 1 - j) ==
          neu.codeUnitAt(neu.length - 1 - j)) {
    j++;
  }
  final oldMidStart = i;
  final oldMidEnd = old.length - j;
  final newMidEnd = neu.length - j;
  final inserted = neu.substring(i, newMidEnd);
  final deletedLen = oldMidEnd - oldMidStart;
  final expectedNewLen = old.length - deletedLen + inserted.length;
  if (expectedNewLen != neu.length) {
    return null;
  }
  return (i, oldMidEnd, inserted);
}
