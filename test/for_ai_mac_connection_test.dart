import 'dart:io';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memo_squares/services/for_ai_mac_connection.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('existing explicit account wins over restored Mac session', () async {
    SharedPreferences.setMockInitialValues({
      'bluecloud_token': 'chosen-account',
    });
    FlutterSecureStorage.setMockInitialValues({
      'for_ai_bluecloud_mac_session': 'old-account',
    });
    final prefs = await SharedPreferences.getInstance();
    expect(await readForAiCloudToken(prefs), 'chosen-account');
  });
  test('Mac restores Keychain token and logout removes both sources', () async {
    if (!Platform.isMacOS) return;
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({
      'for_ai_bluecloud_mac_session': 'restored-account',
    });
    final prefs = await SharedPreferences.getInstance();
    expect(await readForAiCloudToken(prefs), 'restored-account');
    await clearForAiCloudToken(prefs);
    expect(await readForAiCloudToken(prefs), isNull);
  });
}
