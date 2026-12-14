import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;

import 'package:ffi/ffi.dart';

typedef _MergeThreeWayNative =
    Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>);
typedef _MergeThreeWayDart =
    Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>);
typedef _ReconcileEditorSyncNative =
    Pointer<Utf8> Function(
      Pointer<Utf8>,
      Pointer<Utf8>,
      Pointer<Utf8>,
      UintPtr,
      Bool,
      Int64,
      Int64,
      Int64,
      Int64,
    );
typedef _ReconcileEditorSyncDart =
    Pointer<Utf8> Function(
      Pointer<Utf8>,
      Pointer<Utf8>,
      Pointer<Utf8>,
      int,
      bool,
      int,
      int,
      int,
      int,
    );
typedef _FreeStringNative = Void Function(Pointer<Utf8>);
typedef _FreeStringDart = void Function(Pointer<Utf8>);
typedef _MigrationPlanNative =
    Pointer<Utf8> Function(Int32, Pointer<Utf8>, Uint16);
typedef _MigrationPlanDart = Pointer<Utf8> Function(int, Pointer<Utf8>, int);
typedef _MigrationRoadmapNative =
    Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>, Uint16, Bool);
typedef _MigrationRoadmapDart =
    Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>, int, bool);
typedef _BuildIpcEnvelopeNative =
    Pointer<Utf8> Function(
      Pointer<Utf8>,
      Pointer<Utf8>,
      Pointer<Utf8>,
      Pointer<Utf8>,
      Pointer<Utf8>,
    );
typedef _BuildIpcEnvelopeDart =
    Pointer<Utf8> Function(
      Pointer<Utf8>,
      Pointer<Utf8>,
      Pointer<Utf8>,
      Pointer<Utf8>,
      Pointer<Utf8>,
    );
typedef _ProbeLocalIpcNative =
    Pointer<Utf8> Function(Pointer<Utf8>, Uint16, Uint64);
typedef _ProbeLocalIpcDart = Pointer<Utf8> Function(Pointer<Utf8>, int, int);
typedef _IpcPostNative =
    Pointer<Utf8> Function(
      Pointer<Utf8>,
      Pointer<Utf8>,
      Pointer<Utf8>,
      Pointer<Utf8>,
      Uint64,
    );
typedef _IpcPostDart =
    Pointer<Utf8> Function(
      Pointer<Utf8>,
      Pointer<Utf8>,
      Pointer<Utf8>,
      Pointer<Utf8>,
      int,
    );
typedef _ResolveAiebRouteNative =
    Pointer<Utf8> Function(
      Pointer<Utf8>,
      Pointer<Utf8>,
      Pointer<Utf8>,
      Bool,
      Int64,
    );
typedef _ResolveAiebRouteDart =
    Pointer<Utf8> Function(
      Pointer<Utf8>,
      Pointer<Utf8>,
      Pointer<Utf8>,
      bool,
      int,
    );

enum EditorSyncAction {
  keepLocal,
  deferRemote,
  applyRemote,
  applyMerged;

  static EditorSyncAction fromWire(String? raw) => switch (raw) {
    'defer_remote' => EditorSyncAction.deferRemote,
    'apply_remote' => EditorSyncAction.applyRemote,
    'apply_merged' => EditorSyncAction.applyMerged,
    _ => EditorSyncAction.keepLocal,
  };
}

class EditorSyncDecision {
  const EditorSyncDecision({
    required this.action,
    required this.mergedText,
    required this.cursorUtf16,
    required this.needsPush,
    required this.reason,
  });

  final EditorSyncAction action;
  final String mergedText;
  final int cursorUtf16;
  final bool needsPush;
  final String reason;

  bool get shouldApplyToEditor =>
      action == EditorSyncAction.applyRemote ||
      action == EditorSyncAction.applyMerged;

  factory EditorSyncDecision.fromJson(Map<String, dynamic> json) {
    return EditorSyncDecision(
      action: EditorSyncAction.fromWire(json['action'] as String?),
      mergedText: json['mergedText'] as String? ?? '',
      cursorUtf16: (json['cursorUtf16'] as num?)?.toInt() ?? 0,
      needsPush: json['needsPush'] == true,
      reason: json['reason'] as String? ?? '',
    );
  }
}

/// Thin Dart bridge for the bundled macOS Rust core.
///
/// The returned Rust string must be released through the library's own
/// allocator, while input UTF-8 buffers are released through Dart's allocator.
class ForAiRustCoreFfi {
  ForAiRustCoreFfi.fromLibrary(DynamicLibrary library)
    : _library = library,
      _mergeThreeWay = library
          .lookupFunction<_MergeThreeWayNative, _MergeThreeWayDart>(
            'for_ai_merge_three_way',
          ),
      _reconcileEditorSync = _tryLookupReconcile(library),
      _migrationPlan = _tryLookup(
        () => library.lookupFunction<_MigrationPlanNative, _MigrationPlanDart>(
          'for_ai_onlychat_migration_plan_json',
        ),
      ),
      _migrationRoadmap = _tryLookup(
        () => library
            .lookupFunction<_MigrationRoadmapNative, _MigrationRoadmapDart>(
              'for_ai_onlychat_migration_roadmap_json',
            ),
      ),
      _buildIpcEnvelope = _tryLookup(
        () => library
            .lookupFunction<_BuildIpcEnvelopeNative, _BuildIpcEnvelopeDart>(
              'for_ai_build_ipc_envelope_json',
            ),
      ),
      _probeLocalIpc = _tryLookup(
        () => library.lookupFunction<_ProbeLocalIpcNative, _ProbeLocalIpcDart>(
          'for_ai_probe_local_ipc_json',
        ),
      ),
      _ipcPost = _tryLookup(
        () => library.lookupFunction<_IpcPostNative, _IpcPostDart>(
          'for_ai_ipc_post_json',
        ),
      ),
      _resolveAiebRoute = _tryLookup(
        () => library
            .lookupFunction<_ResolveAiebRouteNative, _ResolveAiebRouteDart>(
              'for_ai_resolve_aieb_route_json',
            ),
      ),
      _freeString = library.lookupFunction<_FreeStringNative, _FreeStringDart>(
        'for_ai_free_string',
      );

  static F? _tryLookup<F>(F Function() lookup) {
    try {
      return lookup();
    } on ArgumentError {
      return null;
    }
  }

  static _ReconcileEditorSyncDart? _tryLookupReconcile(DynamicLibrary lib) {
    return _tryLookup(
      () => lib.lookupFunction<
        _ReconcileEditorSyncNative,
        _ReconcileEditorSyncDart
      >('for_ai_reconcile_editor_sync_json'),
    );
  }

  final DynamicLibrary _library;
  final _MergeThreeWayDart _mergeThreeWay;
  final _ReconcileEditorSyncDart? _reconcileEditorSync;
  final _MigrationPlanDart? _migrationPlan;
  final _MigrationRoadmapDart? _migrationRoadmap;
  final _BuildIpcEnvelopeDart? _buildIpcEnvelope;
  final _ProbeLocalIpcDart? _probeLocalIpc;
  final _IpcPostDart? _ipcPost;
  final _ResolveAiebRouteDart? _resolveAiebRoute;
  final _FreeStringDart _freeString;
  static ForAiRustCoreFfi? _cachedBundled;
  static bool _triedBundled = false;

  static ForAiRustCoreFfi? openBundled() {
    if (_triedBundled) return _cachedBundled;
    _triedBundled = true;
    if (!Platform.isMacOS) return null;
    final contents = File(Platform.resolvedExecutable).parent.parent;
    final candidates = <String>[
      '${contents.path}/Frameworks/libfor_ai_core.dylib',
      '${Directory.current.path}/tools/for-ai-bridge/bin/libfor_ai_core.dylib',
    ];
    for (final path in candidates) {
      final libraryFile = File(path);
      if (!libraryFile.existsSync()) continue;
      try {
        _cachedBundled = ForAiRustCoreFfi.fromLibrary(
          DynamicLibrary.open(libraryFile.path),
        );
        return _cachedBundled;
      } on ArgumentError {
        continue;
      }
    }
    return null;
  }

  static EditorSyncDecision reconcileWithFallback({
    required String base,
    required String local,
    required String remote,
    required int cursorUtf16,
    bool isTypingActive = false,
    int lastLocalEditAgeMs = 999999,
    int typingQuietWindowMs = 3000,
    int localEditEpoch = 0,
    int syncedEditEpoch = 0,
  }) {
    final rust = openBundled();
    final rustDecision = rust?.reconcileEditorSync(
      base: base,
      local: local,
      remote: remote,
      cursorUtf16: cursorUtf16,
      isTypingActive: isTypingActive,
      lastLocalEditAgeMs: lastLocalEditAgeMs,
      typingQuietWindowMs: typingQuietWindowMs,
      localEditEpoch: localEditEpoch,
      syncedEditEpoch: syncedEditEpoch,
    );
    if (rustDecision != null) return rustDecision;
    return reconcileFallbackPureDart(
      base: base,
      local: local,
      remote: remote,
      cursorUtf16: cursorUtf16,
      isTypingActive: isTypingActive,
      lastLocalEditAgeMs: lastLocalEditAgeMs,
      typingQuietWindowMs: typingQuietWindowMs,
      localEditEpoch: localEditEpoch,
      syncedEditEpoch: syncedEditEpoch,
    );
  }

  EditorSyncDecision? reconcileEditorSync({
    required String base,
    required String local,
    required String remote,
    required int cursorUtf16,
    bool isTypingActive = false,
    int lastLocalEditAgeMs = 999999,
    int typingQuietWindowMs = 3000,
    int localEditEpoch = 0,
    int syncedEditEpoch = 0,
  }) {
    final fn = _reconcileEditorSync;
    if (fn == null) return null;
    final basePtr = base.toNativeUtf8();
    final localPtr = local.toNativeUtf8();
    final remotePtr = remote.toNativeUtf8();
    Pointer<Utf8>? resultPtr;
    try {
      resultPtr = fn(
        basePtr,
        localPtr,
        remotePtr,
        math.max(0, cursorUtf16),
        isTypingActive,
        lastLocalEditAgeMs,
        typingQuietWindowMs,
        localEditEpoch,
        syncedEditEpoch,
      );
      if (resultPtr == nullptr) return null;
      final decoded = jsonDecode(resultPtr.toDartString()) as Map<String, dynamic>;
      return EditorSyncDecision.fromJson(decoded);
    } catch (_) {
      return null;
    } finally {
      malloc.free(basePtr);
      malloc.free(localPtr);
      malloc.free(remotePtr);
      if (resultPtr != null && resultPtr != nullptr) {
        _freeString(resultPtr);
      }
    }
  }

  static EditorSyncDecision reconcileFallbackPureDart({
    required String base,
    required String local,
    required String remote,
    required int cursorUtf16,
    bool isTypingActive = false,
    int lastLocalEditAgeMs = 999999,
    int typingQuietWindowMs = 3000,
    int localEditEpoch = 0,
    int syncedEditEpoch = 0,
  }) {
    final clamped = cursorUtf16.clamp(0, local.length);
    if (local == remote) {
      return EditorSyncDecision(
        action: EditorSyncAction.keepLocal,
        mergedText: local,
        cursorUtf16: clamped,
        needsPush: false,
        reason: 'already_in_sync',
      );
    }
    final inQuiet =
        lastLocalEditAgeMs >= 0 &&
        lastLocalEditAgeMs < math.max(0, typingQuietWindowMs);
    if (isTypingActive || inQuiet) {
      final remoteChanged = remote.isNotEmpty && remote != base;
      return EditorSyncDecision(
        action: remoteChanged
            ? EditorSyncAction.deferRemote
            : EditorSyncAction.keepLocal,
        mergedText: local,
        cursorUtf16: clamped,
        needsPush: true,
        reason: isTypingActive
            ? 'active_typing_deferred'
            : 'typing_quiet_window_deferred',
      );
    }
    if (localEditEpoch > syncedEditEpoch && local.trim().isNotEmpty) {
      final emptyWipe = remote.trim().isEmpty;
      final severeTrunc =
          local.length >= 40 &&
          remote.length * 2 < local.length &&
          base.length <= local.length;
      final lNorm = local.replaceAll('\r\n', '\n');
      final rNorm = remote.replaceAll('\r\n', '\n');
      final unbasedDeletionResurrection =
          base.isEmpty && lNorm != rNorm && rNorm.contains(lNorm);
      if (emptyWipe || severeTrunc || unbasedDeletionResurrection) {
        return EditorSyncDecision(
          action: EditorSyncAction.keepLocal,
          mergedText: local,
          cursorUtf16: clamped,
          needsPush: true,
          reason: unbasedDeletionResurrection
              ? 'anti_resurrect_deleted_unsynced_local'
              : 'anti_wipe_protected_unsynced_local',
        );
      }
    }
    if (base.isNotEmpty && remote == base) {
      return EditorSyncDecision(
        action: EditorSyncAction.keepLocal,
        mergedText: local,
        cursorUtf16: clamped,
        needsPush: true,
        reason: 'remote_unchanged_local_ahead',
      );
    }
    if (base.isNotEmpty && local == base) {
      return EditorSyncDecision(
        action: EditorSyncAction.applyRemote,
        mergedText: remote,
        cursorUtf16: remapCursorUtf16(local, remote, clamped),
        needsPush: false,
        reason: 'local_clean_fast_forward',
      );
    }
    final merged = _mergeWithoutLoss(base, local, remote);
    if (merged == local) {
      return EditorSyncDecision(
        action: EditorSyncAction.keepLocal,
        mergedText: merged,
        cursorUtf16: clamped,
        needsPush: local != remote,
        reason: 'merged_equals_local',
      );
    }
    return EditorSyncDecision(
      action: (merged == remote && local.trim().isEmpty)
          ? EditorSyncAction.applyRemote
          : EditorSyncAction.applyMerged,
      mergedText: merged,
      cursorUtf16: remapCursorUtf16(local, merged, clamped),
      needsPush: merged != remote,
      reason: 'three_way_non_destructive_merge',
    );
  }

  static String _mergeWithoutLoss(String base, String local, String remote) {
    final bNorm = base.replaceAll('\r\n', '\n');
    final lNorm = local.replaceAll('\r\n', '\n');
    final rNorm = remote.replaceAll('\r\n', '\n');
    if (lNorm.isEmpty) return rNorm;
    if (rNorm.isEmpty) return lNorm;
    if (bNorm.isEmpty) {
      if (lNorm.contains(rNorm)) return lNorm;
      if (rNorm.contains(lNorm)) return rNorm;
    } else {
      // Single-line intraline edits: preserve local additions/deletions alongside remote changes.
      if (!bNorm.contains('\n') &&
          !lNorm.contains('\n') &&
          !rNorm.contains('\n')) {
        if (lNorm.startsWith(bNorm) && rNorm.startsWith(bNorm)) {
          final lTail = lNorm.substring(bNorm.length);
          final rTail = rNorm.substring(bNorm.length);
          if (lTail.contains(rTail)) return lNorm;
          if (rTail.contains(lTail)) return rNorm;
          return '$bNorm$lTail $rTail';
        }
        if (bNorm.startsWith(lNorm) && rNorm.startsWith(bNorm)) {
          return '$lNorm${rNorm.substring(bNorm.length)}';
        }
      }
    }
    final bLines = bNorm.isEmpty ? const <String>[] : bNorm.split('\n');
    final lLines = lNorm.split('\n');
    final rLines = rNorm.split('\n');
    final bSet = bLines.toSet();
    final lSet = lLines.toSet();
    final out = <String>[...lLines];
    for (final line in rLines) {
      if (line.trim().isNotEmpty && !lSet.contains(line) && !bSet.contains(line)) {
        out.add(line);
      }
    }
    return out.join('\n');
  }

  static int remapCursorUtf16(String local, String merged, int cursorUtf16) {
    final lLen = local.length;
    final mLen = merged.length;
    final clamped = cursorUtf16.clamp(0, lLen);
    final minLen = math.min(lLen, mLen);
    var lcp = 0;
    while (lcp < minLen && local.codeUnitAt(lcp) == merged.codeUnitAt(lcp)) {
      lcp += 1;
    }
    var lcs = 0;
    final rem = minLen - lcp;
    while (lcs < rem &&
        local.codeUnitAt(lLen - 1 - lcs) == merged.codeUnitAt(mLen - 1 - lcs)) {
      lcs += 1;
    }
    if (clamped <= lcp) return clamped;
    final suffixStart = math.max(0, lLen - lcs);
    if (clamped >= suffixStart) {
      return math.max(0, mLen - (lLen - clamped));
    }
    final changedEnd = math.max(lcp, mLen - lcs);
    return (lcp + (clamped - lcp)).clamp(0, changedEnd);
  }

  String mergeThreeWay({
    required String base,
    required String local,
    required String remote,
  }) {
    final basePointer = base.toNativeUtf8();
    final localPointer = local.toNativeUtf8();
    final remotePointer = remote.toNativeUtf8();
    Pointer<Utf8>? resultPointer;
    try {
      resultPointer = _mergeThreeWay(basePointer, localPointer, remotePointer);
      if (resultPointer == nullptr) {
        throw StateError('Rust core returned a null merge result.');
      }
      return resultPointer.toDartString();
    } finally {
      malloc.free(basePointer);
      malloc.free(localPointer);
      malloc.free(remotePointer);
      if (resultPointer != null && resultPointer != nullptr) {
        _freeString(resultPointer);
      }
    }
  }

  /// Keeps the handle alive for the lifetime of the FFI function pointers.
  DynamicLibrary get library => _library;

  bool get hasRustIpc =>
      _buildIpcEnvelope != null && _probeLocalIpc != null && _ipcPost != null;

  /// Returns the 3-stage Rust migration plan via Rust FFI, or pure-Dart fallback.
  Map<String, dynamic> getOnlyChatMigrationPlan({
    int stage = 1,
    String platform = 'mac',
    int daemonPort = 8899,
  }) {
    final fn = _migrationPlan;
    if (fn == null) {
      return getOnlyChatMigrationPlanFallbackPureDart(
        stage: stage,
        platform: platform,
        daemonPort: daemonPort,
      );
    }
    final platPtr = platform.toNativeUtf8();
    Pointer<Utf8>? resultPtr;
    try {
      resultPtr = fn(stage, platPtr, daemonPort <= 0 ? 8899 : daemonPort);
      if (resultPtr == nullptr) {
        return getOnlyChatMigrationPlanFallbackPureDart(
          stage: stage,
          platform: platform,
          daemonPort: daemonPort,
        );
      }
      return jsonDecode(resultPtr.toDartString()) as Map<String, dynamic>;
    } finally {
      malloc.free(platPtr);
      if (resultPtr != null && resultPtr != nullptr) {
        _freeString(resultPtr);
      }
    }
  }

  /// Builds a compact local socket/IPC envelope for `for_ai`, `only_chat`, and `aieb`.
  Map<String, dynamic> buildOnlyChatIpcEnvelope({
    required String action,
    required Map<String, dynamic> payload,
    String source = 'for_ai',
    String target = 'only_chat',
    String routerTarget = 'aieb',
  }) {
    final fn = _buildIpcEnvelope;
    if (fn == null) {
      return <String, dynamic>{
        'v': 1,
        'source': source,
        'target': target,
        'router': routerTarget,
        'action': action,
        'rustCore': false,
        'payload': payload,
      };
    }
    final actPtr = action.toNativeUtf8();
    final payloadPtr = jsonEncode(payload).toNativeUtf8();
    final srcPtr = source.toNativeUtf8();
    final dstPtr = target.toNativeUtf8();
    final routerPtr = routerTarget.toNativeUtf8();
    Pointer<Utf8>? resultPtr;
    try {
      resultPtr = fn(actPtr, payloadPtr, srcPtr, dstPtr, routerPtr);
      if (resultPtr == nullptr) {
        throw StateError('Rust IPC envelope builder returned null.');
      }
      return jsonDecode(resultPtr.toDartString()) as Map<String, dynamic>;
    } finally {
      malloc.free(actPtr);
      malloc.free(payloadPtr);
      malloc.free(srcPtr);
      malloc.free(dstPtr);
      malloc.free(routerPtr);
      if (resultPtr != null && resultPtr != nullptr) {
        _freeString(resultPtr);
      }
    }
  }

  /// Probes local OnlyChat / Mac Auto Router IPC availability (Unix socket first, then TCP_NODELAY loopback).
  Map<String, dynamic>? probeLocalIpc({
    String unixSocketPath = '',
    int tcpPort = 8899,
    int timeoutMs = 250,
  }) {
    final fn = _probeLocalIpc;
    if (fn == null) return null;
    final sockPtr = unixSocketPath.toNativeUtf8();
    Pointer<Utf8>? resultPtr;
    try {
      resultPtr = fn(
        sockPtr,
        tcpPort <= 0 ? 8899 : tcpPort,
        timeoutMs <= 0 ? 250 : timeoutMs,
      );
      if (resultPtr == nullptr) return null;
      return jsonDecode(resultPtr.toDartString()) as Map<String, dynamic>;
    } finally {
      malloc.free(sockPtr);
      if (resultPtr != null && resultPtr != nullptr) {
        _freeString(resultPtr);
      }
    }
  }

  /// Sends a JSON POST over Unix Domain Socket or TCP_NODELAY loopback via Rust core.
  Map<String, dynamic>? postLocalIpc({
    required String endpoint,
    required String path,
    required Map<String, dynamic> body,
    String bearerToken = '',
    int timeoutMs = 5000,
  }) {
    final fn = _ipcPost;
    if (fn == null) return null;
    final endpointPtr = endpoint.toNativeUtf8();
    final pathPtr = path.toNativeUtf8();
    final tokenPtr = bearerToken.toNativeUtf8();
    final bodyPtr = jsonEncode(body).toNativeUtf8();
    Pointer<Utf8>? resultPtr;
    try {
      resultPtr = fn(
        endpointPtr,
        pathPtr,
        tokenPtr,
        bodyPtr,
        timeoutMs <= 0 ? 5000 : timeoutMs,
      );
      if (resultPtr == nullptr) return null;
      return jsonDecode(resultPtr.toDartString()) as Map<String, dynamic>;
    } finally {
      malloc.free(endpointPtr);
      malloc.free(pathPtr);
      malloc.free(tokenPtr);
      malloc.free(bodyPtr);
      if (resultPtr != null && resultPtr != nullptr) {
        _freeString(resultPtr);
      }
    }
  }

  /// Returns the 3-stage Rust migration plan for OnlyChat + For AI + aieb IPC.
  static Map<String, dynamic> getOnlyChatMigrationPlanFallbackPureDart({
    int stage = 1,
    String platform = 'mac',
    int daemonPort = 8899,
  }) {
    final port = daemonPort <= 0 ? 8899 : daemonPort;
    final plat = platform.trim().isEmpty ? 'mac' : platform.trim();
    final (int stageNum, String title, String target) = switch (stage) {
      1 => (1, 'large_json_log_parsing', 'rust_cdylib_napi_pyo3'),
      2 => (2, 'standalone_background_daemon', 'rust_daemon_binary'),
      _ => (3, 'cross_platform_common_core', 'shared_rust_ipc_core'),
    };
    return <String, dynamic>{
      'stage': stageNum,
      'title': title,
      'target': target,
      'platform': plat,
      'daemonPort': port,
      'ipcEndpoint': 'http://127.0.0.1:$port/api/forai-feedback/ingest',
    };
  }

  /// Resolves the best available `aieb` account-chain route via Rust FFI, or pure-Dart fallback.
  Map<String, dynamic> resolveAiebRoute({
    required Map<String, dynamic> chainPayload,
    String preferredModel = '',
    List<String> priorityOrder = const [],
    bool allowFallback = true,
    int? nowEpochMs,
  }) {
    final epochMs = nowEpochMs ?? DateTime.now().millisecondsSinceEpoch;
    final fn = _resolveAiebRoute;
    if (fn == null) {
      return resolveAiebRouteFallbackPureDart(
        chainPayload: chainPayload,
        preferredModel: preferredModel,
        priorityOrder: priorityOrder,
        allowFallback: allowFallback,
        nowEpochMs: epochMs,
      );
    }
    final chainPtr = jsonEncode(chainPayload).toNativeUtf8();
    final prefPtr = preferredModel.toNativeUtf8();
    final prioPtr = priorityOrder.join(',').toNativeUtf8();
    Pointer<Utf8>? resultPtr;
    try {
      resultPtr = fn(chainPtr, prefPtr, prioPtr, allowFallback, epochMs);
      if (resultPtr == nullptr) {
        return resolveAiebRouteFallbackPureDart(
          chainPayload: chainPayload,
          preferredModel: preferredModel,
          priorityOrder: priorityOrder,
          allowFallback: allowFallback,
          nowEpochMs: epochMs,
        );
      }
      return jsonDecode(resultPtr.toDartString()) as Map<String, dynamic>;
    } finally {
      malloc.free(chainPtr);
      malloc.free(prefPtr);
      malloc.free(prioPtr);
      if (resultPtr != null && resultPtr != nullptr) {
        _freeString(resultPtr);
      }
    }
  }

  /// Pure-Dart fallback for [resolveAiebRoute] when the Rust dylib is unavailable.
  static Map<String, dynamic> resolveAiebRouteFallbackPureDart({
    required Map<String, dynamic> chainPayload,
    String preferredModel = '',
    List<String> priorityOrder = const [],
    bool allowFallback = true,
    int? nowEpochMs,
  }) {
    final epochMs = nowEpochMs ?? DateTime.now().millisecondsSinceEpoch;
    final rawAccounts = chainPayload['accounts'];
    if (rawAccounts is! List || rawAccounts.isEmpty) {
      return <String, dynamic>{
        'ok': false,
        'router': 'aieb',
        'rustCore': false,
        'selectedAccountId': '',
        'selectedEmail': '',
        'selectedModel': '',
        'fallbackUsed': false,
        'availableAccounts': 0,
        'skippedAccounts': 0,
        'reason': 'empty_account_chain',
      };
    }

    final normalizedOrder = priorityOrder
        .map((e) => e.trim().toLowerCase())
        .where((e) => e.isNotEmpty)
        .toList();

    final indexed = <({int index, Map<String, dynamic> acct})>[];
    for (var i = 0; i < rawAccounts.length; i++) {
      final item = rawAccounts[i];
      if (item is Map) {
        indexed.add((index: i, acct: Map<String, dynamic>.from(item)));
      }
    }

    int prioFor(Map<String, dynamic> acct) {
      if (normalizedOrder.isEmpty) return 1 << 30;
      final id = (acct['id'] ?? acct['accountId'] ?? '')
          .toString()
          .trim()
          .toLowerCase();
      final email = (acct['email'] ?? '').toString().trim().toLowerCase();
      final idx = normalizedOrder.indexWhere(
        (p) => (id.isNotEmpty && p == id) || (email.isNotEmpty && p == email),
      );
      return idx >= 0 ? idx : (1 << 30);
    }

    int rankFor(Map<String, dynamic> acct) {
      final r = acct['rank'] ?? acct['priority'];
      return r is num ? r.toInt() : 9999;
    }

    indexed.sort((a, b) {
      final pCmp = prioFor(a.acct).compareTo(prioFor(b.acct));
      if (pCmp != 0) return pCmp;
      final rCmp = rankFor(a.acct).compareTo(rankFor(b.acct));
      if (rCmp != 0) return rCmp;
      return a.index.compareTo(b.index);
    });

    final available = <Map<String, dynamic>>[];
    var skipped = 0;
    for (final entry in indexed) {
      final acct = entry.acct;
      final authRequired = acct['authRequired'] == true;
      final status = (acct['status'] ?? 'ready').toString().trim().toLowerCase();
      final cooldown = (acct['cooldownUntilMs'] as num?)?.toInt() ?? 0;
      const blockedStatuses = {
        'exhausted',
        'disabled',
        'cooldown',
        'blocked',
        'error',
        'auth_required',
      };
      if (authRequired ||
          blockedStatuses.contains(status) ||
          (cooldown > 0 && cooldown > epochMs)) {
        skipped++;
      } else {
        available.add(acct);
      }
    }

    if (available.isEmpty) {
      return <String, dynamic>{
        'ok': false,
        'router': 'aieb',
        'rustCore': false,
        'selectedAccountId': '',
        'selectedEmail': '',
        'selectedModel': '',
        'fallbackUsed': false,
        'availableAccounts': 0,
        'skippedAccounts': skipped,
        'reason': 'no_available_account',
      };
    }

    List<String> modelsOf(Map<String, dynamic> acct) {
      final raw = acct['models'] ?? acct['availableModels'];
      if (raw is List) {
        return raw.map((e) => e.toString()).toList();
      }
      return const [];
    }

    String activeModelOf(Map<String, dynamic> acct) =>
        (acct['activeModel'] ?? acct['model'] ?? '').toString();

    String pickDefault(Map<String, dynamic> acct, String hint) {
      final active = activeModelOf(acct);
      if (active.trim().isNotEmpty) return active;
      final models = modelsOf(acct);
      if (models.isNotEmpty && models.first.trim().isNotEmpty) {
        return models.first;
      }
      return hint;
    }

    Map<String, dynamic> buildResult(
      Map<String, dynamic> acct,
      String model,
      bool fallbackUsed,
      String reason,
    ) => <String, dynamic>{
      'ok': true,
      'router': 'aieb',
      'rustCore': false,
      'selectedAccountId': (acct['id'] ?? acct['accountId'] ?? '').toString(),
      'selectedEmail': (acct['email'] ?? '').toString(),
      'selectedModel': model,
      'fallbackUsed': fallbackUsed,
      'availableAccounts': available.length,
      'skippedAccounts': skipped,
      'reason': reason,
    };

    final pref = preferredModel.trim();
    if (pref.isNotEmpty) {
      for (final acct in available) {
        final active = activeModelOf(acct);
        final models = modelsOf(acct);
        final matchedModel = models.firstWhere(
          (m) => m.toLowerCase() == pref.toLowerCase(),
          orElse: () => active.toLowerCase() == pref.toLowerCase() ? pref : '',
        );
        if (matchedModel.isNotEmpty) {
          return buildResult(acct, matchedModel, false, 'matched_preferred');
        }
      }
      if (!allowFallback) {
        return <String, dynamic>{
          'ok': false,
          'router': 'aieb',
          'rustCore': false,
          'selectedAccountId': '',
          'selectedEmail': '',
          'selectedModel': '',
          'fallbackUsed': false,
          'availableAccounts': available.length,
          'skippedAccounts': skipped,
          'reason': 'preferred_model_unavailable',
        };
      }
      final top = available.first;
      return buildResult(
        top,
        pickDefault(top, pref),
        true,
        'preferred_model_unavailable_fallback',
      );
    }

    final top = available.first;
    return buildResult(
      top,
      pickDefault(top, ''),
      false,
      'highest_priority_available',
    );
  }

  /// Returns the 3-stage incremental Rust migration roadmap via Rust FFI, or pure-Dart fallback.
  Map<String, dynamic> getOnlyChatMigrationRoadmap({
    String systemName = 'only_chat',
    String platform = 'mac',
    int daemonPort = 0,
    bool daemonReachable = false,
  }) {
    final resolvedPort = daemonPort <= 0 ? 0 : daemonPort;
    final fn = _migrationRoadmap;
    if (fn == null) {
      return getOnlyChatMigrationRoadmapFallbackPureDart(
        systemName: systemName,
        platform: platform,
        daemonPort: resolvedPort,
        daemonReachable: daemonReachable,
        hasFfiCore: true,
        hasIpcCore: hasRustIpc,
      );
    }
    final sysPtr = systemName.toNativeUtf8();
    final platPtr = platform.toNativeUtf8();
    Pointer<Utf8>? resultPtr;
    try {
      resultPtr = fn(sysPtr, platPtr, resolvedPort, daemonReachable);
      if (resultPtr == nullptr) {
        return getOnlyChatMigrationRoadmapFallbackPureDart(
          systemName: systemName,
          platform: platform,
          daemonPort: resolvedPort,
          daemonReachable: daemonReachable,
          hasFfiCore: true,
          hasIpcCore: hasRustIpc,
        );
      }
      return jsonDecode(resultPtr.toDartString()) as Map<String, dynamic>;
    } finally {
      malloc.free(sysPtr);
      malloc.free(platPtr);
      if (resultPtr != null && resultPtr != nullptr) {
        _freeString(resultPtr);
      }
    }
  }

  /// Pure-Dart fallback for the 3-stage incremental Rust migration roadmap.
  static Map<String, dynamic> getOnlyChatMigrationRoadmapFallbackPureDart({
    String systemName = 'only_chat',
    String platform = 'mac',
    int daemonPort = 0,
    bool daemonReachable = false,
    bool hasFfiCore = false,
    bool hasIpcCore = false,
  }) {
    final sys = systemName.trim().isEmpty ? 'only_chat' : systemName.trim();
    final isAieb = const {
      'aieb',
      'mac_auto_router',
      'account_router',
    }.contains(sys.toLowerCase());
    final port = daemonPort <= 0 ? (isAieb ? 18880 : 8899) : daemonPort;
    final ipcEndpoint = isAieb
        ? 'http://127.0.0.1:$port/api/v1/account-chain'
        : 'http://127.0.0.1:$port/api/forai-feedback/ingest';
    final plat = platform.trim().isEmpty ? 'mac' : platform.trim();
    final s1Active = hasFfiCore;
    final s2Active = hasFfiCore && daemonReachable;
    final s3Active = hasFfiCore && hasIpcCore;
    final currentStage = (s3Active && s2Active)
        ? 3
        : (s2Active ? 2 : (s1Active ? 1 : 0));
    final nextStage = !s1Active
        ? 1
        : (!s2Active ? 2 : (!s3Active ? 3 : null));
    return <String, dynamic>{
      'system': sys,
      'platform': plat,
      'daemonPort': port,
      'ipcEndpoint': ipcEndpoint,
      'bigBangRewrite': false,
      'rollbackSafe': true,
      'currentStage': currentStage,
      'nextStage': nextStage,
      'stages': isAieb
          ? <Map<String, dynamic>>[
              {
                'stage': 1,
                'phase': 'ffi_parse_compute',
                'title': 'aieb_account_chain_scoring',
                'target': 'rust_cdylib_napi_pyo3',
                'active': s1Active,
              },
              {
                'stage': 2,
                'phase': 'background_daemon',
                'title': 'aieb_router_daemon',
                'target': 'rust_daemon_binary',
                'active': s2Active,
              },
              {
                'stage': 3,
                'phase': 'cross_platform_core',
                'title': 'cross_platform_aieb_core',
                'target': 'shared_rust_ipc_core',
                'active': s3Active,
              },
            ]
          : <Map<String, dynamic>>[
              {
                'stage': 1,
                'phase': 'ffi_parse_compute',
                'title': 'large_json_log_parsing',
                'target': 'rust_cdylib_napi_pyo3',
                'active': s1Active,
              },
              {
                'stage': 2,
                'phase': 'background_daemon',
                'title': 'standalone_background_daemon',
                'target': 'rust_daemon_binary',
                'active': s2Active,
              },
              {
                'stage': 3,
                'phase': 'cross_platform_core',
                'title': 'cross_platform_common_core',
                'target': 'shared_rust_ipc_core',
                'active': s3Active,
              },
            ],
    };
  }
}
