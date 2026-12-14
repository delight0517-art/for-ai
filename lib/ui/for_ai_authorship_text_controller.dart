import 'package:flutter/material.dart';

import '../services/for_ai_note_link_service.dart';

/// Authorship category used to tint lines in the For AI note editor.
enum ForAiTextAuthor {
  human,
  ai,
  meta,
}

/// Renders human-written notes, AI-structured requirements, and Auto FOR AI
/// status/marker metadata in distinct colors while preserving exact UTF-16
/// character offsets for seamless editing and IME composition.
class ForAiAuthorshipTextController extends TextEditingController {
  ForAiAuthorshipTextController({super.text});

  static final RegExp _stage1StartRe = RegExp(
    r'^\s*<!--\s*for_ai_stage1_structured:v1\b[^>]*-->\s*$',
    caseSensitive: false,
  );
  static final RegExp _stage1EndRe = RegExp(
    r'^\s*<!--\s*for_ai_stage1_end\s*-->\s*$',
    caseSensitive: false,
  );
  static final RegExp _forAiCommentRe = RegExp(
    r'^\s*<!--\s*for_ai_[^>]*-->\s*$',
    caseSensitive: false,
  );
  static final RegExp _rawHeaderRe = RegExp(r'^\s*##\s*📝\s*원문');
  static final RegExp _autoFooterStartRe = RegExp(
    r'^\s*─── 🤖 Auto FOR AI 처리 현황 ───',
  );
  static final RegExp _autoStatusLineRe = RegExp(r'^\s*\[Auto FOR AI 상태\]');
  static final RegExp _boxBorderRe = RegExp(r'^\s*─{15,}\s*$');
  static final RegExp _orphanAutoMetaRe = RegExp(
    r'^\s*(?:상태\s*:\s*[✅⏸️❌🔄⚠️⏳📋📥]|모델/실행\s*:|비고\s*:|마지막\s*업데이트\s*:|처리\s*시각\s*:)',
  );
  static final RegExp _aiStructuredLineRe = RegExp(
    r'^(?:#{1,6}\s+|[-*]\s+\[[ xX]\]\s+|[-*]\s+\*\*[^*]+\*\*\s*:|─{5,}$|---$)',
  );

  static Color colorForAuthor(
    ForAiTextAuthor author, {
    required Brightness brightness,
  }) {
    final isDark = brightness == Brightness.dark;
    switch (author) {
      case ForAiTextAuthor.human:
        return isDark ? const Color(0xFFF5F5F4) : const Color(0xFF1C1917);
      case ForAiTextAuthor.ai:
        return isDark ? const Color(0xFF60A5FA) : const Color(0xFF1D4ED8);
      case ForAiTextAuthor.meta:
        return isDark ? const Color(0xFF94A3B8) : const Color(0xFF64748B);
    }
  }

  /// Splits [text] into consecutive `(start, end, author)` segments whose
  /// concatenation equals [text] identically (`0 .. text.length`).
  static List<({int start, int end, ForAiTextAuthor author})> classifySegments(
    String text,
  ) {
    if (text.isEmpty) {
      return const [];
    }

    final rawLines = text.split('\n');
    final lineAuthors = List<ForAiTextAuthor>.filled(
      rawLines.length,
      ForAiTextAuthor.human,
    );

    var inAiStructured = false;
    var inRawSectionHeader = false;
    var inRawCodeFence = false;
    var inAutoFooter = false;

    for (var i = 0; i < rawLines.length; i++) {
      final line = rawLines[i];
      final trimmed = line.trim();

      if (inAutoFooter) {
        lineAuthors[i] = ForAiTextAuthor.meta;
        if (_boxBorderRe.hasMatch(trimmed)) {
          inAutoFooter = false;
        }
        continue;
      }

      if (_autoFooterStartRe.hasMatch(trimmed)) {
        lineAuthors[i] = ForAiTextAuthor.meta;
        inAutoFooter = true;
        continue;
      }

      if (_stage1StartRe.hasMatch(trimmed)) {
        lineAuthors[i] = ForAiTextAuthor.meta;
        inAiStructured = true;
        inRawSectionHeader = false;
        inRawCodeFence = false;
        continue;
      }

      if (_stage1EndRe.hasMatch(trimmed)) {
        lineAuthors[i] = ForAiTextAuthor.meta;
        inAiStructured = false;
        inRawSectionHeader = false;
        inRawCodeFence = false;
        continue;
      }

      if (_forAiCommentRe.hasMatch(trimmed) ||
          _autoStatusLineRe.hasMatch(trimmed) ||
          _boxBorderRe.hasMatch(trimmed) ||
          (!inRawCodeFence && _orphanAutoMetaRe.hasMatch(trimmed))) {
        lineAuthors[i] = ForAiTextAuthor.meta;
        continue;
      }

      if (inAiStructured) {
        if (!inRawSectionHeader && !inRawCodeFence) {
          // Treat the horizontal divider immediately above `## 📝 원문` as meta.
          final nextTrimmed =
              (i + 1 < rawLines.length) ? rawLines[i + 1].trim() : '';
          if (trimmed == '---' && _rawHeaderRe.hasMatch(nextTrimmed)) {
            lineAuthors[i] = ForAiTextAuthor.meta;
            continue;
          }
          if (_rawHeaderRe.hasMatch(trimmed)) {
            lineAuthors[i] = ForAiTextAuthor.meta;
            inRawSectionHeader = true;
            continue;
          }
          if (trimmed.isEmpty) {
            lineAuthors[i] = ForAiTextAuthor.meta;
          } else if (_aiStructuredLineRe.hasMatch(trimmed)) {
            lineAuthors[i] = ForAiTextAuthor.ai;
          } else {
            // Free-form text typed by the human user inside a structured note.
            lineAuthors[i] = ForAiTextAuthor.human;
          }
          continue;
        }

        if (inRawSectionHeader && !inRawCodeFence) {
          if (trimmed.startsWith('```')) {
            lineAuthors[i] = ForAiTextAuthor.meta;
            inRawCodeFence = true;
          } else if (trimmed.isEmpty) {
            lineAuthors[i] = ForAiTextAuthor.meta;
          } else {
            lineAuthors[i] = ForAiTextAuthor.human;
          }
          continue;
        }

        if (inRawCodeFence) {
          if (trimmed == '```') {
            lineAuthors[i] = ForAiTextAuthor.meta;
            inRawCodeFence = false;
            inRawSectionHeader = false;
          } else {
            lineAuthors[i] = ForAiTextAuthor.human;
          }
          continue;
        }
      }

      lineAuthors[i] = ForAiTextAuthor.human;
    }

    final segments = <({int start, int end, ForAiTextAuthor author})>[];
    var offset = 0;
    for (var i = 0; i < rawLines.length; i++) {
      final hasNewline = i < rawLines.length - 1;
      final lineEnd = offset + rawLines[i].length + (hasNewline ? 1 : 0);
      final author = lineAuthors[i];
      if (segments.isNotEmpty && segments.last.author == author) {
        final prev = segments.removeLast();
        segments.add((start: prev.start, end: lineEnd, author: author));
      } else {
        segments.add((start: offset, end: lineEnd, author: author));
      }
      offset = lineEnd;
    }
    return segments;
  }

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    final fullText = text;
    if (fullText.isEmpty) {
      return TextSpan(style: style, text: '');
    }

    final brightness = Theme.of(context).brightness;
    final segments = classifySegments(fullText);
    final linkRanges = ForAiNoteLinkService.findLinkRanges(fullText);
    final composingActive = withComposing &&
        value.isComposingRangeValid &&
        value.composing.start >= 0 &&
        value.composing.end <= fullText.length &&
        value.composing.start < value.composing.end;
    final compStart = composingActive ? value.composing.start : -1;
    final compEnd = composingActive ? value.composing.end : -1;

    final linkColor = brightness == Brightness.dark
        ? const Color(0xFF38BDF8)
        : const Color(0xFF0284C7);

    final children = <InlineSpan>[];

    void addPiece(
      int start,
      int end,
      ForAiTextAuthor author,
      bool underline, {
      bool isLink = false,
    }) {
      if (start >= end) return;
      final base = style ?? const TextStyle();
      final pieceColor =
          isLink ? linkColor : colorForAuthor(author, brightness: brightness);
      final pieceStyle = (underline || isLink)
          ? base.copyWith(
              color: pieceColor,
              decoration: TextDecoration.underline,
            )
          : base.copyWith(color: pieceColor);
      children.add(
        TextSpan(
          text: fullText.substring(start, end),
          style: pieceStyle,
        ),
      );
    }

    void addSegmentWithLinks(
      int start,
      int end,
      ForAiTextAuthor author,
      bool underline,
    ) {
      if (start >= end) return;
      var cursor = start;
      for (final link in linkRanges) {
        if (link.end <= cursor) continue;
        if (link.start >= end) break;
        if (link.start > cursor) {
          addPiece(cursor, link.start, author, underline);
        }
        final lStart = link.start > cursor ? link.start : cursor;
        final lEnd = link.end < end ? link.end : end;
        addPiece(lStart, lEnd, author, underline, isLink: true);
        cursor = lEnd;
      }
      if (cursor < end) {
        addPiece(cursor, end, author, underline);
      }
    }

    for (final seg in segments) {
      if (!composingActive || seg.end <= compStart || seg.start >= compEnd) {
        addSegmentWithLinks(seg.start, seg.end, seg.author, false);
        continue;
      }
      if (seg.start < compStart) {
        addSegmentWithLinks(seg.start, compStart, seg.author, false);
      }
      final midStart = seg.start > compStart ? seg.start : compStart;
      final midEnd = seg.end < compEnd ? seg.end : compEnd;
      addSegmentWithLinks(midStart, midEnd, seg.author, true);
      if (midEnd < seg.end) {
        addSegmentWithLinks(midEnd, seg.end, seg.author, false);
      }
    }

    return TextSpan(style: style, children: children);
  }
}
