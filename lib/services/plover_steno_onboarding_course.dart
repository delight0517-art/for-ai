import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

/// Isolated preference key for `plover_steno` beginner onboarding progress.
const String kPloverStenoOnboardingPrefsKey =
    'plover_steno_onboarding_progress_v1';

/// Single step/checkpoint in the `plover_steno` beginner onboarding course.
class PloverStenoCheckpoint {
  const PloverStenoCheckpoint({
    required this.id,
    required this.order,
    required this.title,
    required this.subtitle,
    required this.guideSteps,
    required this.acceptedInputs,
    required this.expectedDisplay,
    required this.tutorHint,
    this.mapTargets = const <String>[],
  });

  final String id;
  final int order;
  final String title;
  final String subtitle;
  final List<String> guideSteps;
  final List<String> acceptedInputs;
  final String expectedDisplay;
  final String tutorHint;

  /// Optional sub-targets for checkpoint map completion (e.g. `cp-03-checkpoint-map`).
  final List<String> mapTargets;

  Map<String, dynamic> toJson() => <String, dynamic>{
        'id': id,
        'order': order,
        'title': title,
        'subtitle': subtitle,
        'guideSteps': guideSteps,
        'acceptedInputs': acceptedInputs,
        'expectedDisplay': expectedDisplay,
        'tutorHint': tutorHint,
        'mapTargets': mapTargets,
      };
}

/// Persisted progress of a beginner going through the `plover_steno` course.
class PloverStenoCourseProgress {
  const PloverStenoCourseProgress({
    this.completedCheckpointIds = const <String>[],
    this.verifiedMapTargets = const <String>[],
    this.selectedProtocol = '',
    this.firstWordInput = '',
    this.attemptCount = 0,
    this.updatedAtIso = '',
  });

  final List<String> completedCheckpointIds;
  final List<String> verifiedMapTargets;
  final String selectedProtocol;
  final String firstWordInput;
  final int attemptCount;
  final String updatedAtIso;

  bool isCompleted(String checkpointId) =>
      completedCheckpointIds.contains(checkpointId);

  bool get isCourseCompleted =>
      PloverStenoOnboardingCourse.checkpoints.every(
        (cp) => completedCheckpointIds.contains(cp.id),
      );

  int get completedCount => PloverStenoOnboardingCourse.checkpoints
      .where((cp) => completedCheckpointIds.contains(cp.id))
      .length;

  double get completionRatio {
    final total = PloverStenoOnboardingCourse.checkpoints.length;
    if (total == 0) return 0;
    return completedCount / total;
  }

  String get currentCheckpointId {
    for (final cp in PloverStenoOnboardingCourse.checkpoints) {
      if (!completedCheckpointIds.contains(cp.id)) {
        return cp.id;
      }
    }
    return PloverStenoOnboardingCourse.checkpoints.last.id;
  }

  PloverStenoCourseProgress copyWith({
    List<String>? completedCheckpointIds,
    List<String>? verifiedMapTargets,
    String? selectedProtocol,
    String? firstWordInput,
    int? attemptCount,
    String? updatedAtIso,
  }) {
    return PloverStenoCourseProgress(
      completedCheckpointIds:
          completedCheckpointIds ?? this.completedCheckpointIds,
      verifiedMapTargets: verifiedMapTargets ?? this.verifiedMapTargets,
      selectedProtocol: selectedProtocol ?? this.selectedProtocol,
      firstWordInput: firstWordInput ?? this.firstWordInput,
      attemptCount: attemptCount ?? this.attemptCount,
      updatedAtIso: updatedAtIso ?? this.updatedAtIso,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
        'completedCheckpointIds': completedCheckpointIds,
        'verifiedMapTargets': verifiedMapTargets,
        'selectedProtocol': selectedProtocol,
        'firstWordInput': firstWordInput,
        'attemptCount': attemptCount,
        'updatedAtIso': updatedAtIso,
      };

  factory PloverStenoCourseProgress.fromJson(Map<String, dynamic> json) {
    return PloverStenoCourseProgress(
      completedCheckpointIds:
          (json['completedCheckpointIds'] as List<dynamic>? ?? const [])
              .map((e) => e.toString())
              .toList(),
      verifiedMapTargets:
          (json['verifiedMapTargets'] as List<dynamic>? ?? const [])
              .map((e) => e.toString())
              .toList(),
      selectedProtocol: json['selectedProtocol']?.toString() ?? '',
      firstWordInput: json['firstWordInput']?.toString() ?? '',
      attemptCount: (json['attemptCount'] as num?)?.toInt() ?? 0,
      updatedAtIso: json['updatedAtIso']?.toString() ?? '',
    );
  }
}

/// Result of verifying a user's input against a specific checkpoint.
class PloverCheckpointVerifyResult {
  const PloverCheckpointVerifyResult({
    required this.passed,
    required this.checkpointCompleted,
    required this.courseCompleted,
    required this.message,
    required this.progress,
    this.nextCheckpointId,
  });

  final bool passed;
  final bool checkpointCompleted;
  final bool courseCompleted;
  final String message;
  final PloverStenoCourseProgress progress;
  final String? nextCheckpointId;
}

/// Canonical 4-step beginner onboarding course for `plover_steno`:
/// Device Setup -> Home Position -> Checkpoint Map -> First Steno Word.
class PloverStenoOnboardingCourse {
  PloverStenoOnboardingCourse._();

  static const List<PloverStenoCheckpoint> checkpoints =
      <PloverStenoCheckpoint>[
    PloverStenoCheckpoint(
      id: 'cp-01-device-setup',
      order: 1,
      title: '디바이스 & 입력 프로토콜 셋업',
      subtitle: '속기 키보드(NKRO USB / Gemini PR / TX Bolt) 연결 및 Plover 출력 활성화',
      guideSteps: <String>[
        '1. 속기 키보드를 USB 또는 시리얼 포트로 연결하고 Plover를 실행합니다.',
        '2. Machine 설정에서 NKRO Keyboard, Gemini PR 또는 TX Bolt 프로토콜을 선택합니다.',
        '3. Output 상태가 Enabled인지 확인한 뒤 아래에 프로토콜명(예: NKRO, GEMINI_PR, TX_BOLT)을 입력해 검증합니다.',
      ],
      acceptedInputs: <String>[
        'NKRO',
        'GEMINI_PR',
        'GEMINIPR',
        'TX_BOLT',
        'TXBOLT',
        'USB',
        'READY',
      ],
      expectedDisplay: 'NKRO / GEMINI_PR / TX_BOLT',
      tutorHint: '내 속기 키보드(NKRO 또는 Gemini PR)가 Plover에서 인식되지 않을 때 확인 순서를 알려줘.',
    ),
    PloverStenoCheckpoint(
      id: 'cp-02-home-position',
      order: 2,
      title: '기본 홈 포지션 & 키 배치 익히기',
      subtitle: '왼손(STKPWHR), 엄지(AOEU), 오른손(FRPBLGTSDZ) 기본 손가락 위치 정렬',
      guideSteps: <String>[
        '1. 왼손 네 손가락을 S-T-P-H 열에, 엄지 두 개를 A-O / E-U 모음 바에 올립니다.',
        '2. 오른손 네 손가락을 F-R-P-B 열에 가볍게 올려 균형을 잡습니다.',
        '3. 홈 포지션 테스트 코드(예: STPH 또는 AOEU 또는 FRPB)를 동시 입력해 검증합니다.',
      ],
      acceptedInputs: <String>[
        'STPH',
        'AOEU',
        'FRPB',
        'STKPWHR',
        'HOME',
      ],
      expectedDisplay: 'STPH / AOEU / FRPB',
      tutorHint: '속기 키보드 홈 포지션에서 왼손/엄지/오른손 손가락을 어디에 두어야 오타가 줄어드나요?',
    ),
    PloverStenoCheckpoint(
      id: 'cp-03-checkpoint-map',
      order: 3,
      title: '체크포인트 맵(기초 코드 조합) 달성',
      subtitle: '기초 자음·모음 코드 맵 3종(ST, AO, FRPB)을 순서대로 통과',
      guideSteps: <String>[
        '1. 체크포인트 맵의 첫 번째 노드 ST(왼손 초성 조합)를 입력합니다.',
        '2. 두 번째 노드 AO(엄지 모음 조합)를 입력합니다.',
        '3. 세 번째 노드 FRPB(오른손 종성 조합)를 입력하면 체크포인트 맵 100%가 달성됩니다.',
      ],
      acceptedInputs: <String>['ST', 'AO', 'FRPB', 'MAP_OK'],
      expectedDisplay: 'ST → AO → FRPB',
      tutorHint: '체크포인트 맵의 ST, AO, FRPB 동시 타건이 한 번에 안 눌릴 때 연습 팁을 알려줘.',
      mapTargets: <String>['ST', 'AO', 'FRPB'],
    ),
    PloverStenoCheckpoint(
      id: 'cp-04-first-word',
      order: 4,
      title: '첫 속기 단어 입력 성공',
      subtitle: '단일 스트로크로 첫 단어(hello: HRO / cat: KAT / steno: STENO) 출력 검증',
      guideSteps: <String>[
        '1. 왼손 H-R과 엄지 O를 동시에 눌러 첫 단어 스트로크 HRO(hello)를 입력합니다.',
        '2. 또는 KAT(cat), STENO(steno), 한글 속기 첫 단어(안녕)를 입력해도 통과됩니다.',
        '3. 화면에 입력한 스트로크/단어를 제출하면 첫 속기 단어 입력 성공으로 코스가 완료됩니다.',
      ],
      acceptedInputs: <String>[
        'HRO',
        'HELLO',
        'KAT',
        'CAT',
        'STENO',
        '안녕',
      ],
      expectedDisplay: 'HRO (hello) / KAT (cat)',
      tutorHint: '첫 단어 HRO(hello) 스트로크를 입력할 때 사전(dictionary) 변환이 안 되면 무엇을 확인하나요?',
    ),
  ];

  static PloverStenoCheckpoint? findById(String id) {
    final target = id.trim();
    for (final cp in checkpoints) {
      if (cp.id == target) return cp;
    }
    return null;
  }

  /// Normalizes stroke/word input for reliable cross-OS matching.
  static String normalizeInput(String raw) {
    return raw
        .trim()
        .toUpperCase()
        .replaceAll(RegExp(r'[\s\-]+'), '');
  }

  static Future<PloverStenoCourseProgress> loadProgress({
    SharedPreferences? prefs,
  }) async {
    final sp = prefs ?? await SharedPreferences.getInstance();
    final raw = sp.getString(kPloverStenoOnboardingPrefsKey);
    if (raw == null || raw.trim().isEmpty) {
      return const PloverStenoCourseProgress();
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        return PloverStenoCourseProgress.fromJson(decoded);
      }
      if (decoded is Map) {
        return PloverStenoCourseProgress.fromJson(
          decoded.map((k, v) => MapEntry(k.toString(), v)),
        );
      }
    } catch (_) {
      // Corrupt progress falls back to a clean initial state without affecting other app data.
    }
    return const PloverStenoCourseProgress();
  }

  static Future<void> saveProgress(
    PloverStenoCourseProgress progress, {
    SharedPreferences? prefs,
  }) async {
    final sp = prefs ?? await SharedPreferences.getInstance();
    await sp.setString(
      kPloverStenoOnboardingPrefsKey,
      jsonEncode(progress.toJson()),
    );
  }

  static Future<PloverStenoCourseProgress> resetProgress({
    SharedPreferences? prefs,
  }) async {
    const empty = PloverStenoCourseProgress();
    await saveProgress(empty, prefs: prefs);
    return empty;
  }

  /// Pure verification of [rawInput] against [checkpointId] on [current].
  static PloverCheckpointVerifyResult verifyInput({
    required PloverStenoCourseProgress current,
    required String checkpointId,
    required String rawInput,
  }) {
    final cp = findById(checkpointId);
    if (cp == null) {
      return PloverCheckpointVerifyResult(
        passed: false,
        checkpointCompleted: false,
        courseCompleted: current.isCourseCompleted,
        message: '알 수 없는 체크포인트 ID입니다: $checkpointId',
        progress: current,
      );
    }

    // Enforce sequential progression: prior checkpoints must be completed first.
    for (final prior in checkpoints) {
      if (prior.order < cp.order &&
          !current.completedCheckpointIds.contains(prior.id)) {
        return PloverCheckpointVerifyResult(
          passed: false,
          checkpointCompleted: false,
          courseCompleted: current.isCourseCompleted,
          message: '먼저 ${prior.order}단계(${prior.title})를 완료해 주세요.',
          progress: current,
          nextCheckpointId: prior.id,
        );
      }
    }

    final normalized = normalizeInput(rawInput);
    final nextAttempts = current.attemptCount + 1;
    final nowIso = DateTime.now().toUtc().toIso8601String();

    if (normalized.isEmpty) {
      return PloverCheckpointVerifyResult(
        passed: false,
        checkpointCompleted: current.isCompleted(cp.id),
        courseCompleted: current.isCourseCompleted,
        message: '검증할 입력값을 입력해 주세요. (예: ${cp.expectedDisplay})',
        progress: current.copyWith(
          attemptCount: nextAttempts,
          updatedAtIso: nowIso,
        ),
        nextCheckpointId: current.currentCheckpointId,
      );
    }

    final acceptedNormalized = cp.acceptedInputs.map(normalizeInput).toSet();
    if (!acceptedNormalized.contains(normalized)) {
      return PloverCheckpointVerifyResult(
        passed: false,
        checkpointCompleted: current.isCompleted(cp.id),
        courseCompleted: current.isCourseCompleted,
        message: '입력이 일치하지 않습니다. 권장 입력: ${cp.expectedDisplay}',
        progress: current.copyWith(
          attemptCount: nextAttempts,
          updatedAtIso: nowIso,
        ),
        nextCheckpointId: current.currentCheckpointId,
      );
    }

    var completedIds = List<String>.from(current.completedCheckpointIds);
    var mapTargets = List<String>.from(current.verifiedMapTargets);
    var protocol = current.selectedProtocol;
    var firstWord = current.firstWordInput;
    var checkpointCompletedNow = false;
    late String message;

    if (cp.id == 'cp-01-device-setup') {
      protocol = normalized;
      if (!completedIds.contains(cp.id)) {
        completedIds.add(cp.id);
      }
      checkpointCompletedNow = true;
      message = '디바이스 프로토콜($protocol) 셋업 검증 완료! 다음 단계로 이동합니다.';
    } else if (cp.id == 'cp-03-checkpoint-map') {
      if (normalized == 'MAPOK') {
        for (final target in cp.mapTargets) {
          if (!mapTargets.contains(target)) {
            mapTargets.add(target);
          }
        }
      } else if (!mapTargets.contains(normalized)) {
        mapTargets.add(normalized);
      }

      final allTargetsDone =
          cp.mapTargets.every((target) => mapTargets.contains(target));
      if (allTargetsDone) {
        if (!completedIds.contains(cp.id)) {
          completedIds.add(cp.id);
        }
        checkpointCompletedNow = true;
        message = '체크포인트 맵(${cp.mapTargets.join(" → ")}) 100% 달성!';
      } else {
        final remaining =
            cp.mapTargets.where((t) => !mapTargets.contains(t)).toList();
        message =
            '노드 $normalized 확인 완료! 남은 체크포인트 맵 노드: ${remaining.join(", ")}';
      }
    } else if (cp.id == 'cp-04-first-word') {
      firstWord = rawInput.trim();
      if (!completedIds.contains(cp.id)) {
        completedIds.add(cp.id);
      }
      checkpointCompletedNow = true;
      message = '축하합니다! 첫 속기 단어("$firstWord") 입력 및 온보딩 코스 완주에 성공했습니다.';
    } else {
      if (!completedIds.contains(cp.id)) {
        completedIds.add(cp.id);
      }
      checkpointCompletedNow = true;
      message = '${cp.title} 검증 완료! 다음 단계로 이동합니다.';
    }

    final updated = current.copyWith(
      completedCheckpointIds: completedIds,
      verifiedMapTargets: mapTargets,
      selectedProtocol: protocol,
      firstWordInput: firstWord,
      attemptCount: nextAttempts,
      updatedAtIso: nowIso,
    );

    return PloverCheckpointVerifyResult(
      passed: true,
      checkpointCompleted: checkpointCompletedNow,
      courseCompleted: updated.isCourseCompleted,
      message: message,
      progress: updated,
      nextCheckpointId: updated.currentCheckpointId,
    );
  }

  /// Built-in starter guide topics covering app usage, features, and settings
  /// so beginners can immediately ask the OnlyChat(8899)+aieb tutor.
  static const List<PloverStenoGuideTopic> starterGuideTopics =
      <PloverStenoGuideTopic>[
    PloverStenoGuideTopic(
      id: 'guide-usage',
      category: '사용법',
      label: '사용법: 어떻게 시작하나요?',
      question: '속기 키보드(plover_steno) 앱 사용법과 첫 시작 방법을 알려주세요.',
      instantAnswer:
          '1) 상단 체크포인트 맵 순서(1. 디바이스 셋업 → 2. 홈 포지션 → 3. 체크포인트 맵 → 4. 첫 속기 단어)대로 진행하세요.\n'
          '2) 각 단계의 검증 입력창에 코드(예: GEMINI_PR, S-T-P-H, ST/AO/FRPB, HRO)를 입력하고 [단계 검증하기]를 누르면 자동 저장됩니다.',
    ),
    PloverStenoGuideTopic(
      id: 'guide-features',
      category: '기능',
      label: '기능: 체크포인트·동기화란?',
      question: 'plover_steno 주요 기능(체크포인트 맵, 양방향 동기화, 튜터)을 설명해주세요.',
      instantAnswer:
          '• 순차 체크포인트 코스: 디바이스 연결부터 첫 단어(HRO 등)까지 단계별로 검증합니다.\n'
          '• Mac↔Windows 양방향 동기화: Blue Cloud Handoff로 변경사항과 온보딩 상태를 동기화합니다.\n'
          '• OnlyChat(8899)+aieb 튜터: 로컬/저가형 모델(qwen2.5:3b, gemini-4-hydrogen-low 등)로 자동 라우팅해 비용 부담 없이 질문할 수 있습니다.',
    ),
    PloverStenoGuideTopic(
      id: 'guide-settings',
      category: '설정',
      label: '설정: 프로토콜·OnlyChat 연결',
      question: '프로토콜(GEMINI_PR/TX_BOLT/NKRO)과 OnlyChat 저가형 튜터 설정 방법을 알려주세요.',
      instantAnswer:
          '• 프로토콜 설정: 1단계에서 사용 중인 속기 장비에 맞춰 GEMINI_PR, TX_BOLT, 또는 일반 키보드용 NKRO를 입력해 선택합니다.\n'
          '• OnlyChat(8899)+aieb 라우팅: 로컬 OnlyChat(127.0.0.1:8899)이 실행 중이면 plover_steno_tutor_low_cost 프로파일이 자동으로 저비용 모델을 선택합니다.',
    ),
  ];

  /// Builds an immediate, context-aware built-in tutor reply for offline or
  /// instant-start guidance alongside live OnlyChat(8899)+aieb dispatch.
  static String buildInstantTutorReply({
    required String question,
    required PloverStenoCheckpoint checkpoint,
    PloverStenoCourseProgress? progress,
  }) {
    final q = question.trim();
    final lower = q.toLowerCase();
    final protocolNote = (progress != null && progress.selectedProtocol.isNotEmpty)
        ? '현재 선택된 프로토콜: ${progress.selectedProtocol}'
        : '현재 프로토콜 미선택 (1단계에서 GEMINI_PR / TX_BOLT / NKRO 중 선택)';

    if (lower.contains('설정') ||
        lower.contains('프로토콜') ||
        lower.contains('gemini_pr') ||
        lower.contains('tx_bolt') ||
        lower.contains('nkro') ||
        lower.contains('onlychat') ||
        lower.contains('aieb')) {
      return '${starterGuideTopics[2].instantAnswer}\n'
          '• $protocolNote\n'
          '• 현재 단계(${checkpoint.order}. ${checkpoint.title}) 예상 입력: ${checkpoint.expectedDisplay}';
    }

    if (lower.contains('기능') ||
        lower.contains('동기화') ||
        lower.contains('체크포인트') ||
        lower.contains('맵')) {
      return '${starterGuideTopics[1].instantAnswer}\n'
          '• 현재 단계(${checkpoint.order}. ${checkpoint.title}) 팁: ${checkpoint.guideSteps.first}';
    }

    if (lower.contains('사용법') ||
        lower.contains('시작') ||
        lower.contains('어떻게')) {
      return '${starterGuideTopics[0].instantAnswer}\n'
          '• 지금 바로 진행할 단계: ${checkpoint.order}. ${checkpoint.title} (${checkpoint.expectedDisplay})';
    }

    return '[${checkpoint.order}. ${checkpoint.title}] 안내:\n'
        '${checkpoint.guideSteps.join('\n')}\n'
        '• 검증 입력 예시: ${checkpoint.expectedDisplay}\n'
        '• $protocolNote';
  }
}

/// Starter guide topic shown as a quick-ask chip in the OnlyChat tutor UI.
class PloverStenoGuideTopic {
  const PloverStenoGuideTopic({
    required this.id,
    required this.category,
    required this.label,
    required this.question,
    required this.instantAnswer,
  });

  final String id;
  final String category;
  final String label;
  final String question;
  final String instantAnswer;
}

/// Single chat message in the integrated `plover_steno` OnlyChat tutor thread.
class PloverStenoTutorMessage {
  const PloverStenoTutorMessage({
    required this.id,
    required this.isUser,
    required this.text,
    required this.checkpointId,
    this.category = '일반',
    this.routeNote = '',
    this.timestampIso = '',
  });

  final String id;
  final bool isUser;
  final String text;
  final String checkpointId;
  final String category;
  final String routeNote;
  final String timestampIso;
}
