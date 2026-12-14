import 'package:flutter/material.dart';

/// Pastel sticky-note palette for the iPhone board grid (post-it look).
const List<Color> kStickyPastelNotes = <Color>[
  Color(0xFFFFF59D), // yellow
  Color(0xFFF8BBD0), // pink
  Color(0xFFB3E5FC), // sky
  Color(0xFFC8E6C9), // green
  Color(0xFFE1BEE7), // lavender
  Color(0xFFFFE0B2), // peach
];

/// Stable pastel per memo id (no schema migration).
Color stickyColorForMemoId(String memoId) {
  var hash = 0;
  for (final codeUnit in memoId.codeUnits) {
    hash = (hash * 31 + codeUnit) & 0x7fffffff;
  }
  return kStickyPastelNotes[hash % kStickyPastelNotes.length];
}

/// Warm cork / whiteboard backdrop behind the sticky grid.
BoxDecoration stickyBoardBackgroundDecoration() {
  return const BoxDecoration(
    gradient: LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: <Color>[
        Color(0xFFF8F4EC),
        Color(0xFFEDE6D8),
        Color(0xFFF5F0E6),
      ],
    ),
  );
}
