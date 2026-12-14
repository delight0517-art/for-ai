import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../data/for_ai_note_store.dart';
import 'blue_cloud_sync_service.dart';
import 'for_ai_chunk_diff_service.dart';
import 'for_ai_model_settings_service.dart';
import 'for_ai_os_parity_service.dart';
import 'for_ai_rust_core_ffi.dart';

class OnlyChatRuntimeEndpoint {
  final String url;
  final int port;
  final String version;

  const OnlyChatRuntimeEndpoint({
    required this.url,
    required this.port,
    required this.version,
  });
}

class OnlyChatFeedbackStatus {
  final bool reachable;
  final bool enabled;
  final bool hasIngressToken;
  final int pendingCount;
  final int threshold;
  final String? profileId;
  final int? availableSlots;
  final int? maxSlots;
  final List<Map<String, dynamic>> tasks;
  final String? error;

  const OnlyChatFeedbackStatus({
    required this.reachable,
    this.enabled = false,
    this.hasIngressToken = false,
    this.pendingCount = 0,
    this.threshold = 3,
    this.profileId,
    this.availableSlots,
    this.maxSlots,
    this.tasks = const [],
    this.error,
  });
}

class OnlyChatIngestReceipt {
  final bool ok;
  final int added;
  final int coalesced;
  final int pendingCount;
  final bool dispatchStarted;
  final String? dispatchReason;
  final String? runId;
  final String? selectedModel;
  final String? routerTarget;
  final String? costTier;
  final String? routeReason;
  final bool isFallback;
  final bool recovered;
  final bool allUnavailable;
  final bool authenticationRequired;
  final String? accountId;
  final int? selectedRank;

  const OnlyChatIngestReceipt({
    required this.ok,
    required this.added,
    required this.coalesced,
    required this.pendingCount,
    required this.dispatchStarted,
    this.dispatchReason,
    this.runId,
    this.selectedModel,
    this.routerTarget,
    this.costTier,
    this.routeReason,
    this.isFallback = false,
    this.recovered = false,
    this.allUnavailable = false,
    this.authenticationRequired = false,
    this.accountId,
    this.selectedRank,
  });
}

class AccountChainSkippedEntry {
  final String? accountId;
  final int rank;
  final String? model;
  final String reason;
  final String? availability;
  final num? remainingPercent;

  const AccountChainSkippedEntry({
    this.accountId,
    required this.rank,
    this.model,
    required this.reason,
    this.availability,
    this.remainingPercent,
  });

  Map<String, dynamic> toJson() => {
    'accountId': accountId,
    'rank': rank,
    'model': model,
    'reason': reason,
    'availability': availability,
    'remainingPercent': remainingPercent,
  };

  factory AccountChainSkippedEntry.fromJson(Map<String, dynamic> json) {
    return AccountChainSkippedEntry(
      accountId: json['accountId']?.toString(),
      rank: (json['rank'] as num?)?.toInt() ?? 0,
      model: json['model']?.toString(),
      reason: json['reason']?.toString() ?? 'unknown',
      availability: json['availability']?.toString(),
      remainingPercent: json['remainingPercent'] as num?,
    );
  }
}

class AccountChainResolution {
  final bool hasChainData;
  final String? selectedModel;
  final String? provider;
  final String? accountId;
  final int? selectedRank;
  final String? preferredModel;
  final bool isFallback;
  final bool recovered;
  final bool allUnavailable;
  final String reason;
  final int? revision;
  final List<AccountChainSkippedEntry> skippedAccounts;

  const AccountChainResolution({
    required this.hasChainData,
    this.selectedModel,
    this.provider,
    this.accountId,
    this.selectedRank,
    this.preferredModel,
    this.isFallback = false,
    this.recovered = false,
    this.allUnavailable = false,
    required this.reason,
    this.revision,
    this.skippedAccounts = const [],
  });

  bool get hasAuthenticationRequired => skippedAccounts.any(
    (s) =>
        ForAiOnlyChatBridge.isAuthenticationRequiredStatus(s.reason) ||
        ForAiOnlyChatBridge.isAuthenticationRequiredStatus(s.availability),
  );

  Map<String, dynamic> toJson() => {
    'hasChainData': hasChainData,
    'selectedModel': selectedModel,
    'provider': provider,
    'accountId': accountId,
    'selectedRank': selectedRank,
    'preferredModel': preferredModel,
    'isFallback': isFallback,
    'recovered': recovered,
    'allUnavailable': allUnavailable,
    'reason': reason,
    'revision': revision,
    'skippedAccounts': skippedAccounts.map((e) => e.toJson()).toList(),
  };

  factory AccountChainResolution.fromJson(Map<String, dynamic> json) {
    final rawSkipped = json['skippedAccounts'];
    final skipped = rawSkipped is List
        ? rawSkipped
              .whereType<Map>()
              .map(
                (e) => AccountChainSkippedEntry.fromJson(
                  Map<String, dynamic>.from(e),
                ),
              )
              .toList(growable: false)
        : const <AccountChainSkippedEntry>[];
    return AccountChainResolution(
      hasChainData: json['hasChainData'] == true,
      selectedModel: json['selectedModel']?.toString(),
      provider: json['provider']?.toString(),
      accountId: json['accountId']?.toString(),
      selectedRank: (json['selectedRank'] as num?)?.toInt(),
      preferredModel: json['preferredModel']?.toString(),
      isFallback: json['isFallback'] == true,
      recovered: json['recovered'] == true,
      allUnavailable: json['allUnavailable'] == true,
      reason: json['reason']?.toString() ?? 'unknown',
      revision: (json['revision'] as num?)?.toInt(),
      skippedAccounts: skipped,
    );
  }
}

/// Cross-platform (Windows & macOS) bridge from For AI into OnlyChat's
/// token-authenticated loopback `/api/forai-feedback/ingest` endpoint.
class ForAiOnlyChatBridge {
  static const String _tokenStorageKey = 'for_ai_onlychat_ingress_token';
  static const String defaultAiebRouterEndpoint = 'http://127.0.0.1:18880';
  static const FlutterSecureStorage _storage = FlutterSecureStorage();

  final http.Client _client;
  final String? _overrideEndpoint;
  final String? _overrideRouterEndpoint;
  final Map<String, AccountChainResolution> _lastAccountChainResolutions = {};

  ForAiOnlyChatBridge({
    http.Client? client,
    String? overrideEndpoint,
    String? overrideRouterEndpoint,
  }) : _client = client ?? http.Client(),
       _overrideEndpoint = overrideEndpoint,
       _overrideRouterEndpoint = overrideRouterEndpoint;

  AccountChainResolution? lastAccountChainResolution({
    String scopeKey = 'default',
  }) => _lastAccountChainResolutions[scopeKey];

  static bool isLoopbackUrl(String rawUrl) {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || uri.scheme != 'http') return false;
    return (uri.host == '127.0.0.1' || uri.host == 'localhost') &&
        uri.port > 0 &&
        uri.userInfo.isEmpty;
  }

  static String currentPlatformName() {
    if (Platform.isWindows) return 'windows';
    if (Platform.isMacOS) return 'mac';
    if (Platform.isIOS) return 'ios';
    if (Platform.isAndroid) return 'android';
    return Platform.operatingSystem;
  }

  /// Infers target project `appId` from explicit `[project:...]` tags or title/body keywords
  /// so OnlyChat dispatches each note against its owning project workspace rather than always `for_ai`.
  static String inferAppId(String title, String body) {
    final combined = '$title\n$body'.toLowerCase();
    final explicit = RegExp(r'\[project:([a-z0-9_-]+)\]').firstMatch(combined);
    if (explicit != null) {
      final slug = explicit.group(1)!;
      if (slug == 'idea' || slug == 'forai') return 'for_ai';
      return slug;
    }
    if (combined.contains('3f 브라우저') ||
        combined.contains('3f browser') ||
        combined.contains('threef_browser') ||
        RegExp(r'(?:^|[\s\[/:-])3f(?:$|[\s\]/:-])').hasMatch(combined)) {
      return 'threef_browser';
    }
    if (combined.contains('focus fence') ||
        combined.contains('focusfence') ||
        combined.contains('focus_fence') ||
        RegExp(r'(?:^|[\s\[/:-])ff(?:$|[\s\]/:-])').hasMatch(combined)) {
      return 'focus_fence';
    }
    if (combined.contains('포모도로') ||
        combined.contains('pomodoro') ||
        combined.contains('pomdoro') ||
        combined.contains('vintage pomodro')) {
      return 'pomodoro';
    }
    if (combined.contains('속기') ||
        combined.contains('plover') ||
        combined.contains('steno') ||
        combined.contains('plover_steno')) {
      return 'plover_steno';
    }
    if (combined.contains('aieb') ||
        combined.contains('educational book') ||
        combined.contains('디지털북')) {
      return 'aieb';
    }
    if (combined.contains('secom') || combined.contains('세콤')) {
      return 'secom';
    }
    if (combined.contains('detox') || combined.contains('디톡스')) {
      return 'detox';
    }
    if (combined.contains('errand_radar') ||
        combined.contains('errand radar') ||
        combined.contains('챙겨줘')) {
      return 'errand_radar';
    }
    if (combined.contains('ai auto router') ||
        combined.contains('only chat') ||
        combined.contains('onlychat') ||
        combined.contains('only_chat')) {
      return 'only_chat';
    }
    return 'for_ai';
  }

  /// Canonical low-cost routing profile for `plover_steno` tutor Q&A across
  /// `only_chat` (port 8899) and `aieb` (AI Account Router).
  static const Map<String, dynamic> ploverTutorRoutingProfile = {
    'schemaVersion': 1,
    'profileId': 'plover_steno_tutor_low_cost',
    'appId': 'plover_steno',
    'onlyChatPort': 8899,
    'onlyChatEndpoint': 'http://127.0.0.1:8899',
    'routerTarget': 'aieb',
    'costTier': 'low_cost',
    'taskScope': 'steno_tutor_qa',
    'preferredModels': [
      'qwen2.5:3b',
      'gemini-4-hydrogen-low',
      'gemini-4-neon-low',
      'gemini-4-carbon-low',
      'gpt-5.6-luna',
    ],
    'excludedExpensiveModels': [
      'claude-opus-5-5-high',
      'claude-opus-5-5-medium',
      'gemini-4-hydrogen-xhigh',
      'gemini-4-neon-xhigh',
    ],
    'budgetPolicy': {
      'maxTokens': 1024,
      'temperature': 0.2,
      'preferLocalWhenHealthy': true,
      'autoFallbackOnQuotaLimit': true,
      'escalateOnlyOnExplicitRequest': true,
    },
  };

  /// Returns the default routing profile for [appId], or `null` when default
  /// router behavior applies.
  static Map<String, dynamic>? defaultRoutingProfileForApp(String appId) {
    if (appId.trim().toLowerCase() == 'plover_steno') {
      return Map<String, dynamic>.from(ploverTutorRoutingProfile);
    }
    return null;
  }

  /// Selects the best available low-cost model from OnlyChat + `aieb`
  /// `/api/status` payload, excluding expensive models and falling back to
  /// `preferredModels.first` when offline or throttled.
  static Map<String, dynamic> selectLowCostTutorModel(
    Map<String, dynamic>? statusPayload, {
    Map<String, dynamic>? profile,
  }) {
    final prof = profile ?? ploverTutorRoutingProfile;
    final preferred = (prof['preferredModels'] as List? ?? const [])
        .map((e) => e.toString())
        .where((e) => e.isNotEmpty)
        .toList();
    final excluded = (prof['excludedExpensiveModels'] as List? ?? const [])
        .map((e) => e.toString())
        .toSet();
    final defaultModel = preferred.isNotEmpty ? preferred.first : 'qwen2.5:3b';

    if (statusPayload == null) {
      return {
        'selectedModel': defaultModel,
        'provider': defaultModel == 'qwen2.5:3b'
            ? 'local-openai-compatible'
            : 'account-router',
        'accountId': defaultModel == 'qwen2.5:3b' ? 'ollama-local' : null,
        'tierId': null,
        'reason': 'offline_default_low_cost_profile',
        'fallbackChain': preferred,
      };
    }

    final candidates = <String, Map<String, dynamic>>{};
    final router = statusPayload['accountRouter'];
    if (router is Map) {
      final thresholdPercent = _toDoubleOrNull(router['thresholdPercent']);
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final accounts = router['accounts'];
      if (accounts is List) {
        for (final rawAcc in accounts) {
          if (rawAcc is! Map) continue;
          final eval = _evaluateAccountAvailability(
            rawAcc,
            thresholdPercent: thresholdPercent,
            nowMs: nowMs,
          );
          if (!eval.eligible) continue;

          for (final modelId in _extractAccountModelIds(rawAcc)) {
            if (modelId.isEmpty ||
                excluded.contains(modelId) ||
                candidates.containsKey(modelId)) {
              continue;
            }
            candidates[modelId] = {
              'selectedModel': modelId,
              'provider': rawAcc['provider']?.toString() ?? 'account-router',
              'accountId': rawAcc['id'],
              'tierId': null,
              'availability': eval.availability,
            };
          }
        }
      }
    }

    final tiers = statusPayload['tiers'];
    if (tiers is List) {
      for (final rawTier in tiers) {
        if (rawTier is! Map || rawTier['enabled'] != true) continue;
        final health = rawTier['health'];
        if (health is Map && health['isThrottled'] == true) continue;
        final ready = rawTier['providerReady'];
        if (ready is Map && ready['available'] == false) continue;
        final modelId = rawTier['model']?.toString() ?? '';
        if (modelId.isEmpty ||
            excluded.contains(modelId) ||
            candidates.containsKey(modelId)) {
          continue;
        }
        candidates[modelId] = {
          'selectedModel': modelId,
          'provider': rawTier['provider']?.toString() ?? 'account-router',
          'accountId': rawTier['account'],
          'tierId': rawTier['id'],
          'availability': 'available',
        };
      }
    }

    for (final modelId in preferred) {
      final candidate = candidates[modelId];
      if (candidate != null) {
        return {
          ...candidate,
          'reason': 'matched_preferred_low_cost_model',
          'fallbackChain': preferred,
        };
      }
    }

    final routerModels = statusPayload['routerModels'];
    if (routerModels is List) {
      for (final rawId in routerModels) {
        final modelId = rawId.toString();
        final candidate = candidates[modelId];
        if (candidate != null && !excluded.contains(modelId)) {
          return {
            ...candidate,
            'reason': 'fallback_available_non_excluded_model',
            'fallbackChain': preferred,
          };
        }
      }
    }

    return {
      'selectedModel': defaultModel,
      'provider': 'account-router',
      'accountId': null,
      'tierId': null,
      'reason': 'all_candidates_unavailable_using_profile_default',
      'fallbackChain': preferred,
    };
  }

  static double? _toDoubleOrNull(Object? value) {
    if (value is num) return value.toDouble();
    return null;
  }

  static List<String> _extractAccountModelIds(Map<dynamic, dynamic> rawAcc) {
    final ids = <String>[];
    final primary = rawAcc['model']?.toString().trim();
    if (primary != null && primary.isNotEmpty) {
      ids.add(primary);
    }
    if (rawAcc['autoModAllowedModels'] is List) {
      for (final m in rawAcc['autoModAllowedModels'] as List) {
        final id = m?.toString().trim() ?? '';
        if (id.isNotEmpty && !ids.contains(id)) ids.add(id);
      }
    }
    if (rawAcc['models'] is List) {
      for (final m in rawAcc['models'] as List) {
        final id = m is Map ? m['id']?.toString().trim() : m?.toString().trim();
        if (id != null && id.isNotEmpty && !ids.contains(id)) {
          ids.add(id);
        }
      }
    }
    return ids;
  }

  static const Set<String> _authRequiredStatuses = <String>{
    'authentication_required',
    'auth_required',
    'reauth_required',
    'unauthenticated',
    'unauthorized',
    'login_required',
    'token_expired',
    'session_expired',
    'invalid_credentials',
    'expired_token',
  };

  static const Set<String> _quotaExhaustedStatuses = <String>{
    'quota_limited',
    'throttled',
    'rate_limited',
    'quota_exhausted',
    'exhausted',
    'limit_exceeded',
  };

  /// Returns `true` when [status] indicates an authentication or token failure.
  static bool isAuthenticationRequiredStatus(String? status) {
    final norm = (status ?? '').trim().toLowerCase();
    return _authRequiredStatuses.contains(norm);
  }

  /// Returns `true` when [rawAcc] requires re-authentication before dispatch.
  static bool isAuthenticationRequiredAccount(Map<dynamic, dynamic> rawAcc) {
    if (isAuthenticationRequiredStatus(rawAcc['availability']?.toString())) {
      return true;
    }
    if (rawAcc['authRequired'] == true ||
        rawAcc['requiresAuth'] == true ||
        rawAcc['authenticated'] == false) {
      return true;
    }
    final authState = (rawAcc['authState']?.toString() ?? '')
        .trim()
        .toLowerCase();
    if (authState == 'required' ||
        authState == 'expired' ||
        authState == 'unauthenticated' ||
        authState == 'invalid' ||
        isAuthenticationRequiredStatus(authState)) {
      return true;
    }
    return isAuthenticationRequiredStatus(rawAcc['failureReason']?.toString());
  }

  /// Returns `true` when [status] indicates quota exhaustion or rate limiting.
  static bool isQuotaExhaustedStatus(String? status) {
    final norm = (status ?? '').trim().toLowerCase();
    return _quotaExhaustedStatuses.contains(norm);
  }

  static ({
    bool eligible,
    String reason,
    String availability,
    num? remainingPercent,
  })
  _evaluateAccountAvailability(
    Map<dynamic, dynamic> rawAcc, {
    double? thresholdPercent,
    required int nowMs,
  }) {
    final avail = (rawAcc['availability']?.toString() ?? 'available')
        .trim()
        .toLowerCase();
    final rawQuota = rawAcc['remainingPercent'] ?? rawAcc['quotaPercent'];
    final num? quota = rawQuota is num ? rawQuota : null;

    if (rawAcc['enabled'] == false) {
      return (
        eligible: false,
        reason: 'disabled',
        availability: avail,
        remainingPercent: quota,
      );
    }
    if (isAuthenticationRequiredAccount(rawAcc)) {
      return (
        eligible: false,
        reason: 'authentication_required',
        availability: isAuthenticationRequiredStatus(avail)
            ? avail
            : 'authentication_required',
        remainingPercent: quota,
      );
    }
    if (rawAcc['quotaThrottled'] == true || isQuotaExhaustedStatus(avail)) {
      return (
        eligible: false,
        reason: 'quota_limited',
        availability: avail,
        remainingPercent: quota,
      );
    }
    if (avail != 'available' &&
        avail != 'healthy' &&
        avail != 'ready' &&
        avail != 'ok') {
      final failureReason = rawAcc['failureReason']?.toString().trim();
      return (
        eligible: false,
        reason: (failureReason != null && failureReason.isNotEmpty)
            ? failureReason
            : (avail.isNotEmpty ? avail : 'unavailable'),
        availability: avail,
        remainingPercent: quota,
      );
    }
    final failureReason = rawAcc['failureReason']?.toString().trim();
    if (failureReason != null && failureReason.isNotEmpty) {
      return (
        eligible: false,
        reason: failureReason,
        availability: avail,
        remainingPercent: quota,
      );
    }
    // Null quota is treated as valid when availability is healthy.
    if (quota != null) {
      if (quota <= 0) {
        return (
          eligible: false,
          reason: 'quota_limited',
          availability: avail,
          remainingPercent: quota,
        );
      }
      if (thresholdPercent != null && quota < thresholdPercent) {
        return (
          eligible: false,
          reason: 'quota_below_threshold',
          availability: avail,
          remainingPercent: quota,
        );
      }
    }
    final localAi = rawAcc['localAi'];
    if (localAi is Map && localAi['cooldownUntil'] != null) {
      final cooldown = localAi['cooldownUntil'];
      if (cooldown is! num || cooldown > nowMs) {
        return (
          eligible: false,
          reason: 'local_ai_cooldown',
          availability: avail,
          remainingPercent: quota,
        );
      }
    }
    return (
      eligible: true,
      reason: 'available',
      availability: avail,
      remainingPercent: quota,
    );
  }

  static bool _accountEntryMatchesModel(
    Map<dynamic, dynamic> rawAcc,
    String requestedModel,
  ) {
    final normalized = requestedModel.trim().toLowerCase();
    if (normalized.isEmpty) return false;
    final modelIds = _extractAccountModelIds(rawAcc);
    for (final id in modelIds) {
      final lower = id.toLowerCase();
      if (lower == normalized || lower.startsWith('$normalized-')) {
        return true;
      }
    }
    return false;
  }

  static String? _pickModelFromAccount(
    Map<dynamic, dynamic> rawAcc, {
    String? preferredModel,
  }) {
    final modelIds = _extractAccountModelIds(rawAcc);
    if (modelIds.isEmpty) return null;
    if (preferredModel != null && preferredModel.trim().isNotEmpty) {
      final normalized = preferredModel.trim().toLowerCase();
      for (final id in modelIds) {
        if (id.toLowerCase() == normalized) return id;
      }
      for (final id in modelIds) {
        if (id.toLowerCase().startsWith('$normalized-')) return id;
      }
    }
    // Preserve existing Antigravity Hydrogen -> Sonnet preference when in
    // automatic router mode or falling back across accounts.
    for (final family in kAntigravityPreferredModelFamilies) {
      final mediumId = '$family-medium';
      for (final id in modelIds) {
        if (id.toLowerCase() == mediumId) return id;
      }
      for (final id in modelIds) {
        final lower = id.toLowerCase();
        if (lower == family || lower.startsWith('$family-')) return id;
      }
    }
    for (final keyword in const <String>['hydrogen', 'sonnet']) {
      for (final id in modelIds) {
        if (id.toLowerCase().contains(keyword)) return id;
      }
    }
    return modelIds.first;
  }

  /// Resolves the active model from `GET /api/v1/account-chain` (or
  /// `accountRouter`) with automatic fallback to lower-ranked available models
  /// on `authentication_required`, `quota_limited`, or provider failure, while
  /// treating `quota: null` as eligible when `availability` is healthy and
  /// automatically recovering when higher-ranked accounts become available again.
  static AccountChainResolution resolveAccountChainModel(
    Map<String, dynamic>? chainPayload, {
    String? preferredModel,
    AccountChainResolution? previousResolution,
    List<String>? accountPriorityOrder,
    Set<String> excludedAccountIds = const <String>{},
    String excludedReason = 'quota_limited',
    bool allowFallback = true,
    bool autoRecover = true,
    DateTime? now,
  }) {
    final rawPreferred = preferredModel?.trim();
    final normalizedPreferred =
        (rawPreferred == null ||
            rawPreferred.isEmpty ||
            rawPreferred == kForAiAutomaticRouterModel)
        ? null
        : rawPreferred;

    if (chainPayload == null) {
      return AccountChainResolution(
        hasChainData: false,
        selectedModel: normalizedPreferred,
        preferredModel: normalizedPreferred,
        reason: 'no_account_chain_data',
      );
    }

    Map<String, dynamic>? root;
    if (chainPayload['accounts'] is List) {
      root = chainPayload;
    } else if (chainPayload['accountRouter'] is Map &&
        (chainPayload['accountRouter'] as Map)['accounts'] is List) {
      root = Map<String, dynamic>.from(chainPayload['accountRouter'] as Map);
    } else if (chainPayload['chain'] is List) {
      root = <String, dynamic>{
        ...chainPayload,
        'accounts': chainPayload['chain'],
      };
    }

    if (root == null) {
      return AccountChainResolution(
        hasChainData: false,
        selectedModel: normalizedPreferred,
        preferredModel: normalizedPreferred,
        reason: 'no_account_chain_accounts',
      );
    }

    final rawAccounts = (root['accounts'] as List).whereType<Map>().toList();
    if (rawAccounts.isEmpty) {
      return AccountChainResolution(
        hasChainData: false,
        selectedModel: normalizedPreferred,
        preferredModel: normalizedPreferred,
        revision: (root['revision'] as num?)?.toInt(),
        reason: 'empty_account_chain',
      );
    }

    final thresholdPercent = _toDoubleOrNull(
      root['thresholdPercent'] ?? root['threshold'],
    );
    final revision = (root['revision'] as num?)?.toInt();
    final nowMs = (now ?? DateTime.now()).millisecondsSinceEpoch;

    final priorityIndexById = <String, int>{};
    if (accountPriorityOrder != null) {
      for (final rawId in accountPriorityOrder) {
        final id = rawId.trim();
        if (id.isNotEmpty && !priorityIndexById.containsKey(id)) {
          priorityIndexById[id] = priorityIndexById.length;
        }
      }
    }

    final indexed = rawAccounts.asMap().entries.toList()
      ..sort((a, b) {
        if (priorityIndexById.isNotEmpty) {
          final idA = a.value['id']?.toString().trim() ?? '';
          final idB = b.value['id']?.toString().trim() ?? '';
          final prioA = priorityIndexById[idA];
          final prioB = priorityIndexById[idB];
          if (prioA != null && prioB != null) {
            if (prioA != prioB) return prioA.compareTo(prioB);
          } else if (prioA != null) {
            return -1;
          } else if (prioB != null) {
            return 1;
          }
        }
        final rankA =
            (a.value['rank'] as num?)?.toInt() ??
            (a.value['priority'] as num?)?.toInt() ??
            (a.key + 1);
        final rankB =
            (b.value['rank'] as num?)?.toInt() ??
            (b.value['priority'] as num?)?.toInt() ??
            (b.key + 1);
        if (rankA != rankB) return rankA.compareTo(rankB);
        return a.key.compareTo(b.key);
      });

    final evaluated = indexed.map((entry) {
      final rawAcc = entry.value;
      final id = rawAcc['id']?.toString().trim() ?? '';
      final overridePrio = priorityIndexById[id];
      final rank = overridePrio != null
          ? (overridePrio + 1)
          : ((rawAcc['rank'] as num?)?.toInt() ??
                (rawAcc['priority'] as num?)?.toInt() ??
                (entry.key + 1));
      final eval = (id.isNotEmpty && excludedAccountIds.contains(id))
          ? (
              eligible: false,
              reason: excludedReason,
              availability: excludedReason,
              remainingPercent:
                  (rawAcc['remainingPercent'] ?? rawAcc['quotaPercent'])
                      as num?,
            )
          : _evaluateAccountAvailability(
              rawAcc,
              thresholdPercent: thresholdPercent,
              nowMs: nowMs,
            );
      return (rawAcc: rawAcc, rank: rank, eval: eval);
    }).toList();

    AccountChainResolution? tryStickyFallback() {
      if (autoRecover ||
          previousResolution == null ||
          !previousResolution.isFallback ||
          previousResolution.preferredModel?.toLowerCase() !=
              normalizedPreferred?.toLowerCase()) {
        return null;
      }
      final prevAccountId = previousResolution.accountId?.trim() ?? '';
      final prevModel = previousResolution.selectedModel?.trim() ?? '';
      for (final item in evaluated) {
        if (!item.eval.eligible) continue;
        final id = item.rawAcc['id']?.toString().trim() ?? '';
        final matched = prevAccountId.isNotEmpty
            ? id == prevAccountId
            : (prevModel.isNotEmpty &&
                  _accountEntryMatchesModel(item.rawAcc, prevModel));
        if (!matched) continue;
        final modelId = prevModel.isNotEmpty
            ? (_pickModelFromAccount(item.rawAcc, preferredModel: prevModel) ??
                  _pickModelFromAccount(item.rawAcc))
            : _pickModelFromAccount(item.rawAcc);
        if (modelId == null || modelId.isEmpty) continue;
        return AccountChainResolution(
          hasChainData: true,
          selectedModel: modelId,
          provider: item.rawAcc['provider']?.toString() ?? 'account-router',
          accountId: item.rawAcc['id']?.toString(),
          selectedRank: item.rank,
          preferredModel: normalizedPreferred,
          isFallback: true,
          recovered: false,
          reason: 'fallback_sticky_auto_recover_disabled',
          revision: revision,
          skippedAccounts: previousResolution.skippedAccounts,
        );
      }
      return null;
    }

    if (normalizedPreferred != null) {
      final sticky = tryStickyFallback();
      if (sticky != null) return sticky;
      final skippedForPreferred = <AccountChainSkippedEntry>[];
      for (final item in evaluated) {
        if (!_accountEntryMatchesModel(item.rawAcc, normalizedPreferred)) {
          continue;
        }
        if (item.eval.eligible) {
          final modelId = _pickModelFromAccount(
            item.rawAcc,
            preferredModel: normalizedPreferred,
          );
          final isAccountFallback = skippedForPreferred.isNotEmpty;
          final recovered =
              !isAccountFallback &&
              previousResolution != null &&
              (previousResolution.isFallback ||
                  previousResolution.skippedAccounts.isNotEmpty) &&
              previousResolution.preferredModel?.toLowerCase() ==
                  normalizedPreferred.toLowerCase();
          return AccountChainResolution(
            hasChainData: true,
            selectedModel: modelId,
            provider: item.rawAcc['provider']?.toString() ?? 'account-router',
            accountId: item.rawAcc['id']?.toString(),
            selectedRank: item.rank,
            preferredModel: normalizedPreferred,
            isFallback: isAccountFallback,
            recovered: recovered,
            reason: recovered
                ? 'recovered_to_preferred_model'
                : (isAccountFallback
                      ? 'fallback_after_${skippedForPreferred.first.reason}'
                      : 'preferred_model_available'),
            revision: revision,
            skippedAccounts: skippedForPreferred,
          );
        }
        skippedForPreferred.add(
          AccountChainSkippedEntry(
            accountId: item.rawAcc['id']?.toString(),
            rank: item.rank,
            model: _pickModelFromAccount(
              item.rawAcc,
              preferredModel: normalizedPreferred,
            ),
            reason: item.eval.reason,
            availability: item.eval.availability,
            remainingPercent: item.eval.remainingPercent,
          ),
        );
      }

      if (!allowFallback) {
        final primaryReason = skippedForPreferred.isNotEmpty
            ? skippedForPreferred.first.reason
            : 'preferred_model_unavailable';
        return AccountChainResolution(
          hasChainData: true,
          selectedModel: normalizedPreferred,
          preferredModel: normalizedPreferred,
          isFallback: false,
          recovered: false,
          allUnavailable: true,
          reason: 'fallback_disabled_$primaryReason',
          revision: revision,
          skippedAccounts: skippedForPreferred,
        );
      }

      // Preferred model unavailable or absent: fall back to highest-ranked available entry.
      final skippedAll = <AccountChainSkippedEntry>[...skippedForPreferred];
      for (final item in evaluated) {
        if (item.eval.eligible) {
          final modelId = _pickModelFromAccount(item.rawAcc);
          if (modelId == null || modelId.isEmpty) continue;
          final primaryReason = skippedForPreferred.isNotEmpty
              ? skippedForPreferred.first.reason
              : (skippedAll.isNotEmpty
                    ? skippedAll.first.reason
                    : 'preferred_model_unavailable');
          return AccountChainResolution(
            hasChainData: true,
            selectedModel: modelId,
            provider: item.rawAcc['provider']?.toString() ?? 'account-router',
            accountId: item.rawAcc['id']?.toString(),
            selectedRank: item.rank,
            preferredModel: normalizedPreferred,
            isFallback: true,
            recovered: false,
            reason: 'fallback_after_$primaryReason',
            revision: revision,
            skippedAccounts: skippedAll,
          );
        }
        final alreadyRecorded = skippedAll.any(
          (s) =>
              s.rank == item.rank && s.accountId == item.rawAcc['id']?.toString(),
        );
        if (!alreadyRecorded) {
          skippedAll.add(
            AccountChainSkippedEntry(
              accountId: item.rawAcc['id']?.toString(),
              rank: item.rank,
              model: _pickModelFromAccount(item.rawAcc),
              reason: item.eval.reason,
              availability: item.eval.availability,
              remainingPercent: item.eval.remainingPercent,
            ),
          );
        }
      }

      return AccountChainResolution(
        hasChainData: true,
        selectedModel: normalizedPreferred,
        preferredModel: normalizedPreferred,
        isFallback: false,
        recovered: false,
        allUnavailable: true,
        reason: 'all_chain_accounts_unavailable',
        revision: revision,
        skippedAccounts: skippedAll,
      );
    }

    // Automatic rank-order mode: pick the highest-ranked available entry.
    final sticky = tryStickyFallback();
    if (sticky != null) return sticky;
    final skipped = <AccountChainSkippedEntry>[];
    for (final item in evaluated) {
      final modelId = _pickModelFromAccount(item.rawAcc);
      if (item.eval.eligible && modelId != null && modelId.isNotEmpty) {
        final isFallback = skipped.isNotEmpty;
        final recovered =
            !isFallback &&
            previousResolution != null &&
            previousResolution.isFallback;
        final reason = recovered
            ? 'recovered_to_primary_rank'
            : (isFallback
                  ? 'fallback_after_${skipped.first.reason}'
                  : 'primary_rank_available');
        return AccountChainResolution(
          hasChainData: true,
          selectedModel: modelId,
          provider: item.rawAcc['provider']?.toString() ?? 'account-router',
          accountId: item.rawAcc['id']?.toString(),
          selectedRank: item.rank,
          preferredModel: null,
          isFallback: isFallback,
          recovered: recovered,
          reason: reason,
          revision: revision,
          skippedAccounts: skipped,
        );
      }
      final skipReason = item.eval.eligible ? 'missing_model' : item.eval.reason;
      skipped.add(
        AccountChainSkippedEntry(
          accountId: item.rawAcc['id']?.toString(),
          rank: item.rank,
          model: modelId,
          reason: skipReason,
          availability: item.eval.availability,
          remainingPercent: item.eval.remainingPercent,
        ),
      );
      if (!allowFallback) {
        return AccountChainResolution(
          hasChainData: true,
          selectedModel: modelId,
          preferredModel: null,
          isFallback: false,
          recovered: false,
          allUnavailable: true,
          reason: 'fallback_disabled_$skipReason',
          revision: revision,
          skippedAccounts: skipped,
        );
      }
    }

    return AccountChainResolution(
      hasChainData: true,
      selectedModel: evaluated.isNotEmpty
          ? _pickModelFromAccount(evaluated.first.rawAcc)
          : null,
      preferredModel: null,
      isFallback: false,
      recovered: false,
      allUnavailable: true,
      reason: 'all_chain_accounts_unavailable',
      revision: revision,
      skippedAccounts: skipped,
    );
  }

  static bool _isValidAccountChainPayload(Object? decoded) {
    if (decoded is! Map<String, dynamic>) return false;
    if (decoded['accounts'] is List) return true;
    if (decoded['chain'] is List) return true;
    final router = decoded['accountRouter'];
    return router is Map && router['accounts'] is List;
  }

  /// Fetches `GET /api/v1/account-chain` from `aieb` Router (or OnlyChat
  /// `/api/status` `accountRouter` fallback) over loopback HTTP or a
  /// user-configured mobile/remote `aieb` endpoint.
  Future<Map<String, dynamic>?> fetchAccountChainPayload({
    OnlyChatRuntimeEndpoint? onlyChatEndpoint,
    String? routerEndpoint,
    String? token,
    Map<String, String>? environment,
  }) async {
    final env = environment ?? Platform.environment;
    final candidates = <String>[];
    final explicitConfigured = ForAiModelSettings.normalizeAiebRouterEndpoint(
      routerEndpoint,
    );
    if (explicitConfigured != null) {
      candidates.add(explicitConfigured);
    }
    if (_overrideRouterEndpoint != null &&
        _overrideRouterEndpoint.trim().isNotEmpty &&
        isLoopbackUrl(_overrideRouterEndpoint) &&
        !candidates.contains(_overrideRouterEndpoint.trim())) {
      candidates.add(_overrideRouterEndpoint.trim());
    }
    final envRouter = env['FOR_AI_AIEB_API']?.trim();
    if (envRouter != null &&
        envRouter.isNotEmpty &&
        isLoopbackUrl(envRouter) &&
        !candidates.contains(envRouter)) {
      candidates.add(envRouter);
    }
    if (explicitConfigured == null && _overrideRouterEndpoint == null) {
      try {
        final prefs = await SharedPreferences.getInstance();
        final rawAccountId = prefs
            .getString('bluecloud_cloud_user_id')
            ?.trim();
        final accountId = (rawAccountId != null && rawAccountId.isNotEmpty)
            ? rawAccountId
            : null;
        final savedSettings = await ForAiModelSettingsService.load(
          accountId: accountId,
          prefs: prefs,
        );
        final savedEndpoint = ForAiModelSettings.normalizeAiebRouterEndpoint(
          savedSettings.aiebRouterEndpoint,
        );
        if (savedEndpoint != null && !candidates.contains(savedEndpoint)) {
          candidates.add(savedEndpoint);
        }
      } catch (_) {}
    }
    if (onlyChatEndpoint != null &&
        !candidates.contains(onlyChatEndpoint.url)) {
      candidates.add(onlyChatEndpoint.url);
    }
    if (_overrideRouterEndpoint == null &&
        !candidates.contains(defaultAiebRouterEndpoint)) {
      candidates.add(defaultAiebRouterEndpoint);
    }

    final headers = <String, String>{};
    if (token != null && token.trim().isNotEmpty) {
      headers['Authorization'] = 'Bearer ${token.trim()}';
    }

    for (final baseUrl in candidates) {
      try {
        final cleanBase = baseUrl.endsWith('/')
            ? baseUrl.substring(0, baseUrl.length - 1)
            : baseUrl;
        final res = await _client
            .get(
              Uri.parse('$cleanBase/api/v1/account-chain'),
              headers: headers,
            )
            .timeout(const Duration(seconds: 2));
        if (res.statusCode >= 200 && res.statusCode < 300) {
          final decoded = jsonDecode(res.body);
          if (_isValidAccountChainPayload(decoded)) {
            return decoded as Map<String, dynamic>;
          }
        }
      } catch (_) {}
    }

    if (onlyChatEndpoint != null) {
      final statusPayload = await _fetchStatusPayload(
        onlyChatEndpoint,
        token: token,
      );
      if (statusPayload != null &&
          statusPayload['accountRouter'] is Map &&
          (statusPayload['accountRouter'] as Map)['accounts'] is List) {
        return Map<String, dynamic>.from(
          statusPayload['accountRouter'] as Map,
        );
      }
    }
    return null;
  }

  static const String _resolutionPrefsPrefix = 'for_ai_aieb_last_resolution_';

  Future<AccountChainResolution?> _loadPersistedResolution(
    String scopeKey,
  ) async {
    final mem = _lastAccountChainResolutions[scopeKey];
    if (mem != null) return mem;
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString('$_resolutionPrefsPrefix$scopeKey');
      if (raw == null || raw.trim().isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) {
        final parsed = AccountChainResolution.fromJson(decoded);
        if (parsed.hasChainData) {
          _lastAccountChainResolutions[scopeKey] = parsed;
          return parsed;
        }
      }
    } catch (_) {}
    return null;
  }

  Future<void> _saveResolution(
    String scopeKey,
    AccountChainResolution resolution,
  ) async {
    _lastAccountChainResolutions[scopeKey] = resolution;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(
        '$_resolutionPrefsPrefix$scopeKey',
        jsonEncode(resolution.toJson()),
      );
    } catch (_) {}
  }

  /// Converts a Blue Cloud [ForAiRouterPrioritySnapshot] into an `account-chain`
  /// payload when the local `aieb` router is unreachable from mobile/iOS.
  static Map<String, dynamic>? accountChainPayloadFromPrioritySnapshot(
    ForAiRouterPrioritySnapshot? snapshot,
  ) {
    if (snapshot == null || snapshot.accounts.isEmpty) return null;
    return <String, dynamic>{
      if (snapshot.chainRevision != null || snapshot.revision > 0)
        'revision': snapshot.chainRevision ?? snapshot.revision,
      if (snapshot.thresholdPercent != null)
        'thresholdPercent': snapshot.thresholdPercent,
      'accounts': snapshot.accounts
          .map((account) => account.toJson())
          .toList(growable: false),
    };
  }

  /// Resolves the active `aieb` account-chain route for [scopeKey], tracking
  /// fallback and automatic recovery across calls.
  Future<AccountChainResolution> resolveAccountChainRoute({
    String? preferredModel,
    String scopeKey = 'default',
    OnlyChatRuntimeEndpoint? onlyChatEndpoint,
    String? routerEndpoint,
    String? token,
    List<String>? accountPriorityOrder,
    bool allowFallback = true,
    bool autoRecover = true,
    Map<String, String>? environment,
    DateTime? now,
    Map<String, dynamic>? fallbackChainPayload,
    bool skipNetworkFetch = false,
  }) async {
    final chainPayload = skipNetworkFetch
        ? fallbackChainPayload
        : (await fetchAccountChainPayload(
                onlyChatEndpoint: onlyChatEndpoint,
                routerEndpoint: routerEndpoint,
                token: token,
                environment: environment,
              ) ??
              fallbackChainPayload);
    final previous = await _loadPersistedResolution(scopeKey);
    final resolution = resolveAccountChainModel(
      chainPayload,
      preferredModel: preferredModel,
      previousResolution: previous,
      accountPriorityOrder: accountPriorityOrder,
      allowFallback: allowFallback,
      autoRecover: autoRecover,
      now: now,
    );
    if (resolution.hasChainData) {
      await _saveResolution(scopeKey, resolution);
    }
    return resolution;
  }

  Future<Map<String, dynamic>?> _fetchStatusPayload(
    OnlyChatRuntimeEndpoint endpoint, {
    String? token,
  }) async {
    try {
      final headers = <String, String>{};
      if (token != null && token.trim().isNotEmpty) {
        headers['Authorization'] = 'Bearer ${token.trim()}';
      }
      final res = await _client
          .get(Uri.parse('${endpoint.url}/api/status'), headers: headers)
          .timeout(const Duration(seconds: 2));
      if (res.statusCode < 200 || res.statusCode >= 300) return null;
      final decoded = jsonDecode(res.body);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  /// Resolves the active `plover_steno` OnlyChat(8899) + `aieb` low-cost tutor
  /// routing state so UI and callers can inspect which model is auto-selected.
  Future<Map<String, dynamic>> resolvePloverTutorRoute({
    Map<String, String>? environment,
    bool? isMacOverride,
  }) async {
    final endpoint = await discoverEndpoint(
      environment: environment,
      isMacOverride: isMacOverride,
    );
    Map<String, dynamic>? statusPayload;
    if (endpoint != null) {
      final token = await readIngressToken();
      statusPayload = await _fetchStatusPayload(endpoint, token: token);
    }
    final selected = selectLowCostTutorModel(
      statusPayload,
      profile: ploverTutorRoutingProfile,
    );
    return {
      'connected': endpoint != null,
      'endpointUrl':
          endpoint?.url ?? ploverTutorRoutingProfile['onlyChatEndpoint'],
      'profileId': ploverTutorRoutingProfile['profileId'],
      'routerTarget': ploverTutorRoutingProfile['routerTarget'],
      'costTier': ploverTutorRoutingProfile['costTier'],
      ...selected,
    };
  }

  /// Discovers OnlyChat's local loopback HTTP endpoint from OS runtime metadata,
  /// `FOR_AI_ONLY_CHAT_API`, or macOS loopback `127.0.0.1:8899` probe fallback.
  Future<OnlyChatRuntimeEndpoint?> discoverEndpoint({
    Map<String, String>? environment,
    bool? isMacOverride,
  }) async {
    if (_overrideEndpoint != null && _overrideEndpoint.trim().isNotEmpty) {
      if (!isLoopbackUrl(_overrideEndpoint)) return null;
      final uri = Uri.parse(_overrideEndpoint.trim());
      return OnlyChatRuntimeEndpoint(
        url: 'http://${uri.host}:${uri.port}',
        port: uri.port,
        version: 'override',
      );
    }

    final env = environment ?? Platform.environment;
    final isMac = isMacOverride ?? Platform.isMacOS;
    final candidates = <File>[];
    if (!isMac && Platform.isWindows) {
      final localAppData = env['LOCALAPPDATA'];
      if (localAppData != null && localAppData.isNotEmpty) {
        candidates.add(File('$localAppData\\OnlyChat\\runtime\\endpoint.json'));
      }
    } else if (isMac) {
      final home = env['HOME'];
      if (home != null && home.isNotEmpty) {
        candidates.add(
          File(
            '$home/Library/Application Support/OnlyChat/runtime/endpoint.json',
          ),
        );
        candidates.add(File('$home/.my-codex/runtime/endpoint.json'));
      }
    }

    for (final file in candidates) {
      if (!await file.exists()) continue;
      try {
        final data =
            jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        final rawUrl = data['url']?.toString().trim();
        final portVal = (data['port'] as num?)?.toInt();
        final url = (rawUrl != null && rawUrl.isNotEmpty)
            ? rawUrl
            : (portVal != null ? 'http://127.0.0.1:$portVal' : null);
        if (url != null && isLoopbackUrl(url)) {
          final uri = Uri.parse(url);
          return OnlyChatRuntimeEndpoint(
            url: 'http://${uri.host}:${uri.port}',
            port: uri.port,
            version: data['version']?.toString() ?? '1.0.5',
          );
        }
      } catch (_) {}
    }

    final envApi = env['FOR_AI_ONLY_CHAT_API']?.trim();
    if (envApi != null && envApi.isNotEmpty && isLoopbackUrl(envApi)) {
      final uri = Uri.parse(envApi);
      return OnlyChatRuntimeEndpoint(
        url: 'http://${uri.host}:${uri.port}',
        port: uri.port,
        version: 'env',
      );
    }

    if (isMac) {
      const macProbeUrl = 'http://127.0.0.1:8899';
      try {
        final probe = await _client
            .get(Uri.parse('$macProbeUrl/api/status'))
            .timeout(const Duration(seconds: 2));
        if (probe.statusCode >= 200 && probe.statusCode < 500) {
          return const OnlyChatRuntimeEndpoint(
            url: macProbeUrl,
            port: 8899,
            version: 'mac-probe',
          );
        }
      } catch (_) {}
    }
    return null;
  }

  static final RegExp _pairedTokenPattern = RegExp(r'^[a-f0-9]{64}$');

  /// A future retryAt marks an automatic remote cooldown, not a user pause.
  /// Keep the paired loopback route usable so Only Chat can process locally.
  static bool isLocalPairAvailable(
    Map<dynamic, dynamic> data, {
    DateTime? now,
  }) {
    if (data['paired'] != true) return false;
    if (data['enabled'] == true) return true;
    final retryAt = data['retryAt'];
    return retryAt is num &&
        retryAt > (now ?? DateTime.now()).millisecondsSinceEpoch;
  }

  /// Auto-link: reads the already-paired For AI connector (same Blue Cloud login
  /// that Only Chat trusts) so the user never has to re-enter a token/account.
  /// Returns `(token, scopes)` or null when not paired/enabled.
  Future<({String token, List<String> scopes})?> readPairedConnector() async {
    try {
      final dir = await getApplicationSupportDirectory();
      final file = File(
        '${dir.path}${Platform.pathSeparator}Connector${Platform.pathSeparator}connection.json',
      );
      if (!await file.exists()) return null;
      final data = jsonDecode(await file.readAsString());
      if (data is! Map) return null;
      final token = data['token']?.toString() ?? '';
      if (!isLocalPairAvailable(data) || !_pairedTokenPattern.hasMatch(token)) {
        return null;
      }
      final scopes = ((data['scopes'] as List?) ?? const [])
          .map((e) => e.toString())
          .toList();
      return (token: token, scopes: scopes);
    } catch (_) {
      return null;
    }
  }

  Future<String?> readIngressToken() async {
    try {
      final value = await _storage.read(key: _tokenStorageKey);
      if (value != null && value.trim().isNotEmpty) return value.trim();
    } on MissingPluginException {
      // fall through to auto-linked connector
    } on PlatformException {
      // fall through to auto-linked connector
    }
    return (await readPairedConnector())?.token;
  }

  Future<void> saveIngressToken(String token) async {
    final clean = token.trim();
    if (!RegExp(r'^ocf_[A-Za-z0-9_-]{24,120}$').hasMatch(clean)) {
      throw ArgumentError('유효한 OnlyChat 수신 토큰 형식(ocf_...)이 아닙니다.');
    }
    await _storage.write(key: _tokenStorageKey, value: clean);
  }

  Future<void> clearIngressToken() async {
    try {
      await _storage.delete(key: _tokenStorageKey);
    } on MissingPluginException {
      // Ignored in tests without native storage plugin.
    } on PlatformException {
      // Ignored if unavailable.
    }
  }

  /// Starts Only Chat hidden when needed and waits briefly for its local API.
  Future<OnlyChatRuntimeEndpoint?> discoverOrLaunchMac() async {
    var endpoint = await discoverEndpoint();
    if (endpoint != null || !Platform.isMacOS) return endpoint;

    final home = Platform.environment['HOME'];
    if (home == null || home.isEmpty) return null;
    final candidates = <String>[
      '$home/Applications/Only Chat.app',
      '/Applications/Only Chat.app',
    ];
    String? appPath;
    for (final candidate in candidates) {
      if (await Directory(candidate).exists()) {
        appPath = candidate;
        break;
      }
    }
    if (appPath == null) return null;

    final binary = '$appPath/Contents/MacOS/OnlyChat';
    final processCheck = await Process.run('/usr/bin/pgrep', ['-f', binary]);
    if (processCheck.exitCode != 0) {
      final launch = await Process.run('/usr/bin/open', ['-g', '-a', appPath]);
      if (launch.exitCode != 0) return null;
    }

    for (var attempt = 0; attempt < 15; attempt++) {
      await Future<void>.delayed(const Duration(seconds: 1));
      endpoint = await discoverEndpoint();
      if (endpoint != null) return endpoint;
    }
    return null;
  }

  Future<OnlyChatFeedbackStatus> fetchStatus() async {
    final endpoint = await discoverEndpoint();
    if (endpoint == null) {
      return const OnlyChatFeedbackStatus(
        reachable: false,
        error: '실행 중인 로컬 OnlyChat runtime/endpoint.json을 찾지 못했습니다.',
      );
    }
    try {
      final paired = await readPairedConnector();
      final token = await readIngressToken();
      var tasks = <Map<String, dynamic>>[];
      if (paired != null && token != null && token.isNotEmpty) {
        final taskRes = await _client.get(
          Uri.parse('${endpoint.url}/api/integrations/for-ai/feedback'),
          headers: {'Authorization': 'Bearer $token', 'Origin': endpoint.url},
        ).timeout(const Duration(seconds: 6));
        if (taskRes.statusCode == 200) {
          final taskData = jsonDecode(taskRes.body) as Map<String, dynamic>;
          tasks = ((taskData['tasks'] as List?) ?? const [])
              .whereType<Map>().map((task) => Map<String, dynamic>.from(task)).toList();
        }
      }
      final res = await _client
          .get(
            Uri.parse('${endpoint.url}/api/forai-feedback'),
            headers: {'Origin': endpoint.url},
          )
          .timeout(const Duration(seconds: 6));
      if (res.statusCode == 404) {
        final statusRes = await _client
            .get(
              Uri.parse('${endpoint.url}/api/forai-feedback/status'),
              headers: {'Origin': endpoint.url},
            )
            .timeout(const Duration(seconds: 6));
        if (statusRes.statusCode == 200) {
          final statusData = jsonDecode(statusRes.body);
          if (statusData is Map && statusData['ok'] == true) {
            final directRunner =
                (statusData['directRunner'] as Map?) ?? const {};
            final maxConcurrency =
                (directRunner['maxConcurrency'] as num?)?.toInt();
            final runningCount =
                (directRunner['runningCount'] as num?)?.toInt() ??
                (statusData['runningCount'] as num?)?.toInt() ??
                0;
            final availableSlots = maxConcurrency != null
                ? (maxConcurrency - runningCount).clamp(0, maxConcurrency)
                : null;
            return OnlyChatFeedbackStatus(
              reachable: true,
              enabled: directRunner['enabled'] == true || paired != null,
              hasIngressToken:
                  (token != null && token.isNotEmpty) || paired != null,
              pendingCount: (statusData['pendingCount'] as num?)?.toInt() ?? 0,
              threshold: 3,
              availableSlots: availableSlots,
              maxSlots: maxConcurrency,
              tasks: tasks,
            );
          }
        }
        if (paired != null) {
          // Mac Only Chat has no legacy status route; paired connector = ready.
          return OnlyChatFeedbackStatus(
            reachable: true,
            enabled: true,
            hasIngressToken: true,
            pendingCount: 0,
            threshold: 3,
            tasks: tasks,
          );
        }
      }
      if (res.statusCode != 200) {
        return OnlyChatFeedbackStatus(
          reachable: false,
          error: 'OnlyChat 상태 응답 오류 (HTTP ${res.statusCode})',
        );
      }
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      final config = (data['config'] as Map?) ?? const {};
      final items = (data['items'] as List?) ?? const [];
      final slots = (data['runtimeSlots'] as Map?) ?? const {};
      final pending = items
          .where((e) => e is Map && e['state'] == 'queued')
          .length;
      return OnlyChatFeedbackStatus(
        reachable: true,
        enabled: config['enabled'] == true,
        hasIngressToken: data['hasIngressToken'] == true,
        pendingCount: pending,
        threshold: (config['threshold'] as num?)?.toInt() ?? 3,
        profileId: config['profileId']?.toString(),
        availableSlots: (slots['availableSlots'] as num?)?.toInt(),
        maxSlots: (slots['maxDispatches'] as num?)?.toInt(),
        tasks: tasks,
      );
    } catch (e) {
      return OnlyChatFeedbackStatus(
        reachable: false,
        error: 'OnlyChat 연결 확인 실패: $e',
      );
    }
  }

  Future<void> controlTask(String feedbackId, String action) async {
    if (!RegExp(r'^[0-9a-f-]{36}$', caseSensitive: false).hasMatch(feedbackId) ||
        !{'pause', 'resume'}.contains(action)) {
      throw ArgumentError('잘못된 Only Chat 작업 제어 요청입니다.');
    }
    final endpoint = await discoverEndpoint();
    final token = await readIngressToken();
    if (endpoint == null || token == null || token.isEmpty) {
      throw StateError('Only Chat 연결과 수신 토큰을 먼저 확인하세요.');
    }
    final response = await _client.post(
      Uri.parse('${endpoint.url}/api/integrations/for-ai/feedback/$feedbackId/$action'),
      headers: {'Authorization': 'Bearer $token', 'Origin': endpoint.url},
    ).timeout(const Duration(seconds: 12));
    final data = jsonDecode(response.body) as Map<String, dynamic>;
    if (response.statusCode < 200 || response.statusCode >= 300 || data['ok'] != true) {
      throw StateError(data['error']?.toString() ?? 'Only Chat 작업 제어에 실패했습니다.');
    }
  }

  Future<OnlyChatIngestReceipt> sendFeedbackNote({
    required ForAiNote note,
    ForAiChunkDiffResult? diff,
    ForAiOsParityItem? parity,
    String complexity = 'ordinary',
    bool explicitSend = true,
    String? sourceId,
    String? tokenOverride,
    String? accountRouterModelSelection,
    ForAiTaskRoutingConfig? taskRouting,
    List<String>? accountPriorityOrder,
    int? routerPriorityRevision,
  }) async {
    if (!explicitSend && diff != null && !diff.isMeaningfulChange()) {
      throw StateError('변경량이 최소 기준 미만이라 전송을 보류했습니다.');
    }
    final endpoint = await discoverEndpoint();
    if (endpoint == null) {
      throw StateError('실행 중인 로컬 OnlyChat 엔드포인트를 찾지 못했습니다.');
    }
    final token = (tokenOverride ?? await readIngressToken())?.trim() ?? '';
    if (token.isEmpty) {
      throw StateError('OnlyChat 수신 토큰이 설정되지 않았습니다. 연결 화면에서 토큰을 저장하세요.');
    }

    final platform = currentPlatformName();
    final safeNoteId = note.id.replaceAll(RegExp(r'[^A-Za-z0-9._:-]'), '-');
    final generatedId =
        sourceId ??
        'forai-$safeNoteId-${note.updatedAt.millisecondsSinceEpoch}';
    final summaryHeader = (diff != null && diff.summary.isNotEmpty)
        ? '[변경 섹션 요약] ${diff.summary}\n\n'
        : '';
    final changedText = diff == null
        ? ''
        : ForAiChunkDiffService.changedTextForAgent(note.body, diff);
    final payloadText = changedText.isEmpty
        ? '$summaryHeader${note.body.trim()}'.trim()
        : '$summaryHeader'
            '[AI 우선 검토 · 최근 추가/수정 원문]\n$changedText\n\n'
            '[변경되지 않은 본문은 생략했습니다. 이전 문맥이 필요하면 For AI noteId=$safeNoteId 를 조회하세요.]';
    if (payloadText.isEmpty) {
      throw StateError('전송할 메모 내용이 비어 있습니다.');
    }

    final inferredAppId = inferAppId(note.title, note.body);
    final routingProfile = defaultRoutingProfileForApp(inferredAppId);

    ForAiTaskRoutingConfig? resolvedTaskRouting = taskRouting;
    List<String>? resolvedPriorityOrder = accountPriorityOrder;
    int? resolvedPriorityRevision = routerPriorityRevision;
    if (resolvedTaskRouting == null || resolvedPriorityOrder == null) {
      try {
        final prefs = await SharedPreferences.getInstance();
        final rawAccountId = prefs
            .getString('bluecloud_cloud_user_id')
            ?.trim();
        final accountId = (rawAccountId != null && rawAccountId.isNotEmpty)
            ? rawAccountId
            : null;
        final cachedPriority = accountId != null
            ? await BlueCloudSyncService.readCachedRouterPriority(
                accountId: accountId,
                prefs: prefs,
              )
            : null;
        resolvedPriorityOrder ??= cachedPriority?.accountIds;
        resolvedPriorityRevision ??= cachedPriority?.revision;
        if (resolvedTaskRouting == null &&
            (accountRouterModelSelection == null ||
                accountRouterModelSelection.trim().isEmpty)) {
          resolvedTaskRouting =
              await ForAiModelSettingsService.nextTaskRoutingForRun(
                accountId: accountId,
                accountPriorityOrder: resolvedPriorityOrder,
                routerPriorityRevision: resolvedPriorityRevision,
                prefs: prefs,
              );
        }
      } catch (_) {
        // Ignore preference storage errors in headless/isolated test contexts.
      }
    }

    final effectiveAccountPriorityOrder =
        (resolvedPriorityOrder ??
                resolvedTaskRouting?.accountPriorityOrder ??
                const <String>[])
            .map((id) => id.trim())
            .where((id) => id.isNotEmpty)
            .toList(growable: false);
    final effectivePriorityRevision =
        resolvedPriorityRevision ?? resolvedTaskRouting?.routerPriorityRevision;
    final effectiveAllowFallback =
        resolvedTaskRouting?.enableAccountFallback ?? true;
    final effectiveAutoRecover =
        resolvedTaskRouting?.autoRecoverPrimaryAccount ?? true;
    Map<String, dynamic>? selectedRoute;
    AccountChainResolution? chainResolution;
    final initialPreferredModel =
        accountRouterModelSelection ??
        resolvedTaskRouting?.accountRouterModelSelection;
    final configuredPreferredModel =
        (initialPreferredModel != null &&
            initialPreferredModel.trim().isNotEmpty &&
            initialPreferredModel.trim() != kForAiAutomaticRouterModel)
        ? initialPreferredModel.trim()
        : null;
    var effectiveModelSelection = initialPreferredModel;
    if (routingProfile != null &&
        (effectiveModelSelection == null ||
            effectiveModelSelection.trim().isEmpty ||
            effectiveModelSelection.trim() == kForAiAutomaticRouterModel)) {
      final statusPayload = await _fetchStatusPayload(endpoint, token: token);
      selectedRoute = selectLowCostTutorModel(
        statusPayload,
        profile: routingProfile,
      );
      effectiveModelSelection = selectedRoute['selectedModel']?.toString();
    } else {
      chainResolution = await resolveAccountChainRoute(
        preferredModel: effectiveModelSelection,
        scopeKey: inferredAppId,
        onlyChatEndpoint: endpoint,
        token: token,
        accountPriorityOrder: effectiveAccountPriorityOrder,
        allowFallback: effectiveAllowFallback,
        autoRecover: effectiveAutoRecover,
      );
      if (chainResolution.hasChainData) {
        selectedRoute = chainResolution.toJson();
        if (!chainResolution.allUnavailable &&
            chainResolution.selectedModel != null &&
            chainResolution.selectedModel!.isNotEmpty) {
          effectiveModelSelection = chainResolution.selectedModel;
        }
      }
    }

    Map<String, dynamic> buildItemPayload({
      required String? modelSelection,
      required Map<String, dynamic>? routeJson,
      String? accountId,
    }) {
      final normalizedAccountId = accountId?.trim();
      final Map<String, dynamic>? taskRoutingPayload =
          (resolvedTaskRouting != null ||
              effectiveAccountPriorityOrder.isNotEmpty ||
              effectivePriorityRevision != null)
          ? <String, dynamic>{
              if (resolvedTaskRouting != null) ...resolvedTaskRouting.toJson(),
              'configuredAccountRouterModelSelection':
                  ?configuredPreferredModel,
              if (effectiveAccountPriorityOrder.isNotEmpty)
                'accountPriorityOrder': effectiveAccountPriorityOrder,
              'routerPriorityRevision': ?effectivePriorityRevision,
              'enableAccountFallback': effectiveAllowFallback,
              'autoRecoverPrimaryAccount': effectiveAutoRecover,
              if (modelSelection != null && modelSelection.trim().isNotEmpty)
                'accountRouterModelSelection': modelSelection.trim(),
              if (normalizedAccountId != null && normalizedAccountId.isNotEmpty)
                'selectedAccountId': normalizedAccountId,
              'selectedRoute': ?routeJson,
              'onlyChatPort': endpoint.port,
            }
          : null;
      return <String, dynamic>{
        'id': generatedId.length > 120
            ? generatedId.substring(0, 120)
            : generatedId,
        'noteId': safeNoteId.length > 120
            ? safeNoteId.substring(0, 120)
            : safeNoteId,
        'title': note.title.trim().isNotEmpty ? note.title.trim() : 'For AI 작업',
        'appId': inferredAppId,
        'routingProfile': ?routingProfile,
        'selectedRoute': ?routeJson,
        'taskRouting': ?taskRoutingPayload,
        if (effectiveAccountPriorityOrder.isNotEmpty)
          'accountPriorityOrder': effectiveAccountPriorityOrder,
        if (routingProfile != null)
          'routerTarget': routingProfile['routerTarget'],
        'text': payloadText.length > 12000
            ? payloadText.substring(0, 12000)
            : payloadText,
        'sourceOs': parity?.sourceOs ?? platform,
        'targetOs':
            parity?.targetOs ?? (platform == 'windows' ? 'mac' : 'windows'),
        'parityStatus': parity?.status ?? 'needs_verification',
        'complexity': complexity,
        'explicitSend': explicitSend,
        if (modelSelection != null && modelSelection.trim().isNotEmpty)
          'accountRouterModelSelection': modelSelection,
        if (normalizedAccountId != null && normalizedAccountId.isNotEmpty)
          'selectedAccountId': normalizedAccountId,
        'createdAt': note.createdAt.millisecondsSinceEpoch,
        'updatedAt': note.updatedAt.millisecondsSinceEpoch,
        if (diff != null) ...{
          'changedCharDelta': diff.changedCharDelta,
          'changedChunks': diff.changedChunks
              .take(24)
              .map((c) => c.toJson())
              .toList(),
        },
      };
    }

    final connector = await readPairedConnector();
    final usePairedConnector = connector != null && connector.token == token;

    Future<({
      bool ok,
      int statusCode,
      Map<String, dynamic>? data,
      String? failureKind,
      String errorMessage,
    })>
    postItem(Map<String, dynamic> item) async {
      final http.Response res;
      if (usePairedConnector) {
        final appId = item['appId'].toString();
        final scopes = connector.scopes;
        final project = scopes.contains(appId) ? appId : 'for_ai';
        res = await _client
            .post(
              Uri.parse('${endpoint.url}/api/integrations/for-ai/feedback'),
              headers: {
                'Authorization': 'Bearer $token',
                'Content-Type': 'application/json',
              },
              body: jsonEncode({
                'feedbackId': _stableUuid('${item['id']}|${item['updatedAt']}'),
                'project': project,
                if (item['accountRouterModelSelection'] is String)
                  'accountRouterModelSelection':
                      item['accountRouterModelSelection'],
                if (item['selectedAccountId'] is String)
                  'selectedAccountId': item['selectedAccountId'],
                if (item['routingProfile'] is Map)
                  'routingProfile': item['routingProfile'],
                if (item['selectedRoute'] is Map)
                  'selectedRoute': item['selectedRoute'],
                if (item['taskRouting'] is Map)
                  'taskRouting': item['taskRouting'],
                if (item['accountPriorityOrder'] is List)
                  'accountPriorityOrder': item['accountPriorityOrder'],
                'message':
                    '[${item['title']}]\n[For AI noteId: $safeNoteId]\n${item['text']}',
              }),
            )
            .timeout(const Duration(seconds: 12));
      } else {
        res = await _client
            .post(
              Uri.parse('${endpoint.url}/api/forai-feedback/ingest'),
              headers: {
                'Authorization': 'Bearer $token',
                'Content-Type': 'application/json',
              },
              body: jsonEncode({
                'source': 'forai-$platform',
                'items': [item],
              }),
            )
            .timeout(const Duration(seconds: 12));
      }

      Map<String, dynamic>? data;
      try {
        final decoded = jsonDecode(res.body);
        if (decoded is Map<String, dynamic>) data = decoded;
      } catch (_) {}

      final ok =
          res.statusCode >= 200 && res.statusCode < 300 && data?['ok'] == true;
      if (ok) {
        return (
          ok: true,
          statusCode: res.statusCode,
          data: data,
          failureKind: null,
          errorMessage: '',
        );
      }
      final failureKind = _classifyDispatchFailure(res.statusCode, data);
      final rawError = data?['error']?.toString().trim();
      final errorMessage = (rawError != null && rawError.isNotEmpty)
          ? rawError
          : 'OnlyChat 접수 실패 (HTTP ${res.statusCode})';
      return (
        ok: false,
        statusCode: res.statusCode,
        data: data,
        failureKind: failureKind,
        errorMessage: errorMessage,
      );
    }

    var attempt = await postItem(
      buildItemPayload(
        modelSelection: effectiveModelSelection,
        routeJson: selectedRoute,
        accountId: chainResolution?.accountId,
      ),
    );

    if (!attempt.ok &&
        attempt.failureKind != null &&
        effectiveAllowFallback &&
        chainResolution != null &&
        chainResolution.hasChainData &&
        chainResolution.accountId != null &&
        chainResolution.accountId!.trim().isNotEmpty) {
      final freshPayload = await fetchAccountChainPayload(
        onlyChatEndpoint: endpoint,
        token: token,
      );
      if (freshPayload != null) {
        final retryResolution = resolveAccountChainModel(
          freshPayload,
          preferredModel: initialPreferredModel,
          previousResolution: chainResolution,
          accountPriorityOrder: effectiveAccountPriorityOrder,
          excludedAccountIds: <String>{chainResolution.accountId!.trim()},
          excludedReason: attempt.failureKind!,
          allowFallback: effectiveAllowFallback,
          autoRecover: effectiveAutoRecover,
        );
        if (retryResolution.hasChainData &&
            !retryResolution.allUnavailable &&
            retryResolution.selectedModel != null &&
            retryResolution.selectedModel!.isNotEmpty) {
          chainResolution = retryResolution;
          selectedRoute = retryResolution.toJson();
          effectiveModelSelection = retryResolution.selectedModel;
          await _saveResolution(inferredAppId, retryResolution);
          attempt = await postItem(
            buildItemPayload(
              modelSelection: effectiveModelSelection,
              routeJson: selectedRoute,
              accountId: retryResolution.accountId,
            ),
          );
        }
      }
    }

    if (!attempt.ok) {
      throw StateError(attempt.errorMessage);
    }

    final data = attempt.data ?? const <String, dynamic>{};
    final isFallback =
        chainResolution?.isFallback ?? (selectedRoute?['isFallback'] == true);
    final recovered =
        chainResolution?.recovered ?? (selectedRoute?['recovered'] == true);
    final allUnavailable =
        chainResolution?.allUnavailable ??
        (selectedRoute?['allUnavailable'] == true);
    final authRequired =
        chainResolution?.hasAuthenticationRequired ??
        isAuthenticationRequiredStatus(selectedRoute?['reason']?.toString());

    if (usePairedConnector) {
      return OnlyChatIngestReceipt(
        ok: true,
        added: data['duplicate'] == true ? 0 : 1,
        coalesced: data['duplicate'] == true ? 1 : 0,
        pendingCount: 1,
        dispatchStarted: data['status']?.toString() == 'running',
        dispatchReason: data['status']?.toString(),
        runId: data['taskId']?.toString(),
        selectedModel: effectiveModelSelection,
        routerTarget: routingProfile?['routerTarget']?.toString(),
        costTier: routingProfile?['costTier']?.toString(),
        routeReason: selectedRoute?['reason']?.toString(),
        isFallback: isFallback,
        recovered: recovered,
        allUnavailable: allUnavailable,
        authenticationRequired: authRequired,
        accountId: chainResolution?.accountId,
        selectedRank: chainResolution?.selectedRank,
      );
    }

    final dispatch = (data['dispatch'] as Map?) ?? const {};
    return OnlyChatIngestReceipt(
      ok: true,
      added: (data['added'] as num?)?.toInt() ?? 0,
      coalesced: (data['coalesced'] as num?)?.toInt() ?? 0,
      pendingCount: (data['pendingCount'] as num?)?.toInt() ?? 0,
      dispatchStarted: dispatch['started'] == true,
      dispatchReason: dispatch['reason']?.toString(),
      runId: dispatch['runId']?.toString(),
      selectedModel: effectiveModelSelection,
      routerTarget: routingProfile?['routerTarget']?.toString(),
      costTier: routingProfile?['costTier']?.toString(),
      routeReason: selectedRoute?['reason']?.toString(),
      isFallback: isFallback,
      recovered: recovered,
      allUnavailable: allUnavailable,
      authenticationRequired: authRequired,
      accountId: chainResolution?.accountId,
      selectedRank: chainResolution?.selectedRank,
    );
  }

  static String? _classifyDispatchFailure(
    int statusCode,
    Map<String, dynamic>? data,
  ) {
    final code = (data?['errorCode'] ?? data?['code'] ?? '')
        .toString()
        .trim()
        .toLowerCase();
    final err = (data?['error'] ?? '').toString().trim().toLowerCase();
    if (statusCode == 401 ||
        statusCode == 403 ||
        isAuthenticationRequiredStatus(code) ||
        err.contains('authentication_required') ||
        err.contains('auth_required') ||
        err.contains('reauth_required') ||
        err.contains('unauthorized') ||
        err.contains('token_expired')) {
      return 'authentication_required';
    }
    if (statusCode == 429 ||
        isQuotaExhaustedStatus(code) ||
        err.contains('quota_limited') ||
        err.contains('quota_exhausted') ||
        err.contains('rate_limited') ||
        err.contains('throttled')) {
      return 'quota_limited';
    }
    return null;
  }

  /// Sends a `plover_steno` beginner tutor Q&A query to OnlyChat (`8899`)
  /// with automatic `aieb` low-cost model routing.
  Future<OnlyChatIngestReceipt> sendPloverTutorQuery({
    required String question,
    String checkpointId = '',
    String context = '',
    String? accountRouterModelSelection,
  }) async {
    final trimmedQuestion = question.trim();
    if (trimmedQuestion.isEmpty) {
      throw StateError('튜터 질의 내용이 비어 있습니다.');
    }
    final cp = checkpointId.trim().isEmpty ? 'general' : checkpointId.trim();
    final now = DateTime.now();
    final bodyBuffer = StringBuffer()
      ..writeln('[plover_steno] OnlyChat+aieb Tutor Query')
      ..writeln('Checkpoint: $cp')
      ..writeln('Question: $trimmedQuestion');
    if (context.trim().isNotEmpty) {
      bodyBuffer.writeln('Context:\n${context.trim()}');
    }
    final shortTitle = trimmedQuestion.length > 60
        ? '${trimmedQuestion.substring(0, 60)}…'
        : trimmedQuestion;
    final note = ForAiNote(
      id: 'plover-tutor-$cp',
      title: '[plover_steno:tutor] $shortTitle',
      body: bodyBuffer.toString().trim(),
      createdAt: now,
      updatedAt: now,
    );
    return sendFeedbackNote(
      note: note,
      explicitSend: true,
      accountRouterModelSelection: accountRouterModelSelection,
    );
  }

  /// Shared persistent Auto For AI pause/resume state file inside App Support.
  Future<File> autoForAiStateFile() async {
    final support = await getApplicationSupportDirectory();
    return File('${support.path}${Platform.pathSeparator}auto_for_ai_state.json');
  }

  /// Reads whether Auto For AI is persistently paused.
  Future<bool> readAutoForAiPaused() async {
    try {
      final file = await autoForAiStateFile();
      if (!await file.exists()) return false;
      final raw = jsonDecode(await file.readAsString());
      if (raw is Map) {
        return raw['paused'] == true;
      }
    } catch (_) {}
    return false;
  }

  /// Persists Auto For AI pause/resume state so background watchers, MCP, and
  /// the UI stay synchronized until the user explicitly resumes.
  Future<Map<String, dynamic>> setAutoForAiPaused(
    bool paused, {
    String reason = '',
    String actor = 'for_ai_app',
  }) async {
    final file = await autoForAiStateFile();
    Map<String, dynamic> current = {};
    try {
      if (await file.exists()) {
        final raw = jsonDecode(await file.readAsString());
        if (raw is Map) {
          current = Map<String, dynamic>.from(raw);
        }
      }
    } catch (_) {}

    final now = DateTime.now().toUtc();
    final nowIso = now.toIso8601String();
    final nowMs = now.millisecondsSinceEpoch;
    final updated = <String, dynamic>{
      ...current,
      'version': 1,
      'paused': paused,
      'updatedAtMs': nowMs,
      if (paused) ...{
        'pausedAt': nowIso,
        'pauseReason': reason.trim().isEmpty ? '앱에서 일시중지' : reason.trim(),
        'pausedBy': actor,
      } else ...{
        'resumedAt': nowIso,
        'resumedBy': actor,
      },
    };
    await file.parent.create(recursive: true);
    await file.writeAsString('${jsonEncode(updated)}\n');
    return updated;
  }

  /// Deterministic UUID-shaped id so retries of the same note revision are idempotent.
  static String _stableUuid(String seed) {
    int fnv(String v, int basis) {
      var h = basis;
      for (final c in v.codeUnits) {
        h ^= c;
        h = (h * 0x100000001b3) & 0x7fffffffffffffff;
      }
      return h;
    }

    final a = fnv(
      seed,
      0xcbf29ce484222325 & 0x7fffffffffffffff,
    ).toRadixString(16).padLeft(16, '0');
    final b = fnv(
      '$seed#2',
      0x84222325cbf29ce4 & 0x7fffffffffffffff,
    ).toRadixString(16).padLeft(16, '0');
    final hex = (a + b).substring(0, 32);
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-4${hex.substring(13, 16)}-8${hex.substring(17, 20)}-${hex.substring(20, 32)}';
  }

  /// Builds an OnlyChat+aieb IPC envelope via Rust FFI (`for_ai_build_ipc_envelope_json`)
  /// with rollback-safe pure-Dart fallback.
  static Map<String, dynamic> buildIpcEnvelope({
    required String action,
    required Map<String, dynamic> payload,
    String source = 'for_ai',
    String target = 'only_chat',
    String routerTarget = 'aieb',
  }) {
    final ffi = ForAiRustCoreFfi.openBundled();
    if (ffi != null) {
      return ffi.buildOnlyChatIpcEnvelope(
        action: action,
        payload: payload,
        source: source,
        target: target,
        routerTarget: routerTarget,
      );
    }
    return buildIpcEnvelopeFallbackPureDart(
      action: action,
      payload: payload,
      source: source,
      target: target,
      routerTarget: routerTarget,
    );
  }

  /// Pure-Dart fallback for [buildIpcEnvelope] when the Rust dylib is unavailable.
  static Map<String, dynamic> buildIpcEnvelopeFallbackPureDart({
    required String action,
    required Map<String, dynamic> payload,
    String source = 'for_ai',
    String target = 'only_chat',
    String routerTarget = 'aieb',
  }) {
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

  /// Returns the OnlyChat 3-stage migration plan for [stage] via Rust FFI,
  /// with pure-Dart fallback.
  static Map<String, dynamic> getMigrationPlan({
    int stage = 1,
    String? platform,
    int daemonPort = 8899,
  }) {
    final resolvedPlatform =
        platform ?? (Platform.isWindows ? 'windows' : 'mac');
    final ffi = ForAiRustCoreFfi.openBundled();
    if (ffi != null) {
      return ffi.getOnlyChatMigrationPlan(
        stage: stage,
        platform: resolvedPlatform,
        daemonPort: daemonPort,
      );
    }
    return ForAiRustCoreFfi.getOnlyChatMigrationPlanFallbackPureDart(
      stage: stage,
      platform: resolvedPlatform,
      daemonPort: daemonPort,
    );
  }

  /// Diagnoses the 3-stage incremental Rust migration state for OnlyChat or `aieb`
  /// (Stage 1: Parsing/Compute FFI -> Stage 2: Background Daemon -> Stage 3: Cross-Platform Core).
  static Map<String, dynamic> diagnoseRustMigrationRoadmap({
    String systemName = 'only_chat',
    int daemonPort = 0,
    bool daemonReachable = false,
  }) {
    final platform = Platform.isWindows ? 'windows' : 'mac';
    final ffi = ForAiRustCoreFfi.openBundled();
    if (ffi != null) {
      return ffi.getOnlyChatMigrationRoadmap(
        systemName: systemName,
        platform: platform,
        daemonPort: daemonPort,
        daemonReachable: daemonReachable,
      );
    }
    return ForAiRustCoreFfi.getOnlyChatMigrationRoadmapFallbackPureDart(
      systemName: systemName,
      platform: platform,
      daemonPort: daemonPort,
      daemonReachable: daemonReachable,
    );
  }

  /// Resolves the best available `aieb` account-chain route via Rust Stage 1 FFI
  /// (`for_ai_resolve_aieb_route_json`) with pure-Dart fallback.
  static Map<String, dynamic> resolveAiebRouteFast({
    required Map<String, dynamic> chainPayload,
    String preferredModel = '',
    List<String> priorityOrder = const [],
    bool allowFallback = true,
    int? nowEpochMs,
  }) {
    final ffi = ForAiRustCoreFfi.openBundled();
    if (ffi != null) {
      return ffi.resolveAiebRoute(
        chainPayload: chainPayload,
        preferredModel: preferredModel,
        priorityOrder: priorityOrder,
        allowFallback: allowFallback,
        nowEpochMs: nowEpochMs,
      );
    }
    return ForAiRustCoreFfi.resolveAiebRouteFallbackPureDart(
      chainPayload: chainPayload,
      preferredModel: preferredModel,
      priorityOrder: priorityOrder,
      allowFallback: allowFallback,
      nowEpochMs: nowEpochMs,
    );
  }
}
