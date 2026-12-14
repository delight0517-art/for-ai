import 'package:flutter_test/flutter_test.dart';
import 'package:memo_squares/services/for_ai_model_settings_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('ForAiModelSettingsService', () {
    test('reads current router models and routes using available effort ids', () {
      final options = ForAiRouterModelOption.fromAccountChain({
        'accounts': [
          {
            'models': [
              {'id': 'gemini-4-neon-low', 'name': 'Gemini 4 Neon (Low)'},
              {'id': 'gemini-4-neon-medium', 'name': 'Gemini 4 Neon (Medium)'},
              {'id': 'gpt-6.2-sol', 'name': 'GPT-6.2-Sol'},
            ],
          },
        ],
      });
      final neon = options.singleWhere((option) => option.modelId == 'gemini-4-neon');
      expect(neon.label, 'Gemini 4 Neon');
      expect(neon.effortLevels, ['low', 'medium']);
      final settings = ForAiModelSettings(
        defaultModel: neon.modelId,
        defaultEffort: 'medium',
        routerModelEffortLevels: {neon.modelId: neon.effortLevels},
      );
      expect(settings.buildTaskRoutingForRun().accountRouterModelSelection, 'gemini-4-neon-medium');
      final noEffort = settings.copyWith(
        defaultModel: 'gpt-6.2-sol',
        routerModelEffortLevels: {'gpt-6.2-sol': const <String>[]},
      );
      expect(noEffort.buildTaskRoutingForRun().accountRouterModelSelection, 'gpt-6.2-sol');
    });

    test('exposes full Antigravity model catalog and persists settings', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      expect(
        kAntigravityModelCatalog,
        containsAll(<String>[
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
        ]),
      );

      const custom = ForAiModelSettings(
        defaultModel: 'Gemini 4 Hydrogen',
        defaultEffort: 'low',
        enableSpecialScenario: true,
        specialScenarioModel: 'Claude Opus 4.6',
        specialScenarioEffort: 'high',
      );
      await ForAiModelSettingsService.save(custom);
      final loaded = await ForAiModelSettingsService.load();
      expect(loaded.defaultModel, 'Gemini 4 Hydrogen');
      expect(loaded.defaultEffort, 'low');
      expect(loaded.enableSpecialScenario, isTrue);
      expect(loaded.specialScenarioModel, 'Claude Opus 5.5');
      expect(loaded.specialScenarioEffort, 'high');

      // Run 9 uses default; run 10 uses 10/1 special scenario model.
      expect(loaded.resolveForRun(runCounter: 9).isSpecial, isFalse);
      expect(loaded.resolveForRun(runCounter: 9).model, 'Gemini 4 Hydrogen');
      expect(loaded.resolveForRun(runCounter: 10).isSpecial, isTrue);
      expect(loaded.resolveForRun(runCounter: 10).model, 'Claude Opus 5.5');
      expect(
        loaded.accountRouterModelSelectionForRun(runCounter: 9),
        'gemini-4-hydrogen-low',
      );
      expect(
        loaded.accountRouterModelSelectionForRun(runCounter: 10),
        'claude-opus-5-5-high',
      );
    });

    test('defaults to Only Chat automatic Router priority and fallback', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final loaded = await ForAiModelSettingsService.load();

      expect(loaded.defaultModel, kForAiAutomaticRouterModel);
      expect(loaded.accountRouterModelSelectionForRun(), isNull);
      expect(isForAiOnlyChatModelSupported(kForAiAutomaticRouterModel), isTrue);
    });

    test('sends explicit GPT-6 Luna as the exact Router model id', () {
      const settings = ForAiModelSettings(
        defaultModel: 'GPT-6 Luna',
        defaultEffort: 'high',
      );

      expect(isForAiOnlyChatModelSupported('GPT-6 Luna'), isTrue);
      expect(supportsForAiModelEffort('GPT-6 Luna'), isFalse);
      expect(settings.accountRouterModelSelectionForRun(), 'gpt-6-luna');
    });

    test('routes all current Antigravity model families and effort variants', () {
      const carbon = ForAiModelSettings(
        defaultModel: 'Gemini 4 Carbon',
        defaultEffort: 'medium',
      );
      const opus = ForAiModelSettings(
        defaultModel: 'Claude Opus 5.5',
        defaultEffort: 'high',
      );
      const orchestrator = ForAiModelSettings(
        defaultModel: 'Orchestrator (Carbon)',
        defaultEffort: 'high',
      );
      expect(carbon.accountRouterModelSelectionForRun(), 'gemini-4-carbon-medium');
      expect(opus.accountRouterModelSelectionForRun(), 'claude-opus-5-5-high');
      expect(orchestrator.accountRouterModelSelectionForRun(), 'gemini-pro-orchestrator');
      expect(supportsForAiModelEffort('Orchestrator (Carbon)'), isFalse);
      expect(isForAiStaticRouterModelId('gemini-4-carbon'), isTrue);
      expect(
        ForAiModelSettings.fromJson({
          'specialScenarioModel': 'Claude Opus 4.6',
        }).specialScenarioModel,
        'Claude Opus 5.5',
      );
    });

    test(
      'selects the special model on every tenth account-scoped send',
      () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final prefs = await SharedPreferences.getInstance();
      const settings = ForAiModelSettings(
        defaultModel: 'GPT-6 Luna',
        enableSpecialScenario: true,
        specialScenarioModel: 'Gemini 4 Hydrogen',
        specialScenarioEffort: 'low',
      );
      await ForAiModelSettingsService.save(
        settings,
        accountId: 'account-a',
        prefs: prefs,
      );
      await ForAiModelSettingsService.save(
        settings,
        accountId: 'account-b',
        prefs: prefs,
      );

      final accountARuns = await Future.wait(
        List<Future<String?>>.generate(
          10,
          (_) => ForAiModelSettingsService.nextAccountRouterModelSelectionForRun(
            accountId: 'account-a',
            prefs: prefs,
          ),
        ),
      );
      expect(accountARuns.take(9), everyElement('gpt-6-luna'));
      expect(accountARuns[9], 'gemini-4-hydrogen-low');
      expect(
        await ForAiModelSettingsService.nextAccountRouterModelSelectionForRun(
          accountId: 'account-b',
          prefs: prefs,
        ),
        'gpt-6-luna',
      );
      expect(
        await ForAiModelSettingsService.nextAccountRouterModelSelectionForRun(
          accountId: 'account-a',
          prefs: prefs,
        ),
        'gpt-6-luna',
      );
      expect(
        prefs.getInt(
          ForAiModelSettingsService.runCounterPrefsKey(accountId: 'account-a'),
        ),
        11,
      );
      expect(
        prefs.getInt(
          ForAiModelSettingsService.runCounterPrefsKey(accountId: 'account-b'),
        ),
        1,
      );
      },
    );

    test('keeps authenticated settings separate by account', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final prefs = await SharedPreferences.getInstance();
      await ForAiModelSettingsService.save(
        const ForAiModelSettings(defaultModel: 'Gemini 4 Carbon'),
        accountId: 'account/a',
        prefs: prefs,
      );
      await ForAiModelSettingsService.save(
        const ForAiModelSettings(defaultModel: 'Orchestrator (Argon)'),
        accountId: 'account-b',
        prefs: prefs,
      );

      expect(
        (await ForAiModelSettingsService.load(
          accountId: 'account/a',
          prefs: prefs,
        )).defaultModel,
        'Gemini 4 Carbon',
      );
      expect(
        (await ForAiModelSettingsService.load(
          accountId: 'account-b',
          prefs: prefs,
        )).defaultModel,
        'Orchestrator (Argon)',
      );
      expect(
        (await ForAiModelSettingsService.load(prefs: prefs)).defaultModel,
        kForAiAutomaticRouterModel,
      );
      expect(prefs.getString(ForAiModelSettingsService.prefsKey), isNull);
    });

    test('preserves signed-out settings without assigning them to an account', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      await ForAiModelSettingsService.save(
        const ForAiModelSettings(defaultModel: 'Gemini 4 Hydrogen'),
      );

      expect(
        (await ForAiModelSettingsService.load()).defaultModel,
        'Gemini 4 Hydrogen',
      );
      expect(
        (await ForAiModelSettingsService.load(accountId: 'account-a'))
            .defaultModel,
        kForAiAutomaticRouterModel,
      );
    });

    test('rejects an empty authenticated account identifier', () async {
      await expectLater(
        ForAiModelSettingsService.load(accountId: '  '),
        throwsArgumentError,
      );
    });

    test('does not silently route a model with no Router mapping', () {
      expect(
        () => const ForAiModelSettings(defaultModel: 'GPT-5.4')
            .accountRouterModelSelectionForRun(),
        throwsStateError,
      );
    });

    test('persists fallback and auto-recovery policy in settings and task routing', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      const custom = ForAiModelSettings(
        defaultModel: kForAiAutomaticRouterModel,
        enableAccountFallback: false,
        autoRecoverPrimaryAccount: false,
      );
      await ForAiModelSettingsService.save(custom, accountId: 'account-policy');
      final loaded = await ForAiModelSettingsService.load(
        accountId: 'account-policy',
      );
      expect(loaded.enableAccountFallback, isFalse);
      expect(loaded.autoRecoverPrimaryAccount, isFalse);

      final taskRouting = await ForAiModelSettingsService.nextTaskRoutingForRun(
        accountId: 'account-policy',
      );
      expect(taskRouting.enableAccountFallback, isFalse);
      expect(taskRouting.autoRecoverPrimaryAccount, isFalse);
      expect(taskRouting.toJson()['enableAccountFallback'], isFalse);
      expect(taskRouting.toJson()['autoRecoverPrimaryAccount'], isFalse);
    });

    test('normalizes and persists mobile aiebRouterEndpoint', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      expect(
        ForAiModelSettings.normalizeAiebRouterEndpoint(
          ' HTTP://192.168.0.10:18880/ ',
        ),
        'http://192.168.0.10:18880',
      );
      expect(
        ForAiModelSettings.normalizeAiebRouterEndpoint(
          'https://aieb.my-mac.ts.net',
        ),
        'https://aieb.my-mac.ts.net',
      );
      expect(
        ForAiModelSettings.normalizeAiebRouterEndpoint('ftp://192.168.0.10:18880'),
        isNull,
      );
      expect(
        ForAiModelSettings.normalizeAiebRouterEndpoint(
          'http://user:pass@192.168.0.10:18880',
        ),
        isNull,
      );
      expect(
        ForAiModelSettings.normalizeAiebRouterEndpoint(
          'http://192.168.0.10:18880/extra',
        ),
        isNull,
      );

      const saved = ForAiModelSettings(
        aiebRouterEndpoint: 'http://192.168.0.10:18880',
      );
      await ForAiModelSettingsService.save(saved, accountId: 'ios-user');
      final loaded = await ForAiModelSettingsService.load(
        accountId: 'ios-user',
      );
      expect(loaded.aiebRouterEndpoint, 'http://192.168.0.10:18880');

      final cleared = loaded.copyWith(clearAiebRouterEndpoint: true);
      expect(cleared.aiebRouterEndpoint, isNull);
    });
  });
}
