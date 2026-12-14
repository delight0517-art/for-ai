import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'ui/for_ai_mac_notes_screen.dart';

/// 1 for AI — Windows Desktop Native Entry Point
///
/// Runs directly on Windows (10/11) with native desktop window frame,
/// full 2-column Apple Notes layout, AI Smart Organize,
/// drag-and-drop file import, and bidirectional Blue Cloud & Google Drive synchronization.
void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const ForAiWindowsApp());
}

class ForAiWindowsApp extends StatelessWidget {
  const ForAiWindowsApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: '1 for AI · Desktop (Mac & Windows)',
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: const [
        Locale('ko', 'KR'),
        Locale('en', 'US'),
      ],
      theme: ThemeData(
        useMaterial3: true,
        fontFamily: 'Segoe UI',
        colorScheme: ColorScheme.fromSeed(
          seedColor: const Color(0xFFD49B28),
          brightness: Brightness.light,
        ),
        scaffoldBackgroundColor: const Color(0xFFFBFBFB),
      ),
      home: const ForAiMacNotesScreen(),
    );
  }
}
