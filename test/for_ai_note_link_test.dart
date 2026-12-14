import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memo_squares/data/for_ai_note_store.dart';
import 'package:memo_squares/services/for_ai_note_link_service.dart';
import 'package:memo_squares/ui/for_ai_authorship_text_controller.dart';
import 'package:memo_squares/ui/for_ai_mac_notes_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

ForAiNote _note({
  required String id,
  required String title,
  required String body,
}) {
  final now = DateTime.utc(2026, 12, 14, 12, 0);
  return ForAiNote(
    id: id,
    title: title,
    body: body,
    updatedAt: now,
    createdAt: now,
  );
}

void main() {
  group('ForAiNoteLinkService', () {
    test('builds and parses bare, markdown, and piped deep links', () {
      final uri = ForAiNoteLinkService.buildDeepLinkUri('note/alpha 1');
      expect(uri, 'forai://note/note%2Falpha%201');
      expect(ForAiNoteLinkService.parseDeepLinkNoteId(uri), 'note/alpha 1');

      expect(
        ForAiNoteLinkService.parseDeepLinkNoteId(
          '[설계 노트](forai://note/abc-123)',
        ),
        'abc-123',
      );
      expect(
        ForAiNoteLinkService.parseDeepLinkNoteId(
          '[[설계 노트|forai://note/abc-123]]',
        ),
        'abc-123',
      );
      expect(
        ForAiNoteLinkService.parseDeepLinkNoteId('[[설계 노트|id:xyz-999]]'),
        'xyz-999',
      );
      expect(
        ForAiNoteLinkService.parseDeepLinkNoteId('forai://note/abc-123).'),
        'abc-123',
      );
    });

    test('extracts outgoing links and backlinks without duplicates or self-links', () {
      final noteA = _note(
        id: 'note-a',
        title: '프로젝트 허브',
        body: '''
참조 1: forai://note/note-b
참조 2: [상세 스펙](forai://note/note-b)
자기 참조: forai://note/note-a
없는 노트: forai://note/missing-99
제목 링크: [[릴리스 체크]]
''',
      );
      final noteB = _note(
        id: 'note-b',
        title: '상세 스펙',
        body: '허브로 돌아가기: forai://note/note-a',
      );
      final noteC = _note(
        id: 'note-c',
        title: '릴리스 체크',
        body: '비어 있음',
      );
      final all = [noteA, noteB, noteC];

      final outgoingA = ForAiNoteLinkService.extractOutgoingLinks(
        sourceNote: noteA,
        allNotes: all,
      );
      expect(outgoingA.length, 3);
      expect(outgoingA[0].targetNote?.id, 'note-b');
      expect(outgoingA[1].targetNote?.id, 'note-c');
      expect(outgoingA[2].isResolved, isFalse);
      expect(outgoingA[2].noteId, 'missing-99');

      final backlinksA = ForAiNoteLinkService.findBacklinks(
        targetNote: noteA,
        allNotes: all,
      );
      expect(backlinksA.map((n) => n.id).toList(), ['note-b']);

      final backlinksB = ForAiNoteLinkService.findBacklinks(
        targetNote: noteB,
        allNotes: all,
      );
      expect(backlinksB.map((n) => n.id).toList(), ['note-a']);
    });

    testWidgets('ForAiAuthorshipTextController preserves full text and highlights links', (tester) async {
      const sample = '참고: [스펙](forai://note/note-b) 및 [[릴리스 체크]]';
      final controller = ForAiAuthorshipTextController(text: sample);
      addTearDown(controller.dispose);
      late TextSpan built;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) {
              built = controller.buildTextSpan(
                context: context,
                style: const TextStyle(fontSize: 16),
                withComposing: false,
              );
              return const SizedBox.shrink();
            },
          ),
        ),
      );
      expect(built.toPlainText(), sample);
      final linkSpans = (built.children ?? const <InlineSpan>[])
          .whereType<TextSpan>()
          .where((s) => s.style?.decoration == TextDecoration.underline)
          .map((s) => s.text)
          .toList();
      expect(linkSpans, ['[스펙](forai://note/note-b)', '[[릴리스 체크]]']);
    });
  });

  group('ForAiMacNotesScreen note link UI', () {
    testWidgets(
      'opens initial deep link, copies unique URI, and navigates via link/backlink chips',
      (tester) async {
        final noteA = _note(
          id: 'note-a',
          title: '허브 노트',
          body: '연결된 스펙: [스펙 문서](forai://note/note-b)',
        );
        final noteB = _note(
          id: 'note-b',
          title: '스펙 문서',
          body: '상위 허브: forai://note/note-a',
        );
        SharedPreferences.setMockInitialValues({
          'for_ai_multi_notes_v1': jsonEncode([noteA.toJson(), noteB.toJson()]),
        });

        String? copiedClipboard;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.setData') {
              final args = call.arguments as Map<dynamic, dynamic>;
              copiedClipboard = args['text'] as String?;
            }
            return null;
          },
        );
        addTearDown(() {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          );
        });

        await tester.binding.setSurfaceSize(const Size(1440, 900));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        await tester.pumpWidget(
          const MaterialApp(
            home: ForAiMacNotesScreen(
              initialDeepLink: 'forai://note/note-a',
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Starts on note-a and displays both outgoing link (note-b) and backlink (note-b).
        expect(find.text('🔗 연결된 노트'), findsOneWidget);
        expect(find.text('↩ 이 노트를 참조한 노트'), findsOneWidget);

        // Copy unique deep link via editor toolbar link menu.
        final linkMenuFinder = find.byIcon(Icons.link_rounded);
        await tester.ensureVisible(linkMenuFinder);
        await tester.pumpAndSettle();
        await tester.tap(linkMenuFinder);
        await tester.pumpAndSettle();
        await tester.tap(find.text('고유 참조 링크 복사 (forai://note/...)'));
        await tester.pumpAndSettle();
        expect(copiedClipboard, 'forai://note/note-a');

        // Tap outgoing link chip for note-b to navigate to note-b.
        final chipFinder = find.widgetWithText(ActionChip, '스펙 문서').first;
        await tester.ensureVisible(chipFinder);
        await tester.pumpAndSettle();
        await tester.tap(chipFinder);
        await tester.pumpAndSettle();

        // Now active note should be note-b; verify by copying its deep link.
        await tester.ensureVisible(linkMenuFinder);
        await tester.pumpAndSettle();
        await tester.tap(linkMenuFinder);
        await tester.pumpAndSettle();
        await tester.tap(find.text('고유 참조 링크 복사 (forai://note/...)'));
        await tester.pumpAndSettle();
        expect(copiedClipboard, 'forai://note/note-b');
      },
    );
  });
}
