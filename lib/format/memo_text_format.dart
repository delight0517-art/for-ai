import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';

/// Wraps the current selection (or inserts markers at caret) for lightweight markup.
void memoWrapSelection(
  TextEditingController controller,
  String left,
  String right,
) {
  final value = controller.value;
  final text = value.text;
  var start = value.selection.start;
  var end = value.selection.end;
  if (start < 0 || end < 0) {
    return;
  }
  if (start > end) {
    final t = start;
    start = end;
    end = t;
  }
  start = start.clamp(0, text.length);
  end = end.clamp(0, text.length);
  if (start == end) {
    final insert = '$left$right';
    final newText = text.replaceRange(start, start, insert);
    final cursor = start + left.length;
    controller.value = TextEditingValue(
      text: newText,
      selection: TextSelection.collapsed(offset: cursor),
    );
    return;
  }
  final inner = text.substring(start, end);
  final wrapped = '$left$inner$right';
  final newText = text.replaceRange(start, end, wrapped);
  final newOffset = start + wrapped.length;
  controller.value = TextEditingValue(
    text: newText,
    selection: TextSelection.collapsed(offset: newOffset),
  );
}

/// Plain preview line from markdown-ish content.
String memoStripMarkupForPreview(String raw, {int maxChars = 220}) {
  var t = raw
      .replaceAll(RegExp(r'\*\*'), '')
      .replaceAll(RegExp(r'</?u>', caseSensitive: false), '')
      .replaceAll(RegExp(r'!\[[^\]]*\]\([^)]+\)'), '[image]')
      .replaceAll('\n', ' ')
      .trim();
  if (t.length <= maxChars) {
    return t;
  }
  return '${t.substring(0, maxChars)}…';
}

void memoInsertInlineImageToken(
  TextEditingController controller,
  String dataUri,
) {
  final value = controller.value;
  final text = value.text;
  final selection = value.selection;
  final start = selection.start < 0
      ? text.length
      : selection.start.clamp(0, text.length);
  final end = selection.end < 0 ? start : selection.end.clamp(0, text.length);
  final token = '\n![image]($dataUri)\n';
  final next = text.replaceRange(start, end, token);
  controller.value = TextEditingValue(
    text: next,
    selection: TextSelection.collapsed(offset: start + token.length),
  );
}

List<Widget> memoBuildRichPreviewWidgets(
  String raw, {
  required TextStyle textStyle,
  required Color imageBorderColor,
}) {
  final imagePattern = RegExp(
    r'!\[[^\]]*\]\((data:image/[^;]+;base64,[^)]+)\)',
  );
  final widgets = <Widget>[];
  var cursor = 0;
  for (final match in imagePattern.allMatches(raw)) {
    final before = raw.substring(cursor, match.start);
    if (before.trim().isNotEmpty) {
      widgets.add(
        RichText(
          text: TextSpan(style: textStyle, children: _parseInlineSpans(before)),
        ),
      );
    }
    final dataUri = match.group(1);
    final bytes = dataUri == null ? null : memoDecodeDataUriImage(dataUri);
    if (bytes != null) {
      widgets.add(
        Container(
          margin: const EdgeInsets.symmetric(vertical: 6),
          constraints: const BoxConstraints(maxHeight: 180),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: imageBorderColor),
          ),
          clipBehavior: Clip.antiAlias,
          child: Image.memory(bytes, fit: BoxFit.contain),
        ),
      );
    }
    cursor = match.end;
  }
  final tail = raw.substring(cursor);
  if (tail.trim().isNotEmpty || widgets.isEmpty) {
    widgets.add(
      RichText(
        text: TextSpan(style: textStyle, children: _parseInlineSpans(tail)),
      ),
    );
  }
  return widgets;
}

/// Removes inline image tokens whose closing `)` has been knocked out by a
/// stray Backspace. When the regex stops matching, the editor falls back to
/// rendering the raw `data:image/...;base64,…` string — a 50k-char wall that
/// almost locks up the app. We catch the mutilated leftover ("![image](data:…"
/// with no matching `)`) and strip it cleanly so the photo is gone in one
/// stroke instead of one character at a time.
///
/// Returns `(cleaned, removedRanges)` so callers can position the cursor where
/// the deleted token used to start.
({String text, List<int> deletedAt}) memoStripBrokenImageTokens(String text) {
  if (!text.contains('![image](data:image/')) {
    return (text: text, deletedAt: const <int>[]);
  }
  final brokenStart = RegExp(r'!\[[^\]]*\]\(data:image/[^;]+;base64,');
  final buffer = StringBuffer();
  final deletedAt = <int>[];
  var pos = 0;
  while (pos < text.length) {
    final m = brokenStart.firstMatch(text.substring(pos));
    if (m == null) {
      buffer.write(text.substring(pos));
      break;
    }
    final tokenStart = pos + m.start;
    final innerStart = pos + m.end;
    var close = -1;
    var stopAt = text.length;
    for (var j = innerStart; j < text.length; j++) {
      final c = text.codeUnitAt(j);
      if (c == 0x29) {
        close = j;
        break;
      }
      final isBase64Chr =
          (c >= 0x30 && c <= 0x39) ||
          (c >= 0x41 && c <= 0x5A) ||
          (c >= 0x61 && c <= 0x7A) ||
          c == 0x2B ||
          c == 0x2F ||
          c == 0x3D;
      if (!isBase64Chr) {
        stopAt = j;
        break;
      }
    }
    if (close >= 0) {
      buffer.write(text.substring(pos, close + 1));
      pos = close + 1;
    } else {
      buffer.write(text.substring(pos, tokenStart));
      deletedAt.add(buffer.length);
      pos = stopAt;
    }
  }
  return (text: buffer.toString(), deletedAt: deletedAt);
}

/// Callback signature for taps on a rendered inline image. The window panel
/// uses this to show an Apple-Notes-style action sheet (Copy / Save / Delete).
typedef MemoImageTapCallback = void Function(String token, String dataUri);

/// `TextEditingController` that visually renders inline image tokens
/// (`![image](data:image/...;base64,…)`) as actual images while keeping the
/// underlying raw text intact for storage / sync. This lets the user edit a
/// note like Notion does — they type next to a real photo, not a wall of
/// base64.
class MemoRichTextController extends TextEditingController {
  MemoRichTextController({super.text});

  static final RegExp _imageToken = RegExp(
    r'!\[[^\]]*\]\((data:image/[^;]+;base64,[^)]+)\)',
  );
  static final RegExp _underlineTag = RegExp(r'<u>', caseSensitive: false);

  /// When set, tapping or long-pressing a rendered image fires this callback
  /// so the host widget can show photo-level actions (copy / save / delete).
  MemoImageTapCallback? onImageTap;

  /// Internal flag so our own corrective `value =` writes don't recurse
  /// through the mutilation guard below.
  bool _selfRewrite = false;

  /// Intercepts every IME / keystroke update. If the proposed text would
  /// leave behind a mutilated image token (closing `)` chewed off, base64
  /// half-deleted), we instead apply a clean deletion of the whole token —
  /// so pressing Backspace on a photo deletes the photo in one stroke
  /// instead of producing a 50k-char wall.
  @override
  set value(TextEditingValue newValue) {
    if (_selfRewrite) {
      super.value = newValue;
      return;
    }
    final oldText = text;
    final newText = newValue.text;
    if (oldText.isEmpty || oldText == newText) {
      super.value = newValue;
      return;
    }
    final lenDiff = oldText.length - newText.length;
    // Only intervene on tiny shrinking edits (backspace, forward delete,
    // small IME corrections). Mass-deletes / replacements run through.
    if (lenDiff <= 0 || lenDiff > 8) {
      super.value = newValue;
      return;
    }
    // Image token matching is relatively expensive for long notes. Most notes
    // contain no inline photos, so avoid running the full-document regex on
    // every ordinary backspace in those notes.
    if (!oldText.contains('](data:image/')) {
      super.value = newValue;
      return;
    }
    final oldMatches = _imageToken.allMatches(oldText).toList();
    if (oldMatches.isEmpty) {
      super.value = newValue;
      return;
    }
    for (final m in oldMatches) {
      final token = m.group(0)!;
      if (newText.contains(token)) {
        continue;
      }
      final dataUri = m.group(1)!;
      final base64Idx = dataUri.indexOf('base64,');
      if (base64Idx < 0) {
        continue;
      }
      final fpEnd = (base64Idx + 7 + 32).clamp(0, dataUri.length);
      final fingerprint = dataUri.substring(base64Idx + 7, fpEnd);
      if (fingerprint.length < 16 || !newText.contains(fingerprint)) {
        // Token gone entirely — user intentionally cleared it. Allow.
        continue;
      }
      // Token mutilated. Drop it whole from the previous text and place the
      // caret where the photo used to start.
      final cleaned = oldText.replaceRange(m.start, m.end, '');
      super.value = TextEditingValue(
        text: cleaned,
        selection: TextSelection.collapsed(
          offset: m.start.clamp(0, cleaned.length),
        ),
      );
      return;
    }
    super.value = newValue;
  }

  /// Deletes the image token whose raw form matches [token]. Used by the
  /// image action sheet. Safe to call from any callback; pushes through the
  /// usual listeners so the parent's autosave/undo path runs.
  void removeInlineImageToken(String token) {
    final idx = text.indexOf(token);
    if (idx < 0) {
      return;
    }
    _selfRewrite = true;
    final next = text.replaceRange(idx, idx + token.length, '');
    super.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: idx.clamp(0, next.length)),
    );
    _selfRewrite = false;
  }

  /// Caches decoded bytes keyed by the *full* token, so we don't decode the
  /// same base64 string on every keystroke. Cleared when the controller is
  /// disposed.
  final Map<String, Uint8List?> _decodeCache = <String, Uint8List?>{};

  /// Width clamp for the rendered image inside the editor. Wider photos shrink
  /// down to fit; narrower stay at their natural size up to this max.
  static const double _maxRenderWidth = 280;
  static const double _maxRenderHeight = 220;

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    final raw = text;
    if (raw.isEmpty) {
      return TextSpan(style: style, text: '');
    }
    if (!raw.contains('](data:image/')) {
      return TextSpan(style: style, children: _formatInlineSpans(raw, style));
    }
    final children = <InlineSpan>[];
    var cursor = 0;
    for (final m in _imageToken.allMatches(raw)) {
      if (m.start > cursor) {
        children.addAll(
          _formatInlineSpans(raw.substring(cursor, m.start), style),
        );
      }
      final token = m.group(0)!;
      final dataUri = m.group(1)!;
      final bytes = _decodeCache.putIfAbsent(
        token,
        () => memoDecodeDataUriImage(dataUri),
      );
      if (bytes != null) {
        final tap = onImageTap;
        Widget image = ClipRRect(
          borderRadius: BorderRadius.circular(10),
          child: Image.memory(
            bytes,
            fit: BoxFit.contain,
            gaplessPlayback: true,
            filterQuality: FilterQuality.medium,
            errorBuilder: (ctx, err, st) => _imageErrorChip(style),
          ),
        );
        if (tap != null) {
          image = GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => tap(token, dataUri),
            onLongPress: () => tap(token, dataUri),
            child: image,
          );
        }
        children.add(
          WidgetSpan(
            alignment: PlaceholderAlignment.top,
            baseline: TextBaseline.alphabetic,
            child: Padding(
              padding: const EdgeInsets.only(top: 2, bottom: 4),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: () {
                    final w = MediaQuery.sizeOf(context).width;
                    return (w - 36).clamp(120.0, _maxRenderWidth);
                  }(),
                  maxHeight: _maxRenderHeight,
                ),
                child: image,
              ),
            ),
          ),
        );
      } else {
        // Token isn't a valid data URI any more (rare). Fall back to a chip
        // so the user still sees something instead of the raw base64 wall.
        children.add(
          WidgetSpan(
            alignment: PlaceholderAlignment.top,
            baseline: TextBaseline.alphabetic,
            child: Padding(
              padding: const EdgeInsets.only(top: 2, bottom: 2),
              child: _imageErrorChip(style),
            ),
          ),
        );
      }
      cursor = m.end;
    }
    if (cursor < raw.length) {
      children.addAll(_formatInlineSpans(raw.substring(cursor), style));
    }
    return TextSpan(style: style, children: children);
  }

  Widget _imageErrorChip(TextStyle? style) {
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 4),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: const Color(0xFFF1F5F9),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: const Color(0xFFCBD5E1)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          const Icon(
            Icons.image_outlined,
            size: 16,
            color: Color(0xFF475569),
          ),
          const SizedBox(width: 6),
          Text(
            'photo',
            style: (style ?? const TextStyle()).copyWith(
              color: const Color(0xFF475569),
              fontSize: 12,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }

  /// Apply the same `**bold**` / `<u>…</u>` formatting as the read-view so the
  /// editor preview is consistent with the card preview.
  List<InlineSpan> _formatInlineSpans(String raw, TextStyle? base) {
    final hasUnderline = _underlineTag.hasMatch(raw);
    if (!raw.contains('**') && !hasUnderline) {
      return <InlineSpan>[TextSpan(text: raw, style: base)];
    }
    final lower = hasUnderline ? raw.toLowerCase() : null;
    final spans = <InlineSpan>[];
    var i = 0;
    while (i < raw.length) {
      final boldStart = raw.indexOf('**', i);
      final underlineStart = lower?.indexOf('<u>', i) ?? -1;
      final candidates = <int>[
        if (boldStart >= 0) boldStart,
        if (underlineStart >= 0) underlineStart,
      ]..sort();
      if (candidates.isEmpty) {
        spans.add(TextSpan(text: raw.substring(i), style: base));
        break;
      }
      final next = candidates.first;
      if (next > i) {
        spans.add(TextSpan(text: raw.substring(i, next), style: base));
      }
      if (next == boldStart) {
        final end = raw.indexOf('**', next + 2);
        if (end < 0) {
          spans.add(TextSpan(text: raw.substring(next), style: base));
          break;
        }
        spans.add(
          TextSpan(
            text: raw.substring(next + 2, end),
            style: (base ?? const TextStyle()).copyWith(
              fontWeight: FontWeight.w800,
            ),
          ),
        );
        i = end + 2;
        continue;
      }
      final end = lower!.indexOf('</u>', next + 3);
      if (end < 0) {
        spans.add(TextSpan(text: raw.substring(next), style: base));
        break;
      }
      spans.add(
        TextSpan(
          text: raw.substring(next + 3, end),
          style: (base ?? const TextStyle()).copyWith(
            decoration: TextDecoration.underline,
          ),
        ),
      );
      i = end + 4;
    }
    return spans;
  }

  @override
  void dispose() {
    _decodeCache.clear();
    super.dispose();
  }
}

Uint8List? memoDecodeDataUriImage(String dataUri) {
  final comma = dataUri.indexOf(',');
  if (comma < 0 || !dataUri.startsWith('data:image/')) {
    return null;
  }
  try {
    return base64Decode(dataUri.substring(comma + 1));
  } catch (_) {
    return null;
  }
}

List<InlineSpan> _parseInlineSpans(String raw) {
  final spans = <InlineSpan>[];
  var i = 0;
  while (i < raw.length) {
    final boldStart = raw.indexOf('**', i);
    final underlineStart = raw.toLowerCase().indexOf('<u>', i);
    final candidates = <int>[
      if (boldStart >= 0) boldStart,
      if (underlineStart >= 0) underlineStart,
    ]..sort();
    if (candidates.isEmpty) {
      spans.add(TextSpan(text: raw.substring(i)));
      break;
    }
    final next = candidates.first;
    if (next > i) {
      spans.add(TextSpan(text: raw.substring(i, next)));
    }
    if (next == boldStart) {
      final end = raw.indexOf('**', next + 2);
      if (end < 0) {
        spans.add(TextSpan(text: raw.substring(next)));
        break;
      }
      spans.add(
        TextSpan(
          text: raw.substring(next + 2, end),
          style: const TextStyle(fontWeight: FontWeight.w800),
        ),
      );
      i = end + 2;
      continue;
    }
    final end = raw.toLowerCase().indexOf('</u>', next + 3);
    if (end < 0) {
      spans.add(TextSpan(text: raw.substring(next)));
      break;
    }
    spans.add(
      TextSpan(
        text: raw.substring(next + 3, end),
        style: const TextStyle(decoration: TextDecoration.underline),
      ),
    );
    i = end + 4;
  }
  return spans;
}
