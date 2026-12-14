import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:memo_squares/ui/for_ai_sketch_pad.dart';

void main() {
  testWidgets('drawn strokes insert as a white-background PNG', (tester) async {
    Uint8List? inserted;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 600,
              height: 500,
              child: ForAiSketchPad(
                onCancel: () {},
                onInsert: (bytes) async => inserted = bytes,
              ),
            ),
          ),
        ),
      ),
    );

    final button = tester.widget<FilledButton>(find.byType(FilledButton));
    expect(button.onPressed, isNull);

    final canvas = find.byKey(const ValueKey('for-ai-sketch-canvas'));
    final rect = tester.getRect(canvas);
    final gesture = await tester.startGesture(
      Offset(rect.left + rect.width * .25, rect.center.dy),
    );
    await gesture.moveTo(Offset(rect.left + rect.width * .75, rect.center.dy));
    await gesture.up();
    await tester.pump();

    expect(
      tester.widget<FilledButton>(find.byType(FilledButton)).onPressed,
      isNotNull,
    );
    await tester.tap(find.byType(FilledButton));
    await tester.pump();
    expect(inserted, isNotNull);
    expect(inserted!.take(8), [137, 80, 78, 71, 13, 10, 26, 10]);

    final decoded = img.decodePng(inserted!);
    expect(decoded, isNotNull);
    expect(decoded!.width, 1200);
    expect(decoded.height, 800);
    expect(decoded.getPixel(600, 400).r.toInt(), lessThan(80));
    expect(decoded.getPixel(0, 0).r.toInt(), greaterThan(240));
  });
}
