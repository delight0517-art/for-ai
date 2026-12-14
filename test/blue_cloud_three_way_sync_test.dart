import 'dart:convert';
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:memo_squares/data/for_ai_note_store.dart';
import 'package:memo_squares/services/blue_cloud_sync_service.dart';

ForAiNote _note(String body, {String id = 'note-1'}) {
  final now = DateTime.utc(2026, 11, 20, 12);
  return ForAiNote(
    id: id,
    title: 'Sync test',
    body: body,
    createdAt: now,
    updatedAt: now,
  );
}

List<Map<String, dynamic>> _upsert(
  List<Map<String, dynamic>> before,
  List edits,
) => (<Object?, Map<String, dynamic>>{
  for (final row in before) row['id']: row,
  for (final edit in edits.cast<Map>())
    edit['id']: Map<String, dynamic>.from(edit),
}).values.toList();

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'reads remote state, posts the three-way merge, then advances base',
    () async {
      SharedPreferences.setMockInitialValues({'bluecloud_token': 'test-token'});
      await ForAiNoteStore.saveBlueCloudCommonBase([_note('base\nend')]);
      Map<String, dynamic>? posted;
      final client = MockClient((request) async {
        if (request.method == 'GET') {
          return http.Response(
            jsonEncode({
              'revision': 4,
              'notes': [
                _note('base\nend\nremote').toJson(includeLocalPaths: false),
              ],
              'deletedIds': [],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        posted = jsonDecode(request.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'revision': 5,
            'notes': posted!['notes'],
            'deletedIds': posted!['deletedIds'],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });

      final result = await BlueCloudSyncService(
        client: client,
      ).syncNotes([_note('base\nend\nlocal')], deviceId: 'test-device');

      expect(result.revision, 5);
      expect(posted!['expectedRevision'], 4);
      final submittedBody = (posted!['notes'] as List).single['body'] as String;
      expect(submittedBody, contains('local'));
      expect(submittedBody, contains('remote'));
      final savedBase = await ForAiNoteStore.loadBlueCloudCommonBase();
      expect(savedBase.single.body, submittedBody);
      client.close();
    },
  );

  // Verifies CAS 409 retry + read-after-write preservation across concurrent Mac/Windows clients (2026-12-06).
  test(
    'concurrent note creation with stale revision retry preserves both notes on read-after-write GET',
    () async {
      SharedPreferences.setMockInitialValues({'bluecloud_token': 'test-token'});
      await ForAiNoteStore.saveBlueCloudCommonBase(const []);
      var serverRevision = 1;
      var serverNotes = <Map<String, dynamic>>[
        _note(
          'from-other-instance',
          id: 'note-other',
        ).toJson(includeLocalPaths: false),
      ];
      var postCount = 0;

      final client = MockClient((request) async {
        if (request.method == 'GET') {
          return http.Response(
            jsonEncode({
              'revision': serverRevision,
              'notes': serverNotes,
              'deletedIds': [],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        postCount += 1;
        if (postCount == 1) {
          serverRevision = 2;
          return http.Response(
            jsonEncode({
              'error': 'revision_conflict',
              'revision': serverRevision,
            }),
            409,
            headers: {'content-type': 'application/json'},
          );
        }
        final posted = jsonDecode(request.body) as Map<String, dynamic>;
        serverRevision += 1;
        serverNotes = _upsert(serverNotes, posted['notes'] as List);
        return http.Response(
          jsonEncode({
            'revision': serverRevision,
            'notes': serverNotes,
            'deletedIds': posted['deletedIds'],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });

      final service = BlueCloudSyncService(client: client);
      final result = await service.syncNotes([
        _note('from-local-instance', id: 'note-local'),
      ], deviceId: 'mac-client');

      expect(postCount, 2);
      expect(result.revision, 3);
      final ids = result.notes.map((n) => n.id).toSet();
      expect(ids, containsAll(['note-other', 'note-local']));
      client.close();
    },
  );

  test(
    'read-after-write GET immediately reflects newly created note after sync',
    () async {
      SharedPreferences.setMockInitialValues({'bluecloud_token': 'test-token'});
      await ForAiNoteStore.saveBlueCloudCommonBase(const []);
      var serverRevision = 1;
      var serverNotes = <Map<String, dynamic>>[];

      final client = MockClient((request) async {
        if (request.method == 'GET') {
          return http.Response(
            jsonEncode({
              'revision': serverRevision,
              'notes': serverNotes,
              'deletedIds': [],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        final posted = jsonDecode(request.body) as Map<String, dynamic>;
        serverRevision += 1;
        serverNotes = _upsert(serverNotes, posted['notes'] as List);
        return http.Response(
          jsonEncode({
            'revision': serverRevision,
            'notes': serverNotes,
            'deletedIds': posted['deletedIds'],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });

      final service = BlueCloudSyncService(client: client);
      final created = _note('read-after-write body', id: 'note-raw-1');
      final syncResult = await service.syncNotes([created], deviceId: 'mac-1');
      expect(syncResult.revision, 2);
      expect(syncResult.notes.map((n) => n.id), contains('note-raw-1'));

      final followUp = await service.syncNotes([created], deviceId: 'mac-1');
      expect(followUp.revision, 2);
      expect(followUp.notes.map((n) => n.id), contains('note-raw-1'));
      expect(followUp.notes.single.body, 'read-after-write body');
      expect(followUp.deletedIds, isEmpty);
      client.close();
    },
  );

  test(
    'does not advance the common base when the server rejects a stale revision',
    () async {
      SharedPreferences.setMockInitialValues({'bluecloud_token': 'test-token'});
      await ForAiNoteStore.saveBlueCloudCommonBase([_note('base')]);
      final client = MockClient((request) async {
        if (request.method == 'GET') {
          return http.Response(
            jsonEncode({
              'revision': 9,
              'notes': [_note('remote').toJson(includeLocalPaths: false)],
              'deletedIds': [],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        final payload = jsonDecode(request.body) as Map<String, dynamic>;
        expect(payload['expectedRevision'], 9);
        return http.Response(
          jsonEncode({
            'ok': false,
            'error': 'revision_conflict',
            'currentRevision': 10,
          }),
          409,
          headers: {'content-type': 'application/json'},
        );
      });

      await expectLater(
        BlueCloudSyncService(client: client).syncNotes([_note('local')]),
        throwsException,
      );

      expect(
        (await ForAiNoteStore.loadBlueCloudCommonBase()).single.body,
        'base',
      );
      final prefs = await SharedPreferences.getInstance();
      final savedLocal =
          jsonDecode(prefs.getString('bluecloud_local_notes_backup')!) as List;
      expect(savedLocal.single['body'], 'local');
      client.close();
    },
  );

  test(
    're-reads and retries one concurrent revision conflict without losing either side',
    () async {
      SharedPreferences.setMockInitialValues({'bluecloud_token': 'test-token'});
      await ForAiNoteStore.saveBlueCloudCommonBase([_note('base\nend')]);
      var getCount = 0;
      var postCount = 0;
      Map<String, dynamic>? retriedPayload;
      final client = MockClient((request) async {
        if (request.method == 'GET') {
          getCount++;
          final remoteNotes = [
            _note('base\nend\nremote').toJson(includeLocalPaths: false),
            if (getCount > 1)
              _note(
                'saved during the first request',
                id: 'note-2',
              ).toJson(includeLocalPaths: false),
          ];
          return http.Response(
            jsonEncode({
              'revision': getCount == 1 ? 4 : 5,
              'notes': remoteNotes,
              'deletedIds': [],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }

        postCount++;
        final payload = jsonDecode(request.body) as Map<String, dynamic>;
        if (postCount == 1) {
          expect(payload['expectedRevision'], 4);
          return http.Response(
            jsonEncode({
              'ok': false,
              'error': 'revision_conflict',
              'currentRevision': 5,
            }),
            409,
            headers: {'content-type': 'application/json'},
          );
        }

        retriedPayload = payload;
        return http.Response(
          jsonEncode({
            'revision': 6,
            'notes': [
              ...payload['notes'] as List,
              _note('saved during the first request', id: 'note-2').toJson(),
            ],
            'deletedIds': payload['deletedIds'],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });

      final result = await BlueCloudSyncService(
        client: client,
      ).syncNotes([_note('base\nend\nlocal')], deviceId: 'test-device');

      expect(getCount, 2);
      expect(postCount, 2);
      expect(retriedPayload!['expectedRevision'], 5);
      final retriedNotes = retriedPayload!['notes'] as List;
      expect(retriedNotes.map((note) => note['id']), ['note-1']);
      expect(retriedNotes.first['body'], contains('local'));
      expect(retriedNotes.first['body'], contains('remote'));
      expect(result.revision, 6);
      final savedBase = await ForAiNoteStore.loadBlueCloudCommonBase();
      expect(
        savedBase.map((note) => note.id),
        containsAll(['note-1', 'note-2']),
      );
      client.close();
    },
  );

  test(
    'concurrent clients retain both notes and never roll the local base back',
    () async {
      SharedPreferences.setMockInitialValues({'bluecloud_token': 'test-token'});
      var revision = 0;
      var remoteNotes = <Map<String, dynamic>>[];
      var initialReads = 0;
      final bothReadInitialState = Completer<void>();
      final releaseFirstWriteResponse = Completer<void>();
      final revisionTwoReturned = Completer<void>();

      http.Response stateResponse() => http.Response(
        jsonEncode({
          'revision': revision,
          'notes': remoteNotes,
          'deletedIds': [],
        }),
        200,
        headers: {'content-type': 'application/json'},
      );

      http.Client client() => MockClient((request) async {
        if (request.method == 'GET') {
          if (initialReads < 2) {
            final initialState = stateResponse();
            initialReads++;
            if (initialReads == 2) bothReadInitialState.complete();
            await bothReadInitialState.future;
            return initialState;
          }
          return stateResponse();
        }

        final payload = jsonDecode(request.body) as Map<String, dynamic>;
        if (payload['expectedRevision'] != revision) {
          return http.Response(
            jsonEncode({'ok': false, 'error': 'revision_conflict'}),
            409,
            headers: {'content-type': 'application/json'},
          );
        }
        revision++;
        remoteNotes = _upsert(remoteNotes, payload['notes'] as List);
        final response = stateResponse();
        if (revision == 1) await releaseFirstWriteResponse.future;
        return response;
      });

      final macClient = client();
      final windowsClient = client();
      final macSync = BlueCloudSyncService(client: macClient).syncNotes([
        _note('Mac-created note', id: 'note-mac'),
      ], deviceId: 'mac-device');
      final windowsSync = BlueCloudSyncService(client: windowsClient).syncNotes(
        [_note('Windows-created note', id: 'note-windows')],
        deviceId: 'windows-device',
      );
      for (final future in [macSync, windowsSync]) {
        unawaited(
          future.then((result) {
            if (result.revision == 2 && !revisionTwoReturned.isCompleted) {
              revisionTwoReturned.complete();
            }
          }),
        );
      }

      await revisionTwoReturned.future.timeout(const Duration(seconds: 5));
      releaseFirstWriteResponse.complete();
      final results = await Future.wait([
        macSync,
        windowsSync,
      ]).timeout(const Duration(seconds: 5));

      expect(results.map((result) => result.revision), containsAll([1, 2]));
      expect(
        remoteNotes.map((note) => note['id']),
        containsAll(['note-mac', 'note-windows']),
      );
      expect(
        (await ForAiNoteStore.loadBlueCloudCommonBase()).map((note) => note.id),
        containsAll(['note-mac', 'note-windows']),
      );
      expect(await ForAiNoteStore.getLastSyncRevision(), 2);
      macClient.close();
      windowsClient.close();
    },
  );

  test('does not post or advance base when remote preflight fails', () async {
    SharedPreferences.setMockInitialValues({'bluecloud_token': 'test-token'});
    await ForAiNoteStore.saveBlueCloudCommonBase([_note('base')]);
    var postCalled = false;
    final client = MockClient((request) async {
      if (request.method == 'POST') postCalled = true;
      return http.Response('{"error":"unavailable"}', 503);
    });

    await expectLater(
      BlueCloudSyncService(client: client).syncNotes([_note('local')]),
      throwsException,
    );

    expect(postCalled, isFalse);
    expect(
      (await ForAiNoteStore.loadBlueCloudCommonBase()).single.body,
      'base',
    );
    client.close();
  });

  test(
    'retries multiple consecutive 409 conflicts across 3+ concurrent instances',
    () async {
      SharedPreferences.setMockInitialValues({'bluecloud_token': 'test-token'});
      await ForAiNoteStore.saveBlueCloudCommonBase(const []);
      var serverRevision = 1;
      var serverNotes = <Map<String, dynamic>>[];
      var postCount = 0;

      final client = MockClient((request) async {
        if (request.method == 'GET') {
          return http.Response(
            jsonEncode({
              'revision': serverRevision,
              'notes': serverNotes,
              'deletedIds': [],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        postCount += 1;
        if (postCount == 1) {
          serverRevision = 2;
          serverNotes = [
            _note(
              'from-win-1',
              id: 'note-win-1',
            ).toJson(includeLocalPaths: false),
          ];
          return http.Response(
            jsonEncode({
              'error': 'revision_conflict',
              'revision': serverRevision,
            }),
            409,
            headers: {'content-type': 'application/json'},
          );
        }
        if (postCount == 2) {
          serverRevision = 3;
          serverNotes = [
            _note(
              'from-win-1',
              id: 'note-win-1',
            ).toJson(includeLocalPaths: false),
            _note(
              'from-win-2',
              id: 'note-win-2',
            ).toJson(includeLocalPaths: false),
          ];
          return http.Response(
            jsonEncode({
              'error': 'revision_conflict',
              'revision': serverRevision,
            }),
            409,
            headers: {'content-type': 'application/json'},
          );
        }
        final posted = jsonDecode(request.body) as Map<String, dynamic>;
        serverRevision += 1;
        serverNotes = _upsert(serverNotes, posted['notes'] as List);
        return http.Response(
          jsonEncode({
            'revision': serverRevision,
            'notes': serverNotes,
            'deletedIds': posted['deletedIds'],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });

      final service = BlueCloudSyncService(client: client);
      final result = await service.syncNotes([
        _note('from-mac', id: 'note-mac'),
      ], deviceId: 'mac-client');

      expect(postCount, 3);
      expect(result.revision, 4);
      expect(
        result.notes.map((n) => n.id),
        containsAll(['note-win-1', 'note-win-2', 'note-mac']),
      );
      client.close();
    },
  );

  test(
    'serializes concurrent syncNotes calls on the same service instance without self-conflict',
    () async {
      SharedPreferences.setMockInitialValues({'bluecloud_token': 'test-token'});
      await ForAiNoteStore.saveBlueCloudCommonBase(const []);
      var serverRevision = 1;
      var serverNotes = <Map<String, dynamic>>[];
      var inFlightGetOrPost = 0;
      var maxConcurrentRequests = 0;

      final client = MockClient((request) async {
        inFlightGetOrPost += 1;
        if (inFlightGetOrPost > maxConcurrentRequests) {
          maxConcurrentRequests = inFlightGetOrPost;
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
        try {
          if (request.method == 'GET') {
            return http.Response(
              jsonEncode({
                'revision': serverRevision,
                'notes': serverNotes,
                'deletedIds': [],
              }),
              200,
              headers: {'content-type': 'application/json'},
            );
          }
          final posted = jsonDecode(request.body) as Map<String, dynamic>;
          if (posted['expectedRevision'] != serverRevision) {
            return http.Response(
              jsonEncode({
                'error': 'revision_conflict',
                'revision': serverRevision,
              }),
              409,
              headers: {'content-type': 'application/json'},
            );
          }
          serverRevision += 1;
          serverNotes = _upsert(serverNotes, posted['notes'] as List);
          return http.Response(
            jsonEncode({
              'revision': serverRevision,
              'notes': serverNotes,
              'deletedIds': posted['deletedIds'],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        } finally {
          inFlightGetOrPost -= 1;
        }
      });

      final service = BlueCloudSyncService(client: client);
      final results = await Future.wait([
        service.syncNotes([_note('first', id: 'note-1')], deviceId: 'mac-1'),
        service.syncNotes([_note('second', id: 'note-2')], deviceId: 'mac-1'),
      ]);

      expect(maxConcurrentRequests, 1);
      expect(results.last.revision, 3);
      expect(
        results.last.notes.map((n) => n.id),
        containsAll(['note-1', 'note-2']),
      );
      client.close();
    },
  );

  test(
    'incremental pull reconstructs the remote base and sends only the local edit',
    () async {
      SharedPreferences.setMockInitialValues({'bluecloud_token': 'one-token'});
      final stable = _note(
        List.filled(2000, 'unchanged text').join(' '),
        id: 'stable-note',
      );
      final edited = _note('old text', id: 'edited-note');
      final removed = _note('will be deleted', id: 'removed-note');
      final updatedAt = DateTime.now().toUtc().toIso8601String();
      http.Response envelope(Map<String, Object?> fields) => http.Response(
        jsonEncode(fields),
        200,
        headers: {'content-type': 'application/json'},
      );
      var reads = 0;
      var writes = 0;
      final client = MockClient((request) async {
        final params = request.url.queryParameters;
        if (request.method == 'GET') {
          reads++;
          if (reads == 1) {
            expect(params, isEmpty);
            return envelope({
              'revision': 3,
              'updatedAt': 'before',
              'notes': [stable.toJson(), edited.toJson(), removed.toJson()],
              'deletedIds': [],
            });
          }
          expect(params['sinceRevision'], '3');
          expect(params['sinceUpdatedAt'], 'before');
          return envelope({
            'revision': 4,
            'updatedAt': 'remote',
            'delta': true,
            'baseRevision': 3,
            'notes': [],
            'deletedIds': [
              {'id': 'removed-note', 'deletedAt': updatedAt},
            ],
            'removedNoteIds': ['removed-note'],
            'removedDeletedIds': [],
          });
        }
        writes++;
        expect(params['sinceRevision'], '4');
        final payload = jsonDecode(request.body) as Map;
        expect(payload['expectedRevision'], 4);
        expect(payload['deletedIds'], isEmpty);
        final sent = (payload['notes'] as List).single as Map;
        expect(sent['id'], 'edited-note');
        expect(request.bodyBytes.length, lessThan(1000));
        return envelope({
          'revision': 5,
          'updatedAt': 'done',
          'delta': true,
          'baseRevision': 4,
          'notes': [sent],
          'deletedIds': [],
          'removedNoteIds': [],
          'removedDeletedIds': [],
        });
      });
      addTearDown(client.close);
      final service = BlueCloudSyncService(client: client);
      expect((await service.pullNotes()).notes, hasLength(3));
      final result = await service.syncNotes([
        stable,
        _note('new text', id: 'edited-note'),
        removed,
      ]);
      expect(writes, 1);
      expect(
        result.notes.map((note) => note.id),
        unorderedEquals(['stable-note', 'edited-note']),
      );
      expect(result.deletedIds.single.id, 'removed-note');
      expect(result.revision, 5);
    },
  );

  test(
    'another Blue Cloud token cannot use the previous account snapshot',
    () async {
      SharedPreferences.setMockInitialValues({
        'bluecloud_token': 'first-token',
      });
      final prefs = await SharedPreferences.getInstance();
      var requestCount = 0;
      final client = MockClient((request) async {
        expect(request.url.queryParameters, isEmpty);
        requestCount++;
        return http.Response(
          jsonEncode({
            'revision': 1,
            'updatedAt': 'account-time',
            'notes': [
              _note('private record', id: 'private-$requestCount').toJson(),
            ],
            'deletedIds': [],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });
      addTearDown(client.close);
      final service = BlueCloudSyncService(client: client);
      await service.pullNotes();
      await prefs.setString('bluecloud_token', 'second-token');
      final second = await service.pullNotes();
      expect(second.notes.single.id, 'private-2');
    },
  );

  test(
    'pullNotes followed by syncNotes preserves remote peer edits using common base',
    () async {
      SharedPreferences.setMockInitialValues({'bluecloud_token': 'test-token'});
      final base = _note('공통 기준', id: 'note-shared');
      await ForAiNoteStore.saveBlueCloudCommonBase([base]);

      var serverRevision = 2;
      var serverNotes = <Map<String, dynamic>>[
        _note('공통 기준\nWindows 작성 내용', id: 'note-shared')
            .toJson(includeLocalPaths: false),
      ];

      final client = MockClient((request) async {
        if (request.method == 'GET') {
          return http.Response(
            jsonEncode({
              'revision': serverRevision,
              'updatedAt': '2026-12-14T00:01:00.000Z',
              'notes': serverNotes,
              'deletedIds': [],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }
        final posted = jsonDecode(request.body) as Map<String, dynamic>;
        serverRevision += 1;
        serverNotes = _upsert(serverNotes, posted['notes'] as List);
        return http.Response(
          jsonEncode({
            'revision': serverRevision,
            'updatedAt': '2026-12-14T00:02:00.000Z',
            'notes': serverNotes,
            'deletedIds': posted['deletedIds'],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });
      addTearDown(client.close);

      final service = BlueCloudSyncService(client: client);
      final localEdited = _note('공통 기준\niPhone 작성 내용', id: 'note-shared');

      // Simulate pullNotes caching server revision 2 while UI deferred applying it.
      await service.pullNotes(mergeWithLocal: [localEdited]);

      // Subsequent syncNotes must still use common base ('공통 기준'), never rev 2.
      final synced = await service.syncNotes(
        [localEdited],
        deviceId: 'iphone-client',
      );
      expect(synced.revision, 3);
      expect(synced.notes.single.body, contains('Windows 작성 내용'));
      expect(synced.notes.single.body, contains('iPhone 작성 내용'));
      expect(serverNotes.single['body'], contains('Windows 작성 내용'));
      expect(serverNotes.single['body'], contains('iPhone 작성 내용'));
    },
  );

  test(
    'two independent client instances racing on note creation resolve 409 CAS and preserve both notes on subsequent GET',
    () async {
      SharedPreferences.setMockInitialValues({'bluecloud_token': 'test-token'});
      await ForAiNoteStore.saveBlueCloudCommonBase(const []);

      var serverRevision = 1;
      var serverNotes = <Map<String, dynamic>>[];
      var initialGetCount = 0;
      final bothInitialGetsDone = Completer<void>();

      Future<http.Response> handleRequest(http.Request request) async {
        if (request.method == 'GET') {
          initialGetCount += 1;
          if (initialGetCount <= 2) {
            if (initialGetCount == 2 && !bothInitialGetsDone.isCompleted) {
              bothInitialGetsDone.complete();
            }
            await bothInitialGetsDone.future;
          }
          return http.Response(
            jsonEncode({
              'revision': serverRevision,
              'updatedAt': '2026-12-14T05:00:00.000Z',
              'notes': serverNotes,
              'deletedIds': [],
            }),
            200,
            headers: {'content-type': 'application/json'},
          );
        }

        final posted = jsonDecode(request.body) as Map<String, dynamic>;
        if (posted['expectedRevision'] != serverRevision) {
          return http.Response(
            jsonEncode({
              'error': 'revision_conflict',
              'revision': serverRevision,
            }),
            409,
            headers: {'content-type': 'application/json'},
          );
        }
        serverRevision += 1;
        serverNotes = _upsert(serverNotes, posted['notes'] as List);
        return http.Response(
          jsonEncode({
            'revision': serverRevision,
            'updatedAt': '2026-12-14T05:00:01.000Z',
            'notes': serverNotes,
            'deletedIds': posted['deletedIds'],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }

      final macClient = MockClient(handleRequest);
      final winClient = MockClient(handleRequest);
      final observerClient = MockClient(handleRequest);
      addTearDown(() {
        macClient.close();
        winClient.close();
        observerClient.close();
      });

      final macService = BlueCloudSyncService(client: macClient);
      final winService = BlueCloudSyncService(client: winClient);

      final results = await Future.wait([
        macService.syncNotes([
          _note('created on mac', id: 'mac-race-note'),
        ], deviceId: 'mac-instance'),
        winService.syncNotes([
          _note('created on windows', id: 'win-race-note'),
        ], deviceId: 'win-instance'),
      ]);

      expect(serverRevision, 3);
      expect(
        results.map((r) => r.revision).toList()..sort(),
        equals([2, 3]),
      );

      final subsequentGet = await BlueCloudSyncService(
        client: observerClient,
      ).pullNotes();
      expect(subsequentGet.revision, 3);
      expect(
        subsequentGet.notes.map((n) => n.id),
        unorderedEquals(['mac-race-note', 'win-race-note']),
      );
    },
  );
}
