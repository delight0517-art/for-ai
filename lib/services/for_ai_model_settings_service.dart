import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

const String kForAiAutomaticRouterModel = 'AI Router 자동 우선순위';

/// Existing Antigravity model preference order when Router is in automatic
/// or fallback mode: Hydrogen first, then Sonnet.
const List<String> kAntigravityPreferredModelFamilies = <String>[
  'gemini-4-hydrogen',
  'claude-sonnet-5-5',
];

const List<String> kAntigravityModelCatalog = <String>[
  kForAiAutomaticRouterModel,
  'Gemini 4 Neon',
  'Gemini 4 Carbon',
  'Gemini 4 Hydrogen',
  'Orchestrator (Neon)',
  'Orchestrator (Carbon)',
  'Orchestrator (Argon)',
  'Claude Opus 5.5',
  'Claude Sonnet 5.5',
  'GPT-6 Luna',
];

const List<String> kForAiModelEffortLevels = <String>[
  'low',
  'medium',
  'high',
  'xhigh',
];

const Map<String, String> _accountRouterModelFamilies = <String, String>{
  'Gemini 4 Neon': 'gemini-4-neon',
  'Gemini 4 Carbon': 'gemini-4-carbon',
  'Gemini 4 Hydrogen': 'gemini-4-hydrogen',
  'Orchestrator (Neon)': 'gemini-pro-orchestrator-neon',
  'Orchestrator (Carbon)': 'gemini-pro-orchestrator',
  'Orchestrator (Argon)': 'gemini-pro-orchestrator-argon',
  'Claude Opus 5.5': 'claude-opus-5-5',
  'Claude Sonnet 5.5': 'claude-sonnet-5-5',
  // Legacy settings labels migrate to the current Antigravity catalog.
  'Claude Opus 4.6': 'claude-opus-5-5',
  'Claude Sonnet 4.6': 'claude-sonnet-5-5',
  'GPT-6 Luna': 'gpt-6-luna',
};

const Set<String> _modelsWithoutEffort = <String>{
  'GPT-6 Luna',
  'Orchestrator (Neon)',
  'Orchestrator (Carbon)',
  'Orchestrator (Argon)',
};

bool isForAiStaticRouterModelId(String modelId) =>
    _accountRouterModelFamilies.values.contains(modelId);

class ForAiRouterModelOption {
  const ForAiRouterModelOption({
    required this.modelId,
    required this.label,
    required this.effortLevels,
  });

  final String modelId;
  final String label;
  final List<String> effortLevels;

  static List<ForAiRouterModelOption> fromAccountChain(
    Map<String, dynamic> payload,
  ) {
    final accounts = payload['accounts'] is List
        ? payload['accounts'] as List
        : payload['accountRouter'] is Map &&
              (payload['accountRouter'] as Map)['accounts'] is List
        ? (payload['accountRouter'] as Map)['accounts'] as List
        : const <dynamic>[];
    final names = <String, String>{};
    final efforts = <String, Set<String>>{};
    final suffix = RegExp(r'^(.*)-(low|medium|high|xhigh)$');
    for (final account in accounts.whereType<Map>()) {
      final models = account['models'];
      if (models is! List) continue;
      for (final raw in models.whereType<Map>()) {
        final id = raw['id']?.toString().trim() ?? '';
        if (id.isEmpty) continue;
        final match = suffix.firstMatch(id);
        final family = match?.group(1) ?? id;
        final effort = match?.group(2);
        final rawName = raw['name']?.toString().trim() ?? id;
        final label = rawName.replaceFirst(
          RegExp(r'\s+\((Low|Medium|High|XHigh)\)$'),
          '',
        );
        names.putIfAbsent(family, () => label);
        if (effort != null) {
          efforts.putIfAbsent(family, () => <String>{}).add(effort);
        }
      }
    }
    final options =
        names.entries
            .map(
              (entry) => ForAiRouterModelOption(
                modelId: entry.key,
                label: entry.value,
                effortLevels: List<String>.unmodifiable(
                  efforts[entry.key] ?? const <String>{},
                ),
              ),
            )
            .toList()
          ..sort((a, b) => a.label.compareTo(b.label));
    return List<ForAiRouterModelOption>.unmodifiable(options);
  }
}

bool isForAiOnlyChatModelSupported(String model) =>
    model == kForAiAutomaticRouterModel ||
    _accountRouterModelFamilies.containsKey(model);

bool supportsForAiModelEffort(String model) =>
    _accountRouterModelFamilies.containsKey(model) &&
    !_modelsWithoutEffort.contains(model);

class ForAiModelSettings {
  final String defaultModel;
  final String defaultEffort;
  final bool enableSpecialScenario;
  final String specialScenarioModel;
  final String specialScenarioEffort;
  final bool enableAccountFallback;
  final bool autoRecoverPrimaryAccount;
  final String? aiebRouterEndpoint;
  final Map<String, List<String>> routerModelEffortLevels;

  const ForAiModelSettings({
    this.defaultModel = kForAiAutomaticRouterModel,
    this.defaultEffort = 'medium',
    this.enableSpecialScenario = false,
    this.specialScenarioModel = 'Claude Opus 5.5',
    this.specialScenarioEffort = 'high',
    this.enableAccountFallback = true,
    this.autoRecoverPrimaryAccount = true,
    this.aiebRouterEndpoint,
    this.routerModelEffortLevels = const <String, List<String>>{},
  });

  /// Normalizes a user-configured `aieb` AI Account Router HTTP(S) base URL
  /// (used on desktop or mobile LAN/Tailscale/tunnel connections). Returns
  /// `null` when [raw] is empty or invalid.
  static String? normalizeAiebRouterEndpoint(String? raw) {
    final trimmed = raw?.trim() ?? '';
    if (trimmed.isEmpty) return null;
    final uri = Uri.tryParse(trimmed);
    if (uri == null) return null;
    final scheme = uri.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return null;
    if (uri.host.isEmpty || uri.userInfo.isNotEmpty) return null;
    if (uri.hasQuery || uri.hasFragment) return null;
    if (uri.path.isNotEmpty && uri.path != '/') return null;
    return Uri(
      scheme: scheme,
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
    ).toString();
  }

  ForAiModelSettings copyWith({
    String? defaultModel,
    String? defaultEffort,
    bool? enableSpecialScenario,
    String? specialScenarioModel,
    String? specialScenarioEffort,
    bool? enableAccountFallback,
    bool? autoRecoverPrimaryAccount,
    String? aiebRouterEndpoint,
    bool clearAiebRouterEndpoint = false,
    Map<String, List<String>>? routerModelEffortLevels,
  }) {
    return ForAiModelSettings(
      defaultModel: defaultModel ?? this.defaultModel,
      defaultEffort: defaultEffort ?? this.defaultEffort,
      enableSpecialScenario:
          enableSpecialScenario ?? this.enableSpecialScenario,
      specialScenarioModel: specialScenarioModel ?? this.specialScenarioModel,
      specialScenarioEffort:
          specialScenarioEffort ?? this.specialScenarioEffort,
      enableAccountFallback:
          enableAccountFallback ?? this.enableAccountFallback,
      autoRecoverPrimaryAccount:
          autoRecoverPrimaryAccount ?? this.autoRecoverPrimaryAccount,
      aiebRouterEndpoint: clearAiebRouterEndpoint
          ? null
          : (aiebRouterEndpoint ?? this.aiebRouterEndpoint),
      routerModelEffortLevels:
          routerModelEffortLevels ?? this.routerModelEffortLevels,
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'defaultModel': defaultModel,
    'defaultEffort': defaultEffort,
    'enableSpecialScenario': enableSpecialScenario,
    'specialScenarioModel': specialScenarioModel,
    'specialScenarioEffort': specialScenarioEffort,
    'enableAccountFallback': enableAccountFallback,
    'autoRecoverPrimaryAccount': autoRecoverPrimaryAccount,
    if (aiebRouterEndpoint != null && aiebRouterEndpoint!.trim().isNotEmpty)
      'aiebRouterEndpoint': aiebRouterEndpoint,
    'routerModelEffortLevels': routerModelEffortLevels,
  };

  factory ForAiModelSettings.fromJson(Map<String, dynamic> json) {
    final defModel =
        json['defaultModel']?.toString() ?? kForAiAutomaticRouterModel;
    final defEffort = json['defaultEffort']?.toString() ?? 'medium';
    final spModel =
        json['specialScenarioModel']?.toString() ?? 'Claude Opus 5.5';
    final spEffort = json['specialScenarioEffort']?.toString() ?? 'high';
    final rawLevels = json['routerModelEffortLevels'];
    final dynamicLevels = <String, List<String>>{};
    if (rawLevels is Map) {
      for (final entry in rawLevels.entries) {
        final id = entry.key.toString();
        if (!RegExp(r'^[a-zA-Z0-9._:-]+$').hasMatch(id) ||
            entry.value is! List) {
          continue;
        }
        dynamicLevels[id] = (entry.value as List)
            .map((value) => value.toString())
            .where(
              (value) => const <String>[
                'low',
                'medium',
                'high',
                'xhigh',
              ].contains(value),
            )
            .toSet()
            .toList(growable: false);
      }
    }
    String validModel(String value, String fallback) {
      final current = switch (value) {
        'Claude Opus 4.6' => 'Claude Opus 5.5',
        'Claude Sonnet 4.6' => 'Claude Sonnet 5.5',
        _ => value,
      };
      return kAntigravityModelCatalog.contains(current) ||
              RegExp(r'^[a-zA-Z0-9._:-]+$').hasMatch(current) &&
                  dynamicLevels.containsKey(current)
          ? current
          : fallback;
    }

    return ForAiModelSettings(
      defaultModel: validModel(defModel, kForAiAutomaticRouterModel),
      defaultEffort: kForAiModelEffortLevels.contains(defEffort)
          ? defEffort
          : 'medium',
      enableSpecialScenario: json['enableSpecialScenario'] == true,
      specialScenarioModel: validModel(spModel, 'Claude Opus 5.5'),
      specialScenarioEffort: kForAiModelEffortLevels.contains(spEffort)
          ? spEffort
          : 'high',
      enableAccountFallback: json['enableAccountFallback'] is bool
          ? json['enableAccountFallback'] as bool
          : true,
      autoRecoverPrimaryAccount: json['autoRecoverPrimaryAccount'] is bool
          ? json['autoRecoverPrimaryAccount'] as bool
          : true,
      aiebRouterEndpoint: normalizeAiebRouterEndpoint(
        json['aiebRouterEndpoint']?.toString(),
      ),
      routerModelEffortLevels: Map<String, List<String>>.unmodifiable(
        dynamicLevels,
      ),
    );
  }

  /// Resolves which model+effort should execute a run (10/1 special scenario uses
  /// `specialScenarioModel` on special 1-in-10 ticks when enabled).
  ({String model, String effort, bool isSpecial}) resolveForRun({
    int? runCounter,
    bool forceSpecial = false,
  }) {
    final hitSpecial =
        forceSpecial ||
        (enableSpecialScenario &&
            runCounter != null &&
            runCounter > 0 &&
            runCounter % 10 == 0);
    if (hitSpecial) {
      return (
        model: specialScenarioModel,
        effort: specialScenarioEffort,
        isSpecial: true,
      );
    }
    return (model: defaultModel, effort: defaultEffort, isSpecial: false);
  }

  String? accountRouterModelSelectionForRun({int? runCounter}) {
    final selected = resolveForRun(runCounter: runCounter);
    return _mapModelSelectionToRouterId(selected.model, selected.effort);
  }

  static String? _mapModelSelectionToRouterId(String model, String effort) {
    if (model == kForAiAutomaticRouterModel) return null;
    final family = _accountRouterModelFamilies[model];
    if (family == null) {
      throw StateError(
        '선택한 모델($model)은 현재 For AI→Only Chat 라우팅 목록에 없습니다. 지원되는 Router 모델을 선택해 주세요.',
      );
    }
    if (_modelsWithoutEffort.contains(model)) return family;
    return '$family-$effort';
  }

  ForAiTaskRoutingConfig buildTaskRoutingForRun({
    int? runCounter,
    bool forceSpecial = false,
    String? accountId,
    List<String>? accountPriorityOrder,
    int? routerPriorityRevision,
  }) {
    final selected = resolveForRun(
      runCounter: runCounter,
      forceSpecial: forceSpecial,
    );
    final dynamicEfforts = routerModelEffortLevels[selected.model];
    final String? routerModelId;
    if (_accountRouterModelFamilies.containsKey(selected.model)) {
      routerModelId = _mapModelSelectionToRouterId(
        selected.model,
        selected.effort,
      );
    } else if (dynamicEfforts == null) {
      routerModelId = _mapModelSelectionToRouterId(
        selected.model,
        selected.effort,
      );
    } else if (dynamicEfforts.isEmpty) {
      routerModelId = selected.model;
    } else if (dynamicEfforts.contains(selected.effort)) {
      routerModelId = '${selected.model}-${selected.effort}';
    } else {
      throw StateError(
        '선택한 난이도(${selected.effort})를 Router 모델(${selected.model})에서 사용할 수 없습니다.',
      );
    }
    final normalizedPriority = (accountPriorityOrder ?? const <String>[])
        .map((id) => id.trim())
        .where((id) => id.isNotEmpty)
        .toList(growable: false);
    return ForAiTaskRoutingConfig(
      defaultModel: defaultModel,
      defaultEffort: defaultEffort,
      enableSpecialScenario: enableSpecialScenario,
      specialScenarioModel: specialScenarioModel,
      specialScenarioEffort: specialScenarioEffort,
      selectedModelLabel: selected.model,
      selectedEffort: selected.effort,
      isSpecialScenario: selected.isSpecial,
      runCounter: runCounter,
      accountRouterModelSelection: routerModelId,
      accountId: accountId?.trim().isEmpty == true ? null : accountId?.trim(),
      accountPriorityOrder: List<String>.unmodifiable(normalizedPriority),
      routerPriorityRevision: routerPriorityRevision,
      enableAccountFallback: enableAccountFallback,
      autoRecoverPrimaryAccount: autoRecoverPrimaryAccount,
      savedRouterModels: List<String>.unmodifiable(
        routerModelEffortLevels.keys,
      ),
      preferredModelOrder: kAntigravityPreferredModelFamilies,
    );
  }
}

/// Per-task model priority and account-chain configuration attached to
/// OnlyChat (port 8899) execution requests.
class ForAiTaskRoutingConfig {
  const ForAiTaskRoutingConfig({
    required this.defaultModel,
    required this.defaultEffort,
    required this.enableSpecialScenario,
    required this.specialScenarioModel,
    required this.specialScenarioEffort,
    required this.selectedModelLabel,
    required this.selectedEffort,
    required this.isSpecialScenario,
    this.runCounter,
    this.accountRouterModelSelection,
    this.accountId,
    this.accountPriorityOrder = const <String>[],
    this.routerPriorityRevision,
    this.enableAccountFallback = true,
    this.autoRecoverPrimaryAccount = true,
    this.savedRouterModels = const <String>[],
    this.preferredModelOrder = kAntigravityPreferredModelFamilies,
  });

  final String defaultModel;
  final String defaultEffort;
  final bool enableSpecialScenario;
  final String specialScenarioModel;
  final String specialScenarioEffort;
  final String selectedModelLabel;
  final String selectedEffort;
  final bool isSpecialScenario;
  final int? runCounter;
  final String? accountRouterModelSelection;
  final String? accountId;
  final List<String> accountPriorityOrder;
  final int? routerPriorityRevision;
  final bool enableAccountFallback;
  final bool autoRecoverPrimaryAccount;
  final List<String> savedRouterModels;
  final List<String> preferredModelOrder;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'schemaVersion': 1,
    'defaultModel': defaultModel,
    'defaultEffort': defaultEffort,
    'enableSpecialScenario': enableSpecialScenario,
    'specialScenarioModel': specialScenarioModel,
    'specialScenarioEffort': specialScenarioEffort,
    'selectedModelLabel': selectedModelLabel,
    'selectedEffort': selectedEffort,
    'isSpecialScenario': isSpecialScenario,
    if (runCounter != null) 'runCounter': runCounter,
    if (accountRouterModelSelection != null &&
        accountRouterModelSelection!.trim().isNotEmpty)
      'accountRouterModelSelection': accountRouterModelSelection,
    if (accountId != null && accountId!.isNotEmpty) 'accountId': accountId,
    if (accountPriorityOrder.isNotEmpty)
      'accountPriorityOrder': accountPriorityOrder,
    if (routerPriorityRevision != null)
      'routerPriorityRevision': routerPriorityRevision,
    'enableAccountFallback': enableAccountFallback,
    'autoRecoverPrimaryAccount': autoRecoverPrimaryAccount,
    if (savedRouterModels.isNotEmpty) 'savedRouterModels': savedRouterModels,
    if (preferredModelOrder.isNotEmpty)
      'preferredModelOrder': preferredModelOrder,
  };
}

class ForAiModelSettingsService {
  ForAiModelSettingsService._();

  static Future<void> _runCounterTail = Future<void>.value();

  // Keep the original unscoped key for signed-out settings. Authenticated
  // settings use a separate key so one Blue Cloud account cannot affect another.
  static const String prefsKey = 'for_ai_model_settings_v1';

  static String prefsKeyForAccount(String accountId) {
    final normalized = accountId.trim();
    if (normalized.isEmpty) {
      throw ArgumentError.value(accountId, 'accountId', 'must not be empty');
    }
    return '${prefsKey}_account_${Uri.encodeComponent(normalized)}';
  }

  static String runCounterPrefsKey({String? accountId}) {
    final settingsKey = accountId == null
        ? prefsKey
        : prefsKeyForAccount(accountId);
    return '${settingsKey}_run_count';
  }

  static Future<ForAiModelSettings> load({
    String? accountId,
    SharedPreferences? prefs,
  }) async {
    final sp = prefs ?? await SharedPreferences.getInstance();
    final key = accountId == null ? prefsKey : prefsKeyForAccount(accountId);
    final raw = sp.getString(key);
    if (raw == null || raw.trim().isEmpty) {
      return const ForAiModelSettings();
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return ForAiModelSettings.fromJson(Map<String, dynamic>.from(decoded));
      }
    } catch (_) {}
    return const ForAiModelSettings();
  }

  static Future<void> save(
    ForAiModelSettings settings, {
    String? accountId,
    SharedPreferences? prefs,
  }) async {
    final sp = prefs ?? await SharedPreferences.getInstance();
    final key = accountId == null ? prefsKey : prefsKeyForAccount(accountId);
    await sp.setString(key, jsonEncode(settings.toJson()));
  }

  static Future<String?> nextAccountRouterModelSelectionForRun({
    String? accountId,
    SharedPreferences? prefs,
  }) async {
    final config = await nextTaskRoutingForRun(
      accountId: accountId,
      prefs: prefs,
    );
    return config.accountRouterModelSelection;
  }

  /// Atomically advances the per-account run counter and returns the full
  /// per-task model priority + account-chain routing snapshot for OnlyChat.
  static Future<ForAiTaskRoutingConfig> nextTaskRoutingForRun({
    String? accountId,
    List<String>? accountPriorityOrder,
    int? routerPriorityRevision,
    SharedPreferences? prefs,
  }) {
    final routing = _runCounterTail.then((_) async {
      final sp = prefs ?? await SharedPreferences.getInstance();
      final settings = await load(accountId: accountId, prefs: sp);
      final key = runCounterPrefsKey(accountId: accountId);
      final runCounter = (sp.getInt(key) ?? 0) + 1;
      if (!await sp.setInt(key, runCounter)) {
        throw StateError('For AI 모델 실행 횟수를 저장하지 못했습니다.');
      }
      return settings.buildTaskRoutingForRun(
        runCounter: runCounter,
        accountId: accountId,
        accountPriorityOrder: accountPriorityOrder,
        routerPriorityRevision: routerPriorityRevision,
      );
    });
    _runCounterTail = routing.then<void>((_) {}, onError: (_, _) {});
    return routing;
  }
}
