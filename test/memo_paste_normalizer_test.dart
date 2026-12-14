import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memo_squares/format/memo_paste_normalizer.dart';

void main() {
  final formatter = MemoPasteMarkdownNormalizer();

  test('ordinary edits in a long document pass through unchanged', () {
    final text = 'long note content ' * 10000;
    final oldValue = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    final newValue = TextEditingValue(
      text: '${text}x',
      selection: TextSelection.collapsed(offset: text.length + 1),
    );

    expect(formatter.formatEditUpdate(oldValue, newValue), newValue);
  });

  test('same-length Korean IME composition stays on the fast path', () {
    final prefix = 'long note content ' * 10000;
    final oldText = '$prefixㅎ';
    final newText = '$prefix하';
    final oldValue = TextEditingValue(
      text: oldText,
      selection: TextSelection.collapsed(offset: oldText.length),
      composing: TextRange(start: prefix.length, end: oldText.length),
    );
    final newValue = TextEditingValue(
      text: newText,
      selection: TextSelection.collapsed(offset: newText.length),
      composing: TextRange(start: prefix.length, end: newText.length),
    );

    expect(formatter.formatEditUpdate(oldValue, newValue), newValue);
  });

  test('large paste at the caret keeps markdown normalization', () {
    final oldValue = TextEditingValue(
      text: 'note ',
      selection: TextSelection.collapsed(offset: 5),
    );
    final newValue = TextEditingValue(
      text: 'note __important text__',
      selection: TextSelection.collapsed(offset: 23),
    );

    final result = formatter.formatEditUpdate(oldValue, newValue);

    expect(result.text, 'note **important text**');
    expect(result.selection, TextSelection.collapsed(offset: 23));
  });

  test('small net-growth paste replacing a selection keeps normalization', () {
    final oldValue = TextEditingValue(
      text: 'replace word',
      selection: TextSelection(baseOffset: 8, extentOffset: 12),
    );
    final newValue = TextEditingValue(
      text: 'replace __bold__',
      selection: TextSelection.collapsed(offset: 16),
    );

    final result = formatter.formatEditUpdate(oldValue, newValue);

    expect(result.text, 'replace **bold**');
    expect(result.selection, TextSelection.collapsed(offset: 16));
  });

  test(
    'IME composition commit still normalizes a short net-growth replacement',
    () {
      final oldValue = TextEditingValue(
        text: 'prefix 123456',
        selection: TextSelection.collapsed(offset: 13),
        composing: TextRange(start: 7, end: 13),
      );
      final newValue = TextEditingValue(
        text: 'prefix __bold__',
        selection: TextSelection.collapsed(offset: 15),
      );

      final result = formatter.formatEditUpdate(oldValue, newValue);

      expect(result.text, 'prefix **bold**');
      expect(result.selection, TextSelection.collapsed(offset: 15));
    },
  );
}
