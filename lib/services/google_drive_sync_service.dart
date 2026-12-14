import 'dart:convert';
import 'dart:io' as io;

import 'package:flutter/services.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:googleapis/drive/v3.dart';
import 'package:http/http.dart' as http;

class GoogleDriveSyncService {
  GoogleDriveSyncService({
    String? clientId,
    String? serverClientId,
  })  : _clientId = _normalized(clientId),
        _signIn = GoogleSignIn(
          scopes: const <String>[DriveApi.driveAppdataScope],
          clientId: _normalized(clientId),
          serverClientId: _normalized(serverClientId),
        );

  final GoogleSignIn _signIn;
  final String? _clientId;
  static const MethodChannel _googleConfigChannel = MethodChannel(
    'appmemo/google_config',
  );

  bool get hasDartClientIdOverride => _clientId != null;

  GoogleSignInAccount? get currentUser => _signIn.currentUser;

  /// 로컬 데스크톱(Mac/Windows) Google Drive 동기화 디렉토리 탐색
  static io.Directory? getLocalDriveHandoffDir() {
    try {
      if (io.Platform.isMacOS) {
        final home = io.Platform.environment['HOME'];
        if (home == null || home.isEmpty) return null;
        final cloudStorage = io.Directory('$home/Library/CloudStorage');
        if (cloudStorage.existsSync()) {
          final entries = cloudStorage.listSync();
          for (final entry in entries) {
            if (entry is io.Directory && entry.path.contains('GoogleDrive')) {
              final handoff = io.Directory(
                '${entry.path}/My Drive/For AI Mac Handoff/GPT-Shared-Work/handoffs',
              );
              if (handoff.existsSync()) return handoff;
              // 폴더가 없으면 상위 My Drive 경로 확인
              final myDrive = io.Directory('${entry.path}/My Drive');
              if (myDrive.existsSync()) {
                handoff.createSync(recursive: true);
                return handoff;
              }
            }
          }
        }
      } else if (io.Platform.isWindows) {
        final userProfile = io.Platform.environment['USERPROFILE'] ?? 'C:\\Users\\Default';
        final candidates = [
          '$userProfile\\Google Drive\\My Drive\\For AI Mac Handoff\\GPT-Shared-Work\\handoffs',
          '$userProfile\\My Drive\\For AI Mac Handoff\\GPT-Shared-Work\\handoffs',
          'G:\\My Drive\\For AI Mac Handoff\\GPT-Shared-Work\\handoffs',
        ];
        for (final p in candidates) {
          final dir = io.Directory(p);
          if (dir.existsSync()) return dir;
        }
      }
    } catch (_) {}
    return null;
  }

  Future<bool> isSignInConfigured() async {
    try {
      final status = await _googleConfigChannel
          .invokeMapMethod<String, dynamic>('googleConfigStatus');
      final hasUrlScheme = status?['hasUrlScheme'] == true;
      final hasPlistClientId = status?['hasPlistClientId'] == true;
      return hasUrlScheme && (hasPlistClientId || hasDartClientIdOverride);
    } on MissingPluginException {
      return hasDartClientIdOverride;
    } catch (_) {
      try {
        final configured = await _googleConfigChannel.invokeMethod<bool>('isConfigured');
        return configured == true || hasDartClientIdOverride;
      } on MissingPluginException {
        return hasDartClientIdOverride;
      } catch (_) {
        return hasDartClientIdOverride;
      }
    }
  }

  Future<GoogleSignInAccount?> signInSilently() async {
    try {
      return await _signIn.signInSilently();
    } catch (_) {
      return null;
    }
  }

  Future<GoogleSignInAccount?> signInInteractive() async {
    return _signIn.signIn();
  }

  Future<void> signOut() async {
    await _signIn.disconnect();
  }

  static String? _normalized(String? value) {
    final trimmed = value?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      return null;
    }
    return trimmed;
  }

  Future<void> uploadLatestBackup({
    required String payload,
    String filename = 'app_memo_backup_latest.json',
  }) async {
    // 1. 데스크톱(Mac/Windows) Google Drive 동기화 폴더 우선 즉시 저장
    try {
      final localDir = getLocalDriveHandoffDir();
      if (localDir != null) {
        final localFile = io.File('${localDir.path}/$filename');
        await localFile.writeAsString(payload, flush: true);
      }
    } catch (_) {}

    // 2. Google REST API 백엔드 업로드 (계정 연동 시)
    final account = _signIn.currentUser ?? await _signIn.signInSilently();
    if (account == null) {
      // 로컬 드라이브 저장에 성공했다면 예외 던지지 않음
      final localDir = getLocalDriveHandoffDir();
      if (localDir != null && io.File('${localDir.path}/$filename').existsSync()) {
        return;
      }
      throw Exception('Google account is not connected.');
    }
    final api = await _createDriveApi(account);

    final existing = await api.files.list(
      spaces: 'appDataFolder',
      q: "name='$filename' and trashed=false",
      $fields: 'files(id,name)',
    );
    final bytes = utf8.encode(payload);
    final media = Media(Stream<List<int>>.value(bytes), bytes.length);

    if (existing.files != null && existing.files!.isNotEmpty) {
      final fileId = existing.files!.first.id;
      if (fileId != null) {
        await api.files.update(
          File(),
          fileId,
          uploadMedia: media,
        );
        return;
      }
    }

    await api.files.create(
      File()
        ..name = filename
        ..parents = <String>['appDataFolder'],
      uploadMedia: media,
    );
  }

  Future<String> downloadLatestBackup({
    String filename = 'app_memo_backup_latest.json',
  }) async {
    // 1. 데스크톱 Google Drive 동기화 폴더 파일 확인
    String? localContent;
    DateTime? localModified;
    try {
      final localDir = getLocalDriveHandoffDir();
      if (localDir != null) {
        final localFile = io.File('${localDir.path}/$filename');
        if (await localFile.exists()) {
          localContent = await localFile.readAsString();
          localModified = (await localFile.lastModified()).toUtc();
        }
      }
    } catch (_) {}

    // 2. Google REST API 계정 확인
    final account = _signIn.currentUser ?? await _signIn.signInSilently();
    if (account == null) {
      if (localContent != null && localContent.trim().isNotEmpty) {
        return localContent;
      }
      throw Exception('Google account is not connected.');
    }

    try {
      final api = await _createDriveApi(account);
      final listed = await api.files.list(
        spaces: 'appDataFolder',
        q: "name='$filename' and trashed=false",
        orderBy: 'modifiedTime desc',
        pageSize: 1,
        $fields: 'files(id,name,modifiedTime)',
      );
      final files = listed.files;
      if (files == null || files.isEmpty || files.first.id == null) {
        if (localContent != null) return localContent;
        throw Exception('No synced backup found in Google Drive.');
      }

      final remoteModified = files.first.modifiedTime?.toUtc();
      if (localContent != null && localModified != null && remoteModified != null) {
        // 로컬 구글 드라이브 파일이 더 최신이면 로컬 사용
        if (localModified.isAfter(remoteModified)) {
          return localContent;
        }
      }

      final response = await api.files.get(
        files.first.id!,
        downloadOptions: DownloadOptions.fullMedia,
      );
      if (response is! Media) {
        if (localContent != null) return localContent;
        throw Exception('Unexpected Drive response format.');
      }
      final bytes = await response.stream.fold<List<int>>(<int>[], (buffer, data) {
        buffer.addAll(data);
        return buffer;
      });
      return utf8.decode(bytes);
    } catch (e) {
      if (localContent != null) return localContent;
      rethrow;
    }
  }

  /// Drive file `modifiedTime` (cheap metadata check before downloading the body).
  Future<DateTime?> getLatestBackupModifiedTime({String filename = 'app_memo_backup_latest.json'}) async {
    final account = _signIn.currentUser ?? await _signIn.signInSilently();
    if (account == null) {
      return null;
    }
    final api = await _createDriveApi(account);
    final listed = await api.files.list(
      spaces: 'appDataFolder',
      q: "name='$filename' and trashed=false",
      orderBy: 'modifiedTime desc',
      pageSize: 1,
      $fields: 'files(id,modifiedTime)',
    );
    final files = listed.files;
    if (files == null || files.isEmpty) {
      return null;
    }
    final modified = files.first.modifiedTime;
    if (modified == null) {
      return null;
    }
    return modified.toUtc();
  }

  Future<DriveApi> _createDriveApi(GoogleSignInAccount account) async {
    final headers = await account.authHeaders;
    final client = _GoogleAuthClient(headers);
    return DriveApi(client);
  }
}

class _GoogleAuthClient extends http.BaseClient {
  _GoogleAuthClient(this._headers);

  final Map<String, String> _headers;
  final http.Client _inner = http.Client();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    request.headers.addAll(_headers);
    return _inner.send(request);
  }

  @override
  void close() {
    _inner.close();
    super.close();
  }
}
