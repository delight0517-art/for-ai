import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:memo_squares/ui/for_ai_voice_notes.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('offers device-local speech input in the macOS app', (
    tester,
  ) async {
    if (!Platform.isMacOS) return;
    SharedPreferences.setMockInitialValues({});
    final calls = <String>[];
    const channel = MethodChannel('appmemo/voice_notes');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls.add(call.method);
          return call.method == 'start' ? true : null;
        });
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ForAiVoiceNotes(onUseNote: (_) {}, onNotesChanged: () {}),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('음성 받아쓰기'), findsOneWidget);
    await tester.tap(find.text('음성 받아쓰기'));
    // Recording shows an indeterminate LinearProgressIndicator, so settling
    // all animations can never complete until the user stops recording.
    await tester.pump();
    expect(calls, <String>['start']);
    expect(find.text('받아쓰기 중지'), findsOneWidget);
    await tester.tap(find.text('받아쓰기 중지'));
    await tester.pumpAndSettle();
    expect(calls, <String>['start', 'stop']);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  testWidgets('migrates old account notes to device-only storage', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'for_ai_voice_notes_v1_test-account': jsonEncode(<Map<String, Object>>[
        <String, Object>{
          'id': 'keep-me',
          'text': '방석을 챙기기',
          'createdAt': '2026-10-22T09:00:00.000',
          'status': 'ready',
        },
        <String, Object>{
          'id': 'expired',
          'text': '지난 처리 노트',
          'createdAt': '2026-09-01T09:00:00.000',
          'status': 'processed',
          'processedAt': DateTime.now()
              .subtract(const Duration(days: 31))
              .toIso8601String(),
        },
      ]),
    });

    final prefs = await SharedPreferences.getInstance();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ForAiVoiceNotes(onUseNote: (_) {}, onNotesChanged: () {}),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 20));

    expect(find.text('방석을 챙기기'), findsOneWidget);
    expect(find.text('지난 처리 노트'), findsNothing);
    expect(prefs.containsKey('for_ai_voice_notes_v1_test-account'), isFalse);
    final localNotes =
        jsonDecode(prefs.getString('for_ai_voice_notes_v1')!) as List;
    expect(localNotes, hasLength(1));
    expect((localNotes.single as Map)['text'], '방석을 챙기기');
  });
}
