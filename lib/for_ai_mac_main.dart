import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'ui/for_ai_mac_notes_screen.dart';

/// 1 for AI — Native Mac Desktop Application
///
/// Pure Apple Notes aesthetic, multi-note sidebar, Cmd+N shortcut,
/// AI Smart Organize, unified settings modal (Cmd+,), and drag-and-drop.
void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const ForAiMacApp());
}

class ForAiMacApp extends StatelessWidget {
  const ForAiMacApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: '1 for AI',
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
        fontFamily: '-apple-system',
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
