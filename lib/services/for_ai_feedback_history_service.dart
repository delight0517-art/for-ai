import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'for_ai_mac_connection.dart';

class ForAiFeedbackHistoryService {
  static const _apiBase = 'https://brainwire-f2gf.onrender.com';

  Future<List<Map<String, dynamic>>> loadMine() async {
    final prefs = await SharedPreferences.getInstance();
    final token = await readForAiCloudToken(prefs);
    if (token == null || token.isEmpty) {
      throw const ForAiFeedbackHistoryException('Blue Cloud에 로그인해 주세요.');
    }

    final response = await http
        .get(
          Uri.parse('$_apiBase/api/feedback/mine'),
          headers: {
            'Accept': 'application/json',
            'Authorization': 'Bearer $token',
            'X-Cloud-App': 'for-ai',
          },
        )
        .timeout(const Duration(seconds: 12));
    if (response.statusCode == 401 || response.statusCode == 403) {
      throw const ForAiFeedbackHistoryException('로그인이 만료됐어요. 다시 로그인해 주세요.');
    }
    if (response.statusCode != 200) {
      throw ForAiFeedbackHistoryException(
        '피드백을 불러오지 못했어요. (${response.statusCode})',
      );
    }

    final body = jsonDecode(response.body);
    if (body is! Map || body['ok'] != true || body['items'] is! List) {
      throw const ForAiFeedbackHistoryException('서버 응답을 확인할 수 없어요.');
    }
    return (body['items'] as List)
        .whereType<Map>()
        .map((item) => Map<String, dynamic>.from(item))
        .toList();
  }
}

class ForAiFeedbackHistoryException implements Exception {
  const ForAiFeedbackHistoryException(this.message);

  final String message;

  @override
  String toString() => message;
}
