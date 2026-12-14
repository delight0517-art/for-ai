import 'package:device_preview/device_preview.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'ui/for_ai_request_screen.dart';

/// 1 for AI — iPhone UI Fast Preview (Without Full iOS Device Build)
///
/// Runs directly on macOS desktop with realistic iPhone frames (14/15/16 Pro),
/// Dynamic Island, orientation controls, dark/light mode toggle, and instant Hot Reload.
void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(
    DevicePreview(
      enabled: !kReleaseMode,
      builder: (context) => MaterialApp(
        locale: DevicePreview.locale(context),
        builder: DevicePreview.appBuilder,
        debugShowCheckedModeBanner: false,
        title: '1 for AI · Preview',
        theme: ThemeData(
          useMaterial3: true,
          colorScheme: ColorScheme.fromSeed(
            seedColor: const Color(0xFF168A76),
            brightness: Brightness.light,
          ),
          scaffoldBackgroundColor: const Color(0xFFF5F3ED),
        ),
        home: const ForAiRequestScreen(),
      ),
    ),
  );
}
