import 'dart:io';

import 'package:integration_test/integration_test_driver_extended.dart';

Future<void> main() async {
  await integrationDriver(
    onScreenshot:
        (String name, List<int> bytes, [Map<String, Object?>? args]) async {
          final file = File(
            'runtime-evidence/$name-f43ebecd-f79c-4752-8d8d-9574851d9f79.png',
          );
          await file.writeAsBytes(bytes, flush: true);
          return true;
        },
  );
}
