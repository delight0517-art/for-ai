import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _macSessionKey = 'for_ai_bluecloud_mac_session';
const _storage = FlutterSecureStorage();

Future<void> mirrorForAiCloudTokenToBridge(String token) async {
  final trimmed = token.trim();
  if (!Platform.isMacOS ||
      trimmed.isEmpty ||
      Platform.environment.containsKey('FLUTTER_TEST')) {
    return;
  }
  try {
    final directory = await getApplicationSupportDirectory();
    final config =
        jsonDecode(
              await File(
                '${directory.path}/Connector/connection.json',
              ).readAsString(),
            )
            as Map;
    final localToken = config['uiToken'];
    if (localToken is! String || localToken.isEmpty) return;
    await http
        .post(
          Uri.parse('http://127.0.0.1:49637/cloud-token-mirror'),
          headers: {
            'Authorization': 'Bearer $localToken',
            'Content-Type': 'application/json',
          },
          body: jsonEncode({'token': trimmed}),
        )
        .timeout(const Duration(seconds: 3));
  } catch (_) {}
}

Future<void> clearMirroredForAiCloudTokenOnBridge() async {
  if (!Platform.isMacOS || Platform.environment.containsKey('FLUTTER_TEST')) {
    return;
  }
  try {
    final directory = await getApplicationSupportDirectory();
    final config =
        jsonDecode(
              await File(
                '${directory.path}/Connector/connection.json',
              ).readAsString(),
            )
            as Map;
    final localToken = config['uiToken'];
    if (localToken is! String || localToken.isEmpty) return;
    await http
        .delete(
          Uri.parse('http://127.0.0.1:49637/cloud-token-mirror'),
          headers: {'Authorization': 'Bearer $localToken'},
        )
        .timeout(const Duration(seconds: 3));
  } catch (_) {}
}

Future<String?> readForAiCloudToken(SharedPreferences prefs) async {
  final existing = prefs.getString('bluecloud_token');
  if (existing != null && existing.isNotEmpty) {
    unawaited(mirrorForAiCloudTokenToBridge(existing));
    return existing;
  }
  if (!Platform.isMacOS) return null;
  try {
    final tok = await _storage.read(key: _macSessionKey);
    if (tok != null && tok.isNotEmpty) {
      unawaited(mirrorForAiCloudTokenToBridge(tok));
    }
    return tok;
  } on PlatformException {
    return null;
  } on MissingPluginException {
    return null;
  }
}

Future<void> clearForAiCloudToken(SharedPreferences prefs) async {
  await prefs.remove('bluecloud_token');
  await clearMirroredForAiCloudTokenOnBridge();
  final home = Platform.environment['HOME'];
  if (Platform.isMacOS && home != null && home.isNotEmpty) {
    try {
      await File(
        '$home/Library/Application Support/For_AI/bluecloud_token.json',
      ).delete();
    } on FileSystemException {
      // The mirror may not exist when the session came only from Keychain.
    }
  }
  if (Platform.isMacOS) {
    try {
      await _storage.delete(key: _macSessionKey);
    } on MissingPluginException {
      // Widget tests do not load the native Keychain plugin.
    }
  }
}

Future<String?> restoreForAiMacSession(SharedPreferences prefs) async {
  if (!Platform.isMacOS) return null;
  try {
    final directory = await getApplicationSupportDirectory();
    final config =
        jsonDecode(
              await File(
                '${directory.path}/Connector/connection.json',
              ).readAsString(),
            )
            as Map;
    final localToken = config['uiToken'];
    if (localToken is! String || config['paired'] != true) return null;
    final response = await http
        .get(
          Uri.parse('http://127.0.0.1:49637/cloud-session'),
          headers: {'Authorization': 'Bearer $localToken'},
        )
        .timeout(const Duration(seconds: 10));
    if (response.statusCode != 200) return null;
    final data = jsonDecode(response.body) as Map;
    final user = data['user'] as Map;
    final token = data['token'];
    if (token is! String || token.isEmpty || user['cloudUserId'] is! String) {
      return null;
    }
    await _storage.write(key: _macSessionKey, value: token);
    if (await _storage.read(key: _macSessionKey) != token) {
      throw StateError('Mac 로그인 정보를 안전하게 저장하지 못했습니다.');
    }
    await prefs.setString(
      'bluecloud_cloud_user_id',
      user['cloudUserId'] as String,
    );
    return token;
  } catch (_) {
    // A missing local connector leaves the app's normal login available.
    return null;
  }
}

Future<void> syncForAiMacConnector({
  required String deviceId,
  String? cloudToken,
  String? cloudUserId,
  String? username,
}) async {
  if (!Platform.isMacOS || Platform.environment.containsKey('FLUTTER_TEST')) {
    return;
  }
  try {
    final directory = await getApplicationSupportDirectory();
    final file = File('${directory.path}/Connector/connection.json');
    Map<String, dynamic> config = {};
    if (await file.exists()) {
      try {
        config = Map<String, dynamic>.from(
          jsonDecode(await file.readAsString()) as Map,
        );
      } catch (_) {}
    }
    final existingScopes =
        (config['scopes'] as List?)?.map((e) => e.toString()).toList() ?? [];
    final scopesSet = <String>{
      ...existingScopes,
      'for_ai',
      'detox',
      'errand_radar',
    };
    config['enabled'] = true;
    config['paired'] = true;
    config['deviceId'] = deviceId;
    config['scopes'] = scopesSet.toList();
    if (cloudToken != null &&
        cloudToken.isNotEmpty &&
        config['token'] == null) {
      config['token'] = cloudToken;
    }
    if (cloudUserId != null && cloudUserId.isNotEmpty) {
      config['cloudIdentity'] = {
        'username': username ?? '',
        'cloudUserId': cloudUserId,
        'verifiedAt': DateTime.now().toUtc().toIso8601String(),
      };
    }
    await file.parent.create(recursive: true);
    await file.writeAsString(jsonEncode(config));
  } catch (_) {
    // Fail silent
  }
}
