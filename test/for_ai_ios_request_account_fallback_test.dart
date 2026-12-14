import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:memo_squares/data/for_ai_account_storage.dart';
import 'package:memo_squares/services/blue_cloud_sync_service.dart';
import 'package:memo_squares/services/for_ai_model_settings_service.dart';
import 'package:memo_squares/services/for_ai_onlychat_bridge.dart';
import 'package:memo_squares/ui/for_ai_request_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(cancelForAiFeedbackRetryTimer);

  test(
    'applyFreshAccountChainToSubmission skips authentication_required via aieb, falls back to available, and recovers when normalized',
    () async {
      const accountId = 'ios-user-1';
      SharedPreferences.setMockInitialValues(<String, Object>{
        'bluecloud_token': 'test-token',
        'bluecloud_cloud_user_id': accountId,
      });
      final prefs = await SharedPreferences.getInstance();
      await ForAiModelSettingsService.save(
        const ForAiModelSettings(
          defaultModel: kForAiAutomaticRouterModel,
          aiebRouterEndpoint: 'http://192.168.0.50:18880',
          enableAccountFallback: true,
          autoRecoverPrimaryAccount: true,
        ),
        accountId: accountId,
        prefs: prefs,
      );

      var rank1AuthRequired = true;
      final mockClient = MockClient((request) async {
        if (request.url.toString() ==
            'http://192.168.0.50:18880/api/v1/account-chain') {
          return http.Response(
            jsonEncode(<String, Object>{
              'apiVersion': 1,
              'revision': rank1AuthRequired ? 97 : 98,
              'thresholdPercent': 10,
              'accounts': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'yena',
                  'rank': 1,
                  'enabled': true,
                  'provider': 'chatgpt-plan',
                  'model': 'gpt-6-luna',
                  'remainingPercent': null,
                  'availability': rank1AuthRequired
                      ? 'authentication_required'
                      : 'available',
                },
                <String, Object?>{
                  'id': 'antigravity-google',
                  'rank': 2,
                  'enabled': true,
                  'provider': 'antigravity-cli',
                  'model': 'gemini-4-hydrogen-low',
                  'remainingPercent': null,
                  'availability': 'available',
                },
              ],
            }),
            200,
          );
        }
        return http.Response('{}', 404);
      });

      final bridge = ForAiOnlyChatBridge(client: mockClient);
      final syncService = BlueCloudSyncService(client: mockClient);

      final firstTaskRouting = await ForAiModelSettingsService.nextTaskRoutingForRun(
        accountId: accountId,
        prefs: prefs,
      );
      final firstSubmission = <String, dynamic>{
        'kind': 'feature_request',
        'taskRouting': firstTaskRouting.toJson(),
      };
      await applyFreshAccountChainToSubmission(
        firstSubmission,
        accountId: accountId,
        prefs: prefs,
        routerBridge: bridge,
        syncService: syncService,
      );

      expect(
        firstSubmission['accountRouterModelSelection'],
        'gemini-4-hydrogen-low',
      );
      expect(firstSubmission['selectedAccountId'], 'antigravity-google');
      final firstRoute = firstSubmission['selectedRoute'] as Map<String, dynamic>;
      expect(firstRoute['isFallback'], isTrue);
      expect(firstRoute['recovered'], isFalse);
      expect(
        firstRoute['reason'],
        'fallback_after_authentication_required',
      );
      expect(
        (firstRoute['skippedAccounts'] as List).single['accountId'],
        'yena',
      );

      // Rank 1 normalizes back to available -> automatic recovery.
      rank1AuthRequired = false;
      final secondTaskRouting = await ForAiModelSettingsService.nextTaskRoutingForRun(
        accountId: accountId,
        prefs: prefs,
      );
      final secondSubmission = <String, dynamic>{
        'kind': 'feature_request',
        'taskRouting': secondTaskRouting.toJson(),
      };
      await applyFreshAccountChainToSubmission(
        secondSubmission,
        accountId: accountId,
        prefs: prefs,
        routerBridge: bridge,
        syncService: syncService,
      );

      expect(secondSubmission['accountRouterModelSelection'], 'gpt-6-luna');
      expect(secondSubmission['selectedAccountId'], 'yena');
      final secondRoute =
          secondSubmission['selectedRoute'] as Map<String, dynamic>;
      expect(secondRoute['isFallback'], isFalse);
      expect(secondRoute['recovered'], isTrue);
      expect(secondRoute['reason'], 'recovered_to_primary_rank');
    },
  );

  test(
    'applyFreshAccountChainToSubmission falls back to Blue Cloud priority snapshot on mobile when aieb is unconfigured',
    () async {
      const accountId = 'ios-user-cloud-only';
      SharedPreferences.setMockInitialValues(<String, Object>{
        'bluecloud_token': 'test-token',
        'bluecloud_cloud_user_id': accountId,
      });
      final prefs = await SharedPreferences.getInstance();

      var primaryAuthRequired = true;
      final mockClient = MockClient((request) async {
        if (request.url.path == '/api/cloud-state/for_ai_router_priority_v1') {
          return http.Response(
            jsonEncode(<String, Object>{
              'state': <String, Object>{
                '_rev': primaryAuthRequired ? 10 : 11,
                'accountIds': <String>['yena', 'antigravity-backup'],
                'accounts': <Map<String, Object?>>[
                  <String, Object?>{
                    'id': 'yena',
                    'rank': 1,
                    'model': 'gpt-6-luna',
                    'provider': 'chatgpt-plan',
                    'availability': primaryAuthRequired
                        ? 'authentication_required'
                        : 'available',
                    'remainingPercent': null,
                    'enabled': true,
                  },
                  <String, Object?>{
                    'id': 'antigravity-backup',
                    'rank': 2,
                    'model': 'gemini-4-hydrogen-low',
                    'provider': 'antigravity-cli',
                    'availability': 'available',
                    'remainingPercent': null,
                    'enabled': true,
                  },
                ],
              },
            }),
            200,
          );
        }
        return http.Response('{}', 500);
      });

      final syncService = BlueCloudSyncService(client: mockClient);
      final taskRouting = await ForAiModelSettingsService.nextTaskRoutingForRun(
        accountId: accountId,
        prefs: prefs,
      );
      final submission = <String, dynamic>{
        'kind': 'feature_request',
        'taskRouting': taskRouting.toJson(),
      };

      await applyFreshAccountChainToSubmission(
        submission,
        accountId: accountId,
        prefs: prefs,
        syncService: syncService,
        isDesktopOverride: false,
      );

      expect(
        submission['accountRouterModelSelection'],
        'gemini-4-hydrogen-low',
      );
      expect(submission['selectedAccountId'], 'antigravity-backup');
      expect((submission['selectedRoute'] as Map)['isFallback'], isTrue);

      // Next run after Blue Cloud snapshot shows rank 1 normalized.
      primaryAuthRequired = false;
      final recoveredSubmission = <String, dynamic>{
        'kind': 'feature_request',
        'taskRouting': taskRouting.toJson(),
      };
      await applyFreshAccountChainToSubmission(
        recoveredSubmission,
        accountId: accountId,
        prefs: prefs,
        syncService: syncService,
        isDesktopOverride: false,
      );

      expect(recoveredSubmission['accountRouterModelSelection'], 'gpt-6-luna');
      expect(recoveredSubmission['selectedAccountId'], 'yena');
      expect((recoveredSubmission['selectedRoute'] as Map)['recovered'], isTrue);
      expect(
        (recoveredSubmission['selectedRoute'] as Map)['isFallback'],
        isFalse,
      );
    },
  );

  test(
    'retryForAiFeedbackOutbox re-checks latest account-chain right before submit and recovers when rank 1 normalizes',
    () async {
      const accountId = 'ios-outbox-recover';
      final outboxKey = forAiAccountStorageKey(
        'for_ai_feedback_outbox_v1',
        accountId,
      );
      SharedPreferences.setMockInitialValues(<String, Object>{
        'bluecloud_token': 'test-token',
        'bluecloud_cloud_user_id': accountId,
      });
      final prefs = await SharedPreferences.getInstance();
      await ForAiModelSettingsService.save(
        const ForAiModelSettings(
          defaultModel: kForAiAutomaticRouterModel,
          aiebRouterEndpoint: 'http://192.168.0.50:18880',
          enableAccountFallback: true,
          autoRecoverPrimaryAccount: true,
        ),
        accountId: accountId,
        prefs: prefs,
      );

      // Seed outbox as if queued while rank 1 was authentication_required (fallback to rank 2).
      var rank1AuthRequired = true;
      final mockClient = MockClient((request) async {
        if (request.url.toString() ==
            'http://192.168.0.50:18880/api/v1/account-chain') {
          return http.Response(
            jsonEncode(<String, Object>{
              'apiVersion': 1,
              'revision': rank1AuthRequired ? 100 : 101,
              'accounts': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'yena',
                  'rank': 1,
                  'enabled': true,
                  'provider': 'chatgpt-plan',
                  'model': 'gpt-6-luna',
                  'availability': rank1AuthRequired
                      ? 'authentication_required'
                      : 'available',
                },
                <String, Object?>{
                  'id': 'antigravity-google',
                  'rank': 2,
                  'enabled': true,
                  'provider': 'antigravity-cli',
                  'model': 'gemini-4-hydrogen-low',
                  'availability': 'available',
                },
              ],
            }),
            200,
          );
        }
        return http.Response('{}', 404);
      });

      final bridge = ForAiOnlyChatBridge(client: mockClient);
      final syncService = BlueCloudSyncService(client: mockClient);
      final taskRouting = await ForAiModelSettingsService.nextTaskRoutingForRun(
        accountId: accountId,
        prefs: prefs,
      );
      final queuedRow = <String, dynamic>{
        'appId': 'for_ai',
        'kind': 'feature_request',
        'message': 'Queued request',
        'clientSubmissionId': 'sub-outbox-recover-1',
        'requiresAuth': true,
        'taskRouting': taskRouting.toJson(),
      };
      await applyFreshAccountChainToSubmission(
        queuedRow,
        accountId: accountId,
        prefs: prefs,
        routerBridge: bridge,
        syncService: syncService,
      );
      expect(queuedRow['accountRouterModelSelection'], 'gemini-4-hydrogen-low');
      await prefs.setString(outboxKey, jsonEncode(<Object>[queuedRow]));

      // Now rank 1 recovers before outbox retry fires!
      rank1AuthRequired = false;
      Map<String, dynamic>? submittedPayload;

      await http.runWithClient(
        () => retryForAiFeedbackOutbox(
          routerBridge: bridge,
          syncService: syncService,
        ),
        () => MockClient((request) async {
          if (request.url.path == '/api/feedback/submit') {
            submittedPayload =
                jsonDecode(request.body) as Map<String, dynamic>;
            return http.Response('{"ok":true,"id":"ack-1"}', 200);
          }
          return http.Response('{}', 404);
        }),
      );

      expect(submittedPayload, isNotNull);
      expect(submittedPayload!['accountRouterModelSelection'], 'gpt-6-luna');
      expect(submittedPayload!['selectedAccountId'], 'yena');
      final submittedRoute =
          submittedPayload!['selectedRoute'] as Map<String, dynamic>;
      expect(submittedRoute['recovered'], isTrue);
      expect(submittedRoute['isFallback'], isFalse);
      expect(jsonDecode(prefs.getString(outboxKey)!), isEmpty);
    },
  );

  test(
    'retryForAiFeedbackOutbox refreshes older queued rows even when skipping newly refreshed submissionId',
    () async {
      const accountId = 'ios-outbox-skip-new';
      final outboxKey = forAiAccountStorageKey(
        'for_ai_feedback_outbox_v1',
        accountId,
      );
      SharedPreferences.setMockInitialValues(<String, Object>{
        'bluecloud_token': 'test-token',
        'bluecloud_cloud_user_id': accountId,
      });
      final prefs = await SharedPreferences.getInstance();
      await ForAiModelSettingsService.save(
        const ForAiModelSettings(
          defaultModel: kForAiAutomaticRouterModel,
          aiebRouterEndpoint: 'http://192.168.0.50:18880',
          enableAccountFallback: true,
          autoRecoverPrimaryAccount: true,
        ),
        accountId: accountId,
        prefs: prefs,
      );

      var rank1AuthRequired = true;
      var accountChainFetches = 0;
      final mockClient = MockClient((request) async {
        if (request.url.toString() ==
            'http://192.168.0.50:18880/api/v1/account-chain') {
          accountChainFetches++;
          return http.Response(
            jsonEncode(<String, Object>{
              'apiVersion': 1,
              'revision': rank1AuthRequired ? 100 : 101,
              'accounts': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'yena',
                  'rank': 1,
                  'enabled': true,
                  'provider': 'chatgpt-plan',
                  'model': 'gpt-6-luna',
                  'availability': rank1AuthRequired
                      ? 'authentication_required'
                      : 'available',
                },
                <String, Object?>{
                  'id': 'antigravity-google',
                  'rank': 2,
                  'enabled': true,
                  'provider': 'antigravity-cli',
                  'model': 'gemini-4-hydrogen-low',
                  'availability': 'available',
                },
              ],
            }),
            200,
          );
        }
        return http.Response('{}', 404);
      });

      final bridge = ForAiOnlyChatBridge(client: mockClient);
      final syncService = BlueCloudSyncService(client: mockClient);
      final taskRouting = await ForAiModelSettingsService.nextTaskRoutingForRun(
        accountId: accountId,
        prefs: prefs,
      );

      final olderRow = <String, dynamic>{
        'appId': 'for_ai',
        'kind': 'feature_request',
        'message': 'Older queued request',
        'clientSubmissionId': 'sub-older-1',
        'requiresAuth': true,
        'taskRouting': taskRouting.toJson(),
      };
      await applyFreshAccountChainToSubmission(
        olderRow,
        accountId: accountId,
        prefs: prefs,
        routerBridge: bridge,
        syncService: syncService,
      );
      expect(olderRow['accountRouterModelSelection'], 'gemini-4-hydrogen-low');

      // Rank 1 recovers before a new request is submitted.
      rank1AuthRequired = false;
      final newerRow = <String, dynamic>{
        'appId': 'for_ai',
        'kind': 'feature_request',
        'message': 'Newer request',
        'clientSubmissionId': 'sub-newer-2',
        'requiresAuth': true,
        'taskRouting': taskRouting.toJson(),
      };
      await applyFreshAccountChainToSubmission(
        newerRow,
        accountId: accountId,
        prefs: prefs,
        routerBridge: bridge,
        syncService: syncService,
      );
      expect(newerRow['accountRouterModelSelection'], 'gpt-6-luna');
      await prefs.setString(outboxKey, jsonEncode(<Object>[olderRow, newerRow]));

      final fetchesBeforeFlush = accountChainFetches;
      final submittedPayloads = <Map<String, dynamic>>[];

      await http.runWithClient(
        () => retryForAiFeedbackOutbox(
          skipRefreshSubmissionIds: const <String>{'sub-newer-2'},
          routerBridge: bridge,
          syncService: syncService,
        ),
        () => MockClient((request) async {
          if (request.url.path == '/api/feedback/submit') {
            submittedPayloads.add(
              jsonDecode(request.body) as Map<String, dynamic>,
            );
            return http.Response('{"ok":true,"id":"ack-1"}', 200);
          }
          return http.Response('{}', 404);
        }),
      );

      expect(submittedPayloads, hasLength(2));
      // Only the older row triggered an account-chain re-fetch; the newer row was skipped.
      expect(accountChainFetches - fetchesBeforeFlush, 1);
      expect(submittedPayloads[0]['clientSubmissionId'], 'sub-older-1');
      expect(submittedPayloads[0]['accountRouterModelSelection'], 'gpt-6-luna');
      expect(submittedPayloads[0]['selectedAccountId'], 'yena');
      expect(
        (submittedPayloads[0]['selectedRoute'] as Map<String, dynamic>)['isFallback'],
        isFalse,
      );
      expect(submittedPayloads[1]['clientSubmissionId'], 'sub-newer-2');
      expect(submittedPayloads[1]['accountRouterModelSelection'], 'gpt-6-luna');
    },
  );
}
