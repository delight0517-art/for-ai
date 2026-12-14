import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:memo_squares/data/quick_note_store.dart';
import 'package:memo_squares/ui/quick_note_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('typing is available while account verification is pending', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({'bluecloud_token': 'test-token'});
    final response = Completer<http.Response>();
    await http.runWithClient(() async {
      await tester.pumpWidget(const MaterialApp(home: QuickNoteScreen()));
      await tester.pump();
      await tester.pump();
      expect(find.byType(TextField), findsOneWidget);
      await tester.enterText(find.byType(TextField), '네트워크 대기 없이 입력');
      await tester.pump(const Duration(milliseconds: 500));
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(quickNotesStorageKey);
      expect(QuickNoteStore(prefs).read().single['text'], '네트워크 대기 없이 입력');
      tester.widget<TextField>(find.byType(TextField)).controller!.selection =
          const TextSelection.collapsed(offset: 2);
      await tester.pump(const Duration(milliseconds: 500));
      expect(prefs.getString(quickNotesStorageKey), saved);
      response.complete(http.Response('{}', 503));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
    }, () => MockClient((_) => response.future));
  });

  test('quick notes upsert without replacing other notes', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final store = QuickNoteStore(preferences);
    final first = DateTime(2026, 10, 22, 10);
    final second = DateTime(2026, 10, 22, 11);

    await store.save('one', '첫 메모', first);
    await store.save('two', '두 번째 메모', second);
    await store.save('one', '수정한 첫 메모', first);

    final saved = store.read();
    expect(saved, hasLength(2));
    expect(
      saved.map((note) => note['id']),
      containsAll(<String>['one', 'two']),
    );
    expect(
      saved.singleWhere((note) => note['id'] == 'one')['text'],
      '수정한 첫 메모',
    );
    expect(
      jsonDecode(preferences.getString(quickNotesStorageKey)!),
      isA<List>(),
    );
  });

  test('quick notes persist app section and custom section names', () async {
    SharedPreferences.setMockInitialValues({});
    final preferences = await SharedPreferences.getInstance();
    final store = QuickNoteStore(preferences);

    await store.save(
      'app-note',
      'Detox에서 발견한 점',
      DateTime(2026, 11, 12),
      appName: 'Detox',
    );
    final names = await store.addAppName('My Reading App');

    expect(store.read().single['appName'], 'Detox');
    expect(names, containsAll(<String>['For AI', 'Detox', 'My Reading App']));
    expect(
      QuickNoteStore(preferences).readAppNames(),
      contains('My Reading App'),
    );
  });

  testWidgets('switching app starts a separately tagged note', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const MaterialApp(home: QuickNoteScreen()));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField), 'For AI 생각');
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.widgetWithText(ChoiceChip, 'Detox'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'Detox 메모');
    await tester.pump(const Duration(milliseconds: 500));

    final preferences = await SharedPreferences.getInstance();
    final notes = QuickNoteStore(preferences).read();
    expect(notes, hasLength(2));
    expect(notes.first['text'], 'Detox 메모');
    expect(notes.first['appName'], 'Detox');
    expect(notes.last['appName'], 'For AI');
  });

  testWidgets('opens on a blank page and starts a fresh note each time', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const MaterialApp(home: QuickNoteScreen()));
    await tester.pumpAndSettle();

    expect(find.text('여기에 바로 적어 보세요…'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '밖에서 적은 메모');
    await tester.pump(const Duration(milliseconds: 500));

    final preferences = await SharedPreferences.getInstance();
    expect(QuickNoteStore(preferences).read().single['text'], '밖에서 적은 메모');

    await tester.tap(find.byTooltip('새 메모'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      '',
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(const MaterialApp(home: QuickNoteScreen()));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      '',
    );
    expect(QuickNoteStore(preferences).read().single['text'], '밖에서 적은 메모');
  });

  testWidgets('connects the existing Blue Cloud account session', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await http.runWithClient(
      () async {
        await tester.pumpWidget(const MaterialApp(home: QuickNoteScreen()));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('계정 연결'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Blue Cloud 로그인'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField).at(1), 'demo-user');
        await tester.enterText(
          find.byType(TextField).at(2),
          'not-a-real-password',
        );
        await tester.tap(find.text('로그인'));
        await tester.pumpAndSettle();

        final preferences = await SharedPreferences.getInstance();
        expect(preferences.getString('bluecloud_token'), 'test-token');
        expect(preferences.getString('bluecloud_cloud_user_id'), 'user-123');
        expect(find.byIcon(Icons.cloud_done_rounded), findsOneWidget);
      },
      () => MockClient((request) async {
        expect(request.method, 'POST');
        expect(request.url.path, '/api/auth/login');
        return http.Response(
          jsonEncode(<String, Object>{
            'token': 'test-token',
            'user': <String, String>{
              'cloudUserId': 'user-123',
              'username': 'demo-user',
            },
          }),
          200,
        );
      }),
    );
  });
}
