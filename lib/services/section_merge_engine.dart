import 'dart:convert';
import 'package:crypto/crypto.dart';

/// 🧩 NoteSection (노션 스타일 블록/섹션)
class NoteSection {
  final String key; // 섹션 고유 식별자 (헤더 또는 해시 기반)
  final String header; // 예: "### 1단계", "--- ⏳ 진행해야 할 작업 ---", "일반 본문"
  final String content;
  final int order;

  NoteSection({
    required this.key,
    required this.header,
    required this.content,
    required this.order,
  });

  Map<String, dynamic> toJson() => {
    'key': key,
    'header': header,
    'content': content,
    'order': order,
  };

  factory NoteSection.fromJson(Map<String, dynamic> json) => NoteSection(
    key: json['key'] as String? ?? '',
    header: json['header'] as String? ?? '',
    content: json['content'] as String? ?? '',
    order: json['order'] as int? ?? 0,
  );
}

/// 🧠 SectionMergeEngine (노션 스타일 블록/섹션 단위 비충돌 동시 병합 엔진)
///
/// 서로 다른 디바이스에서 동시에 문서를 수정할 때 전체 덮어쓰기 대신,
/// 문서를 섹션/블록 단위로 분화하여 각자 수정한 부위를 보존하고 스마트하게 결합합니다.
///
/// 예:
/// - 디바이스 A(Mac)에서 상단 아이디어 문단을 수정
/// - 디바이스 B(Windows)에서 하단 To-Do 체크리스트를 수정
/// => 두 디바이스의 변경 사항이 소실 없이 상단(A)과 하단(B) 모두 온전히 합성됨!
class SectionMergeEngine {
  /// 텍스트 본문을 섹션 블록 단위로 분해
  static List<NoteSection> parseSections(String fullText) {
    if (fullText.trim().isEmpty) return [];

    final lines = fullText.split('\n');
    final sections = <NoteSection>[];

    String currentHeader = 'root';
    final currentLines = <String>[];
    int sectionIndex = 0;

    void flushSection() {
      if (currentLines.isEmpty && currentHeader == 'root') return;
      final body = currentLines.join('\n').trimRight();
      final key = _generateKey(currentHeader, sectionIndex);
      sections.add(NoteSection(
        key: key,
        header: currentHeader,
        content: body,
        order: sectionIndex++,
      ));
      currentLines.clear();
    }

    for (final line in lines) {
      final trimmed = line.trim();
      // 섹션 구분자: 마크다운 헤더(#, ##, ###), 구분선(---), 또는 특수 헤더(📌, 💡, ⏳, ✅)
      final isHeader = trimmed.startsWith('#') ||
          trimmed.startsWith('---') ||
          trimmed.startsWith('📌 ') ||
          trimmed.startsWith('💡 ') ||
          trimmed.startsWith('⏳ ') ||
          trimmed.startsWith('✅ ');

      if (isHeader && currentLines.isNotEmpty) {
        flushSection();
        currentHeader = trimmed;
      } else if (isHeader && currentLines.isEmpty) {
        currentHeader = trimmed;
      } else {
        currentLines.add(line);
      }
    }

    flushSection();
    return sections;
  }

  /// 섹션 리스트를 다시 온전한 마크다운 텍스트로 결합
  static String assembleSections(List<NoteSection> sections) {
    if (sections.isEmpty) return '';
    final buffer = StringBuffer();

    for (int i = 0; i < sections.length; i++) {
      final s = sections[i];
      if (s.header != 'root' && s.header.isNotEmpty) {
        buffer.writeln(s.header);
      }
      if (s.content.isNotEmpty) {
        buffer.writeln(s.content);
      }
      if (i < sections.length - 1) {
        buffer.writeln();
      }
    }

    return buffer.toString().trimRight();
  }

  /// ⚡ 로컬 텍스트와 원격(클라우드) 텍스트를 섹션 단위로 스마트 병합
  static String mergeTexts({
    required String localText,
    required String remoteText,
    String baseText = '',
  }) {
    if (localText == remoteText) return localText;
    if (localText.trim().isEmpty) return remoteText;
    if (remoteText.trim().isEmpty) return localText;

    final localSecs = parseSections(localText);
    final remoteSecs = parseSections(remoteText);

    final merged = <NoteSection>[];
    final localMap = {for (final s in localSecs) s.header: s};
    final remoteMap = {for (final s in remoteSecs) s.header: s};

    // 1. 로컬에 존재하는 섹션 순서대로 처리
    int order = 0;
    for (final lSec in localSecs) {
      final rSec = remoteMap[lSec.header];
      if (rSec == null) {
        // 로컬에만 새로 추가된 섹션 -> 로컬 유지
        merged.add(NoteSection(
          key: lSec.key,
          header: lSec.header,
          content: lSec.content,
          order: order++,
        ));
      } else {
        // 양쪽 모두에 존재하는 섹션:
        if (lSec.content == rSec.content) {
          merged.add(NoteSection(
            key: lSec.key,
            header: lSec.header,
            content: lSec.content,
            order: order++,
          ));
        } else {
          // 같은 섹션 내용이 다를 때: 체크리스트라면 합집합 병합, 텍스트라면 로컬 우선 + 원격 신규행 보존
          final mergedContent = _mergeSectionBody(lSec.content, rSec.content);
          merged.add(NoteSection(
            key: lSec.key,
            header: lSec.header,
            content: mergedContent,
            order: order++,
          ));
        }
      }
    }

    // 2. 원격에만 새로 추가된 섹션들 끝에 덧붙이기
    for (final rSec in remoteSecs) {
      if (!localMap.containsKey(rSec.header)) {
        merged.add(NoteSection(
          key: rSec.key,
          header: rSec.header,
          content: rSec.content,
          order: order++,
        ));
      }
    }

    return assembleSections(merged);
  }

  /// 세부 섹션 본문 병합 (체크리스트의 완료 상태 및 항목 합집합 보존)
  static String _mergeSectionBody(String localBody, String remoteBody) {
    final localLines = localBody.split('\n').map((l) => l.trimRight()).toList();
    final remoteLines = remoteBody.split('\n').map((l) => l.trimRight()).toList();

    final resultLines = <String>[...localLines];
    final localNormalized = localLines.map(_normalizeLine).toSet();

    for (final rLine in remoteLines) {
      final rNorm = _normalizeLine(rLine);
      if (rNorm.isEmpty) continue;

      if (!localNormalized.contains(rNorm)) {
        // 원격 기기에서 새롭게 덧붙여진 라인은 소실되지 않고 아래에 추가
        resultLines.add(rLine);
      } else if (rLine.contains('- [x]') || rLine.contains('- [X]')) {
        // 원격에서 완료('- [x]') 처리된 항목은 로컬의 미완료('- [ ]') 항목을 완료 상태로 갱신!
        for (int i = 0; i < resultLines.length; i++) {
          if (_normalizeLine(resultLines[i]) == rNorm && resultLines[i].contains('- [ ]')) {
            resultLines[i] = rLine;
            break;
          }
        }
      }
    }

    return resultLines.join('\n').trimRight();
  }

  static String _normalizeLine(String line) {
    return line.replaceAll(RegExp(r'^\s*[-*•\d.]+\s*(\[[ xX]\]\s*)?'), '').trim();
  }

  static String _generateKey(String header, int index) {
    final bytes = utf8.encode('$header:$index');
    return sha256.convert(bytes).toString().substring(0, 16);
  }
}
