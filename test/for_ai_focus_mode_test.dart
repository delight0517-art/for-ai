import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memo_squares/ui/for_ai_night_focus_mode.dart';

void main() {
  testWidgets('edits the existing note fields and exits with Escape', (
    tester,
  ) async {
    var savedTitle = 'First title';
    var savedBody = 'First line';

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: FilledButton(
                onPressed: () => Navigator.of(context).push<void>(
                  MaterialPageRoute<void>(
                    builder: (_) => ForAiNightFocusMode(
                      title: savedTitle,
                      body: savedBody,
                      onTitleChanged: (value) => savedTitle = value,
                      onBodyChanged: (value) => savedBody = value,
                    ),
                  ),
                ),
                child: const Text('Open focus mode'),
              ),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open focus mode'));
    await tester.pumpAndSettle();
    expect(find.text('NIGHT STAR'), findsOneWidget);
    expect(find.byTooltip('집중 모드 닫기 (Esc)'), findsOneWidget);

    await tester.enterText(find.byType(TextField).first, 'Revised title');
    await tester.enterText(find.byType(TextField).last, 'Revised body');
    expect(savedTitle, 'Revised title');
    expect(savedBody, 'Revised body');

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('NIGHT STAR'), findsNothing);
    expect(find.text('Open focus mode'), findsOneWidget);
  });

  test('splits focus sentences at punctuation and new lines', () {
    const text = '첫 문장. 두 번째 문장?\n세 번째!';
    final ranges = ForAiFocusTextController.sentenceRanges(text);
    expect(ranges.map((range) => text.substring(range.start, range.end)), [
      '첫 문장.',
      ' 두 번째 문장?\n',
      '세 번째!',
    ]);
  });

  testWidgets('dims sentences outside the caret sentence', (tester) async {
    final controller = ForAiFocusTextController(
      text: 'Earlier sentence. Current sentence.',
    );
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: TextField(controller: controller)),
      ),
    );

    final editable = find.byType(EditableText);
    TextSpan currentSpan() => controller.buildTextSpan(
      context: tester.element(editable),
      style: const TextStyle(color: Colors.white),
      withComposing: false,
    );
    TextSpan childAt(TextSpan parent, int index) =>
        parent.children![index] as TextSpan;

    final initial = currentSpan();
    expect(initial.children, hasLength(2));
    expect(childAt(initial, 0).style?.color?.a, closeTo(0.38, 0.01));
    expect(childAt(initial, 1).style, isNull);

    controller.selection = const TextSelection.collapsed(offset: 3);
    await tester.pump();
    final moved = currentSpan();
    expect(childAt(moved, 0).style, isNull);
    expect(childAt(moved, 1).style?.color?.a, closeTo(0.38, 0.01));
  });
}
