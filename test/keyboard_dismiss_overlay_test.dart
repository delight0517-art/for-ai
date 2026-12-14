import 'package:flutter_test/flutter_test.dart';
import 'package:memo_squares/widgets/keyboard_dismiss_overlay.dart';

void main() {
  group('shouldDismissKeyboardDrag', () {
    test('dismisses after 28px drag', () {
      expect(
        shouldDismissKeyboardDrag(dragOffset: 28, flickVelocityY: 0),
        isTrue,
      );
    });

    test('dismisses on fast downward flick', () {
      expect(
        shouldDismissKeyboardDrag(dragOffset: 0, flickVelocityY: 221),
        isTrue,
      );
    });

    test('does not dismiss on small drag or slow flick', () {
      expect(
        shouldDismissKeyboardDrag(dragOffset: 12, flickVelocityY: 100),
        isFalse,
      );
    });
  });
}
