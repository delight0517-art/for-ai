import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

const quickNotesStorageKey = 'memosky_quick_notes_v1';
const quickNoteAppNamesStorageKey = 'for_ai_quick_note_app_names_v1';
const defaultQuickNoteAppNames = <String>[
  'For AI',
  'Detox',
  'Pomodoro',
  'RiseSync',
  'Firefox',
  '3F Browser',
  'Only Chat',
  '일반',
];

class QuickNoteStore {
  QuickNoteStore(this._preferences);

  final SharedPreferences _preferences;

  List<String> readAppNames() {
    final saved =
        _preferences.getStringList(quickNoteAppNamesStorageKey) ??
        const <String>[];
    final names = <String>[...defaultQuickNoteAppNames];
    for (final name in saved) {
      final value = name.trim();
      if (value.isNotEmpty &&
          !names.any(
            (existing) => existing.toLowerCase() == value.toLowerCase(),
          )) {
        names.add(value);
      }
    }
    return names;
  }

  Future<List<String>> addAppName(String name) async {
    final value = name.trim();
    if (value.isEmpty) return readAppNames();
    final names = readAppNames();
    if (names.any(
      (existing) => existing.toLowerCase() == value.toLowerCase(),
    )) {
      return names;
    }
    names.add(value);
    await _preferences.setStringList(
      quickNoteAppNamesStorageKey,
      names.where((item) => !defaultQuickNoteAppNames.contains(item)).toList(),
    );
    return names;
  }

  List<Map<String, dynamic>> read() {
    final raw = _preferences.getString(quickNotesStorageKey);
    if (raw == null) return <Map<String, dynamic>>[];
    try {
      return (jsonDecode(raw) as List)
          .whereType<Map>()
          .map((row) => Map<String, dynamic>.from(row))
          .toList();
    } on FormatException {
      return <Map<String, dynamic>>[];
    } on TypeError {
      return <Map<String, dynamic>>[];
    }
  }

  Future<void> save(
    String id,
    String text,
    DateTime createdAt, {
    String appName = '일반',
  }) async {
    final content = text.trimRight();
    if (content.trim().isEmpty) return;
    final notes = read();
    final index = notes.indexWhere((note) => note['id'] == id);
    final note = <String, dynamic>{
      'id': id,
      'text': content,
      'appName': appName.trim().isEmpty ? '일반' : appName.trim(),
      'createdAt': createdAt.toIso8601String(),
      'updatedAt': DateTime.now().toIso8601String(),
    };
    if (index < 0) {
      notes.insert(0, note);
    } else {
      notes[index] = note;
    }
    await _preferences.setString(quickNotesStorageKey, jsonEncode(notes));
  }

  String newId() => const Uuid().v4();
}
