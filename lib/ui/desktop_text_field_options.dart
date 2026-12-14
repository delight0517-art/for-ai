import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';

/// Reduces native macOS crashes in FlutterTextInputPlugin (Utf16ToUtf8 during
/// setMarkedText) when dictation or some IMEs send non-UTF-16-marked text.
bool get memoDesktopTextInputHardening =>
    !kIsWeb && Platform.isMacOS;

/// TextField tweaks for macOS: fewer marked-text / suggestion code paths.
class MemoDesktopTextFieldOptions {
  const MemoDesktopTextFieldOptions._();

  static bool get enabled => memoDesktopTextInputHardening;

  static bool get autocorrect => !enabled;

  static bool get enableSuggestions => !enabled;

  static SmartDashesType get smartDashesType =>
      enabled ? SmartDashesType.disabled : SmartDashesType.enabled;

  static SmartQuotesType get smartQuotesType =>
      enabled ? SmartQuotesType.disabled : SmartQuotesType.enabled;

  static SpellCheckConfiguration? get spellCheckConfiguration =>
      enabled ? const SpellCheckConfiguration.disabled() : null;
}
