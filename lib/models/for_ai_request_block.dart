import 'package:uuid/uuid.dart';

/// Notion-style single request block inside a For AI note.
/// Each block pairs a discrete request / requirement text with its own attached
/// image references so Auto For AI and users maintain clear block boundaries.
class ForAiRequestBlock {
  final String id;
  String text;
  List<String> imageRefs;

  ForAiRequestBlock({
    required this.id,
    this.text = '',
    List<String>? imageRefs,
  }) : imageRefs = List<String>.from(imageRefs ?? const []);

  factory ForAiRequestBlock.empty({String? id}) => ForAiRequestBlock(
        id: id ?? _newShortBlockId(),
        text: '',
        imageRefs: const [],
      );
}

class ForAiParsedBlocks {
  final List<ForAiRequestBlock> blocks;
  final String preservedPrefix;
  final String preservedSuffix;

  const ForAiParsedBlocks({
    required this.blocks,
    this.preservedPrefix = '',
    this.preservedSuffix = '',
  });
}

String _newShortBlockId() => const Uuid().v4().replaceAll('-', '').substring(0, 8);

final RegExp _blockMarkerLineRe = RegExp(
  r'^\s*<!--\s*for_ai_block:([A-Za-z0-9_-]+)\s*-->\s*$',
  caseSensitive: false,
);
final RegExp _inlineImageLineRe = RegExp(
  r'^\s*!\[[^\]]*\]\(([^)]+)\)\s*$',
);
final RegExp _inlineImageAnywhereRe = RegExp(
  r'!\[[^\]]*\]\(([^)]+)\)',
);
final RegExp _stage1SpanRe = RegExp(
  r'<!--\s*for_ai_stage1_structured:v1\b[\s\S]*?<!--\s*for_ai_stage1_end\s*-->',
  caseSensitive: false,
);
final RegExp _autoFooterBoxStartRe = RegExp(
  r'^(?:[-*]\s*\[[ xX]\]\s*)?─── 🤖 Auto FOR AI 처리 현황 ───',
  multiLine: true,
);
final RegExp _statusFooterLineRe = RegExp(
  r'^(?:<!--\s*for_ai_os_status:[^>]*-->|(?:[-*]\s*\[[ xX]\]\s*)?(?:\[Auto FOR AI 상태\]|상태\s*:\s*[✅⏸️❌🔄⚠️⏳📋📥])[^\n]*)$',
  multiLine: true,
);

/// Splits [body] into `(preservedPrefix, editableUserBody, preservedSuffix)` so
/// Stage-1 structured blocks and trailing Auto FOR AI status footers survive edits.
({String prefix, String editable, String suffix}) _splitPreservedEnvelope(
  String body,
) {
  final norm = body.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
  var remaining = norm;
  final prefixParts = <String>[];

  // Preserve leading Stage-1 structured envelope if the body starts with it.
  final trimmedStart = remaining.trimLeft();
  if (trimmedStart.startsWith('<!--')) {
    final m = _stage1SpanRe.firstMatch(trimmedStart);
    if (m != null && m.start == 0) {
      prefixParts.add(m.group(0)!.trim());
      remaining = trimmedStart.substring(m.end).trimLeft();
    }
  }

  // Extract trailing Auto FOR AI footer box if present at the bottom.
  var suffix = '';
  final footerMatch = _autoFooterBoxStartRe.firstMatch(remaining);
  if (footerMatch != null) {
    final candidate = remaining.substring(footerMatch.start).trimRight();
    final before = remaining.substring(0, footerMatch.start).trimRight();
    remaining = before;
    suffix = candidate;
  }

  // Extract any trailing status tag lines at the very end of remaining.
  while (true) {
    final m = _statusFooterLineRe.allMatches(remaining).lastOrNull;
    if (m == null) break;
    if (remaining.substring(m.end).trim().isNotEmpty) break;
    final tag = m.group(0)!.trim();
    suffix = suffix.isEmpty ? tag : '$tag\n\n$suffix';
    remaining = remaining.substring(0, m.start).trimRight();
  }

  return (
    prefix: prefixParts.join('\n\n'),
    editable: remaining.trim(),
    suffix: suffix.trim(),
  );
}

List<String> _extractImageRefsFromText(String rawBlockText, List<String> seed) {
  final refs = List<String>.from(seed);
  final seen = refs.toSet();
  for (final m in _inlineImageAnywhereRe.allMatches(rawBlockText)) {
    final ref = (m.group(1) ?? '').trim();
    if (ref.isNotEmpty && seen.add(ref)) {
      refs.add(ref);
    }
  }
  return refs;
}

String _stripImageLinesFromText(String rawBlockText) {
  final kept = <String>[];
  for (final ln in rawBlockText.split('\n')) {
    if (_inlineImageLineRe.hasMatch(ln)) continue;
    kept.add(ln);
  }
  return kept
      .map((l) => l.replaceAll(_inlineImageAnywhereRe, '').trimRight())
      .join('\n')
      .trim();
}

/// Parses a For AI note body into Notion-style [ForAiRequestBlock] entries.
///
/// - Preserves Stage-1 structured metadata (`preservedPrefix`) and Auto FOR AI
///   footers (`preservedSuffix`).
/// - Respects explicit `<!-- for_ai_block:<id> -->` markers when present.
/// - For legacy plain notes, splits on `---` dividers or blank lines while
///   attaching standalone `![사진](...)` lines directly to the preceding block.
ForAiParsedBlocks parseForAiRequestBlocks(String body) {
  final env = _splitPreservedEnvelope(body);
  final editable = env.editable;
  if (editable.isEmpty) {
    return ForAiParsedBlocks(
      blocks: [ForAiRequestBlock.empty(id: 'req1')],
      preservedPrefix: env.prefix,
      preservedSuffix: env.suffix,
    );
  }

  final lines = editable.split('\n');
  final hasExplicitMarkers = lines.any((ln) => _blockMarkerLineRe.hasMatch(ln));

  if (hasExplicitMarkers) {
    final blocks = <ForAiRequestBlock>[];
    String? curId;
    var curLines = <String>[];

    void flushExplicit() {
      if (curId == null && curLines.isEmpty) return;
      final raw = curLines.join('\n');
      final refs = _extractImageRefsFromText(raw, const []);
      final cleanText = _stripImageLinesFromText(raw);
      if (cleanText.isNotEmpty || refs.isNotEmpty || curId != null) {
        blocks.add(ForAiRequestBlock(
          id: curId ?? _newShortBlockId(),
          text: cleanText,
          imageRefs: refs,
        ));
      }
      curId = null;
      curLines = <String>[];
    }

    for (final ln in lines) {
      final m = _blockMarkerLineRe.firstMatch(ln);
      if (m != null) {
        flushExplicit();
        curId = m.group(1)!.trim();
      } else {
        curLines.add(ln);
      }
    }
    flushExplicit();

    if (blocks.isEmpty) {
      blocks.add(ForAiRequestBlock.empty(id: 'req1'));
    }
    return ForAiParsedBlocks(
      blocks: blocks,
      preservedPrefix: env.prefix,
      preservedSuffix: env.suffix,
    );
  }

  // Legacy plain-text splitting: separate on '---' or blank lines, while
  // attaching standalone ![...](...) image lines to the preceding block.
  final blocks = <ForAiRequestBlock>[];
  var curTextLines = <String>[];
  var curImages = <String>[];

  void flushLegacy() {
    final raw = curTextLines.join('\n').trim();
    final refs = _extractImageRefsFromText(raw, curImages);
    final cleanText = _stripImageLinesFromText(raw);
    if (cleanText.isNotEmpty || refs.isNotEmpty) {
      blocks.add(ForAiRequestBlock(
        id: 'req${blocks.length + 1}',
        text: cleanText,
        imageRefs: refs,
      ));
    }
    curTextLines = <String>[];
    curImages = <String>[];
  }

  for (final ln in lines) {
    final trimmed = ln.trim();
    final imgMatch = _inlineImageLineRe.firstMatch(trimmed);
    if (imgMatch != null) {
      final ref = (imgMatch.group(1) ?? '').trim();
      if (ref.isNotEmpty) {
        if (curTextLines.isNotEmpty) {
          if (!curImages.contains(ref)) curImages.add(ref);
        } else if (blocks.isNotEmpty) {
          if (!blocks.last.imageRefs.contains(ref)) {
            blocks.last.imageRefs.add(ref);
          }
        } else {
          curImages.add(ref);
        }
      }
      continue;
    }

    if (trimmed == '---' || trimmed.startsWith('--- [추가된 아이디어]')) {
      flushLegacy();
      continue;
    }

    if (trimmed.isEmpty) {
      flushLegacy();
      continue;
    }

    if (curImages.isNotEmpty) {
      flushLegacy();
    }
    curTextLines.add(ln);
  }
  flushLegacy();

  if (blocks.isEmpty) {
    blocks.add(ForAiRequestBlock.empty(id: 'req1'));
  }

  return ForAiParsedBlocks(
    blocks: blocks,
    preservedPrefix: env.prefix,
    preservedSuffix: env.suffix,
  );
}

/// Serializes [blocks] back into markdown note body text while preserving
/// Stage-1 header and Auto FOR AI footer metadata verbatim.
String serializeForAiRequestBlocks(
  List<ForAiRequestBlock> blocks, {
  String preservedPrefix = '',
  String preservedSuffix = '',
}) {
  final blockStrings = <String>[];
  final usedIds = <String>{};

  for (var i = 0; i < blocks.length; i++) {
    final b = blocks[i];
    final cleanText = _stripImageLinesFromText(b.text);
    final cleanRefs = b.imageRefs
        .map((r) => r.trim())
        .where((r) => r.isNotEmpty)
        .toSet()
        .toList();
    if (cleanText.isEmpty && cleanRefs.isEmpty && blocks.length > 1) {
      continue;
    }
    var blockId = b.id.trim().isNotEmpty ? b.id.trim() : 'req${i + 1}';
    if (!usedIds.add(blockId)) {
      blockId = '${blockId}_${i + 1}';
      usedIds.add(blockId);
    }

    final sb = StringBuffer()..writeln('<!-- for_ai_block:$blockId -->');
    if (cleanText.isNotEmpty) {
      sb.write(cleanText);
    }
    for (final ref in cleanRefs) {
      if (cleanText.isNotEmpty || sb.toString().trimRight().isNotEmpty) {
        sb.write('\n');
      }
      sb.write('![사진]($ref)');
    }
    blockStrings.add(sb.toString().trimRight());
  }

  final parts = <String>[];
  if (preservedPrefix.trim().isNotEmpty) {
    parts.add(preservedPrefix.trim());
  }
  final blocksJoined = blockStrings.join('\n\n').trim();
  if (blocksJoined.isNotEmpty) {
    parts.add(blocksJoined);
  }
  if (preservedSuffix.trim().isNotEmpty) {
    parts.add(preservedSuffix.trim());
  }
  return parts.join('\n\n').trim();
}

/// Result of inserting one or more inline image references into a block list.
class ForAiInlineImageInsertResult {
  final List<ForAiRequestBlock> blocks;
  final int focusedBlockIndex;

  const ForAiInlineImageInsertResult({
    required this.blocks,
    required this.focusedBlockIndex,
  });
}

/// Inserts [imageRefs] inline at [cursorOffset] inside `blocks[blockIndex]` so
/// multiple photos are placed sequentially with an editable continuation block
/// directly below each inserted photo.
ForAiInlineImageInsertResult insertInlineImagesIntoBlocks(
  List<ForAiRequestBlock> blocks, {
  required int blockIndex,
  required int cursorOffset,
  required List<String> imageRefs,
}) {
  final cleanedRefs = imageRefs
      .map((r) => r.trim())
      .where((r) => r.isNotEmpty)
      .toList();
  final working = blocks.isEmpty
      ? <ForAiRequestBlock>[ForAiRequestBlock.empty(id: 'req1')]
      : blocks
          .map(
            (b) => ForAiRequestBlock(
              id: b.id,
              text: b.text,
              imageRefs: b.imageRefs,
            ),
          )
          .toList();
  final safeIndex = blockIndex.clamp(0, working.length - 1);
  if (cleanedRefs.isEmpty) {
    return ForAiInlineImageInsertResult(
      blocks: working,
      focusedBlockIndex: safeIndex,
    );
  }

  final target = working[safeIndex];
  final safeOffset = cursorOffset.clamp(0, target.text.length);
  final beforeText = target.text.substring(0, safeOffset).trimRight();
  final afterText = target.text.substring(safeOffset).trimLeft();
  final existingRefs = List<String>.from(target.imageRefs);
  final splitBeforeExistingRefs = safeOffset < target.text.length;

  final replacement = <ForAiRequestBlock>[];
  var refCursor = 0;

  if (splitBeforeExistingRefs || existingRefs.isEmpty) {
    replacement.add(
      ForAiRequestBlock(
        id: target.id,
        text: beforeText,
        imageRefs: [cleanedRefs[0]],
      ),
    );
    refCursor = 1;
  } else {
    replacement.add(
      ForAiRequestBlock(
        id: target.id,
        text: beforeText,
        imageRefs: existingRefs,
      ),
    );
  }

  while (refCursor < cleanedRefs.length) {
    replacement.add(
      ForAiRequestBlock(
        id: _newShortBlockId(),
        text: '',
        imageRefs: [cleanedRefs[refCursor]],
      ),
    );
    refCursor++;
  }

  final trailingRefs = splitBeforeExistingRefs ? existingRefs : const <String>[];
  replacement.add(
    ForAiRequestBlock(
      id: _newShortBlockId(),
      text: afterText,
      imageRefs: trailingRefs,
    ),
  );

  final updated = <ForAiRequestBlock>[
    ...working.sublist(0, safeIndex),
    ...replacement,
    ...working.sublist(safeIndex + 1),
  ];
  final focusedIndex = safeIndex + replacement.length - 1;
  return ForAiInlineImageInsertResult(
    blocks: updated,
    focusedBlockIndex: focusedIndex,
  );
}

/// Splits `blocks[blockIndex]` immediately after `imageRefs[imageIndex]` so
/// the user can write or continue text directly below that specific photo.
ForAiInlineImageInsertResult splitRequestBlockBelowImage(
  List<ForAiRequestBlock> blocks, {
  required int blockIndex,
  required int imageIndex,
}) {
  if (blocks.isEmpty) {
    return ForAiInlineImageInsertResult(
      blocks: [ForAiRequestBlock.empty(id: 'req1')],
      focusedBlockIndex: 0,
    );
  }
  final working = blocks
      .map(
        (b) => ForAiRequestBlock(
          id: b.id,
          text: b.text,
          imageRefs: b.imageRefs,
        ),
      )
      .toList();
  final safeBlockIndex = blockIndex.clamp(0, working.length - 1);
  final target = working[safeBlockIndex];
  if (target.imageRefs.isEmpty) {
    return ForAiInlineImageInsertResult(
      blocks: working,
      focusedBlockIndex: safeBlockIndex,
    );
  }
  final safeImageIndex = imageIndex.clamp(0, target.imageRefs.length - 1);
  final headRefs = target.imageRefs.sublist(0, safeImageIndex + 1);
  final tailRefs = target.imageRefs.sublist(safeImageIndex + 1);

  target.imageRefs = headRefs;
  final continuation = ForAiRequestBlock(
    id: _newShortBlockId(),
    text: '',
    imageRefs: tailRefs,
  );
  final insertAt = safeBlockIndex + 1;
  working.insert(insertAt, continuation);
  return ForAiInlineImageInsertResult(
    blocks: working,
    focusedBlockIndex: insertAt,
  );
}

List<ForAiRequestBlock> _cloneRequestBlocks(List<ForAiRequestBlock> blocks) {
  if (blocks.isEmpty) {
    return <ForAiRequestBlock>[ForAiRequestBlock.empty(id: 'req1')];
  }
  return blocks
      .map(
        (b) => ForAiRequestBlock(
          id: b.id,
          text: b.text,
          imageRefs: b.imageRefs,
        ),
      )
      .toList();
}

String? _popDraggedImageRef(
  List<ForAiRequestBlock> working, {
  int? sourceBlockIndex,
  int? sourceImageIndex,
  String? imageRef,
}) {
  if (sourceBlockIndex == null) {
    final trimmed = imageRef?.trim() ?? '';
    return trimmed.isEmpty ? null : trimmed;
  }
  if (sourceBlockIndex < 0 || sourceBlockIndex >= working.length) {
    return null;
  }
  final source = working[sourceBlockIndex];
  if (sourceImageIndex != null &&
      sourceImageIndex >= 0 &&
      sourceImageIndex < source.imageRefs.length) {
    return source.imageRefs.removeAt(sourceImageIndex);
  }
  final trimmed = imageRef?.trim() ?? '';
  if (trimmed.isNotEmpty) {
    final idx = source.imageRefs.indexOf(trimmed);
    if (idx != -1) {
      return source.imageRefs.removeAt(idx);
    }
  }
  return null;
}

int _cleanupEmptySourceBlockIfNeeded(
  List<ForAiRequestBlock> working, {
  required int? sourceBlockIndex,
  required int targetBlockIndex,
}) {
  var adjustedTarget = targetBlockIndex;
  if (sourceBlockIndex != null &&
      sourceBlockIndex != targetBlockIndex &&
      sourceBlockIndex >= 0 &&
      sourceBlockIndex < working.length &&
      working.length > 1) {
    final source = working[sourceBlockIndex];
    if (source.text.trim().isEmpty && source.imageRefs.isEmpty) {
      working.removeAt(sourceBlockIndex);
      if (sourceBlockIndex < adjustedTarget) {
        adjustedTarget--;
      }
    }
  }
  return adjustedTarget.clamp(0, working.length - 1);
}

/// Moves an image (from `blocks[sourceBlockIndex].imageRefs` or an unplaced
/// [imageRef]) so it appears directly after [afterLineCount] lines in
/// `blocks[targetBlockIndex].text`.
ForAiInlineImageInsertResult moveRequestBlockImageToLine(
  List<ForAiRequestBlock> blocks, {
  int? sourceBlockIndex,
  int? sourceImageIndex,
  String? imageRef,
  required int targetBlockIndex,
  required int afterLineCount,
}) {
  final working = _cloneRequestBlocks(blocks);
  final safeOrigTarget = targetBlockIndex.clamp(0, working.length - 1);
  final movedRef = _popDraggedImageRef(
    working,
    sourceBlockIndex: sourceBlockIndex,
    sourceImageIndex: sourceImageIndex,
    imageRef: imageRef,
  );
  if (movedRef == null) {
    return ForAiInlineImageInsertResult(
      blocks: working,
      focusedBlockIndex: safeOrigTarget,
    );
  }

  final targetIdx = _cleanupEmptySourceBlockIfNeeded(
    working,
    sourceBlockIndex: sourceBlockIndex,
    targetBlockIndex: safeOrigTarget,
  );
  final target = working[targetIdx];
  final lines = target.text.isEmpty ? <String>[] : target.text.split('\n');
  final safeAfterLines = afterLineCount.clamp(0, lines.length);

  if (lines.isEmpty || safeAfterLines >= lines.length) {
    target.imageRefs.add(movedRef);
    return ForAiInlineImageInsertResult(
      blocks: working,
      focusedBlockIndex: targetIdx,
    );
  }

  if (safeAfterLines == 0) {
    working.insert(
      targetIdx,
      ForAiRequestBlock(
        id: _newShortBlockId(),
        text: '',
        imageRefs: [movedRef],
      ),
    );
    return ForAiInlineImageInsertResult(
      blocks: working,
      focusedBlockIndex: targetIdx,
    );
  }

  final beforeText = lines.sublist(0, safeAfterLines).join('\n').trimRight();
  final afterText = lines.sublist(safeAfterLines).join('\n').trimLeft();
  final existingRefs = List<String>.from(target.imageRefs);
  target.text = beforeText;
  target.imageRefs = [movedRef];
  final insertAt = targetIdx + 1;
  working.insert(
    insertAt,
    ForAiRequestBlock(
      id: _newShortBlockId(),
      text: afterText,
      imageRefs: existingRefs,
    ),
  );
  return ForAiInlineImageInsertResult(
    blocks: working,
    focusedBlockIndex: insertAt,
  );
}

/// Moves an image (from another block, within the same block, or unplaced)
/// into `blocks[targetBlockIndex].imageRefs` at [targetImageIndex].
ForAiInlineImageInsertResult moveRequestBlockImageToSlot(
  List<ForAiRequestBlock> blocks, {
  int? sourceBlockIndex,
  int? sourceImageIndex,
  String? imageRef,
  required int targetBlockIndex,
  required int targetImageIndex,
}) {
  final working = _cloneRequestBlocks(blocks);
  final safeOrigTarget = targetBlockIndex.clamp(0, working.length - 1);
  final movedRef = _popDraggedImageRef(
    working,
    sourceBlockIndex: sourceBlockIndex,
    sourceImageIndex: sourceImageIndex,
    imageRef: imageRef,
  );
  if (movedRef == null) {
    return ForAiInlineImageInsertResult(
      blocks: working,
      focusedBlockIndex: safeOrigTarget,
    );
  }

  final targetIdx = _cleanupEmptySourceBlockIfNeeded(
    working,
    sourceBlockIndex: sourceBlockIndex,
    targetBlockIndex: safeOrigTarget,
  );
  final target = working[targetIdx];
  final insertAt = targetImageIndex.clamp(0, target.imageRefs.length);
  target.imageRefs.insert(insertAt, movedRef);
  return ForAiInlineImageInsertResult(
    blocks: working,
    focusedBlockIndex: targetIdx,
  );
}

/// Inserts a markdown `![사진](imageRef)` line into plain-text [body] after
/// [afterLineCount] lines (moving any existing identical markdown line first).
String insertImageRefAtBodyLine(
  String body, {
  required String imageRef,
  required int afterLineCount,
}) {
  final trimmedRef = imageRef.trim();
  if (trimmedRef.isEmpty) return body;
  final fileName = trimmedRef.split(RegExp(r'[/\\]')).last;
  final rawLines = body.isEmpty ? <String>[] : body.split('\n');
  final filtered = <String>[];
  var removedBeforeTarget = 0;
  for (var i = 0; i < rawLines.length; i++) {
    final line = rawLines[i];
    final match = RegExp(r'^\s*!\[[^\]]*\]\(([^)]+)\)\s*$').firstMatch(line);
    if (match != null) {
      final ref = (match.group(1) ?? '').trim();
      final refBase = ref.split(RegExp(r'[/\\]')).last;
      if (ref == trimmedRef || (fileName.isNotEmpty && refBase == fileName)) {
        if (i < afterLineCount) removedBeforeTarget++;
        continue;
      }
    }
    filtered.add(line);
  }
  final insertAt = (afterLineCount - removedBeforeTarget).clamp(0, filtered.length);
  filtered.insert(insertAt, '![사진]($trimmedRef)');
  return filtered.join('\n');
}
