import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:app_bug_report/app_bug_report.dart' show AppBugReport;
import 'package:desktop_drop/desktop_drop.dart';
import 'package:memo_squares/services/bug_report.dart';
import 'package:memo_squares/ui/for_ai_request_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:memo_squares/data/for_ai_account_storage.dart';
import 'package:memo_squares/services/for_ai_model_settings_service.dart';

void main() {
  tearDown(cancelForAiFeedbackRetryTimer);

  test('rejects stale cloud session restore responses', () {
    expect(
      canApplyForAiCloudSessionResponse(requestRevision: 3, activeRevision: 4),
      isFalse,
    );
    expect(
      canApplyForAiCloudSessionResponse(requestRevision: 4, activeRevision: 4),
      isTrue,
    );
  });

  test('clears only the token that received an unauthorized response', () {
    expect(
      canClearForAiExpiredSession(
        requestRevision: 4,
        activeRevision: 5,
        requestToken: 'old-token',
        activeToken: 'old-token',
      ),
      isFalse,
    );
    expect(
      canClearForAiExpiredSession(
        requestRevision: 4,
        activeRevision: 4,
        requestToken: 'old-token',
        activeToken: 'new-token',
      ),
      isFalse,
    );
    expect(
      canClearForAiExpiredSession(
        requestRevision: 4,
        activeRevision: 4,
        requestToken: 'old-token',
        activeToken: 'old-token',
      ),
      isTrue,
    );
  });

  test('rejects cloud draft responses after an account switch', () {
    expect(
      canApplyForAiDraftResponse(
        requestAccountId: 'account-a',
        activeAccountId: 'account-b',
        storedAccountId: 'account-b',
      ),
      isFalse,
    );
    expect(
      canApplyForAiDraftResponse(
        requestAccountId: 'account-a',
        activeAccountId: 'account-a',
        storedAccountId: 'account-b',
      ),
      isFalse,
    );
    expect(
      canApplyForAiDraftResponse(
        requestAccountId: 'account-a',
        activeAccountId: 'account-a',
        storedAccountId: 'account-a',
      ),
      isTrue,
    );
  });

  testWidgets(
    'global debugger queues the report and stays on the current screen',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        'bluecloud_token': 'expired-test-token',
        'bluecloud_cloud_user_id': 'expired-test-account',
      });
      BugReport.pendingId = null;
      BugReport.latest.value = 'simulated crash details';
      await http.runWithClient(() async {
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: AppBugReport.navigatorKey,
            home: Scaffold(
              body: TextButton(
                onPressed: openForAiDiagnosticFeedback,
                child: const Text('Open debugger'),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open debugger'));
        await tester.pumpAndSettle();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 250)),
        );
        await tester.pumpAndSettle();
        expect(find.text('Open debugger'), findsOneWidget);
        expect(find.byType(ForAiRequestScreen), findsNothing);
        expect(BugReport.latest.value, isNull);
        final prefs = await SharedPreferences.getInstance();
        final outbox =
            jsonDecode(
                  prefs.getString(
                        'for_ai_feedback_outbox_v1_expired-test-account',
                      ) ??
                      '[]',
                )
                as List;
        expect(outbox, hasLength(1));
        expect(outbox.single['message'], 'simulated crash details');
        BugReport.latest.value = null;
        BugReport.pendingId = null;
        await tester.pumpWidget(const SizedBox.shrink());
      }, () => MockClient((_) async => http.Response('{}', 401)));
    },
  );

  testWidgets('late expired auth cannot clear a newer Blue Cloud login', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{
      'bluecloud_token': 'expired-token',
      'bluecloud_cloud_user_id': 'account-a',
    });
    final authStarted = Completer<void>();
    final authResponse = Completer<http.Response>();

    await http.runWithClient(
      () async {
        await tester.pumpWidget(const MaterialApp(home: ForAiRequestScreen()));
        await tester.pump();
        await tester.runAsync(() => authStarted.future);

        final loginButton = find.text('Blue Cloud');
        await tester.ensureVisible(loginButton);
        await tester.tap(loginButton);
        await tester.pumpAndSettle();
        final dialog = find.byType(AlertDialog).last;
        final loginFields = find.descendant(
          of: dialog,
          matching: find.byType(TextField),
        );
        await tester.enterText(loginFields.at(0), 'new-user');
        await tester.enterText(loginFields.at(1), 'test-password');
        await tester.tap(find.widgetWithText(FilledButton, '로그인'));
        await tester.pumpAndSettle();

        final prefs = await SharedPreferences.getInstance();
        expect(prefs.getString('bluecloud_token'), 'new-token');
        expect(prefs.getString('bluecloud_cloud_user_id'), 'account-b');

        authResponse.complete(http.Response('{}', 401));
        await tester.pumpAndSettle();
        expect(prefs.getString('bluecloud_token'), 'new-token');
        expect(prefs.getString('bluecloud_cloud_user_id'), 'account-b');
        await tester.pumpWidget(const SizedBox.shrink());
      },
      () => MockClient((request) async {
        if (request.url.path == '/api/auth/me') {
          if (!authStarted.isCompleted) authStarted.complete();
          return authResponse.future;
        }
        if (request.url.path == '/api/auth/login') {
          return http.Response(
            jsonEncode(<String, Object>{
              'token': 'new-token',
              'user': <String, String>{
                'cloudUserId': 'account-b',
                'username': 'new-user',
              },
            }),
            200,
          );
        }
        if (request.url.path == '/api/cloud-state/for_ai_draft_v1') {
          return http.Response('{"error":"not_configured"}', 503);
        }
        return http.Response('{}', 500);
      }),
    );
  });

  testWidgets('shows request submission and photo attachment controls', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const MaterialApp(home: ForAiRequestScreen()));
    await tester.pump();

    expect(find.text('사진 첨부'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Blue Cloud로 작업 요청 보내기'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Blue Cloud로 작업 요청 보내기'), findsOneWidget);
  });

  testWidgets(
    'shows sending state and stores a request immediately for outbox retry',
    (tester) async {
      const accountId = 'account-a';
      const targetId = 'phone';
      const outboxKey = 'for_ai_feedback_outbox_v1_account-a';
      SharedPreferences.setMockInitialValues(<String, Object>{
        'bluecloud_token': 'test-token',
        'bluecloud_cloud_user_id': accountId,
        'for_ai_target_devices_v1_account-a': jsonEncode(<Object>[
          <String, String>{'id': targetId, 'name': 'My iPhone'},
        ]),
        'for_ai_selected_target_device_v1_account-a': targetId,
      });
      final preferences = await SharedPreferences.getInstance();
      await ForAiModelSettingsService.save(
        const ForAiModelSettings(defaultModel: 'GPT-6 Luna'),
        accountId: accountId,
        prefs: preferences,
      );
      final submitResponse = Completer<http.Response>();
      var submitStarted = false;
      String? submittedModel;

      await http.runWithClient(
        () async {
          await tester.pumpWidget(
            const MaterialApp(home: ForAiRequestScreen()),
          );
          await tester.pumpAndSettle();
          await tester.enterText(find.byType(TextField).at(0), '빠른 요청');
          await tester.enterText(
            find.byType(TextField).at(1),
            '저장 후 바로 입력 화면으로 돌아와야 해요.',
          );
          await tester.scrollUntilVisible(
            find.text('Blue Cloud로 작업 요청 보내기'),
            300,
            scrollable: find.byType(Scrollable).first,
          );
          await tester.tap(find.text('Blue Cloud로 작업 요청 보내기'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('My iPhone'));
          await tester.pump();
          for (var i = 0; i < 8; i++) {
            await tester.pump();
          }
          expect(submitStarted, isTrue);
          expect(find.text('전송 중…'), findsOneWidget);

          final row =
              (jsonDecode(preferences.getString(outboxKey)!) as List).single
                  as Map<String, dynamic>;
          expect(row['title'], '빠른 요청');
          expect(row['message'], contains('저장 후 바로 입력 화면으로 돌아와야 해요.'));
          expect(row['accountRouterModelSelection'], 'gpt-6-luna');
          expect(submittedModel, 'gpt-6-luna');
          expect(row.containsKey('notBefore'), isFalse);
          submitResponse.complete(http.Response('{}', 503));
          await tester.pump();
          await tester.pumpAndSettle();
          expect(find.text('전송 중…'), findsNothing);
          await tester.drag(find.byType(ListView).first, const Offset(0, 1200));
          await tester.pumpAndSettle();
          expect(
            tester
                .widget<TextField>(find.byType(TextField).at(0))
                .controller!
                .text,
            '새 For AI 작업 요청',
          );
          expect(
            tester
                .widget<TextField>(find.byType(TextField).at(1))
                .controller!
                .text,
            isEmpty,
          );

          await tester.tap(find.byTooltip('전송 대기함'));
          await tester.pumpAndSettle();
          expect(find.text('전송 대기함'), findsOneWidget);
          expect(find.text('빠른 요청'), findsOneWidget);
          await tester.tap(find.byTooltip('대기 항목 삭제'));
          await tester.pumpAndSettle();
          expect(jsonDecode(preferences.getString(outboxKey)!), isEmpty);
          expect(find.text('전송 대기함'), findsOneWidget);
          await tester.pump(const Duration(seconds: 8));
          await tester.pumpAndSettle();
          await tester.pumpWidget(const SizedBox.shrink());
          cancelForAiFeedbackRetryTimer();
        },
        () => MockClient((request) async {
          if (request.url.path == '/api/auth/me') {
            return http.Response(
              jsonEncode(<String, Object>{
                'user': <String, String>{
                  'cloudUserId': accountId,
                  'username': 'tester',
                },
              }),
              200,
            );
          }
          if (request.url.path == '/api/cloud-state/for_ai_draft_v1') {
            return http.Response('{"error":"not_configured"}', 503);
          }
          if (request.url.path == '/api/feedback/submit') {
            submitStarted = true;
            submittedModel =
                (jsonDecode(request.body)
                        as Map<String, dynamic>)['accountRouterModelSelection']
                    as String?;
            return submitResponse.future;
          }
          return http.Response('{}', 500);
        }),
      );
    },
  );

  testWidgets('restores the local draft when the request screen is recreated', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const MaterialApp(home: ForAiRequestScreen()));
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField).at(0), '테스트 제목');
    await tester.enterText(find.byType(TextField).at(1), '테스트 요청 내용');
    await tester.tap(find.byTooltip('초안 저장'));
    await tester.pumpAndSettle();

    final prefs = await SharedPreferences.getInstance();
    final saved =
        jsonDecode(prefs.getString('for_ai_request_draft_v1')!)
            as Map<String, dynamic>;
    expect(saved['title'], '테스트 제목');
    expect(saved['body'], '테스트 요청 내용');
    expect(saved['images'], isEmpty);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(const MaterialApp(home: ForAiRequestScreen()));
    await tester.pumpAndSettle();

    expect(
      tester.widget<TextField>(find.byType(TextField).at(0)).controller!.text,
      '테스트 제목',
    );
    expect(
      tester.widget<TextField>(find.byType(TextField).at(1)).controller!.text,
      '테스트 요청 내용',
    );
  });

  testWidgets('keeps a draft edited and reverted while restoring the account', (
    tester,
  ) async {
    const originalTitle = '기기 초안 제목';
    const originalBody = '기기 초안 본문';
    SharedPreferences.setMockInitialValues(<String, Object>{
      'bluecloud_token': 'test-token',
      'bluecloud_cloud_user_id': 'account-a',
      'for_ai_request_draft_v1_account-a': jsonEncode(<String, Object>{
        'title': originalTitle,
        'body': originalBody,
        'images': <Object>[],
      }),
      'for_ai_request_draft_v1_account-b': jsonEncode(<String, Object>{
        'title': '다른 계정 서버 초안',
        'body': '인증 중 덮어쓰면 안 되는 내용',
        'images': <Object>[],
      }),
    });
    final authStarted = Completer<void>();
    final authResponse = Completer<http.Response>();

    await http.runWithClient(
      () async {
        await tester.pumpWidget(const MaterialApp(home: ForAiRequestScreen()));
        await tester.pump();
        await tester.runAsync(() => authStarted.future);

        final bodyField = tester.widget<TextField>(
          find.byType(TextField).at(1),
        );
        await tester.enterText(find.byType(TextField).at(1), '임시 편집 내용');
        await tester.enterText(find.byType(TextField).at(1), originalBody);
        expect(bodyField.controller!.text, originalBody);

        authResponse.complete(
          http.Response(
            jsonEncode(<String, Object>{
              'user': <String, String>{
                'cloudUserId': 'account-b',
                'username': 'tester',
              },
            }),
            200,
          ),
        );
        await tester.pump();
        await tester.pumpAndSettle();

        expect(
          tester
              .widget<TextField>(find.byType(TextField).at(0))
              .controller!
              .text,
          originalTitle,
        );
        expect(
          tester
              .widget<TextField>(find.byType(TextField).at(1))
              .controller!
              .text,
          originalBody,
        );
        await tester.pumpWidget(const SizedBox.shrink());
      },
      () => MockClient((request) async {
        if (request.url.path == '/api/auth/me') {
          if (!authStarted.isCompleted) authStarted.complete();
          return authResponse.future;
        }
        if (request.url.path == '/api/cloud-state/for_ai_draft_v1') {
          return http.Response('{"error":"not_configured"}', 503);
        }
        return http.Response('{}', 500);
      }),
    );
  });

  testWidgets(
    'autosaves typed drafts locally and flushes the last edit on close',
    (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'bluecloud_cloud_user_id': 'account-a',
      });
      await tester.pumpWidget(const MaterialApp(home: ForAiRequestScreen()));
      await tester.pumpAndSettle();

      await tester.enterText(find.byType(TextField).at(0), '자동 저장 제목');
      await tester.enterText(find.byType(TextField).at(1), '입력 중에도 로컬에 보존');
      await tester.pump(const Duration(milliseconds: 400));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );

      final prefs = await SharedPreferences.getInstance();
      final accountKey = forAiAccountStorageKey(
        'for_ai_request_draft_v1',
        'account-a',
      );
      var saved =
          jsonDecode(prefs.getString(accountKey)!) as Map<String, dynamic>;
      expect(saved['title'], '자동 저장 제목');
      expect(saved['body'], '입력 중에도 로컬에 보존');

      await tester.enterText(find.byType(TextField).at(1), '닫기 직전의 마지막 문장');
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );

      saved = jsonDecode(prefs.getString(accountKey)!) as Map<String, dynamic>;
      expect(saved['body'], '닫기 직전의 마지막 문장');
      expect(prefs.getString('for_ai_request_draft_v1'), isNull);
    },
  );

  testWidgets(
    'keeps the account draft when durable cloud storage is unavailable',
    (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'bluecloud_token': 'test-token',
        'bluecloud_cloud_user_id': 'account-a',
      });
      final requests = <Map<String, Object?>>[];

      await http.runWithClient(
        () async {
          await tester.pumpWidget(
            const MaterialApp(home: ForAiRequestScreen()),
          );
          await tester.pumpAndSettle();

          expect(
            find.text('Blue Cloud 영속 저장소가 준비될 때까지 기기 초안만 유지돼요.'),
            findsOneWidget,
          );
          await tester.enterText(find.byType(TextField).at(0), '보존할 제목');
          await tester.enterText(
            find.byType(TextField).at(1),
            '서버가 준비될 때까지 로컬 보존',
          );
          await tester.tap(find.byTooltip('초안 저장'));
          await tester.pumpAndSettle();

          final prefs = await SharedPreferences.getInstance();
          final raw = prefs.getString(
            forAiAccountStorageKey('for_ai_request_draft_v1', 'account-a'),
          );
          final saved = jsonDecode(raw!) as Map<String, dynamic>;
          expect(saved['title'], '보존할 제목');
          expect(saved['body'], '서버가 준비될 때까지 로컬 보존');
          expect(requests.any((r) => r['method'] == 'PUT'), isFalse);
        },
        () => MockClient((request) async {
          requests.add(<String, Object?>{
            'method': request.method,
            'path': request.url.path,
          });
          if (request.url.path == '/api/auth/me') {
            return http.Response(
              jsonEncode(<String, Object>{
                'user': <String, String>{
                  'cloudUserId': 'account-a',
                  'username': 'tester',
                },
              }),
              200,
            );
          }
          if (request.url.path == '/api/cloud-state/for_ai_draft_v1' &&
              request.method == 'GET') {
            return http.Response(
              jsonEncode(<String, String>{
                'error': 'draft_sync_storage_not_durable',
              }),
              503,
            );
          }
          return http.Response('{}', 500);
        }),
      );
    },
  );

  testWidgets('restores a text-only server draft with a bounded frame pump', (
    tester,
  ) async {
    const accountId = 'account-text-only-restore';
    SharedPreferences.setMockInitialValues(<String, Object>{
      'bluecloud_token': 'test-token',
      'bluecloud_cloud_user_id': accountId,
    });
    final draftRequests = <http.Request>[];

    await http.runWithClient(
      () async {
        await tester.pumpWidget(const MaterialApp(home: ForAiRequestScreen()));

        // Pump a finite number of frames. The screen owns periodic timers,
        // so waiting for global animation quiescence can hang this journey.
        for (var frame = 0; frame < 20; frame++) {
          await tester.pump(const Duration(milliseconds: 50));
          if (find.text('Blue Cloud 초안을 이 기기로 복원했어요.').evaluate().isNotEmpty) {
            break;
          }
        }

        expect(find.text('Blue Cloud 초안을 이 기기로 복원했어요.'), findsOneWidget);
        expect(
          tester
              .widget<TextField>(find.byType(TextField).at(0))
              .controller!
              .text,
          '복원된 텍스트 초안',
        );
        expect(
          tester
              .widget<TextField>(find.byType(TextField).at(1))
              .controller!
              .text,
          '이미지가 없는 서버 초안',
        );

        final prefs = await SharedPreferences.getInstance();
        final raw = prefs.getString(
          forAiAccountStorageKey('for_ai_request_draft_v1', accountId),
        );
        final saved = jsonDecode(raw!) as Map<String, dynamic>;
        expect(saved['title'], '복원된 텍스트 초안');
        expect(saved['body'], '이미지가 없는 서버 초안');
        expect(saved['images'], isEmpty);
        expect(
          draftRequests.where((request) => request.method == 'PUT'),
          isEmpty,
        );
        await tester.pumpWidget(const SizedBox.shrink());
      },
      () => MockClient((request) async {
        if (request.url.path == '/api/auth/me') {
          return http.Response(
            jsonEncode(<String, Object>{
              'user': <String, String>{
                'cloudUserId': accountId,
                'username': 'tester',
              },
            }),
            200,
          );
        }
        if (request.url.path == '/api/cloud-state/for_ai_draft_v1') {
          draftRequests.add(request);
          if (request.method == 'GET') {
            return http.Response(
              jsonEncode(<String, Object>{
                'state': <String, Object>{
                  '_rev': 3,
                  'title': '복원된 텍스트 초안',
                  'body': '이미지가 없는 서버 초안',
                  'images': <Object>[],
                },
              }),
              200,
            );
          }
        }
        return http.Response('{}', 404);
      }),
    );
  });

  testWidgets(
    'requires an explicit choice before replacing a conflicting draft',
    (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{
        'bluecloud_token': 'test-token',
        'bluecloud_cloud_user_id': 'account-a',
        'for_ai_request_draft_v1_account-a': jsonEncode(<String, Object>{
          'title': '이 기기 제목',
          'body': '이 기기 본문',
          'images': <Object>[],
        }),
      });
      final prefCheck = await SharedPreferences.getInstance();
      expect(
        prefCheck.getString(
          forAiAccountStorageKey('for_ai_request_draft_v1', 'account-a'),
        ),
        isNotNull,
      );
      final requests = <Map<String, Object?>>[];

      await http.runWithClient(
        () async {
          await tester.pumpWidget(
            const MaterialApp(home: ForAiRequestScreen()),
          );
          await tester.pumpAndSettle();

          expect(
            find.text('기기 초안과 서버 초안이 달라요. 유지할 내용을 선택해 주세요.'),
            findsOneWidget,
          );
          expect(find.text('서버 초안 불러오기'), findsOneWidget);
          expect(find.text('이 기기 초안 저장'), findsOneWidget);
          await tester.drag(find.byType(ListView).first, const Offset(0, -350));
          await tester.pumpAndSettle();
          await tester.tap(find.text('이 기기 초안 저장'));
          await tester.pumpAndSettle();

          final put = requests.singleWhere((r) => r['method'] == 'PUT');
          final payload =
              jsonDecode(put['body']! as String) as Map<String, dynamic>;
          expect(payload['_rev'], 7);
          expect(payload['title'], '이 기기 제목');
          expect(payload['body'], '이 기기 본문');
          expect(put['authorization'], 'Bearer test-token');
          expect(put['cloudApp'], 'for-ai');
          await tester.drag(find.byType(ListView).first, const Offset(0, 700));
          await tester.pumpAndSettle();
          expect(find.text('초안을 Blue Cloud에 저장했어요.'), findsOneWidget);
        },
        () => MockClient((request) async {
          final headers = <String, String>{
            for (final entry in request.headers.entries)
              entry.key.toLowerCase(): entry.value,
          };
          requests.add(<String, Object?>{
            'method': request.method,
            'path': request.url.path,
            'body': request.body,
            'authorization': headers['authorization'],
            'cloudApp': headers['x-cloud-app'],
          });
          if (request.url.path == '/api/auth/me') {
            return http.Response(
              jsonEncode(<String, Object>{
                'user': <String, String>{
                  'cloudUserId': 'account-a',
                  'username': 'tester',
                },
              }),
              200,
            );
          }
          if (request.url.path == '/api/cloud-state/for_ai_draft_v1' &&
              request.method == 'GET') {
            return http.Response(
              jsonEncode(<String, Object>{
                'state': <String, Object>{
                  '_rev': 7,
                  'title': '서버 제목',
                  'body': '서버 본문',
                  'images': <Object>[],
                },
              }),
              200,
              headers: <String, String>{
                'content-type': 'application/json; charset=utf-8',
              },
            );
          }
          if (request.url.path == '/api/cloud-state/for_ai_draft_v1' &&
              request.method == 'PUT') {
            return http.Response(
              jsonEncode(<String, Object>{'ok': true, 'rev': 8}),
              200,
            );
          }
          return http.Response('{}', 500);
        }),
      );
    },
  );

  testWidgets(
    'submitting a request clears text, images, local draft and synchronizes an empty draft to cloud',
    (tester) async {
      const accountId = 'account-submit-clear';
      const targetId = 'mac-worker';
      final requests = <Map<String, Object?>>[];
      SharedPreferences.setMockInitialValues(<String, Object>{
        'bluecloud_token': 'test-token',
        'bluecloud_cloud_user_id': accountId,
        'for_ai_target_devices_v1_$accountId': jsonEncode(<Object>[
          <String, String>{'id': targetId, 'name': 'My Mac'},
        ]),
        'for_ai_selected_target_device_v1_$accountId': targetId,
      });

      await http.runWithClient(
        () async {
          await tester.pumpWidget(
            const MaterialApp(home: ForAiRequestScreen()),
          );
          await tester.pumpAndSettle();
          await tester.enterText(find.byType(TextField).at(0), '제출 후 자동 정리');
          await tester.enterText(
            find.byType(TextField).at(1),
            '전송이 끝나면 텍스트와 사진이 깔끔하게 비워져야 해요.',
          );
          await tester.scrollUntilVisible(
            find.text('Blue Cloud로 작업 요청 보내기'),
            300,
            scrollable: find.byType(Scrollable).first,
          );
          await tester.tap(find.text('Blue Cloud로 작업 요청 보내기'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('My Mac'));
          await tester.pumpAndSettle();

          await tester.drag(find.byType(ListView).first, const Offset(0, 1200));
          await tester.pumpAndSettle();

          final titleField = tester.widget<TextField>(
            find.byType(TextField).at(0),
          );
          final bodyField = tester.widget<TextField>(
            find.byType(TextField).at(1),
          );
          expect(titleField.controller!.text, '새 For AI 작업 요청');
          expect(bodyField.controller!.text, isEmpty);

          final prefs = await SharedPreferences.getInstance();
          final localDraft =
              jsonDecode(prefs.getString('for_ai_request_draft_v1_$accountId')!)
                  as Map<String, dynamic>;
          expect(localDraft['title'], '새 For AI 작업 요청');
          expect(localDraft['body'], isEmpty);
          expect(localDraft['images'], isEmpty);

          final putRequests = requests
              .where((r) => r['method'] == 'PUT')
              .toList();
          expect(putRequests.isNotEmpty, isTrue);
          final putPayload =
              jsonDecode(putRequests.last['body']! as String)
                  as Map<String, dynamic>;
          expect(putPayload['title'], '새 For AI 작업 요청');
          expect(putPayload['body'], isEmpty);
          expect(putPayload['images'], isEmpty);

          await prefs.remove('for_ai_feedback_outbox_v1_$accountId');
          await tester.pump(const Duration(seconds: 8));
          await tester.pumpAndSettle();
          await tester.pumpWidget(const SizedBox.shrink());
          cancelForAiFeedbackRetryTimer();
        },
        () => MockClient((request) async {
          requests.add(<String, Object?>{
            'method': request.method,
            'path': request.url.path,
            'body': request.body,
          });
          if (request.url.path == '/api/auth/me') {
            return http.Response(
              jsonEncode(<String, Object>{
                'user': <String, String>{
                  'cloudUserId': accountId,
                  'username': 'tester',
                },
              }),
              200,
            );
          }
          if (request.url.path == '/api/cloud-state/for_ai_draft_v1') {
            return http.Response(
              jsonEncode(<String, Object>{'ok': true, 'rev': 1}),
              200,
            );
          }
          return http.Response('{}', 200);
        }),
      );
    },
  );

  testWidgets(
    'selecting 챙겨줘 tags request with [project:errand_radar] and auto-configures target device',
    (tester) async {
      const accountId = 'account-radar';
      const outboxKey = 'for_ai_feedback_outbox_v1_$accountId';
      SharedPreferences.setMockInitialValues(<String, Object>{
        'bluecloud_token': 'test-token',
        'bluecloud_cloud_user_id': accountId,
        if (!Platform.isMacOS) ...<String, Object>{
          'for_ai_target_devices_v1_$accountId': jsonEncode(<Object>[
            <String, String>{'id': 'win-target', 'name': 'Windows Only Chat'},
          ]),
          'for_ai_selected_target_device_v1_$accountId': 'win-target',
        },
      });

      await http.runWithClient(
        () async {
          await tester.pumpWidget(
            const MaterialApp(home: ForAiRequestScreen()),
          );
          await tester.pumpAndSettle();

          // Select 챙겨줘 (Errand Radar) chip
          await tester.tap(find.text('챙겨줘 (Errand Radar)'));
          await tester.pumpAndSettle();

          expect(
            tester
                .widget<TextField>(find.byType(TextField).at(0))
                .controller!
                .text,
            '[챙겨줘] 새 작업 요청',
          );

          await tester.enterText(
            find.byType(TextField).at(1),
            '버스 도착 알림 연동 테스트',
          );

          await tester.scrollUntilVisible(
            find.text('Blue Cloud로 작업 요청 보내기'),
            300,
            scrollable: find.byType(Scrollable).first,
          );
          await tester.tap(find.text('Blue Cloud로 작업 요청 보내기'));
          await tester.pumpAndSettle();

          // On Mac, 내 Mac is automatically configured; on non-macOS use seeded target device
          final targetLabel = Platform.isMacOS ? '내 Mac' : 'Windows Only Chat';
          expect(find.text(targetLabel), findsOneWidget);
          await tester.tap(find.text(targetLabel));
          await tester.pumpAndSettle();

          final prefs = await SharedPreferences.getInstance();
          final rows = jsonDecode(prefs.getString(outboxKey)!) as List;
          expect(rows.length, 1);
          final row = rows.single as Map<String, dynamic>;
          expect(row['title'], '[챙겨줘] 새 작업 요청');
          expect(row['message'], contains('[project:errand_radar]'));
          expect(row['message'], contains('버스 도착 알림 연동 테스트'));

          await prefs.remove(outboxKey);
          await tester.pump(const Duration(seconds: 8));
          await tester.pumpAndSettle();
          await tester.pumpWidget(const SizedBox.shrink());
          cancelForAiFeedbackRetryTimer();
        },
        () => MockClient((request) async {
          if (request.url.path == '/api/auth/me') {
            return http.Response(
              jsonEncode(<String, Object>{
                'user': <String, String>{
                  'cloudUserId': accountId,
                  'username': 'delight0517',
                },
              }),
              200,
            );
          }
          if (request.url.path == '/api/cloud-state/for_ai_draft_v1') {
            return http.Response('{"error":"not_configured"}', 503);
          }
          return http.Response('{}', 200);
        }),
      );
    },
  );

  testWidgets(
    'Apple Notes mode: writes idea without title, automatically extracts first line as title with [project:idea]',
    (tester) async {
      const accountId = 'account-apple-notes';
      const targetId = 'mac-target';
      const outboxKey = 'for_ai_feedback_outbox_v1_$accountId';
      SharedPreferences.setMockInitialValues(<String, Object>{
        'bluecloud_token': 'test-token',
        'bluecloud_cloud_user_id': accountId,
        'for_ai_target_devices_v1_$accountId': jsonEncode(<Object>[
          <String, String>{'id': targetId, 'name': 'Mac for AI'},
        ]),
        'for_ai_selected_target_device_v1_$accountId': targetId,
      });

      await http.runWithClient(
        () async {
          await tester.pumpWidget(
            const MaterialApp(home: ForAiRequestScreen()),
          );
          await tester.pumpAndSettle();

          // Title is cleared (user decides not to write a title, just like Apple Notes)
          await tester.enterText(find.byType(TextField).at(0), '');

          // User writes multi-line app idea in the body
          await tester.enterText(
            find.byType(TextField).at(1),
            'AI 기반 영수증 자동 정리 가계부 앱\n사진을 올리면 자동으로 카테고리를 분류하고 월별 지출을 분석해주는 기능 추가',
          );

          await tester.scrollUntilVisible(
            find.text('Blue Cloud로 작업 요청 보내기'),
            300,
            scrollable: find.byType(Scrollable).first,
          );
          await tester.tap(find.text('Blue Cloud로 작업 요청 보내기'));
          await tester.pumpAndSettle();

          // Select Mac target
          await tester.tap(find.text('Mac for AI'));
          await tester.pumpAndSettle();

          final prefs = await SharedPreferences.getInstance();
          final rows = jsonDecode(prefs.getString(outboxKey)!) as List;
          expect(rows.length, 1);
          final row = rows.single as Map<String, dynamic>;

          // First line extracted as title
          expect(row['title'], 'AI 기반 영수증 자동 정리 가계부 앱');
          // Default target is [project:idea] for OnlyChat / Mac auto-routing
          expect(row['message'], contains('[project:idea]'));
          expect(row['message'], contains('AI 기반 영수증 자동 정리 가계부 앱'));
          expect(row['message'], contains('사진을 올리면 자동으로 카테고리를 분류'));

          await prefs.remove(outboxKey);
          await tester.pump(const Duration(seconds: 8));
          await tester.pumpAndSettle();
          await tester.pumpWidget(const SizedBox.shrink());
          cancelForAiFeedbackRetryTimer();
        },
        () => MockClient((request) async {
          if (request.url.path == '/api/auth/me') {
            return http.Response(
              jsonEncode(<String, Object>{
                'user': <String, String>{
                  'cloudUserId': accountId,
                  'username': 'delight0517',
                },
              }),
              200,
            );
          }
          if (request.url.path == '/api/cloud-state/for_ai_draft_v1') {
            return http.Response('{"error":"not_configured"}', 503);
          }
          return http.Response('{}', 200);
        }),
      );
    },
  );

  testWidgets(
    'organizes tasks into completed/pending/title and supports clipboard paste',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      await tester.pumpWidget(const MaterialApp(home: ForAiRequestScreen()));
      await tester.pumpAndSettle();

      // Find the main body input field
      final bodyField = find.byWidgetPredicate(
        (w) =>
            w is TextField &&
            w.decoration?.hintText?.contains('자유롭게 적어보세요') == true,
      );
      expect(bodyField, findsOneWidget);

      await tester.enterText(
        bodyField,
        '디톡스 앱 만들기\n'
        '1. 카카오톡 차단 기능 완료함\n'
        '2. 유튜브 차단 구현 끝남\n'
        '3. 타이머 남은 시간 푸시 알림 추가해야함\n'
        '4. 위젯 연동 필요\n'
        '아이폰 잠금 화면에서도 바로 볼 수 있으면 좋겠다.',
      );
      await tester.pumpAndSettle();

      // Tap AI Smart Organize button
      final organizeBtn = find.text('✨ AI 스마트 정리');
      expect(organizeBtn, findsOneWidget);
      await tester.ensureVisible(organizeBtn);
      await tester.tap(organizeBtn);
      await tester.runAsync(() async {
        await Future<void>.delayed(const Duration(milliseconds: 300));
      });
      await tester.pump();

      // Verify that Title was automatically detected & set
      final titleField = find.byWidgetPredicate(
        (w) =>
            w is TextField && w.decoration?.hintText?.contains('비워두면') == true,
      );
      expect(titleField, findsOneWidget);
      final titleWidget = tester.widget<TextField>(titleField);
      expect(titleWidget.controller?.text, contains('디톡스'));

      // Verify that Body was organized into sections
      final updatedBody = tester.widget<TextField>(bodyField);
      final content = updatedBody.controller?.text ?? '';
      expect(content, contains('📌 앱: 디톡스 (Detox)'));
      expect(content, contains('--- ⏳ 진행해야 할 작업 (To-Do) ---'));
      expect(content, contains('- [ ] 타이머 남은 시간 푸시 알림 추가해야함'));
      expect(content, contains('- [ ] 위젯 연동 필요'));
      expect(content, contains('--- ✅ 완료된 사항 (Completed) ---'));
      expect(content, contains('- [x] 카카오톡 차단 기능 완료함'));
      expect(content, contains('- [x] 유튜브 차단 구현 끝남'));
      expect(content, contains('--- 💡 핵심 메모 및 아이디어 ---'));
      expect(content, contains('아이폰 잠금 화면에서도 바로 볼 수 있으면 좋겠다'));

      // Paste button is visible
      expect(find.text('붙여넣기 (Ctrl+V)'), findsOneWidget);

      // DropTarget is active for drag & drop files
      expect(find.byType(DropTarget), findsOneWidget);
    },
  );
}
