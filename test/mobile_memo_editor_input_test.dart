import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memo_squares/data/models.dart';
import 'package:memo_squares/format/memo_text_format.dart';
import 'package:memo_squares/ui/mobile_memo_editor.dart';

void main() {
  testWidgets('selection changes do not postpone publishing a text edit', (
    tester,
  ) async {
    final memo = MemoSquare.newMemo(index: 1);
    final published = <MemoSquare>[];
    await tester.pumpWidget(
      MaterialApp(
        home: MobileMemoEditor(
          memo: memo,
          settings: MemoUiSettings.defaults(),
          onMemoChanged: published.add,
        ),
      ),
    );
    final body = find.byWidgetPredicate(
      (widget) =>
          widget is TextField && widget.controller is MemoRichTextController,
    );
    await tester.enterText(body, '수정된 본문');
    await tester.pump(const Duration(milliseconds: 600));
    final controller = tester.widget<TextField>(body).controller!;
    controller.selection = const TextSelection.collapsed(offset: 1);
    await tester.pump(const Duration(milliseconds: 500));
    expect(published, hasLength(1));
    expect(published.single.activeTab.content, '수정된 본문');
    controller.selection = const TextSelection.collapsed(offset: 2);
    await tester.pump(const Duration(seconds: 2));
    expect(published, hasLength(1));
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
