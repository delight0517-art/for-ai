import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memo_squares/ui/for_ai_authorship_text_controller.dart';

void main() {
  String collectPlainText(InlineSpan span) {
    return span.toPlainText();
  }

  List<({String text, Color? color, TextDecoration? decoration})> flattenSpans(
    TextSpan root,
  ) {
    final result = <({String text, Color? color, TextDecoration? decoration})>[];
    void visit(InlineSpan span) {
      if (span is TextSpan) {
        if ((span.text ?? '').isNotEmpty) {
          result.add((
            text: span.text!,
            color: span.style?.color,
            decoration: span.style?.decoration,
          ));
        }
        for (final child in span.children ?? const <InlineSpan>[]) {
          visit(child);
        }
      }
    }

    visit(root);
    return result;
  }

  testWidgets(
    'preserves plain text and distinguishes human, AI-structured, and meta lines',
    (tester) async {
      const sample =
          '사용자가 위에 새로 추가한 평상어 메모입니다\n'
          '<!-- for_ai_stage1_structured:v1 raw_hash=abc1234567 -->\n'
          '<!-- for_ai_os_status: win=false, mac=false -->\n'
          '# 📋 에디터 색상 구분\n'
          '\n'
          '## 🍎 Mac 할 일 [Mac]\n'
          '- [ ] AI 작성 영역과 사용자 작성 영역 색상 분리\n'
          '\n'
          '---\n'
          '## 📝 원문 (보존)\n'
          '```text\n'
          '인간이 쓴 것과 ai가 정리한 것 색이 다르게 보여줘\n'
          '```\n'
          '<!-- for_ai_stage1_end -->\n'
          '사용자가 하단에 추가로 적은 메모\n'
          '\n'
          '─── 🤖 Auto FOR AI 처리 현황 ───\n'
          '상태: 🔄 진행중\n'
          '─────────────────────────────\n'
          '[Auto FOR AI 상태] Mac 대기\n'
          '모델/실행: gemini-3.8-flash-low';

      final controller = ForAiAuthorshipTextController(text: sample);
      late TextSpan renderedSpan;

      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData.light(),
          home: Builder(
            builder: (context) {
              renderedSpan = controller.buildTextSpan(
                context: context,
                style: const TextStyle(fontSize: 16),
                withComposing: false,
              );
              return const SizedBox.shrink();
            },
          ),
        ),
      );

      expect(collectPlainText(renderedSpan), sample);

      final flat = flattenSpans(renderedSpan);
      final humanColor = ForAiAuthorshipTextController.colorForAuthor(
        ForAiTextAuthor.human,
        brightness: Brightness.light,
      );
      final aiColor = ForAiAuthorshipTextController.colorForAuthor(
        ForAiTextAuthor.ai,
        brightness: Brightness.light,
      );
      final metaColor = ForAiAuthorshipTextController.colorForAuthor(
        ForAiTextAuthor.meta,
        brightness: Brightness.light,
      );

      bool hasColorForSubstring(String needle, Color expected) {
        return flat.any((p) => p.text.contains(needle) && p.color == expected);
      }

      expect(hasColorForSubstring('사용자가 위에 새로 추가한 평상어 메모입니다', humanColor), isTrue);
      expect(hasColorForSubstring('인간이 쓴 것과 ai가 정리한 것 색이 다르게 보여줘', humanColor), isTrue);
      expect(hasColorForSubstring('사용자가 하단에 추가로 적은 메모', humanColor), isTrue);

      expect(hasColorForSubstring('# 📋 에디터 색상 구분', aiColor), isTrue);
      expect(hasColorForSubstring('- [ ] AI 작성 영역과 사용자 작성 영역 색상 분리', aiColor), isTrue);

      expect(hasColorForSubstring('<!-- for_ai_stage1_structured:v1', metaColor), isTrue);
      expect(hasColorForSubstring('<!-- for_ai_stage1_end -->', metaColor), isTrue);
      expect(hasColorForSubstring('## 📝 원문 (보존)', metaColor), isTrue);
      expect(hasColorForSubstring('🤖 Auto FOR AI 처리 현황', metaColor), isTrue);
      expect(hasColorForSubstring('[Auto FOR AI 상태]', metaColor), isTrue);
      expect(hasColorForSubstring('모델/실행: gemini-3.8-flash-low', metaColor), isTrue);
    },
  );

  testWidgets('preserves IME composing underline across segment boundaries', (
    tester,
  ) async {
    const sample =
        '안녕\n'
        '<!-- for_ai_stage1_structured:v1 raw_hash=0000000000 -->\n'
        '# 📋 제목';
    final controller = ForAiAuthorshipTextController();
    final compStart = sample.indexOf('안녕') + 1;
    final compEnd = sample.indexOf('제목') + 1;
    controller.value = TextEditingValue(
      text: sample,
      composing: TextRange(start: compStart, end: compEnd),
    );

    late TextSpan renderedSpan;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.light(),
        home: Builder(
          builder: (context) {
            renderedSpan = controller.buildTextSpan(
              context: context,
              style: const TextStyle(fontSize: 16),
              withComposing: true,
            );
            return const SizedBox.shrink();
          },
        ),
      ),
    );

    expect(collectPlainText(renderedSpan), sample);
    final flat = flattenSpans(renderedSpan);
    final underlinedText = flat
        .where((p) => p.decoration == TextDecoration.underline)
        .map((p) => p.text)
        .join();
    expect(underlinedText, sample.substring(compStart, compEnd));
  });
}
