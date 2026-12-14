import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

class ForAiNightFocusMode extends StatefulWidget {
  const ForAiNightFocusMode({
    required this.title,
    required this.body,
    required this.onTitleChanged,
    required this.onBodyChanged,
    super.key,
  });

  final String title;
  final String body;
  final ValueChanged<String> onTitleChanged;
  final ValueChanged<String> onBodyChanged;

  @override
  State<ForAiNightFocusMode> createState() => _ForAiNightFocusModeState();
}

class _ForAiNightFocusModeState extends State<ForAiNightFocusMode> {
  late final TextEditingController _titleController;
  late final ForAiFocusTextController _bodyController;
  final FocusNode _bodyFocusNode = FocusNode();

  @override
  void initState() {
    super.initState();
    _titleController = TextEditingController(text: widget.title);
    _bodyController = ForAiFocusTextController(text: widget.body);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _bodyFocusNode.requestFocus();
    });
  }

  @override
  void dispose() {
    _titleController.dispose();
    _bodyController.dispose();
    _bodyFocusNode.dispose();
    super.dispose();
  }

  void _close() => Navigator.of(context).maybePop();

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): _close},
      child: Focus(
        autofocus: true,
        child: Scaffold(
          backgroundColor: const Color(0xFF080D1B),
          body: Stack(
            children: [
              const Positioned.fill(
                child: IgnorePointer(
                  child: CustomPaint(painter: _NightStarsPainter()),
                ),
              ),
              SafeArea(
                child: Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 18,
                        vertical: 8,
                      ),
                      child: Row(
                        children: [
                          const Icon(
                            Icons.nights_stay_outlined,
                            color: Color(0xFFF4D58D),
                            size: 18,
                          ),
                          const SizedBox(width: 8),
                          const Text(
                            'NIGHT STAR',
                            style: TextStyle(
                              color: Color(0xFFB8C3DE),
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                              letterSpacing: 2.2,
                            ),
                          ),
                          const Spacer(),
                          IconButton(
                            tooltip: '집중 모드 닫기 (Esc)',
                            onPressed: _close,
                            icon: const Icon(
                              Icons.close_rounded,
                              color: Color(0xFFB8C3DE),
                            ),
                          ),
                        ],
                      ),
                    ),
                    Expanded(
                      child: Center(
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 760),
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(28, 20, 28, 12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                TextField(
                                  controller: _titleController,
                                  onChanged: widget.onTitleChanged,
                                  textCapitalization:
                                      TextCapitalization.sentences,
                                  style: const TextStyle(
                                    color: Color(0xFFF3E9CE),
                                    fontSize: 24,
                                    fontWeight: FontWeight.w700,
                                    height: 1.3,
                                  ),
                                  decoration: const InputDecoration(
                                    hintText: '제목 없음',
                                    hintStyle: TextStyle(
                                      color: Color(0xFF58647C),
                                    ),
                                    border: InputBorder.none,
                                  ),
                                ),
                                const SizedBox(height: 12),
                                Expanded(
                                  child: TextField(
                                    controller: _bodyController,
                                    focusNode: _bodyFocusNode,
                                    onChanged: widget.onBodyChanged,
                                    expands: true,
                                    minLines: null,
                                    maxLines: null,
                                    keyboardType: TextInputType.multiline,
                                    textCapitalization:
                                        TextCapitalization.sentences,
                                    textAlignVertical: TextAlignVertical.top,
                                    style: const TextStyle(
                                      color: Color(0xFFD5DDF0),
                                      fontSize: 17,
                                      height: 1.8,
                                    ),
                                    decoration: const InputDecoration(
                                      hintText: '조용히 생각을 이어가세요…',
                                      hintStyle: TextStyle(
                                        color: Color(0xFF58647C),
                                      ),
                                      border: InputBorder.none,
                                      contentPadding: EdgeInsets.zero,
                                    ),
                                  ),
                                ),
                                const SizedBox(height: 10),
                                const Text(
                                  '작성 내용은 For AI 메모에 자동 저장됩니다 · Esc로 닫기',
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    color: Color(0xFF7985A0),
                                    fontSize: 11,
                                  ),
                                ),
                                const SizedBox(height: 8),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class ForAiFocusTextController extends TextEditingController {
  ForAiFocusTextController({super.text});

  static const fadedSentenceAlpha = 0.38;

  static List<TextRange> sentenceRanges(String text) {
    if (text.isEmpty) return const [];
    final ranges = <TextRange>[];
    var start = 0;
    for (final match in RegExp(r'[.!?。！？\n]+').allMatches(text)) {
      if (match.end <= start) continue;
      ranges.add(TextRange(start: start, end: match.end));
      start = match.end;
    }
    if (start < text.length) {
      ranges.add(TextRange(start: start, end: text.length));
    }
    return ranges.isEmpty ? [TextRange(start: 0, end: text.length)] : ranges;
  }

  @override
  TextSpan buildTextSpan({
    required BuildContext context,
    TextStyle? style,
    required bool withComposing,
  }) {
    final composing = value.composing;
    if (text.isEmpty ||
        (withComposing && composing.isValid && !composing.isCollapsed)) {
      return super.buildTextSpan(
        context: context,
        style: style,
        withComposing: withComposing,
      );
    }

    final ranges = sentenceRanges(text);
    final caret = selection.isValid
        ? selection.extentOffset.clamp(0, text.length)
        : text.length;
    var activeIndex = ranges.indexWhere(
      (range) => caret >= range.start && caret <= range.end,
    );
    if (activeIndex < 0) activeIndex = ranges.length - 1;
    final color = (style?.color ?? Colors.white).withValues(
      alpha: fadedSentenceAlpha,
    );

    return TextSpan(
      style: style,
      children: [
        for (var index = 0; index < ranges.length; index++)
          TextSpan(
            text: text.substring(ranges[index].start, ranges[index].end),
            style: index == activeIndex ? null : TextStyle(color: color),
          ),
      ],
    );
  }
}

class _NightStarsPainter extends CustomPainter {
  const _NightStarsPainter();

  static const _stars = <(double, double, double, double)>[
    (0.08, 0.12, 1.2, 0.50),
    (0.21, 0.26, 0.9, 0.34),
    (0.77, 0.16, 1.4, 0.42),
    (0.91, 0.32, 0.8, 0.30),
    (0.14, 0.72, 1.1, 0.28),
    (0.84, 0.78, 1.3, 0.32),
    (0.66, 0.91, 0.8, 0.24),
    (0.38, 0.08, 0.7, 0.30),
  ];

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = const Color(0xFFE4ECFF);
    for (final (x, y, radius, opacity) in _stars) {
      paint.color = const Color(0xFFE4ECFF).withValues(alpha: opacity);
      canvas.drawCircle(Offset(size.width * x, size.height * y), radius, paint);
    }
  }

  @override
  bool shouldRepaint(covariant _NightStarsPainter oldDelegate) => false;
}
