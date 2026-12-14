import 'dart:ffi';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:memo_squares/services/for_ai_onlychat_bridge.dart';
import 'package:memo_squares/services/for_ai_rust_core_ffi.dart';

void main() {
  final libraryPath =
      Platform.environment['FOR_AI_RUST_CORE_DYLIB'] ??
      '${Directory.current.path}/tools/for-ai-bridge/bin/libfor_ai_core.dylib';
  final libraryFile = File(libraryPath);
  final canLoadRustDylib = Platform.isMacOS && libraryFile.existsSync();

  test(
    'Rust FFI three-way merge preserves concurrent local and remote additions',
    () {
      final rust = ForAiRustCoreFfi.fromLibrary(
        DynamicLibrary.open(libraryFile.path),
      );
      const base = 'alpha\nremove this\nomega';
      const local = 'alpha\nlocal draft\nomega';
      const remote = 'alpha\nremove this\nremote note\nomega';

      final merged = rust.mergeThreeWay(
        base: base,
        local: local,
        remote: remote,
      );

      final lines = merged.split('\n');
      expect(
        lines,
        containsAll(['alpha', 'local draft', 'remote note', 'omega']),
      );
      expect(lines, hasLength(4));
      expect(lines.indexOf('alpha'), lessThan(lines.indexOf('local draft')));
      expect(lines.indexOf('local draft'), lessThan(lines.indexOf('omega')));
      expect(lines.indexOf('remote note'), lessThan(lines.indexOf('omega')));
      expect(merged, isNot(contains('remove this')));
    },
    skip: canLoadRustDylib ? false : 'macOS Rust dylib is not available',
  );

  test(
    'Rust FFI typing guard defers remote overwrite during active typing and blocks truncation',
    () {
      final rust = ForAiRustCoreFfi.fromLibrary(
        DynamicLibrary.open(libraryFile.path),
      );
      final typingDecision = rust.reconcileEditorSync(
        base: 'hello',
        local: 'hello typing now',
        remote: 'hello remote edit',
        cursorUtf16: 16,
        isTypingActive: true,
        lastLocalEditAgeMs: 200,
      );
      expect(typingDecision, isNotNull);
      expect(typingDecision!.action, EditorSyncAction.deferRemote);
      expect(typingDecision.mergedText, 'hello typing now');
      expect(typingDecision.cursorUtf16, 16);
      expect(typingDecision.needsPush, isTrue);

      const longLocal =
          '사용자가 방금 입력한 요청 텍스트입니다. 네트워크 지우기로 사라지면 안 됩니다.';
      final antiWipe = rust.reconcileEditorSync(
        base: 'old',
        local: longLocal,
        remote: '',
        cursorUtf16: 25,
        isTypingActive: false,
        lastLocalEditAgeMs: 5000,
        localEditEpoch: 4,
        syncedEditEpoch: 3,
      );
      expect(antiWipe, isNotNull);
      expect(antiWipe!.action, EditorSyncAction.keepLocal);
      expect(antiWipe.mergedText, longLocal);
      expect(antiWipe.cursorUtf16, 25);
      expect(antiWipe.needsPush, isTrue);

      final merged = rust.reconcileEditorSync(
        base: 'line1\nline2',
        local: 'line1\nline2 local',
        remote: 'remote header\nline1\nline2',
        cursorUtf16: 17,
        isTypingActive: false,
        lastLocalEditAgeMs: 5000,
      );
      expect(merged, isNotNull);
      expect(merged!.action, EditorSyncAction.applyMerged);
      expect(merged.mergedText, contains('line2 local'));
      expect(merged.mergedText, contains('remote header'));
      expect(merged.cursorUtf16, greaterThanOrEqualTo(17));
    },
    skip: canLoadRustDylib ? false : 'macOS Rust dylib is not available',
  );

  test('pure-Dart typing guard fallback preserves active typing and remaps UTF-16 cursor', () {
    final deferred = ForAiRustCoreFfi.reconcileFallbackPureDart(
      base: 'base',
      local: 'base + typing',
      remote: 'base + remote',
      cursorUtf16: 13,
      isTypingActive: true,
      lastLocalEditAgeMs: 100,
    );
    expect(deferred.action, EditorSyncAction.deferRemote);
    expect(deferred.mergedText, 'base + typing');
    expect(deferred.cursorUtf16, 13);

    final remapped = ForAiRustCoreFfi.remapCursorUtf16(
      'hello world',
      'prefix\nhello world',
      11,
    );
    expect(remapped, 18);
  });

  test('pure-Dart OnlyChat 3-stage Rust migration plan exposes 8899 IPC endpoint', () {
    final s1 = ForAiRustCoreFfi.getOnlyChatMigrationPlanFallbackPureDart(
      stage: 1,
      platform: 'mac',
    );
    expect(s1['stage'], 1);
    expect(s1['title'], 'large_json_log_parsing');
    expect(s1['target'], 'rust_cdylib_napi_pyo3');
    expect(s1['daemonPort'], 8899);
    expect(s1['ipcEndpoint'], 'http://127.0.0.1:8899/api/forai-feedback/ingest');

    final s2 = ForAiRustCoreFfi.getOnlyChatMigrationPlanFallbackPureDart(stage: 2);
    expect(s2['stage'], 2);
    expect(s2['title'], 'standalone_background_daemon');

    final s3 = ForAiRustCoreFfi.getOnlyChatMigrationPlanFallbackPureDart(stage: 3);
    expect(s3['stage'], 3);
    expect(s3['title'], 'cross_platform_common_core');

    final custom = ForAiRustCoreFfi.getOnlyChatMigrationPlanFallbackPureDart(
      stage: 2,
      platform: 'mac',
      daemonPort: 8899,
    );
    expect(custom['title'], 'standalone_background_daemon');
    expect(custom['platform'], 'mac');
    expect(custom['daemonPort'], 8899);
    expect(custom['ipcEndpoint'], 'http://127.0.0.1:8899/api/forai-feedback/ingest');
  });

  test('Rust FFI builds OnlyChat+aieb IPC envelope and probes local IPC', () {
    final ffi = ForAiRustCoreFfi.openBundled();
    if (ffi == null) return;

    expect(ffi.hasRustIpc, isTrue);

    final plan = ffi.getOnlyChatMigrationPlan(stage: 3, platform: 'mac');
    expect(plan['stage'], 3);
    expect(plan['title'], 'cross_platform_common_core');
    expect(plan['tcpNoDelay'], isTrue);
    expect(plan['unixSocketSupported'], isTrue);

    final envelope = ffi.buildOnlyChatIpcEnvelope(
      action: 'route_feedback',
      payload: {'noteId': 'n42', 'priority': 'mac'},
      source: 'for_ai',
      target: 'only_chat',
      routerTarget: 'aieb',
    );
    expect(envelope['v'], 1);
    expect(envelope['source'], 'for_ai');
    expect(envelope['target'], 'only_chat');
    expect(envelope['router'], 'aieb');
    expect(envelope['rustCore'], isTrue);
    expect((envelope['payload'] as Map)['noteId'], 'n42');

    final probe = ffi.probeLocalIpc(tcpPort: 59999, timeoutMs: 50);
    expect(probe, isNotNull);
    expect(probe!['tcpNoDelay'], isTrue);
  });

  test('3-stage incremental Rust migration roadmap and bridge diagnostic', () {
    final fallback =
        ForAiRustCoreFfi.getOnlyChatMigrationRoadmapFallbackPureDart(
      systemName: 'only_chat',
      platform: 'mac',
      daemonPort: 8899,
      hasFfiCore: true,
      daemonReachable: false,
      hasIpcCore: true,
    );
    expect(fallback['system'], 'only_chat');
    expect(fallback['bigBangRewrite'], isFalse);
    expect(fallback['rollbackSafe'], isTrue);
    expect(fallback['currentStage'], 1);
    expect(fallback['nextStage'], 2);
    final stages = fallback['stages'] as List;
    expect(stages.length, 3);
    expect((stages[0] as Map)['phase'], 'ffi_parse_compute');
    expect((stages[1] as Map)['phase'], 'background_daemon');
    expect((stages[2] as Map)['phase'], 'cross_platform_core');

    final bridgeDiag = ForAiOnlyChatBridge.diagnoseRustMigrationRoadmap(
      systemName: 'only_chat',
      daemonPort: 8899,
      daemonReachable: false,
    );
    expect(bridgeDiag['bigBangRewrite'], isFalse);
    expect(bridgeDiag['rollbackSafe'], isTrue);
    expect((bridgeDiag['stages'] as List).length, 3);
  });

  test(
    'Parity Test: OnlyChat migration plan and IPC envelope match between Rust FFI and pure-Dart fallback',
    () {
      final ffi = ForAiRustCoreFfi.fromLibrary(
        DynamicLibrary.open(libraryFile.path),
      );
      for (final platform in ['mac', 'windows']) {
        for (final stage in [1, 2, 3]) {
          final rustPlan = ffi.getOnlyChatMigrationPlan(
            stage: stage,
            platform: platform,
            daemonPort: 8899,
          );
          final dartPlan =
              ForAiRustCoreFfi.getOnlyChatMigrationPlanFallbackPureDart(
            stage: stage,
            platform: platform,
            daemonPort: 8899,
          );
          expect(rustPlan['stage'], dartPlan['stage']);
          expect(rustPlan['title'], dartPlan['title']);
          expect(rustPlan['target'], dartPlan['target']);
          expect(rustPlan['platform'], dartPlan['platform']);
          expect(rustPlan['daemonPort'], dartPlan['daemonPort']);
          expect(rustPlan['ipcEndpoint'], dartPlan['ipcEndpoint']);
        }
      }

      final payload = <String, dynamic>{
        'noteId': 'parity-n1',
        'appId': 'only_chat',
        'priority': 'mac',
      };
      final rustEnvelope = ffi.buildOnlyChatIpcEnvelope(
        action: 'ingest_feedback',
        payload: payload,
      );
      final dartEnvelope = ForAiOnlyChatBridge.buildIpcEnvelopeFallbackPureDart(
        action: 'ingest_feedback',
        payload: payload,
      );
      expect(rustEnvelope['v'], dartEnvelope['v']);
      expect(rustEnvelope['source'], dartEnvelope['source']);
      expect(rustEnvelope['target'], dartEnvelope['target']);
      expect(rustEnvelope['router'], dartEnvelope['router']);
      expect(rustEnvelope['action'], dartEnvelope['action']);
      expect(rustEnvelope['payload'], dartEnvelope['payload']);
      expect(rustEnvelope['rustCore'], isTrue);
      expect(dartEnvelope['rustCore'], isFalse);
    },
    skip: canLoadRustDylib ? false : 'macOS Rust dylib is not available',
  );

  test(
    'Parity Test: Editor sync typing guard and anti-wipe match between Rust FFI and pure-Dart fallback',
    () {
      final ffi = ForAiRustCoreFfi.fromLibrary(
        DynamicLibrary.open(libraryFile.path),
      );
      final rustTyping = ffi.reconcileEditorSync(
        base: 'hello',
        local: 'hello typing',
        remote: 'hello remote',
        cursorUtf16: 12,
        isTypingActive: true,
        lastLocalEditAgeMs: 150,
      );
      final dartTyping = ForAiRustCoreFfi.reconcileFallbackPureDart(
        base: 'hello',
        local: 'hello typing',
        remote: 'hello remote',
        cursorUtf16: 12,
        isTypingActive: true,
        lastLocalEditAgeMs: 150,
      );
      expect(rustTyping, isNotNull);
      expect(rustTyping!.action, dartTyping.action);
      expect(rustTyping.mergedText, dartTyping.mergedText);
      expect(rustTyping.cursorUtf16, dartTyping.cursorUtf16);
      expect(rustTyping.needsPush, dartTyping.needsPush);
    },
    skip: canLoadRustDylib ? false : 'macOS Rust dylib is not available',
  );
}
