import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';

import '../data/for_ai_note_store.dart';

class _DigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) {
    value = data;
  }

  @override
  void close() {}
}

class DriveUploadResult {
  final String fileId;
  final String folderId;
  final String name;
  final int sizeBytes;
  final String webViewLink;
  final String sha256;

  const DriveUploadResult({
    required this.fileId,
    required this.folderId,
    required this.name,
    required this.sizeBytes,
    required this.webViewLink,
    required this.sha256,
  });
}

class ForAiDesktopDriveService {
  static const String vaultFolderName = 'For_AI_Shared_Vault';
  static const String _brainwireBase = 'https://brainwire-f2gf.onrender.com';
  static const int _chunkSizeBytes = 8 * 1024 * 1024; // 8 MiB (multiple of 256 KiB)

  static const String _secKeyJson = 'for_ai_desktop_gdrive_tokens_v1';
  static const String _prefsKeyJson = 'for_ai_desktop_gdrive_tokens_fallback_v1';
  static const String _prefsEmailKey = 'for_ai_desktop_gdrive_email_v1';
  static const String _prefsFolderIdKey = 'for_ai_desktop_gdrive_vault_id_v1';

  final FlutterSecureStorage _secureStorage = const FlutterSecureStorage();
  String? _cachedClientId;
  String? _cachedClientSecret;
  String? _cachedVaultFolderId;

  Future<Map<String, dynamic>?> _readStoredTokens() async {
    try {
      final raw = await _secureStorage.read(key: _secKeyJson);
      if (raw != null && raw.isNotEmpty) {
        return jsonDecode(raw) as Map<String, dynamic>;
      }
    } catch (_) {
      // Fallback to SharedPreferences on environments without keystore access
    }
    final prefs = await SharedPreferences.getInstance();
    final fallback = prefs.getString(_prefsKeyJson);
    if (fallback != null && fallback.isNotEmpty) {
      try {
        return jsonDecode(fallback) as Map<String, dynamic>;
      } catch (_) {}
    }
    return null;
  }

  Future<void> _saveStoredTokens(Map<String, dynamic> payload) async {
    final encoded = jsonEncode(payload);
    try {
      await _secureStorage.write(key: _secKeyJson, value: encoded);
    } catch (_) {}
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_prefsKeyJson, encoded);
    final email = payload['email']?.toString();
    if (email != null && email.isNotEmpty) {
      await prefs.setString(_prefsEmailKey, email);
    }
  }

  Future<void> signOut() async {
    try {
      await _secureStorage.delete(key: _secKeyJson);
    } catch (_) {}
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_prefsKeyJson);
    await prefs.remove(_prefsEmailKey);
    await prefs.remove(_prefsFolderIdKey);
    _cachedVaultFolderId = null;
  }

  Future<({String clientId, String clientSecret})> _fetchDesktopOAuthConfig() async {
    if (_cachedClientId != null && _cachedClientId!.isNotEmpty) {
      return (
        clientId: _cachedClientId!,
        clientSecret: _cachedClientSecret ?? '',
      );
    }
    final res = await http
        .get(Uri.parse('$_brainwireBase/api/auth/google-client-id?platform=desktop'))
        .timeout(const Duration(seconds: 12));
    if (res.statusCode != 200) {
      throw Exception('Google OAuth 설정을 서버에서 가져오지 못했습니다 (HTTP ${res.statusCode}).');
    }
    final body = jsonDecode(res.body) as Map<String, dynamic>;
    final clientId = body['clientId']?.toString().trim() ?? '';
    final clientSecret = body['clientSecret']?.toString().trim() ?? '';
    if (clientId.isEmpty) {
      throw Exception('서버에 데스크톱용 Google OAuth Client ID가 설정되어 있지 않습니다.');
    }
    _cachedClientId = clientId;
    _cachedClientSecret = clientSecret;
    return (clientId: clientId, clientSecret: clientSecret);
  }

  String _randomUrlSafe(int byteLength) {
    final rng = Random.secure();
    final bytes = List<int>.generate(byteLength, (_) => rng.nextInt(256));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  Future<String?> getSignedInEmail() async {
    final tokens = await _readStoredTokens();
    final email = tokens?['email']?.toString();
    if (email != null && email.isNotEmpty) return email;
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_prefsEmailKey);
  }

  Future<bool> isSignedIn() async {
    final tokens = await _readStoredTokens();
    if (tokens == null) return false;
    final access = tokens['accessToken']?.toString() ?? '';
    final refresh = tokens['refreshToken']?.toString() ?? '';
    return access.isNotEmpty || refresh.isNotEmpty;
  }

  Future<String?> ensureValidAccessToken() async {
    final tokens = await _readStoredTokens();
    if (tokens == null) return null;
    final access = tokens['accessToken']?.toString() ?? '';
    final expiresAtMs = (tokens['expiresAtMs'] as num?)?.toInt() ?? 0;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (access.isNotEmpty && expiresAtMs - nowMs > 90 * 1000) {
      return access;
    }

    final refreshToken = tokens['refreshToken']?.toString() ?? '';
    if (refreshToken.isEmpty) {
      return access.isNotEmpty ? access : null;
    }

    final cfg = await _fetchDesktopOAuthConfig();
    final res = await http
        .post(
          Uri.parse('https://oauth2.googleapis.com/token'),
          headers: {'Content-Type': 'application/x-www-form-urlencoded'},
          body: {
            'client_id': cfg.clientId,
            if (cfg.clientSecret.isNotEmpty) 'client_secret': cfg.clientSecret,
            'refresh_token': refreshToken,
            'grant_type': 'refresh_token',
          },
        )
        .timeout(const Duration(seconds: 15));

    if (res.statusCode != 200) {
      return null;
    }
    final data = jsonDecode(res.body) as Map<String, dynamic>;
    final newAccess = data['access_token']?.toString() ?? '';
    if (newAccess.isEmpty) return null;
    final expiresInSec = (data['expires_in'] as num?)?.toInt() ?? 3600;
    final nextTokens = <String, dynamic>{
      ...tokens,
      'accessToken': newAccess,
      'expiresAtMs': DateTime.now().millisecondsSinceEpoch + expiresInSec * 1000,
    };
    await _saveStoredTokens(nextTokens);
    return newAccess;
  }

  /// Launches browser loopback OAuth2 + PKCE flow to authenticate desktop Google Drive.
  Future<String> signInInteractive() async {
    final cfg = await _fetchDesktopOAuthConfig();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final codeVerifier = _randomUrlSafe(48);
    final codeChallenge = base64UrlEncode(
      sha256.convert(utf8.encode(codeVerifier)).bytes,
    ).replaceAll('=', '');
    final state = _randomUrlSafe(24);
    final redirectUri = 'http://127.0.0.1:${server.port}/oauth2callback';

    try {
      final authUri = Uri.https('accounts.google.com', '/o/oauth2/v2/auth', {
        'client_id': cfg.clientId,
        'redirect_uri': redirectUri,
        'response_type': 'code',
        'scope':
            'https://www.googleapis.com/auth/drive https://www.googleapis.com/auth/userinfo.email',
        'code_challenge': codeChallenge,
        'code_challenge_method': 'S256',
        'state': state,
        'access_type': 'offline',
        'prompt': 'consent select_account',
      });

      final launched = await launchUrl(
        authUri,
        mode: LaunchMode.externalApplication,
      );
      if (!launched) {
        throw Exception('브라우저를 열 수 없어 Google 로그인을 진행하지 못했습니다.');
      }

      String? authCode;
      final completer = Completer<String>();
      final sub = server.listen((HttpRequest req) async {
        if (req.uri.path != '/oauth2callback') {
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
          return;
        }
        final qState = req.uri.queryParameters['state'];
        final err = req.uri.queryParameters['error'];
        final code = req.uri.queryParameters['code'];
        req.response.headers.contentType = ContentType.html;
        if (err != null) {
          req.response.write(
            '<!doctype html><meta charset="utf-8"><body style="font-family:sans-serif;padding:40px">'
            '<h2>Google 로그인 취소됨</h2><p>창을 닫고 For AI 앱으로 돌아가세요.</p></body>',
          );
          await req.response.close();
          if (!completer.isCompleted) {
            completer.completeError(Exception('Google 로그인 실패: $err'));
          }
          return;
        }
        if (qState != state || code == null || code.isEmpty) {
          req.response.statusCode = HttpStatus.badRequest;
          req.response.write('Invalid OAuth callback state');
          await req.response.close();
          if (!completer.isCompleted) {
            completer.completeError(Exception('잘못된 OAuth 응답 상태입니다.'));
          }
          return;
        }
        req.response.write(
          '<!doctype html><meta charset="utf-8"><body style="font-family:sans-serif;padding:40px;background:#111;color:#fff">'
          '<h2>✅ Google Drive 연결 완료</h2><p>이제 이 브라우저 창을 닫고 For AI 앱으로 돌아가세요.</p>'
          '<script>setTimeout(()=>window.close(), 1200);</script></body>',
        );
        await req.response.close();
        if (!completer.isCompleted) completer.complete(code);
      });

      try {
        authCode = await completer.future.timeout(
          const Duration(minutes: 2),
          onTimeout: () => throw Exception('Google 로그인 응답 시간이 초과되었습니다 (2분).'),
        );
      } finally {
        await sub.cancel();
      }

      final tokenRes = await http
          .post(
            Uri.parse('https://oauth2.googleapis.com/token'),
            headers: {'Content-Type': 'application/x-www-form-urlencoded'},
            body: {
              'client_id': cfg.clientId,
              if (cfg.clientSecret.isNotEmpty) 'client_secret': cfg.clientSecret,
              'code': authCode,
              'code_verifier': codeVerifier,
              'redirect_uri': redirectUri,
              'grant_type': 'authorization_code',
            },
          )
          .timeout(const Duration(seconds: 20));

      if (tokenRes.statusCode != 200) {
        throw Exception('Google 토큰 교환 실패 (HTTP ${tokenRes.statusCode}).');
      }
      final tokenJson = jsonDecode(tokenRes.body) as Map<String, dynamic>;
      final accessToken = tokenJson['access_token']?.toString() ?? '';
      final refreshToken = tokenJson['refresh_token']?.toString() ?? '';
      final expiresIn = (tokenJson['expires_in'] as num?)?.toInt() ?? 3600;
      if (accessToken.isEmpty) {
        throw Exception('유효한 Google Access Token을 받지 못했습니다.');
      }

      final userRes = await http
          .get(
            Uri.parse('https://www.googleapis.com/oauth2/v2/userinfo'),
            headers: {'Authorization': 'Bearer $accessToken'},
          )
          .timeout(const Duration(seconds: 12));
      String email = 'connected@google.drive';
      if (userRes.statusCode == 200) {
        final info = jsonDecode(userRes.body) as Map<String, dynamic>;
        email = info['email']?.toString() ?? email;
      }

      await _saveStoredTokens({
        'accessToken': accessToken,
        if (refreshToken.isNotEmpty) 'refreshToken': refreshToken,
        'expiresAtMs': DateTime.now().millisecondsSinceEpoch + expiresIn * 1000,
        'email': email,
      });

      return email;
    } finally {
      await server.close(force: true);
    }
  }

  Future<String> ensureVaultFolder() async {
    final token = await ensureValidAccessToken();
    if (token == null) {
      throw Exception('Google Drive에 먼저 로그인해주세요.');
    }
    if (_cachedVaultFolderId != null && _cachedVaultFolderId!.isNotEmpty) {
      return _cachedVaultFolderId!;
    }
    final prefs = await SharedPreferences.getInstance();
    final savedFolderId = prefs.getString(_prefsFolderIdKey);
    if (savedFolderId != null && savedFolderId.isNotEmpty) {
      final checkRes = await http
          .get(
            Uri.parse(
              'https://www.googleapis.com/drive/v3/files/$savedFolderId?fields=id,trashed',
            ),
            headers: {'Authorization': 'Bearer $token'},
          )
          .timeout(const Duration(seconds: 12));
      if (checkRes.statusCode == 200) {
        final info = jsonDecode(checkRes.body) as Map<String, dynamic>;
        if (info['trashed'] != true) {
          _cachedVaultFolderId = savedFolderId;
          return savedFolderId;
        }
      }
    }

    final query =
        "name = '$vaultFolderName' and mimeType = 'application/vnd.google-apps.folder' and trashed = false";
    final searchUri = Uri.https('www.googleapis.com', '/drive/v3/files', {
      'q': query,
      'spaces': 'drive',
      'fields': 'files(id,name)',
      'pageSize': '5',
    });
    final searchRes = await http
        .get(searchUri, headers: {'Authorization': 'Bearer $token'})
        .timeout(const Duration(seconds: 15));
    if (searchRes.statusCode == 200) {
      final files = (jsonDecode(searchRes.body)['files'] as List<dynamic>?) ?? [];
      if (files.isNotEmpty) {
        final id = (files.first as Map<String, dynamic>)['id'].toString();
        _cachedVaultFolderId = id;
        await prefs.setString(_prefsFolderIdKey, id);
        return id;
      }
    }

    final createRes = await http
        .post(
          Uri.parse('https://www.googleapis.com/drive/v3/files?fields=id,name'),
          headers: {
            'Authorization': 'Bearer $token',
            'Content-Type': 'application/json',
          },
          body: jsonEncode({
            'name': vaultFolderName,
            'mimeType': 'application/vnd.google-apps.folder',
            'description': 'For AI shared 5GB attachments & agent handoffs vault',
          }),
        )
        .timeout(const Duration(seconds: 15));

    if (createRes.statusCode != 200 && createRes.statusCode != 201) {
      throw Exception('Google Drive 공유 폴더 생성 실패 (HTTP ${createRes.statusCode}).');
    }
    final folderId = (jsonDecode(createRes.body) as Map<String, dynamic>)['id'].toString();
    _cachedVaultFolderId = folderId;
    await prefs.setString(_prefsFolderIdKey, folderId);
    return folderId;
  }

  /// Streaming SHA-256 computation safe for files up to 5 GiB.
  static Future<String> computeFileSha256(File file) async {
    final sink = _DigestSink();
    final input = sha256.startChunkedConversion(sink);
    await for (final chunk in file.openRead()) {
      input.add(chunk);
    }
    input.close();
    return sink.value.toString();
  }

  static String guessMimeType(String fileName) {
    final lower = fileName.toLowerCase();
    if (lower.endsWith('.png')) return 'image/png';
    if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
    if (lower.endsWith('.webp')) return 'image/webp';
    if (lower.endsWith('.gif')) return 'image/gif';
    if (lower.endsWith('.zip')) return 'application/zip';
    if (lower.endsWith('.tar.gz') || lower.endsWith('.tgz')) return 'application/gzip';
    if (lower.endsWith('.mp4')) return 'video/mp4';
    if (lower.endsWith('.mov')) return 'video/quicktime';
    if (lower.endsWith('.pdf')) return 'application/pdf';
    if (lower.endsWith('.json')) return 'application/json';
    if (lower.endsWith('.md')) return 'text/markdown';
    if (lower.endsWith('.txt') || lower.endsWith('.log')) return 'text/plain';
    return 'application/octet-stream';
  }

  /// Chunked resumable upload directly to Google Drive (`For_AI_Shared_Vault`),
  /// supporting files up to 5 GiB (5,368,709,120 bytes) with constant memory.
  Future<DriveUploadResult> uploadFileResumable(
    File file, {
    String? uploadName,
    String? mimeType,
    void Function(int sentBytes, int totalBytes)? onProgress,
  }) async {
    if (!await file.exists()) {
      throw Exception('업로드할 로컬 파일을 찾을 수 없습니다: ${file.path}');
    }
    final totalBytes = await file.length();
    if (totalBytes > kForAiMaxAttachmentBytes) {
      throw Exception(
        '파일 크기(${formatForAiByteSize(totalBytes)})가 최대 한도(5 GiB)를 초과합니다.',
      );
    }

    final token = await ensureValidAccessToken();
    if (token == null) {
      throw Exception('Google Drive에 먼저 연결해주세요.');
    }
    final folderId = await ensureVaultFolder();
    final name = uploadName ??
        file.uri.pathSegments.lastWhere((s) => s.isNotEmpty, orElse: () => 'file');
    final resolvedMime = mimeType ?? guessMimeType(name);
    final fileSha = await computeFileSha256(file);

    final initUri = Uri.parse(
      'https://www.googleapis.com/upload/drive/v3/files?uploadType=resumable&fields=id,name,size,webViewLink',
    );
    final initRes = await http
        .post(
          initUri,
          headers: {
            'Authorization': 'Bearer $token',
            'Content-Type': 'application/json; charset=UTF-8',
            'X-Upload-Content-Type': resolvedMime,
            'X-Upload-Content-Length': '$totalBytes',
          },
          body: jsonEncode({
            'name': name,
            'parents': [folderId],
            'description': 'For AI 5GB attachment (sha256=$fileSha)',
            'appProperties': {'forAiSha256': fileSha},
          }),
        )
        .timeout(const Duration(seconds: 20));

    if (initRes.statusCode != 200 && initRes.statusCode != 201) {
      throw Exception(
        'Google Drive 업로드 세션 시작 실패 (HTTP ${initRes.statusCode}): ${initRes.body}',
      );
    }

    final sessionUriStr = initRes.headers['location'];
    if (sessionUriStr == null || sessionUriStr.isEmpty) {
      throw Exception('Google Drive 업로드 세션 URL(Location)을 받지 못했습니다.');
    }
    final sessionUri = Uri.parse(sessionUriStr);
    final client = http.Client();
    final raf = await file.open(mode: FileMode.read);

    try {
      if (totalBytes == 0) {
        final emptyRes = await client.put(
          sessionUri,
          headers: {'Content-Length': '0', 'Content-Type': resolvedMime},
        );
        if (emptyRes.statusCode != 200 && emptyRes.statusCode != 201) {
          throw Exception('빈 파일 업로드 실패 (HTTP ${emptyRes.statusCode})');
        }
        final created = jsonDecode(emptyRes.body) as Map<String, dynamic>;
        onProgress?.call(0, 0);
        return DriveUploadResult(
          fileId: created['id'].toString(),
          folderId: folderId,
          name: created['name']?.toString() ?? name,
          sizeBytes: 0,
          webViewLink: created['webViewLink']?.toString() ??
              'https://drive.google.com/file/d/${created['id']}/view',
          sha256: fileSha,
        );
      }

      int offset = 0;
      while (offset < totalBytes) {
        final end = min(offset + _chunkSizeBytes, totalBytes);
        final chunkLength = end - offset;
        await raf.setPosition(offset);
        final chunkBytes = await raf.read(chunkLength);

        Map<String, dynamic>? completedJson;
        int nextOffset = offset;
        Exception? lastErr;

        for (var attempt = 0; attempt < 3; attempt++) {
          try {
            final req = http.Request('PUT', sessionUri)
              ..headers['Content-Type'] = resolvedMime
              ..headers['Content-Range'] = 'bytes $offset-${end - 1}/$totalBytes'
              ..bodyBytes = chunkBytes;
            final streamed = await client.send(req).timeout(
                  const Duration(minutes: 2),
                );
            final resp = await http.Response.fromStream(streamed);

            if (resp.statusCode == 200 || resp.statusCode == 201) {
              completedJson = jsonDecode(resp.body) as Map<String, dynamic>;
              nextOffset = totalBytes;
              lastErr = null;
              break;
            }
            if (resp.statusCode == 308) {
              final range = resp.headers['range'] ?? '';
              final match = RegExp(r'bytes=0-(\d+)').firstMatch(range);
              nextOffset = match != null
                  ? (int.parse(match.group(1)!) + 1)
                  : end;
              lastErr = null;
              break;
            }
            if (resp.statusCode >= 500 && attempt < 2) {
              await Future<void>.delayed(Duration(seconds: 1 << attempt));
              // Probe remote offset before retrying
              final probe = await client.put(
                sessionUri,
                headers: {'Content-Range': 'bytes */$totalBytes'},
              );
              if (probe.statusCode == 308) {
                final range = probe.headers['range'] ?? '';
                final match = RegExp(r'bytes=0-(\d+)').firstMatch(range);
                if (match != null) {
                  final remoteEnd = int.parse(match.group(1)!) + 1;
                  if (remoteEnd > offset) {
                    nextOffset = remoteEnd;
                    lastErr = null;
                    break;
                  }
                }
              }
              lastErr = Exception('Google Drive 청크 업로드 서버 오류 (${resp.statusCode})');
              continue;
            }
            throw Exception(
              'Google Drive 업로드 실패 (HTTP ${resp.statusCode}): ${resp.body}',
            );
          } catch (e) {
            lastErr = e is Exception ? e : Exception(e.toString());
            if (attempt < 2) {
              await Future<void>.delayed(Duration(seconds: 1 << attempt));
              continue;
            }
          }
        }

        if (lastErr != null) throw lastErr;
        offset = nextOffset;
        onProgress?.call(offset, totalBytes);

        if (completedJson != null) {
          final fileId = completedJson['id'].toString();
          return DriveUploadResult(
            fileId: fileId,
            folderId: folderId,
            name: completedJson['name']?.toString() ?? name,
            sizeBytes: totalBytes,
            webViewLink: completedJson['webViewLink']?.toString() ??
                'https://drive.google.com/file/d/$fileId/view',
            sha256: fileSha,
          );
        }
      }
      throw Exception('Google Drive 업로드가 완료 응답 없이 종료되었습니다.');
    } finally {
      await raf.close();
      client.close();
    }
  }

  /// Streams a Drive file directly to disk without holding it in RAM and verifies SHA-256.
  Future<File> downloadFile({
    required String driveFileId,
    required String destinationPath,
    String? expectedSha256,
    int expectedSizeBytes = 0,
    void Function(int receivedBytes, int totalBytes)? onProgress,
  }) async {
    final token = await ensureValidAccessToken();
    if (token == null) {
      throw Exception('Google Drive에 먼저 연결해주세요.');
    }

    final destFile = File(destinationPath);
    await destFile.parent.create(recursive: true);
    final partFile = File('$destinationPath.part');
    if (await partFile.exists()) {
      await partFile.delete();
    }

    final client = http.Client();
    IOSink? ioSink;
    try {
      final req = http.Request(
        'GET',
        Uri.parse('https://www.googleapis.com/drive/v3/files/$driveFileId?alt=media'),
      )..headers['Authorization'] = 'Bearer $token';

      final response = await client.send(req).timeout(const Duration(minutes: 5));
      if (response.statusCode != 200) {
        final errBody = await response.stream.bytesToString();
        throw Exception(
          'Google Drive 다운로드 실패 (HTTP ${response.statusCode}): $errBody',
        );
      }

      final totalBytes = response.contentLength ?? expectedSizeBytes;
      final digestSink = _DigestSink();
      final hashInput = sha256.startChunkedConversion(digestSink);
      ioSink = partFile.openWrite();
      int received = 0;

      await for (final chunk in response.stream) {
        ioSink.add(chunk);
        hashInput.add(chunk);
        received += chunk.length;
        onProgress?.call(received, totalBytes > 0 ? totalBytes : received);
      }
      await ioSink.flush();
      await ioSink.close();
      ioSink = null;
      hashInput.close();

      final actualSha = digestSink.value.toString().toLowerCase();
      if (expectedSha256 != null &&
          expectedSha256.isNotEmpty &&
          actualSha != expectedSha256.toLowerCase()) {
        await partFile.delete();
        throw Exception('다운로드된 파일의 SHA-256 무결성 검증이 실패했습니다.');
      }

      if (await destFile.exists()) {
        await destFile.delete();
      }
      await partFile.rename(destFile.path);
      return destFile;
    } catch (e) {
      await ioSink?.close();
      if (await partFile.exists()) {
        try {
          await partFile.delete();
        } catch (_) {}
      }
      rethrow;
    } finally {
      client.close();
    }
  }

  /// Finds the latest file inside `For_AI_Shared_Vault` matching [fileName].
  Future<String?> findLatestVaultFileId(String fileName) async {
    final token = await ensureValidAccessToken();
    if (token == null) return null;
    final folderId = await ensureVaultFolder();
    final safeName = fileName.replaceAll("'", r"\'");
    final q =
        "name = '$safeName' and '$folderId' in parents and trashed = false";
    final uri = Uri.https('www.googleapis.com', '/drive/v3/files', {
      'q': q,
      'spaces': 'drive',
      'orderBy': 'modifiedTime desc',
      'pageSize': '1',
      'fields': 'files(id,name,modifiedTime)',
    });
    final res = await http
        .get(uri, headers: {'Authorization': 'Bearer $token'})
        .timeout(const Duration(seconds: 15));
    if (res.statusCode != 200) return null;
    final files = (jsonDecode(res.body)['files'] as List<dynamic>?) ?? [];
    if (files.isEmpty) return null;
    return (files.first as Map<String, dynamic>)['id']?.toString();
  }
}
