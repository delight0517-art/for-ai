import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import 'for_ai_mac_connection.dart';

class ForAiRiseSyncHistoryService {
  ForAiRiseSyncHistoryService({http.Client? client})
    : _client = client ?? http.Client();

  static const _apiBase = 'https://brainwire-f2gf.onrender.com';
  static const _developerUsername = 'delight0517';
  static const _httpTimeout = Duration(seconds: 12);
  final http.Client _client;

  Future<ForAiRiseSyncRemoteState> loadRemoteState() async {
    final headers = await _developerHeaders();
    final response = await _client
        .get(Uri.parse('$_apiBase/api/state'), headers: headers)
        .timeout(_httpTimeout);
    if (response.statusCode == 401 || response.statusCode == 403) {
      throw const ForAiRiseSyncHistoryException('로그인이 만료됐어요. 다시 로그인해 주세요.');
    }
    if (response.statusCode != 200) {
      throw ForAiRiseSyncHistoryException(
        'RiseSync 설정을 불러오지 못했어요. (${response.statusCode})',
      );
    }
    final body = jsonDecode(response.body);
    if (body is! Map || (body['state'] != null && body['state'] is! Map)) {
      throw const ForAiRiseSyncHistoryException('서버 응답을 확인할 수 없어요.');
    }
    final state = body['state'] is Map
        ? Map<String, dynamic>.from(body['state'] as Map)
        : const <String, dynamic>{};
    return ForAiRiseSyncRemoteState.fromState(state);
  }

  Future<void> requestNapAlarmEnabled(bool enabled) async {
    final headers = await _developerHeaders();
    final commandId = const Uuid().v4();
    final requestedAt = DateTime.now().toUtc();
    final command = <String, dynamic>{
      'commandId': commandId,
      'enabled': enabled,
      'requestedAt': requestedAt.toIso8601String(),
      'expiresAt': requestedAt.add(const Duration(hours: 24)).toIso8601String(),
    };

    for (var attempt = 0; attempt < 3; attempt++) {
      final currentResponse = await _client
          .get(Uri.parse('$_apiBase/api/state'), headers: headers)
          .timeout(_httpTimeout);
      if (currentResponse.statusCode == 401 ||
          currentResponse.statusCode == 403) {
        throw const ForAiRiseSyncHistoryException('로그인이 만료됐어요. 다시 로그인해 주세요.');
      }
      if (currentResponse.statusCode != 200) {
        throw ForAiRiseSyncHistoryException(
          'RiseSync 설정을 불러오지 못했어요. (${currentResponse.statusCode})',
        );
      }
      final body = jsonDecode(currentResponse.body);
      if (body is! Map || (body['state'] != null && body['state'] is! Map)) {
        throw const ForAiRiseSyncHistoryException('서버 응답을 확인할 수 없어요.');
      }
      final state = body['state'] is Map
          ? Map<String, dynamic>.from(body['state'] as Map)
          : <String, dynamic>{};
      state['riseSyncNapAlarmCommand'] = command;
      state['_rev'] = state['_rev'] is int ? state['_rev'] : 0;
      final put = await _client
          .put(
            Uri.parse('$_apiBase/api/state'),
            headers: {...headers, 'Content-Type': 'application/json'},
            body: jsonEncode(state),
          )
          .timeout(_httpTimeout);
      if (put.statusCode == 409) continue;
      if (put.statusCode == 401 || put.statusCode == 403) {
        throw const ForAiRiseSyncHistoryException('로그인이 만료됐어요. 다시 로그인해 주세요.');
      }
      if (put.statusCode != 200) {
        throw ForAiRiseSyncHistoryException(
          '원격 낮잠 알람 요청을 저장하지 못했어요. (${put.statusCode})',
        );
      }
      return;
    }
    throw const ForAiRiseSyncHistoryException(
      '다른 기기의 설정이 계속 바뀌어 요청을 저장하지 못했어요. 새로고침 후 다시 시도해 주세요.',
    );
  }

  Future<List<Map<String, dynamic>>> loadMine({int limit = 100}) async {
    final headers = await _developerHeaders();
    final response = await _client
        .get(
          Uri.parse('$_apiBase/api/risesync/debug/decision-logs?limit=$limit'),
          headers: headers,
        )
        .timeout(_httpTimeout);
    if (response.statusCode == 401 || response.statusCode == 403) {
      throw const ForAiRiseSyncHistoryException(
        '이 계정에는 RiseSync 진단 기록을 볼 권한이 없어요.',
      );
    }
    if (response.statusCode != 200) {
      throw ForAiRiseSyncHistoryException(
        'RiseSync 기록을 불러오지 못했어요. (${response.statusCode})',
      );
    }
    final body = jsonDecode(response.body);
    if (body is! Map || body['ok'] != true || body['logs'] is! List) {
      throw const ForAiRiseSyncHistoryException('서버 응답을 확인할 수 없어요.');
    }
    return (body['logs'] as List)
        .whereType<Map>()
        .map((item) => Map<String, dynamic>.from(item))
        .toList();
  }

  Future<Map<String, String>> _developerHeaders() async {
    final prefs = await SharedPreferences.getInstance();
    final token = await readForAiCloudToken(prefs);
    if (token == null || token.isEmpty) {
      throw const ForAiRiseSyncHistoryException('Blue Cloud에 로그인해 주세요.');
    }
    final headers = {
      'Accept': 'application/json',
      'Authorization': 'Bearer $token',
      'X-Cloud-App': 'for-ai',
    };
    final identity = await _client
        .get(Uri.parse('$_apiBase/api/auth/me'), headers: headers)
        .timeout(_httpTimeout);
    if (identity.statusCode == 401 || identity.statusCode == 403) {
      throw const ForAiRiseSyncHistoryException('로그인이 만료됐어요. 다시 로그인해 주세요.');
    }
    if (identity.statusCode != 200) {
      throw ForAiRiseSyncHistoryException(
        '계정을 확인하지 못했어요. (${identity.statusCode})',
      );
    }
    final body = jsonDecode(identity.body);
    final user = body is Map ? body['user'] : null;
    final username = user is Map
        ? user['username']?.toString().toLowerCase()
        : null;
    if (username != _developerUsername) {
      throw const ForAiRiseSyncHistoryException(
        'RiseSync 원격 기능은 개발자 계정 delight0517에서만 사용할 수 있어요.',
      );
    }
    return headers;
  }
}

class ForAiRiseSyncRemoteState {
  const ForAiRiseSyncRemoteState({
    required this.napAlarmsEnabled,
    required this.requestedNapAlarmsEnabled,
    required this.commandStatus,
    required this.requestedAt,
    required this.processedAt,
  });

  final bool? napAlarmsEnabled;
  final bool? requestedNapAlarmsEnabled;
  final String? commandStatus;
  final DateTime? requestedAt;
  final DateTime? processedAt;

  factory ForAiRiseSyncRemoteState.fromState(Map<String, dynamic> state) {
    final profile = state['riseSyncAlarmProfile'];
    final command = state['riseSyncNapAlarmCommand'];
    final result = state['riseSyncNapAlarmCommandResult'];
    return ForAiRiseSyncRemoteState(
      napAlarmsEnabled: profile is Map && profile['napAlarmsEnabled'] is bool
          ? profile['napAlarmsEnabled'] as bool
          : null,
      requestedNapAlarmsEnabled: command is Map && command['enabled'] is bool
          ? command['enabled'] as bool
          : null,
      commandStatus:
          result is Map &&
              command is Map &&
              result['commandId'] == command['commandId']
          ? result['status']?.toString()
          : null,
      requestedAt: command is Map
          ? DateTime.tryParse(command['requestedAt']?.toString() ?? '')
          : null,
      processedAt: result is Map
          ? DateTime.tryParse(result['processedAt']?.toString() ?? '')
          : null,
    );
  }
}

class ForAiRiseSyncHistoryException implements Exception {
  const ForAiRiseSyncHistoryException(this.message);

  final String message;

  @override
  String toString() => message;
}
