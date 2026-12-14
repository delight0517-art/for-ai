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
    'resolveAccountChainModel skips authentication_required and quota_limited and selects lower-rank available model with null quota',
    () {
      final resolution = ForAiOnlyChatBridge.resolveAccountChainModel({
        'revision': 97,
        'thresholdPercent': 10,
        'accounts': [
          {
            'id': 'yena',
            'rank': 1,
            'enabled': true,
            'provider': 'chatgpt-plan',
            'model': 'gpt-6-luna',
            'remainingPercent': null,
            'quotaThrottled': false,
            'availability': 'authentication_required',
          },
          {
            'id': 'antigravity-google',
            'rank': 2,
            'enabled': true,
            'provider': 'antigravity-cli',
            'model': 'gemini-4-hydrogen-medium',
            'remainingPercent': 0,
            'quotaThrottled': true,
            'availability': 'quota_limited',
          },
          {
            'id': 'antigravity-backup',
            'rank': 3,
            'enabled': true,
            'provider': 'antigravity-cli',
            'model': 'gemini-4-hydrogen-low',
            'remainingPercent': null,
            'quotaThrottled': false,
            'availability': 'available',
          },
        ],
      });

      expect(resolution.hasChainData, isTrue);
      expect(resolution.selectedModel, 'gemini-4-hydrogen-low');
      expect(resolution.accountId, 'antigravity-backup');
      expect(resolution.selectedRank, 3);
      expect(resolution.isFallback, isTrue);
      expect(resolution.recovered, isFalse);
      expect(resolution.allUnavailable, isFalse);
      expect(resolution.reason, 'fallback_after_authentication_required');
      expect(resolution.skippedAccounts.length, 2);
      expect(
        resolution.skippedAccounts.map((e) => e.reason).toList(),
        ['authentication_required', 'quota_limited'],
      );
    },
  );

  test(
    'resolveAccountChainModel treats numeric quota below threshold as ineligible while keeping null quota eligible',
    () {
      final resolution = ForAiOnlyChatBridge.resolveAccountChainModel({
        'revision': 113,
        'thresholdPercent': 10,
        'accounts': [
          {
            'id': 'low-quota',
            'rank': 1,
            'enabled': true,
            'provider': 'antigravity-cli',
            'model': 'gemini-4-hydrogen-medium',
            'remainingPercent': 2,
            'quotaThrottled': false,
            'availability': 'available',
          },
          {
            'id': 'null-quota-ready',
            'rank': 2,
            'enabled': true,
            'provider': 'local-openai-compatible',
            'model': 'qwen2.5:3b',
            'remainingPercent': null,
            'quotaThrottled': false,
            'availability': 'available',
          },
        ],
      });

      expect(resolution.selectedModel, 'qwen2.5:3b');
      expect(resolution.isFallback, isTrue);
      expect(resolution.skippedAccounts.single.reason, 'quota_below_threshold');
    },
  );

  test(
    'resolveAccountChainModel reports allUnavailable when every rank is blocked and respects cooldown expiry',
    () {
      final now = DateTime.fromMillisecondsSinceEpoch(1796632000000);
      final blocked = ForAiOnlyChatBridge.resolveAccountChainModel(
        {
          'revision': 113,
          'thresholdPercent': 10,
          'accounts': [
            {
              'id': 'yena',
              'rank': 1,
              'enabled': true,
              'provider': 'chatgpt-plan',
              'model': 'gpt-6-luna',
              'remainingPercent': 0,
              'quotaThrottled': true,
              'availability': 'quota_limited',
            },
            {
              'id': 'rk',
              'rank': 2,
              'enabled': true,
              'provider': 'chatgpt-plan',
              'model': 'gpt-6-luna',
              'remainingPercent': null,
              'quotaThrottled': false,
              'availability': 'authentication_required',
            },
            {
              'id': 'ollama-local',
              'rank': 3,
              'enabled': true,
              'provider': 'local-openai-compatible',
              'model': 'qwen2.5:3b',
              'remainingPercent': null,
              'quotaThrottled': false,
              'availability': 'available',
              'localAi': {'cooldownUntil': 1796632927504},
            },
          ],
        },
        now: now,
      );

      expect(blocked.hasChainData, isTrue);
      expect(blocked.allUnavailable, isTrue);
      expect(blocked.reason, 'all_chain_accounts_unavailable');
      expect(blocked.skippedAccounts.length, 3);
      expect(blocked.skippedAccounts.last.reason, 'local_ai_cooldown');

      // After cooldownUntil passes, rank 3 recovers automatically.
      final afterCooldown = ForAiOnlyChatBridge.resolveAccountChainModel(
        {
          'revision': 113,
          'thresholdPercent': 10,
          'accounts': [
            {
              'id': 'yena',
              'rank': 1,
              'enabled': true,
              'provider': 'chatgpt-plan',
              'model': 'gpt-6-luna',
              'remainingPercent': 0,
              'quotaThrottled': true,
              'availability': 'quota_limited',
            },
            {
              'id': 'ollama-local',
              'rank': 3,
              'enabled': true,
              'provider': 'local-openai-compatible',
              'model': 'qwen2.5:3b',
              'remainingPercent': null,
              'quotaThrottled': false,
              'availability': 'available',
              'localAi': {'cooldownUntil': 1796632927504},
            },
          ],
        },
        now: DateTime.fromMillisecondsSinceEpoch(1796632927505),
      );
      expect(afterCooldown.allUnavailable, isFalse);
      expect(afterCooldown.selectedModel, 'qwen2.5:3b');
      expect(afterCooldown.isFallback, isTrue);
    },
  );

  test(
    'sendFeedbackNote fetches GET /api/v1/account-chain, falls back on authentication_required, and recovers when rank 1 recovers',
    () async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});

      var rank1AuthRequired = true;
      final sentItems = <Map<String, dynamic>>[];

      final mockClient = MockClient((request) async {
        if (request.method == 'GET' &&
            request.url.path == '/api/v1/account-chain') {
          return http.Response(
            jsonEncode({
              'apiVersion': 1,
              'revision': rank1AuthRequired ? 97 : 98,
              'thresholdPercent': 10,
              'accounts': [
                {
                  'id': 'yena',
                  'rank': 1,
                  'enabled': true,
                  'provider': 'chatgpt-plan',
                  'model': 'gpt-6-luna',
                  'remainingPercent': null,
                  'quotaThrottled': false,
                  'availability': rank1AuthRequired
                      ? 'authentication_required'
                      : 'available',
                },
                {
                  'id': 'antigravity-google',
                  'rank': 2,
                  'enabled': true,
                  'provider': 'antigravity-cli',
                  'model': 'gemini-4-hydrogen-medium',
                  'remainingPercent': null,
                  'quotaThrottled': false,
                  'availability': 'available',
                },
              ],
            }),
            200,
          );
        }
        if (request.method == 'POST' &&
            request.url.path == '/api/forai-feedback/ingest') {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          sentItems.add((body['items'] as List).single as Map<String, dynamic>);
          return http.Response(
            jsonEncode({
              'ok': true,
              'added': 1,
              'coalesced': 0,
              'pendingCount': 1,
              'dispatch': {'started': true, 'runId': 'run-chain'},
            }),
            200,
          );
        }
        return http.Response('Not Found', 404);
      });

      final bridge = ForAiOnlyChatBridge(
        client: mockClient,
        overrideEndpoint: 'http://127.0.0.1:8899',
        overrideRouterEndpoint: 'http://127.0.0.1:18880',
      );
      await bridge.saveIngressToken(
        'ocf_test_token_value_for_unit_test_1234567890',
      );

      final now = DateTime.parse('2026-12-07T08:30:00Z');
      final note = ForAiNote(
        id: 'note-chain-1',
        title: 'Account Chain Fallback Test',
        body: 'Verify fallback and recovery via /api/v1/account-chain.',
        createdAt: now,
        updatedAt: now,
      );

      // 1st run: rank 1 (gpt-6-luna) is authentication_required -> fallback to rank 2.
      final firstReceipt = await bridge.sendFeedbackNote(
        note: note,
        explicitSend: true,
        accountRouterModelSelection: 'gpt-6-luna',
      );
      expect(firstReceipt.selectedModel, 'gemini-4-hydrogen-medium');
      expect(firstReceipt.routeReason, 'fallback_after_authentication_required');
      expect(
        sentItems.first['accountRouterModelSelection'],
        'gemini-4-hydrogen-medium',
      );
      expect(
        (sentItems.first['selectedRoute'] as Map)['isFallback'],
        isTrue,
      );

      // 2nd run: rank 1 (gpt-6-luna) recovers -> automatically switches back.
      rank1AuthRequired = false;
      final secondReceipt = await bridge.sendFeedbackNote(
        note: note,
        explicitSend: true,
        accountRouterModelSelection: 'gpt-6-luna',
      );
      expect(secondReceipt.selectedModel, 'gpt-6-luna');
      expect(secondReceipt.routeReason, 'recovered_to_preferred_model');
      expect(sentItems.last['accountRouterModelSelection'], 'gpt-6-luna');
      expect((sentItems.last['selectedRoute'] as Map)['recovered'], isTrue);
      expect((sentItems.last['selectedRoute'] as Map)['isFallback'], isFalse);
    },
  );

  test(
    'resolveAccountChainRoute falls back to OnlyChat /api/status accountRouter when /api/v1/account-chain is 404',
    () async {
      var rank1QuotaLimited = true;
      final mockClient = MockClient((request) async {
        if (request.url.path == '/api/v1/account-chain') {
          return http.Response('Not Found', 404);
        }
        if (request.url.path == '/api/status') {
          return http.Response(
            jsonEncode({
              'ok': true,
              'accountRouter': {
                'revision': 114,
                'thresholdPercent': 10,
                'accounts': [
                  {
                    'id': 'yena',
                    'rank': 1,
                    'enabled': true,
                    'provider': 'chatgpt-plan',
                    'model': 'gpt-6-luna',
                    'remainingPercent': rank1QuotaLimited ? 0 : 80,
                    'quotaThrottled': rank1QuotaLimited,
                    'availability': rank1QuotaLimited
                        ? 'quota_limited'
                        : 'available',
                  },
                  {
                    'id': 'ollama-local',
                    'rank': 2,
                    'enabled': true,
                    'provider': 'local-openai-compatible',
                    'model': 'qwen2.5:3b',
                    'remainingPercent': null,
                    'quotaThrottled': false,
                    'availability': 'available',
                  },
                ],
              },
            }),
            200,
          );
        }
        return http.Response('Not Found', 404);
      });

      final bridge = ForAiOnlyChatBridge(
        client: mockClient,
        overrideEndpoint: 'http://127.0.0.1:8899',
        overrideRouterEndpoint: 'http://127.0.0.1:18880',
      );
      const endpoint = OnlyChatRuntimeEndpoint(
        url: 'http://127.0.0.1:8899',
        port: 8899,
        version: 'test',
      );

      final fallbackRes = await bridge.resolveAccountChainRoute(
        onlyChatEndpoint: endpoint,
      );
      expect(fallbackRes.selectedModel, 'qwen2.5:3b');
      expect(fallbackRes.isFallback, isTrue);
      expect(fallbackRes.reason, 'fallback_after_quota_limited');

      rank1QuotaLimited = false;
      final recoveredRes = await bridge.resolveAccountChainRoute(
        onlyChatEndpoint: endpoint,
      );
      expect(recoveredRes.selectedModel, 'gpt-6-luna');
      expect(recoveredRes.isFallback, isFalse);
      expect(recoveredRes.recovered, isTrue);
      expect(recoveredRes.reason, 'recovered_to_primary_rank');
    },
  );

  test(
    'sendFeedbackNote honors allowFallback=false and autoRecover=false settings from taskRouting',
    () async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});

      var rank1AuthRequired = true;
      final sentItems = <Map<String, dynamic>>[];

      final mockClient = MockClient((request) async {
        if (request.method == 'GET' &&
            request.url.path == '/api/v1/account-chain') {
          return http.Response(
            jsonEncode({
              'apiVersion': 1,
              'revision': rank1AuthRequired ? 120 : 121,
              'thresholdPercent': 10,
              'accounts': [
                {
                  'id': 'yena',
                  'rank': 1,
                  'enabled': true,
                  'provider': 'chatgpt-plan',
                  'model': 'gpt-6-luna',
                  'remainingPercent': null,
                  'quotaThrottled': false,
                  'availability': rank1AuthRequired
                      ? 'authentication_required'
                      : 'available',
                },
                {
                  'id': 'antigravity-google',
                  'rank': 2,
                  'enabled': true,
                  'provider': 'antigravity-cli',
                  'model': 'gemini-4-hydrogen-medium',
                  'remainingPercent': 90,
                  'quotaThrottled': false,
                  'availability': 'available',
                },
              ],
            }),
            200,
          );
        }
        if (request.method == 'POST' &&
            request.url.path == '/api/forai-feedback/ingest') {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          sentItems.add((body['items'] as List).single as Map<String, dynamic>);
          return http.Response(
            jsonEncode({
              'ok': true,
              'added': 1,
              'coalesced': 0,
              'pendingCount': 1,
              'dispatch': {'started': true, 'runId': 'run-policy'},
            }),
            200,
          );
        }
        return http.Response('Not Found', 404);
      });

      final bridge = ForAiOnlyChatBridge(
        client: mockClient,
        overrideEndpoint: 'http://127.0.0.1:8899',
        overrideRouterEndpoint: 'http://127.0.0.1:18880',
      );
      await bridge.saveIngressToken(
        'ocf_test_token_value_for_unit_test_1234567890',
      );

      final now = DateTime.parse('2026-12-14T03:00:00Z');
      final note = ForAiNote(
        id: 'note-policy-1',
        title: 'Fallback & Recovery Policy Test',
        body: 'Verify fallback/recovery flags reach OnlyChat.',
        createdAt: now,
        updatedAt: now,
      );

      // With fallback disabled, rank 1 failure does not fall back to rank 2.
      final noFallbackRouting = const ForAiModelSettings(
        defaultModel: 'GPT-6 Luna',
        enableAccountFallback: false,
        autoRecoverPrimaryAccount: false,
      ).buildTaskRoutingForRun(runCounter: 1);
      final blockedReceipt = await bridge.sendFeedbackNote(
        note: note,
        taskRouting: noFallbackRouting,
      );
      expect(blockedReceipt.selectedModel, 'gpt-6-luna');
      expect(
        blockedReceipt.routeReason,
        'fallback_disabled_authentication_required',
      );
      expect(
        (sentItems.last['selectedRoute'] as Map)['allUnavailable'],
        isTrue,
      );
      expect(
        (sentItems.last['taskRouting'] as Map)['enableAccountFallback'],
        isFalse,
      );

      // With fallback enabled and autoRecover disabled, rank 2 remains sticky after rank 1 recovers.
      final stickyRouting = const ForAiModelSettings(
        defaultModel: 'GPT-6 Luna',
        enableAccountFallback: true,
        autoRecoverPrimaryAccount: false,
      ).buildTaskRoutingForRun(runCounter: 2);
      final fallbackReceipt = await bridge.sendFeedbackNote(
        note: note,
        taskRouting: stickyRouting,
      );
      expect(fallbackReceipt.selectedModel, 'gemini-4-hydrogen-medium');
      expect(
        fallbackReceipt.routeReason,
        'fallback_after_authentication_required',
      );

      rank1AuthRequired = false;
      final stickyReceipt = await bridge.sendFeedbackNote(
        note: note,
        taskRouting: stickyRouting,
      );
      expect(stickyReceipt.selectedModel, 'gemini-4-hydrogen-medium');
      expect(
        stickyReceipt.routeReason,
        'fallback_sticky_auto_recover_disabled',
      );
      expect((sentItems.last['selectedRoute'] as Map)['isFallback'], isTrue);
      expect((sentItems.last['selectedRoute'] as Map)['recovered'], isFalse);
      expect(
        (sentItems.last['taskRouting'] as Map)['autoRecoverPrimaryAccount'],
        isFalse,
      );
    },
  );

  test(
    'normalizes auth_required/token_expired/authenticated=false and quota_exhausted variants safely',
    () {
      final resolution = ForAiOnlyChatBridge.resolveAccountChainModel({
        'revision': 200,
        'thresholdPercent': 10,
        'accounts': [
          {
            'id': 'acc-auth-flag',
            'rank': 1,
            'enabled': true,
            'provider': 'chatgpt-plan',
            'model': 'gpt-6-luna',
            'availability': 'available',
            'authenticated': false,
          },
          {
            'id': 'acc-token-expired',
            'rank': 2,
            'enabled': true,
            'provider': 'chatgpt-plan',
            'model': 'gpt-6-luna',
            'availability': 'token_expired',
          },
          {
            'id': 'acc-quota-exhausted',
            'rank': 3,
            'enabled': true,
            'provider': 'antigravity-cli',
            'model': 'gemini-4-hydrogen-high',
            'availability': 'quota_exhausted',
          },
          {
            'id': 'acc-healthy',
            'rank': 4,
            'enabled': true,
            'provider': 'antigravity-cli',
            'model': 'claude-sonnet-5-5-medium',
            'remainingPercent': null,
            'availability': 'available',
          },
        ],
      });

      expect(resolution.allUnavailable, isFalse);
      expect(resolution.isFallback, isTrue);
      expect(resolution.accountId, 'acc-healthy');
      expect(resolution.selectedModel, 'claude-sonnet-5-5-medium');
      expect(
        resolution.skippedAccounts.map((s) => s.reason).toList(),
        [
          'authentication_required',
          'authentication_required',
          'quota_limited',
        ],
      );
      expect(resolution.hasAuthenticationRequired, isTrue);

      final parsedStatus = ForAiRouterAccountStatus.fromJson({
        'id': 'acc-auth-flag',
        'availability': 'available',
        'authenticated': false,
      });
      expect(parsedStatus.availability, 'authentication_required');
      expect(parsedStatus.isEligible, isFalse);
    },
  );

  test(
    'sendFeedbackNote retries once with fallback account on runtime 429 quota_limited and recovers across bridge instances',
    () async {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});

      var rank1Quota = 80;
      var failRank1AtRuntime = true;
      final postedModels = <String?>[];

      final mockClient = MockClient((request) async {
        if (request.method == 'GET' &&
            request.url.path == '/api/v1/account-chain') {
          return http.Response(
            jsonEncode({
              'apiVersion': 1,
              'revision': 301,
              'thresholdPercent': 10,
              'accounts': [
                {
                  'id': 'primary-acc',
                  'rank': 1,
                  'enabled': true,
                  'provider': 'antigravity-cli',
                  'model': 'gemini-4-hydrogen-medium',
                  'remainingPercent': rank1Quota,
                  'quotaThrottled': false,
                  'availability': 'available',
                },
                {
                  'id': 'backup-acc',
                  'rank': 2,
                  'enabled': true,
                  'provider': 'antigravity-cli',
                  'model': 'claude-sonnet-5-5-medium',
                  'remainingPercent': 95,
                  'quotaThrottled': false,
                  'availability': 'available',
                },
              ],
            }),
            200,
          );
        }
        if (request.method == 'POST' &&
            request.url.path == '/api/forai-feedback/ingest') {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          final item = (body['items'] as List).single as Map<String, dynamic>;
          final model = item['accountRouterModelSelection']?.toString();
          postedModels.add(model);
          if (failRank1AtRuntime && model == 'gemini-4-hydrogen-medium') {
            return http.Response(
              jsonEncode({
                'ok': false,
                'errorCode': 'quota_limited',
                'error': 'Primary account quota exhausted at dispatch',
              }),
              429,
            );
          }
          return http.Response(
            jsonEncode({
              'ok': true,
              'added': 1,
              'coalesced': 0,
              'pendingCount': 1,
              'dispatch': {'started': true, 'runId': 'run-retry'},
            }),
            200,
          );
        }
        return http.Response('Not Found', 404);
      });

      final bridge1 = ForAiOnlyChatBridge(
        client: mockClient,
        overrideEndpoint: 'http://127.0.0.1:8899',
        overrideRouterEndpoint: 'http://127.0.0.1:18880',
      );
      await bridge1.saveIngressToken(
        'ocf_test_token_value_for_unit_test_1234567890',
      );

      final now = DateTime.parse('2026-12-14T04:00:00Z');
      final note = ForAiNote(
        id: 'note-runtime-fallback',
        title: 'Runtime Quota Fallback',
        body: 'Verify runtime 429 fallback retry and cross-instance recovery.',
        createdAt: now,
        updatedAt: now,
      );

      final fallbackReceipt = await bridge1.sendFeedbackNote(note: note);
      expect(postedModels, [
        'gemini-4-hydrogen-medium',
        'claude-sonnet-5-5-medium',
      ]);
      expect(fallbackReceipt.isFallback, isTrue);
      expect(fallbackReceipt.recovered, isFalse);
      expect(fallbackReceipt.selectedModel, 'claude-sonnet-5-5-medium');
      expect(fallbackReceipt.accountId, 'backup-acc');

      // Simulate new bridge instance after quota recovers on primary-acc.
      failRank1AtRuntime = false;
      rank1Quota = 75;
      final bridge2 = ForAiOnlyChatBridge(
        client: mockClient,
        overrideEndpoint: 'http://127.0.0.1:8899',
        overrideRouterEndpoint: 'http://127.0.0.1:18880',
      );
      final recoveredReceipt = await bridge2.sendFeedbackNote(note: note);
      expect(recoveredReceipt.isFallback, isFalse);
      expect(recoveredReceipt.recovered, isTrue);
      expect(recoveredReceipt.selectedModel, 'gemini-4-hydrogen-medium');
      expect(recoveredReceipt.accountId, 'primary-acc');
      expect(recoveredReceipt.routeReason, 'recovered_to_primary_rank');
    },
  );
}
