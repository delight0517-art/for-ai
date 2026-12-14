import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:memo_squares/data/for_ai_note_store.dart';
import 'package:memo_squares/services/blue_cloud_sync_debug_log.dart';
import 'package:memo_squares/services/blue_cloud_sync_service.dart';

class VirtualSyncHttpTrace {
  const VirtualSyncHttpTrace({
    required this.method,
    required this.path,
    required this.statusCode,
    this.expectedRevision,
    this.resultingRevision,
    this.deviceId,
    this.platform,
  });

  final String method;
  final String path;
  final int statusCode;
  final int? expectedRevision;
  final int? resultingRevision;
  final String? deviceId;
  final String? platform;
}

/// Stateful in-memory Blue Cloud server simulator for reproducing race
/// conditions, excessive sync storms, 409 CAS conflicts, and multi-device syncs.
class VirtualBlueCloudServer {
  VirtualBlueCloudServer({
    List<ForAiNote> initialNotes = const [],
    this.initialRevision = 1,
  }) : revision = initialRevision {
    for (final note in initialNotes) {
      notesById[note.id] = note.toJson(includeLocalPaths: false);
    }
  }

  final int initialRevision;
  int revision;
  DateTime updatedAt = DateTime.utc(2026, 12, 14, 0, 0, 0);
  final Map<String, Map<String, dynamic>> notesById = {};
  final Map<String, Map<String, dynamic>> deletedById = {};
  final List<VirtualSyncHttpTrace> httpTraces = [];

  Completer<void>? nextGetStarted;
  Completer<void>? nextGetGate;
  Duration postDelay = Duration.zero;

  /// Simulates another peer (e.g., Windows/Mac) updating a note directly on server.
  int applyRemotePeerEdit(ForAiNote note) {
    revision += 1;
    updatedAt = updatedAt.add(const Duration(seconds: 1));
    notesById[note.id] = note.toJson(includeLocalPaths: false);
    deletedById.remove(note.id);
    return revision;
  }

  BlueCloudSyncService createClientService({
    String username = 'rogan',
    String userId = 'u1',
    BlueCloudSyncDebugLog? debugLog,
  }) {
    final client = MockClient((request) async {
      final path = request.url.path;
      if (path.endsWith('/api/user/me') || path.endsWith('/api/auth/me')) {
        return _jsonResponse(200, {
          'user': {
            'id': userId,
            'cloudUserId': userId,
            'username': username,
          },
        });
      }
      if (path.endsWith('/api/for-ai/handoffs')) {
        return _jsonResponse(200, {'handoffs': <dynamic>[]});
      }
      if (path.endsWith('/api/for-ai/router-priority')) {
        return _jsonResponse(200, {
          'revision': 1,
          'accountIds': <String>[],
          'accounts': <dynamic>[],
        });
      }
      if (path.endsWith('/api/user/notes-sync')) {
        if (request.method == 'GET') {
          final started = nextGetStarted;
          if (started != null && !started.isCompleted) {
            started.complete();
          }
          final gate = nextGetGate;
          if (gate != null && !gate.isCompleted) {
            await gate.future;
          }
          httpTraces.add(
            VirtualSyncHttpTrace(
              method: 'GET',
              path: path,
              statusCode: 200,
              resultingRevision: revision,
            ),
          );
          return _jsonResponse(200, _snapshotJson());
        }
        if (request.method == 'POST') {
          if (postDelay > Duration.zero) {
            await Future<void>.delayed(postDelay);
          }
          final payload = jsonDecode(request.body) as Map<String, dynamic>;
          final expectedRevision = (payload['expectedRevision'] as num?)?.toInt();
          final deviceId = payload['deviceId']?.toString();
          final platform = payload['platform']?.toString();

          if (expectedRevision != null && expectedRevision != revision) {
            httpTraces.add(
              VirtualSyncHttpTrace(
                method: 'POST',
                path: path,
                statusCode: 409,
                expectedRevision: expectedRevision,
                resultingRevision: revision,
                deviceId: deviceId,
                platform: platform,
              ),
            );
            return _jsonResponse(409, {
              'error': 'revision_conflict',
              'revision': revision,
            });
          }

          revision += 1;
          updatedAt = updatedAt.add(const Duration(seconds: 1));
          for (final raw in (payload['notes'] as List<dynamic>? ?? const [])) {
            if (raw is Map) {
              final map = Map<String, dynamic>.from(raw);
              final id = map['id']?.toString() ?? '';
              if (id.isNotEmpty) {
                notesById[id] = map;
                deletedById.remove(id);
              }
            }
          }
          for (final raw
              in (payload['deletedIds'] as List<dynamic>? ?? const [])) {
            if (raw is Map) {
              final map = Map<String, dynamic>.from(raw);
              final id = map['id']?.toString() ?? '';
              if (id.isNotEmpty) {
                deletedById[id] = map;
                notesById.remove(id);
              }
            }
          }
          httpTraces.add(
            VirtualSyncHttpTrace(
              method: 'POST',
              path: path,
              statusCode: 200,
              expectedRevision: expectedRevision,
              resultingRevision: revision,
              deviceId: deviceId,
              platform: platform,
            ),
          );
          return _jsonResponse(200, _snapshotJson());
        }
      }
      return _jsonResponse(200, <String, dynamic>{});
    });

    return BlueCloudSyncService(
      client: client,
      debugLog: debugLog ?? BlueCloudSyncDebugLog(mirrorToEventLog: false),
    );
  }

  Map<String, dynamic> _snapshotJson() => {
    'revision': revision,
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    'notes': notesById.values.toList(),
    'deletedIds': deletedById.values.toList(),
  };

  http.Response _jsonResponse(int statusCode, Map<String, dynamic> body) =>
      http.Response(
        jsonEncode(body),
        statusCode,
        headers: {'content-type': 'application/json'},
      );
}
