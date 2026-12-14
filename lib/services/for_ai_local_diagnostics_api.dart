import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'blue_cloud_sync_debug_log.dart';

/// Read-only loopback HTTP diagnostics API for For AI (Windows & macOS).
/// Exposes objective local state without tokens/secrets so external tools or
/// monitors can verify health, parity, note status, and snapshot history cleanly.
class ForAiLocalDiagnosticsApi {
  final FutureOr<Map<String, dynamic>> Function() getHealthSnapshot;
  final FutureOr<Map<String, dynamic>> Function() getNotesSummary;
  final FutureOr<Map<String, dynamic>> Function() getParitySummary;
  final FutureOr<List<Map<String, dynamic>>> Function(String noteId)
      getHistoryForNote;
  final FutureOr<Map<String, dynamic>> Function({String? noteId, int limit})?
      getSyncLogs;
  final File? endpointFileOverride;

  HttpServer? _server;
  int? _boundPort;
  File? _activeEndpointFile;

  ForAiLocalDiagnosticsApi({
    required this.getHealthSnapshot,
    required this.getNotesSummary,
    required this.getParitySummary,
    required this.getHistoryForNote,
    this.getSyncLogs,
    this.endpointFileOverride,
  });

  int? get port => _boundPort;
  String? get baseUrl =>
      _boundPort != null ? 'http://127.0.0.1:$_boundPort' : null;
  bool get isRunning => _server != null;

  static String currentPlatformName() {
    if (Platform.isWindows) return 'windows';
    if (Platform.isMacOS) return 'mac';
    if (Platform.isLinux) return 'linux';
    return Platform.operatingSystem;
  }

  static File defaultEndpointFile({Map<String, String>? environment}) {
    final env = environment ?? Platform.environment;
    if (Platform.isWindows) {
      final base = (env['LOCALAPPDATA'] ?? '').trim();
      final root = base.isNotEmpty ? base : Directory.systemTemp.path;
      return File('$root\\For_AI\\runtime\\endpoint.json');
    }
    if (Platform.isMacOS) {
      final home = (env['HOME'] ?? '').trim();
      final root = home.isNotEmpty
          ? '$home/Library/Application Support'
          : Directory.systemTemp.path;
      return File('$root/For_AI/runtime/endpoint.json');
    }
    return File('${Directory.systemTemp.path}/for_ai/runtime/endpoint.json');
  }

  Future<String> start() async {
    if (_server != null && _boundPort != null) {
      return 'http://127.0.0.1:$_boundPort';
    }
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    _server = server;
    _boundPort = server.port;
    final endpointFile = endpointFileOverride ?? defaultEndpointFile();
    _activeEndpointFile = endpointFile;

    await endpointFile.parent.create(recursive: true);
    final payload = jsonEncode({
      'schema': 'for-ai-local-api/v1',
      'url': 'http://127.0.0.1:${server.port}',
      'port': server.port,
      'pid': pid,
      'platform': currentPlatformName(),
      'startedAt': DateTime.now().toUtc().toIso8601String(),
    });
    final tmp = File('${endpointFile.path}.$pid.tmp');
    await tmp.writeAsString(payload, flush: true);
    await tmp.rename(endpointFile.path);

    unawaited(_serveRequests(server));
    return 'http://127.0.0.1:${server.port}';
  }

  Future<void> _serveRequests(HttpServer server) async {
    await for (final req in server) {
      try {
        await _handleRequest(req);
      } catch (e) {
        try {
          await _writeJson(req.response, HttpStatus.internalServerError, {
            'ok': false,
            'error': e.toString(),
          });
        } catch (_) {}
      }
    }
  }

  Future<void> _handleRequest(HttpRequest req) async {
    if (req.method != 'GET') {
      await _writeJson(req.response, HttpStatus.methodNotAllowed, {
        'ok': false,
        'error': 'Read-only diagnostics API only supports GET.',
      });
      return;
    }

    final path = req.uri.path;
    if (path == '/api/health') {
      final snap = await getHealthSnapshot();
      await _writeJson(req.response, HttpStatus.ok, {
        'ok': true,
        'schema': 'for-ai-local-api/v1',
        'platform': currentPlatformName(),
        'pid': pid,
        'port': _boundPort,
        ...snap,
      });
      return;
    }

    if (path == '/api/sync-logs') {
      final noteId = req.uri.queryParameters['noteId']?.trim();
      final rawLimit = int.tryParse(req.uri.queryParameters['limit'] ?? '');
      final limit = (rawLimit != null && rawLimit > 0) ? rawLimit.clamp(1, 300) : 50;
      final payload = getSyncLogs != null
          ? await getSyncLogs!(
              noteId: (noteId != null && noteId.isNotEmpty) ? noteId : null,
              limit: limit,
            )
          : <String, dynamic>{
              'summary': BlueCloudSyncDebugLog.instance.summarize(),
              'entries': BlueCloudSyncDebugLog.instance
                  .entries(
                    noteId:
                        (noteId != null && noteId.isNotEmpty) ? noteId : null,
                    limit: limit,
                  )
                  .map((e) => e.toJson())
                  .toList(),
            };
      await _writeJson(req.response, HttpStatus.ok, {
        'ok': true,
        'platform': currentPlatformName(),
        ...payload,
      });
      return;
    }

    if (path == '/api/notes/summary') {
      final summary = await getNotesSummary();
      await _writeJson(req.response, HttpStatus.ok, {
        'ok': true,
        'platform': currentPlatformName(),
        ...summary,
      });
      return;
    }

    if (path == '/api/parity') {
      final parity = await getParitySummary();
      await _writeJson(req.response, HttpStatus.ok, {
        'ok': true,
        'platform': currentPlatformName(),
        ...parity,
      });
      return;
    }

    if (path == '/api/history') {
      final noteId = req.uri.queryParameters['noteId']?.trim() ?? '';
      if (noteId.isEmpty) {
        await _writeJson(req.response, HttpStatus.badRequest, {
          'ok': false,
          'error': 'noteId query parameter is required.',
        });
        return;
      }
      final snapshots = await getHistoryForNote(noteId);
      await _writeJson(req.response, HttpStatus.ok, {
        'ok': true,
        'noteId': noteId,
        'count': snapshots.length,
        'snapshots': snapshots,
      });
      return;
    }

    await _writeJson(req.response, HttpStatus.notFound, {
      'ok': false,
      'error': 'Not found.',
    });
  }

  Future<void> _writeJson(
    HttpResponse response,
    int statusCode,
    Map<String, dynamic> body,
  ) async {
    response.statusCode = statusCode;
    response.headers.contentType = ContentType.json;
    response.headers.set('Cache-Control', 'no-store');
    response.headers.set('X-Content-Type-Options', 'nosniff');
    response.write(jsonEncode(body));
    await response.close();
  }

  Future<void> stop() async {
    final server = _server;
    final port = _boundPort;
    final endpointFile = _activeEndpointFile;
    _server = null;
    _boundPort = null;
    _activeEndpointFile = null;

    if (server != null) {
      await server.close(force: true);
    }
    if (endpointFile != null && port != null && await endpointFile.exists()) {
      try {
        final decoded = jsonDecode(await endpointFile.readAsString());
        if (decoded is Map &&
            decoded['pid'] == pid &&
            decoded['port'] == port) {
          await endpointFile.delete();
        }
      } catch (_) {}
    }
  }
}
