import 'package:flutter_test/flutter_test.dart';
import 'package:memo_squares/data/for_ai_note_store.dart';
import 'package:memo_squares/models/for_ai_request_block.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test(
    'parses and serializes explicit request blocks round-trip with per-block images',
    () {
      const raw = '''<!-- for_ai_block:b1 -->
1) 포모도로 설정 화면 다크모드 색상 수정
![사진](photo_a.png)

<!-- for_ai_block:b2 -->
2) 디톡스 통계 차트 정렬 개선
![사진](photo_b1.png)
![사진](photo_b2.jpg)''';

      final parsed = parseForAiRequestBlocks(raw);
      expect(parsed.blocks.length, 2);
      expect(parsed.blocks[0].id, 'b1');
      expect(parsed.blocks[0].text, '1) 포모도로 설정 화면 다크모드 색상 수정');
      expect(parsed.blocks[0].imageRefs, ['photo_a.png']);

      expect(parsed.blocks[1].id, 'b2');
      expect(parsed.blocks[1].text, '2) 디톡스 통계 차트 정렬 개선');
      expect(parsed.blocks[1].imageRefs, ['photo_b1.png', 'photo_b2.jpg']);

      final roundTrip = serializeForAiRequestBlocks(parsed.blocks);
      final reparsed = parseForAiRequestBlocks(roundTrip);
      expect(reparsed.blocks.length, 2);
      expect(reparsed.blocks[0].imageRefs, ['photo_a.png']);
      expect(reparsed.blocks[1].imageRefs, ['photo_b1.png', 'photo_b2.jpg']);
    },
  );

  test('keeps the next request text after a photo block', () {
    final parsed = parseForAiRequestBlocks('''<!-- for_ai_block:before -->
요청 사진에 대한 설명
![사진](inline_photo.jpg)

<!-- for_ai_block:after -->
사진 아래에 이어 쓰는 설명''');

    final roundTrip = serializeForAiRequestBlocks(parsed.blocks);
    final reparsed = parseForAiRequestBlocks(roundTrip);
    expect(reparsed.blocks, hasLength(2));
    expect(reparsed.blocks[0].text, '요청 사진에 대한 설명');
    expect(reparsed.blocks[0].imageRefs, ['inline_photo.jpg']);
    expect(reparsed.blocks[1].text, '사진 아래에 이어 쓰는 설명');
  });

  test(
    'saves and reloads reordered photos inside their request block',
    () async {
      SharedPreferences.setMockInitialValues({});
      final parsed = parseForAiRequestBlocks('''<!-- for_ai_block:images -->
사진 참고
![사진](first.png)
![사진](second.png)''');

      parsed.blocks.single.imageRefs = ForAiNoteStore.reorderImagePaths(
        parsed.blocks.single.imageRefs,
        0,
        1,
      );

      final now = DateTime.utc(2026, 12, 3);
      await ForAiNoteStore.saveNotes([
        ForAiNote(
          id: 'image-order',
          title: '사진 정렬',
          body: serializeForAiRequestBlocks(parsed.blocks),
          updatedAt: now,
          createdAt: now,
        ),
      ]);

      final savedNotes = await ForAiNoteStore.loadNotes();
      final savedBody = savedNotes.single.body;
      final reloaded = parseForAiRequestBlocks(savedBody);
      expect(reloaded.blocks.single.imageRefs, ['second.png', 'first.png']);
      expect(
        savedBody.indexOf('second.png'),
        lessThan(savedBody.indexOf('first.png')),
      );
    },
  );

  test(
    'attaches legacy standalone image line to the immediately preceding request block',
    () {
      const legacy = '''첫 번째 요청: 상단 버튼 정렬 버그

![사진](img_first.png)

---
두 번째 요청: 알림 팝업 문구 수정
![사진](img_second.png)''';

      final parsed = parseForAiRequestBlocks(legacy);
      expect(parsed.blocks.length, 2);
      expect(parsed.blocks[0].text, '첫 번째 요청: 상단 버튼 정렬 버그');
      expect(parsed.blocks[0].imageRefs, ['img_first.png']);
      expect(parsed.blocks[1].text, '두 번째 요청: 알림 팝업 문구 수정');
      expect(parsed.blocks[1].imageRefs, ['img_second.png']);
    },
  );

  test(
    'preserves Stage 1 structured envelope and Auto FOR AI footer verbatim',
    () {
      const body = '''<!-- for_ai_stage1_structured:v1 hash=abc -->
# 📋 요약
## 🍎 Mac 할 일 [Mac]
- [ ] 기존 할 일
<!-- for_ai_stage1_end -->

<!-- for_ai_block:r1 -->
새로 추가한 블록 요청
![사진](shot1.png)

<!-- for_ai_os_status:mac -->
─── 🤖 Auto FOR AI 처리 현황 ───
상태 : 🔄 처리중
───────────────────────────────''';

      final parsed = parseForAiRequestBlocks(body);
      expect(parsed.preservedPrefix, contains('for_ai_stage1_structured:v1'));
      expect(parsed.preservedPrefix, contains('for_ai_stage1_end'));
      expect(parsed.preservedSuffix, contains('for_ai_os_status:mac'));
      expect(parsed.preservedSuffix, contains('Auto FOR AI 처리 현황'));
      expect(parsed.blocks.length, 1);
      expect(parsed.blocks[0].text, '새로 추가한 블록 요청');
      expect(parsed.blocks[0].imageRefs, ['shot1.png']);

      parsed.blocks[0].imageRefs.add('shot2.png');
      final rebuilt = serializeForAiRequestBlocks(
        parsed.blocks,
        preservedPrefix: parsed.preservedPrefix,
        preservedSuffix: parsed.preservedSuffix,
      );
      expect(rebuilt, contains('for_ai_stage1_structured:v1'));
      expect(rebuilt, contains('![사진](shot1.png)'));
      expect(rebuilt, contains('![사진](shot2.png)'));
      expect(rebuilt, contains('Auto FOR AI 처리 현황'));
    },
  );

  test(
    'preserves Auto FOR AI footer even when prefixed with an unchecked checkbox',
    () {
      const body = '''
<!-- for_ai_block:r1 -->
사용자 요청 본문

- [ ] ─── 🤖 Auto FOR AI 처리 현황 ───
상태 : ⏸️ 대기
───────────────────────────────''';

      final parsed = parseForAiRequestBlocks(body);
      expect(parsed.blocks.length, 1);
      expect(parsed.blocks[0].text, '사용자 요청 본문');
      expect(parsed.preservedSuffix, contains('Auto FOR AI 처리 현황'));
    },
  );

  test(
    'preserves checkbox-prefixed standalone status footer line in preservedSuffix',
    () {
      const body = '''
<!-- for_ai_block:r1 -->
사용자 요청 본문

- [ ] 상태: ⚠️ 검토필요 | 프로젝트: only_chat''';

      final parsed = parseForAiRequestBlocks(body);
      expect(parsed.blocks.length, 1);
      expect(parsed.blocks[0].text, '사용자 요청 본문');
      expect(parsed.preservedSuffix, contains('상태: ⚠️ 검토필요 | 프로젝트: only_chat'));
    },
  );

  test(
    'keeps legacy interleaved text-photo-text-photo as sequential blocks',
    () {
      const legacy = '''첫 번째 문단
![사진](a.png)
사진 1 아래 이어쓰기
![사진](b.png)
사진 2 아래 이어쓰기''';

      final parsed = parseForAiRequestBlocks(legacy);
      expect(parsed.blocks, hasLength(3));
      expect(parsed.blocks[0].text, '첫 번째 문단');
      expect(parsed.blocks[0].imageRefs, ['a.png']);
      expect(parsed.blocks[1].text, '사진 1 아래 이어쓰기');
      expect(parsed.blocks[1].imageRefs, ['b.png']);
      expect(parsed.blocks[2].text, '사진 2 아래 이어쓰기');
      expect(parsed.blocks[2].imageRefs, isEmpty);
    },
  );

  test(
    'insertInlineImagesIntoBlocks splits at cursor and allows writing below each photo',
    () {
      final blocks = [
        ForAiRequestBlock(id: 'b1', text: '앞 문단\n뒷 문단'),
      ];
      final cursor = blocks[0].text.indexOf('\n');
      final res = insertInlineImagesIntoBlocks(
        blocks,
        blockIndex: 0,
        cursorOffset: cursor,
        imageRefs: ['img1.jpg', 'img2.jpg'],
      );

      expect(res.blocks, hasLength(3));
      expect(res.blocks[0].text, '앞 문단');
      expect(res.blocks[0].imageRefs, ['img1.jpg']);
      expect(res.blocks[1].text, '');
      expect(res.blocks[1].imageRefs, ['img2.jpg']);
      expect(res.blocks[2].text, '뒷 문단');
      expect(res.blocks[2].imageRefs, isEmpty);
      expect(res.focusedBlockIndex, 2);
    },
  );

  test(
    'splitRequestBlockBelowImage creates an editable block directly below a chosen photo',
    () {
      final blocks = [
        ForAiRequestBlock(
          id: 'b1',
          text: '원래 문단',
          imageRefs: ['first.png', 'second.png'],
        ),
      ];
      final res = splitRequestBlockBelowImage(
        blocks,
        blockIndex: 0,
        imageIndex: 0,
      );

      expect(res.blocks, hasLength(2));
      expect(res.blocks[0].text, '원래 문단');
      expect(res.blocks[0].imageRefs, ['first.png']);
      expect(res.blocks[1].text, '');
      expect(res.blocks[1].imageRefs, ['second.png']);
      expect(res.focusedBlockIndex, 1);
    },
  );

  test(
    'moveRequestBlockImageToLine splits target block at chosen line and cleans empty source block',
    () {
      final blocks = [
        ForAiRequestBlock(id: 'b1', text: '첫째 줄\n둘째 줄\n셋째 줄'),
        ForAiRequestBlock(id: 'b2', text: '', imageRefs: ['dragged.png']),
      ];
      final res = moveRequestBlockImageToLine(
        blocks,
        sourceBlockIndex: 1,
        sourceImageIndex: 0,
        targetBlockIndex: 0,
        afterLineCount: 1,
      );

      expect(res.blocks, hasLength(2));
      expect(res.blocks[0].text, '첫째 줄');
      expect(res.blocks[0].imageRefs, ['dragged.png']);
      expect(res.blocks[1].text, '둘째 줄\n셋째 줄');
      expect(res.blocks[1].imageRefs, isEmpty);
    },
  );

  test(
    'moveRequestBlockImageToLine places dragged photo above line 0 when afterLineCount is 0',
    () {
      final blocks = [
        ForAiRequestBlock(
          id: 'b1',
          text: '첫 줄\n둘째 줄',
          imageRefs: ['p1.png'],
        ),
      ];
      final res = moveRequestBlockImageToLine(
        blocks,
        sourceBlockIndex: 0,
        sourceImageIndex: 0,
        targetBlockIndex: 0,
        afterLineCount: 0,
      );

      expect(res.blocks, hasLength(2));
      expect(res.blocks[0].text, '');
      expect(res.blocks[0].imageRefs, ['p1.png']);
      expect(res.blocks[1].text, '첫 줄\n둘째 줄');
      expect(res.blocks[1].imageRefs, isEmpty);
    },
  );

  test(
    'moveRequestBlockImageToSlot moves photo across blocks and reorders within same block',
    () {
      final blocks = [
        ForAiRequestBlock(
          id: 'b1',
          text: '블록 1',
          imageRefs: ['a.png', 'b.png'],
        ),
        ForAiRequestBlock(
          id: 'b2',
          text: '블록 2',
          imageRefs: ['c.png'],
        ),
      ];

      final crossBlock = moveRequestBlockImageToSlot(
        blocks,
        sourceBlockIndex: 1,
        sourceImageIndex: 0,
        targetBlockIndex: 0,
        targetImageIndex: 1,
      );
      expect(crossBlock.blocks[0].imageRefs, ['a.png', 'c.png', 'b.png']);
      expect(crossBlock.blocks[1].imageRefs, isEmpty);

      final sameBlock = moveRequestBlockImageToSlot(
        crossBlock.blocks,
        sourceBlockIndex: 0,
        sourceImageIndex: 0,
        targetBlockIndex: 0,
        targetImageIndex: 2,
      );
      expect(sameBlock.blocks[0].imageRefs, ['c.png', 'b.png', 'a.png']);
    },
  );

  test(
    'insertImageRefAtBodyLine moves or inserts markdown photo at chosen plain-body line',
    () {
      const body = '첫 줄\n둘째 줄\n![사진](p1.png)\n셋째 줄';
      final updated = insertImageRefAtBodyLine(
        body,
        imageRef: 'p1.png',
        afterLineCount: 1,
      );
      expect(updated, '첫 줄\n![사진](p1.png)\n둘째 줄\n셋째 줄');
    },
  );
}
