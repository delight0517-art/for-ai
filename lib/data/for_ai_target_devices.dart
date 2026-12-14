import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import 'for_ai_account_storage.dart';

const _devicesKey = 'for_ai_target_devices_v1';
const _selectedDeviceKey = 'for_ai_selected_target_device_v1';
const defaultMacDeviceId = 'a1c0de01-0000-4000-8000-000000000001';
const defaultMacDeviceName = '내 Mac';

Future<Map<String, String>> ensureForAiMacTargetDevice(
  SharedPreferences prefs,
  String? accountId, {
  String deviceId = defaultMacDeviceId,
  String deviceName = defaultMacDeviceName,
}) async {
  final devices = await readForAiTargetDevices(prefs, accountId);
  var selected = await readForAiSelectedTarget(prefs, accountId);
  var match = devices.where((d) => d['id'] == selected).firstOrNull;
  if (match == null && devices.isNotEmpty) {
    match = devices.where((d) => d['id'] == deviceId).firstOrNull ?? devices.first;
    selected = match['id'];
    await saveForAiSelectedTarget(prefs, accountId, selected);
  }
  if (match == null) {
    match = <String, String>{'id': deviceId, 'name': deviceName};
    devices.add(match);
    await prefs.setString(
      forAiAccountStorageKey(_devicesKey, accountId),
      jsonEncode(devices),
    );
    await saveForAiSelectedTarget(prefs, accountId, deviceId);
  }
  return match;
}

Future<List<Map<String, String>>> readForAiTargetDevices(
  SharedPreferences prefs,
  String? accountId,
) async {
  final raw = prefs.getString(forAiAccountStorageKey(_devicesKey, accountId));
  if (raw == null) return [];
  try {
    return (jsonDecode(raw) as List)
        .whereType<Map>()
        .map((row) => Map<String, String>.from(row))
        .where(
          (row) =>
              row['id']?.isNotEmpty == true && row['name']?.isNotEmpty == true,
        )
        .toList();
  } catch (_) {
    return [];
  }
}

Future<Map<String, String>> addForAiTargetDevice(
  SharedPreferences prefs,
  String? accountId,
  String name,
) async {
  final devices = await readForAiTargetDevices(prefs, accountId);
  final device = <String, String>{'id': const Uuid().v4(), 'name': name.trim()};
  devices.add(device);
  await prefs.setString(
    forAiAccountStorageKey(_devicesKey, accountId),
    jsonEncode(devices),
  );
  return device;
}

Future<void> saveForAiSelectedTarget(
  SharedPreferences prefs,
  String? accountId,
  String? deviceId,
) => prefs.setString(
  forAiAccountStorageKey(_selectedDeviceKey, accountId),
  deviceId ?? '',
);

Future<String?> readForAiSelectedTarget(
  SharedPreferences prefs,
  String? accountId,
) async {
  final id = prefs.getString(
    forAiAccountStorageKey(_selectedDeviceKey, accountId),
  );
  return id == null || id.isEmpty ? null : id;
}

String forAiDeviceSetupPrompt(Map<String, String> device) =>
    '''For AI의 실행 기기 "${device['name']}"를 이 Mac에 연결해 주세요.
기기 ID: ${device['id']}

For AI 원본의 tools/for-ai-connector를 사용해 기존 Codex 연결 도구를 확인하고 설치하세요. 설정 파일과 사용자 데이터를 보존하고 중복 LaunchAgent를 만들지 마세요.
먼저 아래 명령으로 이 Mac의 수신 기기 ID를 설정한 다음, For AI Mac 앱에서 일회용 연결 코드를 만들고 이 Mac의 Codex에서 연결하세요.
node "\$HOME/.for-ai/repo/tools/for-ai-connector/bridge.cjs" device-id ${device['id']}
허용 프로젝트는 For AI, Detox, 챙겨줘(Errand Radar)로 제한하고, 자동 수신은 사용자가 켠 뒤에만 시작하세요. 비밀번호, API 키, 토큰은 채팅에 요청하거나 출력하지 마세요.''';
