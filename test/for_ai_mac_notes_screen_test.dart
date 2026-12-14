import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:memo_squares/data/for_ai_note_store.dart';
import 'package:memo_squares/ui/for_ai_mac_notes_screen.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const pathProviderChannel = MethodChannel('plugins.flutter.io/path_provider');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late Directory supportDirectory;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    supportDirectory =
        await Directory.systemTemp.createTemp('for-ai-mac-notes-test-');
    messenger.setMockMethodCallHandler(pathProviderChannel, (call) async {
      if (call.method == 'getApplicationSupportDirectory') {
        return supportDirectory.path;
      }
      return null;
    });
  });

  tearDown(() async {
    messenger.setMockMethodCallHandler(pathProviderChannel, null);
    if (await supportDirectory.exists()) {
      await supportDirectory.delete(recursive: true);
    }
  });

  testWidgets('renders Apple Notes Mac interface with sidebar and editor', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() => tester.view.resetPhysicalSize());

    await tester.pumpWidget(
      const MaterialApp(
        home: ForAiMacNotesScreen(),
      ),
    );
    await _pumpUntil(tester, () => find.text('검색').evaluate().isNotEmpty);

    // Verify Apple Notes toolbar and buttons exist
    expect(find.text('검색'), findsOneWidget);
    expect(find.text('AI 스마트 정돈'), findsOneWidget);
    expect(find.byTooltip('붙여넣기 (Cmd+V · 사진 자동 첨부)'), findsOneWidget);
    expect(find.byTooltip('OnlyChat 전송'), findsOneWidget);
    expect(find.byTooltip('설정 (Cmd+,)'), findsOneWidget);

    // Verify initial note is selected and title editor is visible
    expect(find.text('새로운 앱 아이디어'), findsWidgets);

    // Test creating a new note
    final addBtn = find.byTooltip('새로운 메모 (Cmd+N)');
    expect(addBtn, findsOneWidget);
    await tester.tap(addBtn);
    await _pumpUntil(tester, () => find.text('2개의 메모').evaluate().isNotEmpty);

    // Notes count increased
    expect(find.text('2개의 메모'), findsOneWidget);

    // Test opening settings dialog
    final settingsBtn = find.byTooltip('설정 (Cmd+,)');
    expect(settingsBtn, findsOneWidget);
    await tester.tap(settingsBtn);
    await _pumpUntil(tester, () => find.text('1 for AI 설정').evaluate().isNotEmpty);

    // Settings modal verified
    expect(find.text('1 for AI 설정'), findsOneWidget);
    expect(find.text('🤖 OnlyChat & Mac for AI 연동'), findsOneWidget);
    expect(find.text('🌐 Blue Cloud (Brainwire) 실시간 계정 동기화'), findsOneWidget);
    expect(find.text('☁️ Google Drive 멀티 디바이스 동기화'), findsOneWidget);

    // Close settings dialog
    await tester.ensureVisible(find.text('완료'));
    await tester.pump();
    await tester.tap(find.text('완료'));
    await tester.pump(const Duration(milliseconds: 100));
  });

  testWidgets('Mac note filters and secondary-click menu are available', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() => tester.view.resetPhysicalSize());

    await tester.pumpWidget(
      const MaterialApp(home: ForAiMacNotesScreen()),
    );
    await _pumpUntil(tester, () => find.text('검색').evaluate().isNotEmpty);

    for (final label in <String>[
      '전체',
      '둘다 미완',
      '윈도우 할것',
      '맥 할것',
      '둘다 완료',
    ]) {
      expect(find.widgetWithText(ChoiceChip, label), findsOneWidget);
    }

    await tester.tap(
      find.text('새로운 앱 아이디어').first,
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    expect(find.text('창 ID 복사'), findsOneWidget);
    expect(find.text('제목 복사'), findsOneWidget);
    expect(find.text('[[노트 링크]] 복사'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    final windowsFilter = find.widgetWithText(ChoiceChip, '윈도우 할것');
    await tester.tap(windowsFilter);
    await tester.pump();
    expect(tester.widget<ChoiceChip>(windowsFilter).selected, isTrue);
  });

  testWidgets('AI smart organize formats notes with title and checklist on Mac', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() => tester.view.resetPhysicalSize());

    await tester.pumpWidget(
      const MaterialApp(
        home: ForAiMacNotesScreen(),
      ),
    );
    await _pumpUntil(tester, () => bodyFieldFinder(tester).evaluate().isNotEmpty);

    // Find the body text field
    final bodyField = find.byWidgetPredicate(
      (w) => w is TextField &&
          w.decoration?.hintText?.contains('Request #1 내용을 입력하세요') == true,
    );
    expect(bodyField, findsOneWidget);

    await tester.enterText(
      bodyField,
      '챙겨줘 앱 만들기\n'
      '- 물건 등록 기능 끝남\n'
      '- 분실 방지 알림 해야함\n'
      '- 위치 추적 완료\n'
      '나중에 지도 연동도 해보자',
    );
    await tester.pump(const Duration(milliseconds: 100));

    // Tap AI smart organize
    final organizeBtn = find.text('AI 스마트 정돈');
    await tester.tap(organizeBtn);
    await _pumpUntil(tester, () {
      if (bodyFieldFinder(tester).evaluate().isEmpty) return false;
      final field = tester.widget<TextField>(bodyFieldFinder(tester));
      return field.controller?.text.contains('📌 앱: 챙겨줘 (Errand Radar)') ?? false;
    });

    // Verify content organized
    final text = tester.widgetList<TextField>(find.byType(TextField))
        .where((field) => field.decoration?.hintText?.contains('Request #') == true)
        .map((field) => field.controller?.text ?? '')
        .join('\\n');
    expect(text, contains('📌 앱: 챙겨줘 (Errand Radar)'));
    expect(text, contains('--- ⏳ 진행해야 할 작업 (To-Do) ---'));
    expect(text, contains('- [ ] 분실 방지 알림 해야함'));
    expect(text, contains('--- ✅ 완료된 사항 (Completed) ---'));
    expect(text, contains('- [x] 물건 등록 기능 끝남'));
    expect(text, contains('- [x] 위치 추적 완료'));
  });

  testWidgets('mobile Night Star edits and saves the selected note', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() => tester.view.resetPhysicalSize());

    await tester.pumpWidget(const MaterialApp(home: ForAiMacNotesScreen()));
    await _pumpUntil(tester, () => find.text('새로운 앱 아이디어').evaluate().isNotEmpty);
    await tester.tap(find.text('새로운 앱 아이디어').first);
    await _pumpUntil(tester, () => find.byTooltip('Night Star 집중 글쓰기').evaluate().isNotEmpty);

    await tester.tap(find.byTooltip('Night Star 집중 글쓰기'));
    await _pumpUntil(tester, () => find.text('NIGHT STAR').evaluate().isNotEmpty);
    await tester.enterText(find.byType(TextField).last, 'Mobile focus save check');
    await tester.pump(const Duration(milliseconds: 50));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump(const Duration(milliseconds: 350));

    final savedNotes = await ForAiNoteStore.loadNotes();
    expect(savedNotes.single.body, contains('Mobile focus save check'));
  });
}

Finder bodyFieldFinder(WidgetTester tester) => find.byWidgetPredicate(
      (w) => w is TextField &&
          w.decoration?.hintText?.contains('Request #1 내용을 입력하세요') == true,
    );

Future<void> _pumpUntil(WidgetTester tester, bool Function() condition,
    {int maxPumps = 80}) async {
  for (var i = 0; i < maxPumps; i++) {
    if (condition()) return;
    await tester.pump(const Duration(milliseconds: 50));
  }
  expect(condition(), isTrue, reason: 'UI did not reach its expected state');
}
