import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:memo_squares/data/for_ai_note_store.dart';
import 'package:memo_squares/services/blue_cloud_sync_service.dart';
import 'package:memo_squares/services/for_ai_model_settings_service.dart';
import 'package:memo_squares/services/for_ai_onlychat_bridge.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'nextTaskRoutingForRun + readCachedRouterPriority captures per-task model priority and account order',
    () async {
      final accountId = 'user-123';
      final priorityKey = BlueCloudSyncService.routerPriorityCacheKey(accountId);
      final runCountKey = ForAiModelSettingsService.runCounterPrefsKey(
        accountId: accountId,
      );
      SharedPreferences.setMockInitialValues({
        'bluecloud_cloud_user_id': accountId,
        runCountKey: 9,
        priorityKey: jsonEncode({
          'accountId': accountId,
          '_rev': 7,
          'accountIds': ['acc-backup', 'acc-primary'],
          'updatedAt': '2026-12-07T08:00:00Z',
          'deviceId': 'mac-test',
        }),
      });
      final prefs = await SharedPreferences.getInstance();
      await ForAiModelSettingsService.save(
        const ForAiModelSettings(
          defaultModel: 'Gemini 4 Hydrogen',
          defaultEffort: 'medium',
          enableSpecialScenario: true,
          specialScenarioModel: 'GPT-6 Luna',
          specialScenarioEffort: 'high',
        ),
        accountId: accountId,
        prefs: prefs,
      );

      final cachedPriority =
          await BlueCloudSyncService.readCachedRouterPriority(
            accountId: accountId,
            prefs: prefs,
          );
      expect(cachedPriority, isNotNull);
      expect(cachedPriority!.accountIds, ['acc-backup', 'acc-primary']);
      expect(cachedPriority.revision, 7);

      final taskRouting = await ForAiModelSettingsService.nextTaskRoutingForRun(
        accountId: accountId,
        accountPriorityOrder: cachedPriority.accountIds,
        routerPriorityRevision: cachedPriority.revision,
        prefs: prefs,
      );
      expect(taskRouting.isSpecialScenario, isTrue);
      expect(taskRouting.runCounter, 10);
      expect(taskRouting.accountRouterModelSelection, 'gpt-6-luna');
      expect(taskRouting.accountPriorityOrder, ['acc-backup', 'acc-primary']);
      expect(taskRouting.routerPriorityRevision, 7);

      final json = taskRouting.toJson();
      expect(json['accountRouterModelSelection'], 'gpt-6-luna');
      expect(json['accountPriorityOrder'], ['acc-backup', 'acc-primary']);
      expect(json['routerPriorityRevision'], 7);
      expect(json['isSpecialScenario'], isTrue);
    },
  );

  test(
    'resolveAccountChainModel honors per-task accountPriorityOrder over default chain rank',
    () {
      final resolution = ForAiOnlyChatBridge.resolveAccountChainModel(
        {
          'revision': 12,
          'thresholdPercent': 10,
          'accounts': [
            {
              'id': 'acc-primary',
              'rank': 1,
              'enabled': true,
              'provider': 'antigravity-cli',
              'model': 'gemini-4-hydrogen-medium',
              'remainingPercent': 90,
              'availability': 'available',
            },
            {
              'id': 'acc-backup',
              'rank': 2,
              'enabled': true,
              'provider': 'chatgpt-plan',
              'model': 'gpt-6-luna',
              'remainingPercent': 80,
              'availability': 'available',
            },
          ],
        },
        accountPriorityOrder: const ['acc-backup', 'acc-primary'],
      );

      expect(resolution.accountId, 'acc-backup');
      expect(resolution.selectedModel, 'gpt-6-luna');
      expect(resolution.selectedRank, 1);
    },
  );

  test(
    'sendFeedbackNote attaches per-task taskRouting and accountPriorityOrder to OnlyChat 8899 ingest and paired feedback',
    () async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});

      final ingestItems = <Map<String, dynamic>>[];
      final pairedPayloads = <Map<String, dynamic>>[];

      final mockClient = MockClient((request) async {
        if (request.url.port == 8899 && request.url.path == '/api/status') {
          return http.Response(
            jsonEncode({'ok': true, 'service': 'onlychat'}),
            200,
          );
        }
        if (request.url.port == 8899 &&
            request.url.path == '/api/v1/account-chain') {
          return http.Response(
            jsonEncode({
              'revision': 5,
              'thresholdPercent': 10,
              'accounts': [
                {
                  'id': 'acc-primary',
                  'rank': 1,
                  'enabled': true,
                  'provider': 'antigravity-cli',
                  'model': 'gemini-4-hydrogen-medium',
                  'remainingPercent': 90,
                  'availability': 'available',
                },
                {
                  'id': 'acc-backup',
                  'rank': 2,
                  'enabled': true,
                  'provider': 'chatgpt-plan',
                  'model': 'gpt-6-luna',
                  'remainingPercent': 85,
                  'availability': 'available',
                },
              ],
            }),
            200,
          );
        }
        if (request.url.port == 8899 &&
            request.url.path == '/api/forai-feedback/ingest') {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          final items = (body['items'] as List).cast<Map<String, dynamic>>();
          ingestItems.addAll(items);
          return http.Response(
            jsonEncode({
              'ok': true,
              'added': 1,
              'coalesced': 0,
              'pendingCount': 1,
              'dispatch': {'started': true, 'runId': 'run-per-task-1'},
            }),
            200,
          );
        }
        if (request.url.port == 8899 &&
            request.url.path == '/api/integrations/for-ai/feedback') {
          pairedPayloads.add(jsonDecode(request.body) as Map<String, dynamic>);
          return http.Response(
            jsonEncode({
              'ok': true,
              'taskId': 'task-per-task-2',
              'status': 'running',
            }),
            202,
          );
        }
        return http.Response('not found', 404);
      });

      final bridge = ForAiOnlyChatBridge(
        client: mockClient,
        overrideEndpoint: 'http://127.0.0.1:8899',
        overrideRouterEndpoint: 'http://127.0.0.1:8899',
      );
      await bridge.saveIngressToken('ocf_test_token_1234567890abcdef');

      const taskRouting = ForAiTaskRoutingConfig(
        defaultModel: 'Gemini 4 Hydrogen',
        defaultEffort: 'medium',
        enableSpecialScenario: false,
        specialScenarioModel: 'Claude Opus 4.6',
        specialScenarioEffort: 'high',
        selectedModelLabel: 'Gemini 4 Hydrogen',
        selectedEffort: 'medium',
        isSpecialScenario: false,
        runCounter: 1,
        accountPriorityOrder: ['acc-backup', 'acc-primary'],
        routerPriorityRevision: 7,
      );

      final now = DateTime.now();
      final note = ForAiNote(
        id: 'note-per-task-1',
        title: 'Per-Task Routing Test',
        body: 'Verify per-task routing reaches OnlyChat 8899.',
        createdAt: now,
        updatedAt: now,
      );

      final receipt1 = await bridge.sendFeedbackNote(
        note: note,
        taskRouting: taskRouting,
      );
      expect(receipt1.ok, isTrue);
      expect(receipt1.selectedModel, 'gpt-6-luna');
      expect(ingestItems, hasLength(1));
      final sentIngest = ingestItems.single;
      expect(sentIngest['accountPriorityOrder'], ['acc-backup', 'acc-primary']);
      expect(sentIngest['accountRouterModelSelection'], 'gpt-6-luna');
      expect(sentIngest['selectedAccountId'], 'acc-backup');
      final sentTaskRouting = sentIngest['taskRouting'] as Map<String, dynamic>;
      expect(sentTaskRouting['onlyChatPort'], 8899);
      expect(sentTaskRouting['routerPriorityRevision'], 7);
      expect(sentTaskRouting['selectedAccountId'], 'acc-backup');
      expect(sentTaskRouting['accountPriorityOrder'], [
        'acc-backup',
        'acc-primary',
      ]);
      expect(
        (sentTaskRouting['selectedRoute'] as Map<String, dynamic>)['accountId'],
        'acc-backup',
      );
    },
  );

  test(
    'resolveAccountChainModel preserves Antigravity Hydrogen -> Sonnet preference in automatic and fallback modes',
    () {
      final hydrogenResolution = ForAiOnlyChatBridge.resolveAccountChainModel({
        'revision': 20,
        'thresholdPercent': 10,
        'accounts': [
          {
            'id': 'acc-antigravity-1',
            'rank': 1,
            'enabled': true,
            'provider': 'antigravity-cli',
            'remainingPercent': 85,
            'availability': 'available',
            'models': [
              {'id': 'claude-opus-5-5-high'},
              {'id': 'claude-sonnet-5-5-medium'},
              {'id': 'gemini-4-hydrogen-medium'},
            ],
          },
        ],
      });

      expect(hydrogenResolution.selectedModel, 'gemini-4-hydrogen-medium');
      expect(hydrogenResolution.accountId, 'acc-antigravity-1');

      final sonnetFallbackResolution =
          ForAiOnlyChatBridge.resolveAccountChainModel({
            'revision': 21,
            'thresholdPercent': 10,
            'accounts': [
              {
                'id': 'acc-antigravity-2',
                'rank': 1,
                'enabled': true,
                'provider': 'antigravity-cli',
                'remainingPercent': 70,
                'availability': 'available',
                'models': [
                  {'id': 'claude-opus-5-5-high'},
                  {'id': 'claude-sonnet-5-5-medium'},
                  {'id': 'gemini-4-neon-low'},
                ],
              },
            ],
          });

      expect(sonnetFallbackResolution.selectedModel, 'claude-sonnet-5-5-medium');
      expect(sonnetFallbackResolution.accountId, 'acc-antigravity-2');
    },
  );

  test(
    'sendFeedbackNote automatically loads saved For AI model settings, model list, and cached account priority when taskRouting is omitted',
    () async {
      const accountId = 'user-auto-wire';
      final priorityKey = BlueCloudSyncService.routerPriorityCacheKey(accountId);
      SharedPreferences.setMockInitialValues({
        'bluecloud_cloud_user_id': accountId,
        priorityKey: jsonEncode({
          'accountId': accountId,
          '_rev': 11,
          'accountIds': ['acc-second', 'acc-first'],
          'updatedAt': '2026-12-14T03:00:00Z',
          'deviceId': 'mac-test',
        }),
      });
      FlutterSecureStorage.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      await ForAiModelSettingsService.save(
        const ForAiModelSettings(
          defaultModel: kForAiAutomaticRouterModel,
          defaultEffort: 'medium',
          routerModelEffortLevels: <String, List<String>>{
            'gemini-4-hydrogen': <String>['low', 'medium', 'high'],
            'claude-sonnet-5-5': <String>['medium', 'high'],
          },
        ),
        accountId: accountId,
        prefs: prefs,
      );

      final ingestItems = <Map<String, dynamic>>[];
      final mockClient = MockClient((request) async {
        if (request.url.port == 8899 && request.url.path == '/api/status') {
          return http.Response(
            jsonEncode({'ok': true, 'service': 'onlychat'}),
            200,
          );
        }
        if (request.url.port == 8899 &&
            request.url.path == '/api/v1/account-chain') {
          return http.Response(
            jsonEncode({
              'revision': 11,
              'thresholdPercent': 10,
              'accounts': [
                {
                  'id': 'acc-first',
                  'rank': 1,
                  'enabled': true,
                  'provider': 'antigravity-cli',
                  'remainingPercent': 90,
                  'availability': 'available',
                  'models': [
                    {'id': 'claude-opus-5-5-high'},
                  ],
                },
                {
                  'id': 'acc-second',
                  'rank': 2,
                  'enabled': true,
                  'provider': 'antigravity-cli',
                  'remainingPercent': 75,
                  'availability': 'available',
                  'models': [
                    {'id': 'claude-opus-5-5-high'},
                    {'id': 'claude-sonnet-5-5-medium'},
                    {'id': 'gemini-4-hydrogen-medium'},
                  ],
                },
              ],
            }),
            200,
          );
        }
        if (request.url.port == 8899 &&
            request.url.path == '/api/forai-feedback/ingest') {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          ingestItems.addAll((body['items'] as List).cast<Map<String, dynamic>>());
          return http.Response(
            jsonEncode({
              'ok': true,
              'added': 1,
              'coalesced': 0,
              'pendingCount': 1,
              'dispatch': {'started': true, 'runId': 'run-auto-1'},
            }),
            200,
          );
        }
        return http.Response('not found', 404);
      });

      final bridge = ForAiOnlyChatBridge(
        client: mockClient,
        overrideEndpoint: 'http://127.0.0.1:8899',
      );
      await bridge.saveIngressToken('ocf_test_token_value_for_unit_test_1234567890');

      final now = DateTime.now();
      final receipt = await bridge.sendFeedbackNote(
        note: ForAiNote(
          id: 'note-auto-wire-1',
          title: 'Auto Wire Test',
          body: 'Verify saved settings & priority reach AIEB and OnlyChat.',
          createdAt: now,
          updatedAt: now,
        ),
      );

      expect(receipt.ok, isTrue);
      expect(receipt.selectedModel, 'gemini-4-hydrogen-medium');
      expect(ingestItems, hasLength(1));
      final sent = ingestItems.single;
      expect(sent['accountPriorityOrder'], ['acc-second', 'acc-first']);
      expect(sent['accountRouterModelSelection'], 'gemini-4-hydrogen-medium');
      final sentTaskRouting = sent['taskRouting'] as Map<String, dynamic>;
      expect(sentTaskRouting['routerPriorityRevision'], 11);
      expect(sentTaskRouting['savedRouterModels'], [
        'gemini-4-hydrogen',
        'claude-sonnet-5-5',
      ]);
      expect(
        sentTaskRouting['preferredModelOrder'],
        kAntigravityPreferredModelFamilies,
      );
      expect(
        (sentTaskRouting['selectedRoute'] as Map<String, dynamic>)['accountId'],
        'acc-second',
      );
    },
  );
}
