import 'package:flutter_test/flutter_test.dart';

import 'package:memo_squares/data/for_ai_note_store.dart';

void main() {
  const images = <String>['a.jpg', 'b.jpg', 'c.jpg'];

  test(
    'moves a photo to a later position using ReorderableListView indices',
    () {
      expect(ForAiNoteStore.reorderImagePaths(images, 0, 2), <String>[
        'b.jpg',
        'c.jpg',
        'a.jpg',
      ]);
    },
  );

  test('moves a photo to an earlier position', () {
    expect(ForAiNoteStore.reorderImagePaths(images, 2, 0), <String>[
      'c.jpg',
      'a.jpg',
      'b.jpg',
    ]);
  });

  test('leaves the order unchanged for a no-op or invalid index', () {
    expect(ForAiNoteStore.reorderImagePaths(images, 1, 1), images);
    expect(ForAiNoteStore.reorderImagePaths(images, -1, 2), images);
  });
}
