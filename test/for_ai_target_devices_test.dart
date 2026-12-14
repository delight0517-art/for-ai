import 'package:flutter_test/flutter_test.dart';
import 'package:memo_squares/data/for_ai_target_devices.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'stores devices per account and creates a device-specific setup prompt',
    () async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final device = await addForAiTargetDevice(prefs, 'account-a', 'Work Mac');

      expect((await readForAiTargetDevices(prefs, 'account-a')).single, device);
      expect(await readForAiTargetDevices(prefs, 'account-b'), isEmpty);
      final prompt = forAiDeviceSetupPrompt(device);
      expect(prompt, contains('Work Mac'));
      expect(prompt, contains(device['id']!));
      expect(prompt, contains('device-id'));
    },
  );
}
