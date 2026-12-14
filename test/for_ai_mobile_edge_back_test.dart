import 'package:flutter_test/flutter_test.dart';

import 'package:memo_squares/ui/for_ai_mobile_edge_back.dart';

void main() {
  test('accepts a deliberate swipe beginning in the left edge zone', () {
    expect(
      shouldCompleteForAiEdgeBackSwipe(startX: 12, distance: 84, velocityX: 0),
      isTrue,
    );
    expect(
      shouldCompleteForAiEdgeBackSwipe(
        startX: 12,
        distance: 24,
        velocityX: 650,
      ),
      isTrue,
    );
  });

  test('ignores gestures outside the edge or moving back toward the edge', () {
    expect(
      shouldCompleteForAiEdgeBackSwipe(
        startX: 17,
        distance: 100,
        velocityX: 800,
      ),
      isFalse,
    );
    expect(
      shouldCompleteForAiEdgeBackSwipe(
        startX: 8,
        distance: -30,
        velocityX: 900,
      ),
      isFalse,
    );
    expect(
      shouldCompleteForAiEdgeBackSwipe(startX: 8, distance: 79, velocityX: 599),
      isFalse,
    );
  });

  test('expands edge zone by left safe-area padding when present', () {
    expect(forAiMobileEdgeBackZoneWidth(0), 16.0);
    expect(forAiMobileEdgeBackZoneWidth(24), 40.0);
    expect(
      shouldCompleteForAiEdgeBackSwipe(
        startX: 36,
        distance: 90,
        velocityX: 0,
        leftSafePadding: 24,
      ),
      isTrue,
    );
  });
}
