import 'dart:convert';
import 'dart:io';
import 'package:shared_preferences/shared_preferences.dart';

/// Cross-OS capability parity status tracked between macOS and Windows For AI builds.
class ForAiOsParityItem {
  final String featureId;
  final String title;
  final String sourceOs; // 'mac' | 'windows'
  final String targetOs; // 'mac' | 'windows'
  final String status; // 'implemented' | 'pending' | 'needs_verification' | 'unsupported'
  final String version;
  final DateTime updatedAt;
  final String notes;

  const ForAiOsParityItem({
    required this.featureId,
    required this.title,
    required this.sourceOs,
    required this.targetOs,
    required this.status,
    this.version = '1.2.0',
    required this.updatedAt,
    this.notes = '',
  });

  bool get needsAttentionOnCurrentOs {
    final current = Platform.isMacOS ? 'mac' : Platform.isWindows ? 'windows' : 'other';
    return targetOs == current &&
        (status == 'pending' || status == 'needs_verification');
  }

  Map<String, dynamic> toJson() => {
        'featureId': featureId,
        'title': title,
        'sourceOs': sourceOs,
        'targetOs': targetOs,
        'status': status,
        'version': version,
        'updatedAt': updatedAt.toIso8601String(),
        if (notes.isNotEmpty) 'notes': notes,
      };

  factory ForAiOsParityItem.fromJson(Map<String, dynamic> json) {
    final rawStatus = json['status']?.toString() ?? 'needs_verification';
    const valid = {'implemented', 'pending', 'needs_verification', 'unsupported'};
    return ForAiOsParityItem(
      featureId: json['featureId']?.toString() ?? 'unknown',
      title: json['title']?.toString() ?? 'Cross-OS Feature',
      sourceOs: json['sourceOs']?.toString() ?? 'mac',
      targetOs: json['targetOs']?.toString() ?? 'windows',
      status: valid.contains(rawStatus) ? rawStatus : 'needs_verification',
      version: json['version']?.toString() ?? '1.2.0',
      updatedAt:
          DateTime.tryParse(json['updatedAt']?.toString() ?? '') ?? DateTime.now(),
      notes: json['notes']?.toString() ?? '',
    );
  }

  ForAiOsParityItem copyWith({
    String? status,
    String? version,
    DateTime? updatedAt,
    String? notes,
  }) =>
      ForAiOsParityItem(
        featureId: featureId,
        title: title,
        sourceOs: sourceOs,
        targetOs: targetOs,
        status: status ?? this.status,
        version: version ?? this.version,
        updatedAt: updatedAt ?? this.updatedAt,
        notes: notes ?? this.notes,
      );
}

class ForAiOsParityService {
  static const String _prefsKey = 'for_ai_os_parity_v1';

  static List<ForAiOsParityItem> defaultBaseline() {
    final now = DateTime.parse('2026-11-21T11:30:00Z');
    return [
      ForAiOsParityItem(
        featureId: 'onlychat-loopback-ingest',
        title: 'OnlyChat 로컬 자동 수신 & 프로젝트별 라우팅 (Loopback Ingest)',
        sourceOs: 'mac',
        targetOs: 'windows',
        status: 'implemented',
        version: '1.2.0+141',
        updatedAt: now,
        notes: 'ForAiOnlyChatBridge로 Windows/Mac 공통 endpoint.json, 8899 프로브 및 appId 추론 지원',
      ),
      ForAiOsParityItem(
        featureId: 'chunk-change-tracker',
        title: '부분(1000자) 변경 감지 & 타임스탬프 요약',
        sourceOs: 'windows',
        targetOs: 'mac',
        status: 'implemented',
        version: '1.2.0+141',
        updatedAt: now,
        notes: 'Windows/Mac 1.2.0+141 동기화, 테스트 및 릴리즈 번들 검증 완료',
      ),
      ForAiOsParityItem(
        featureId: 'ai-chart-cards',
        title: 'AI 노트 내장 차트(forai-chart) 시각화',
        sourceOs: 'windows',
        targetOs: 'mac',
        status: 'implemented',
        version: '1.2.0+141',
        updatedAt: now,
        notes: 'Windows/Mac 1.2.0+141 병합 및 위젯 테스트·릴리즈 빌드 검증 완료',
      ),
      ForAiOsParityItem(
        featureId: 'bluecloud-5gb-handoff',
        title: 'Blue Cloud 노트 동기화 & 5GB Drive Handoff',
        sourceOs: 'windows',
        targetOs: 'mac',
        status: 'implemented',
        version: '1.2.0+141',
        updatedAt: now,
        notes: 'Windows <-> Mac 양방향 전달함 연동',
      ),
      ForAiOsParityItem(
        featureId: 'sync-focus-ime-guard',
        title: '타이핑 중 동기화 포커스 이탈/커서 점프 및 한글 IME 지연 방지',
        sourceOs: 'windows',
        targetOs: 'mac',
        status: 'implemented',
        version: '1.2.0+141',
        updatedAt: now,
        notes: 'Windows/Mac 1.2.0+141 로컬 입력 에포크/조합 가드 적용 및 테스트 검증 완료',
      ),
      ForAiOsParityItem(
        featureId: 'note-history-7d-backup',
        title: '노트 7일 자동 백업 · 최대 5개 스냅샷 버전 복원',
        sourceOs: 'windows',
        targetOs: 'mac',
        status: 'implemented',
        version: '1.2.0+141',
        updatedAt: now,
        notes: 'Windows/Mac 1.2.0+141 5개 스냅샷/7일 자동 만료 적용 및 테스트 검증 완료',
      ),
      ForAiOsParityItem(
        featureId: 'forai-local-diagnostics-api',
        title: 'For AI 로컬 읽기 전용 진단 HTTP API (/api/health, /parity, /history)',
        sourceOs: 'windows',
        targetOs: 'mac',
        status: 'implemented',
        version: '1.2.0+141',
        updatedAt: now,
        notes: 'Windows/Mac 1.2.0+141 루프백 진단 API 및 Release 네트워크 서버 권한 적용 완료',
      ),
      ForAiOsParityItem(
        featureId: 'delayed-feedback-outbox-retention',
        title: '즉시 피드백 Outbox 전송 · 3초 타임아웃 · 5분 백그라운드 재시도',
        sourceOs: 'mac',
        targetOs: 'windows',
        status: 'implemented',
        version: '1.2.0+141',
        updatedAt: now,
        notes: 'Mac 8d19e06/93acbc2 수정사항 Windows 1.2.0+141에 병합 완료',
      ),
      ForAiOsParityItem(
        featureId: 'cloudflare-429-ua-sync',
        title: 'Cloudflare 429 회피 Browser User-Agent & 순수 온보딩 노트 보호 정리',
        sourceOs: 'mac',
        targetOs: 'windows',
        status: 'implemented',
        version: '1.2.0+141',
        updatedAt: now,
        notes: 'Mac 99c3f49/2529956 헤더 및 웰컴 노트 보호 로직 Windows 1.2.0+141에 병합(토큰 미포함)',
      ),
      ForAiOsParityItem(
        featureId: 'threef-macos-google-oauth-protected-browser',
        title: '3F Google OAuth · macOS Focus Fence 보호 브라우저 전달',
        sourceOs: 'mac',
        targetOs: 'windows',
        status: 'unsupported',
        version: '1.2.0+153',
        updatedAt: now,
        notes: 'Safari/Aside 및 macOS Focus Fence 전용 정책. Windows에 해당 경로나 규칙을 복사하지 않고 Windows 자체 인증·보호 흐름을 사용.',
      ),
      ForAiOsParityItem(
        featureId: 'cross-os-auto-sync-bridge',
        title: 'Mac <-> Windows 공유 코드 패리티 자동 동기화 & LaunchAgent 감시자',
        sourceOs: 'windows',
        targetOs: 'mac',
        status: 'implemented',
        version: '1.2.0+141',
        updatedAt: now,
        notes: 'for_ai_cross_os_sync.py (드리프트 0) + Mac LaunchAgent handoff 감시자 검증 완료',
      ),
      ForAiOsParityItem(
        featureId: 'plover-steno-bidirectional-sync',
        title: 'plover_steno Mac <-> Windows 양방향 개발 내역 송신·수신·반영(apply) 파이프라인',
        sourceOs: 'mac',
        targetOs: 'windows',
        status: 'implemented',
        version: '1.2.0+222',
        updatedAt: now,
        notes: 'tools/for-ai-bridge/plover_steno_sync.py (pull/inspect/push/apply/status + 429 backoff)',
      ),
    ];
  }

  /// Merges local and remote parity registries deterministically by `(featureId, sourceOs, targetOs)`
  /// keeping the newest `updatedAt` entry (and favoring `'implemented'` on timestamp tie).
  static List<ForAiOsParityItem> mergeParityItems(
    List<ForAiOsParityItem> local,
    List<ForAiOsParityItem> remote,
  ) {
    String keyOf(ForAiOsParityItem item) =>
        '${item.featureId}|${item.sourceOs}|${item.targetOs}';

    final byKey = <String, ForAiOsParityItem>{};
    for (final item in local) {
      byKey[keyOf(item)] = item;
    }
    for (final r in remote) {
      final k = keyOf(r);
      final existing = byKey[k];
      if (existing == null) {
        byKey[k] = r;
        continue;
      }
      if (r.updatedAt.isAfter(existing.updatedAt)) {
        byKey[k] = r;
      } else if (r.updatedAt.isAtSameMomentAs(existing.updatedAt)) {
        if (r.status == 'implemented' && existing.status != 'implemented') {
          byKey[k] = r;
        } else if (r.status == existing.status) {
          byKey[k] = r;
        }
      }
    }
    return byKey.values.toList();
  }

  /// Extracts structured ` ```forai-parity ` blocks from a note body.
  static List<ForAiOsParityItem> extractFromNoteBody(String body) {
    final regex = RegExp(
      r'```forai-parity\s*\r?\n([\s\S]*?)```',
      multiLine: true,
    );
    final items = <ForAiOsParityItem>[];
    for (final match in regex.allMatches(body)) {
      final raw = match.group(1)?.trim() ?? '';
      if (raw.isEmpty) continue;
      try {
        final decoded = jsonDecode(raw);
        if (decoded is List) {
          for (final entry in decoded) {
            if (entry is Map) {
              items.add(ForAiOsParityItem.fromJson(Map<String, dynamic>.from(entry)));
            }
          }
        } else if (decoded is Map) {
          items.add(ForAiOsParityItem.fromJson(Map<String, dynamic>.from(decoded)));
        }
      } catch (_) {}
    }
    return items;
  }

  Future<List<ForAiOsParityItem>> loadRegistry() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_prefsKey);
    if (raw == null || raw.isEmpty) {
      final baseline = defaultBaseline();
      await saveRegistry(baseline);
      return baseline;
    }
    try {
      final decoded = jsonDecode(raw) as List<dynamic>;
      final existing = decoded
          .whereType<Map>()
          .map((e) => ForAiOsParityItem.fromJson(Map<String, dynamic>.from(e)))
          .toList();
      return mergeParityItems(defaultBaseline(), existing);
    } catch (_) {
      return defaultBaseline();
    }
  }

  Future<void> saveRegistry(List<ForAiOsParityItem> items) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _prefsKey,
      jsonEncode(items.map((e) => e.toJson()).toList()),
    );
  }
}
