import 'package:flutter/material.dart';

import '../data/models.dart';

/// Named look presets. **classic** matches the original MemoSquare defaults.
class MemoThemePreset {
  const MemoThemePreset({
    required this.id,
    required this.label,
    required this.settings,
  });

  final String id;
  final String label;
  final MemoUiSettings settings;
}

class MemoThemePresets {
  MemoThemePresets._();

  static const String classicId = 'classic';

  static final MemoThemePreset classic = MemoThemePreset(
    id: classicId,
    label: 'MemoSquare Classic',
    settings: MemoUiSettings.defaults(),
  );

  static final MemoThemePreset ocean = MemoThemePreset(
    id: 'ocean',
    label: 'Ocean Calm',
    settings: MemoUiSettings.defaults().copyWith(
      primaryColor: const Color(0xFFE8F4FC),
      secondaryColor: const Color(0xFFB8D9EE),
      accentColor: const Color(0xFF0E7490),
      textColor: const Color(0xFF0C2D3E),
    ),
  );

  static final MemoThemePreset sunset = MemoThemePreset(
    id: 'sunset',
    label: 'Warm Sunset',
    settings: MemoUiSettings.defaults().copyWith(
      primaryColor: const Color(0xFFFFF4EB),
      secondaryColor: const Color(0xFFFFDCC8),
      accentColor: const Color(0xFFE85D04),
      textColor: const Color(0xFF3D1F0F),
    ),
  );

  static final MemoThemePreset forest = MemoThemePreset(
    id: 'forest',
    label: 'Soft Forest',
    settings: MemoUiSettings.defaults().copyWith(
      primaryColor: const Color(0xFFEEF8EE),
      secondaryColor: const Color(0xFFC8E6C9),
      accentColor: const Color(0xFF2E7D32),
      textColor: const Color(0xFF1B2E1B),
    ),
  );

  static final List<MemoThemePreset> all = <MemoThemePreset>[
    classic,
    ocean,
    sunset,
    forest,
  ];

  static MemoThemePreset byId(String? id) {
    if (id == null || id.isEmpty) {
      return classic;
    }
    for (final p in all) {
      if (p.id == id) {
        return p;
      }
    }
    return classic;
  }
}
