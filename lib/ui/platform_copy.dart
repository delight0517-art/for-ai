import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';

/// Short device-aware hints (Apple HIG vs desktop).
class PlatformCopy {
  PlatformCopy._();

  static bool get isAppleMobile =>
      !kIsWeb && (defaultTargetPlatform == TargetPlatform.iOS);

  static bool get isDesktop =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.macOS ||
          defaultTargetPlatform == TargetPlatform.windows ||
          defaultTargetPlatform == TargetPlatform.linux);

  static bool get isMacOS => !kIsWeb && Platform.isMacOS;

  static String get quickBackupTooltip {
    if (isAppleMobile) {
      return 'Save a copy to Files or iCloud (share sheet next)';
    }
    if (isMacOS) {
      return 'Save a copy to Desktop or Downloads (⌘ like other Mac apps)';
    }
    return 'Save a copy to Desktop or Downloads folder';
  }

  static String get trustStripPrimaryButton {
    if (isAppleMobile) {
      return 'Save copy';
    }
    return 'Desktop / Downloads';
  }

  static String get undoHint {
    if (isMacOS) {
      return 'Undo: ⌘Z';
    }
    if (isDesktop) {
      return 'Undo: Ctrl+Z';
    }
    return 'Shake to undo (system)';
  }

  /// After copying the rotating autosave file path (non-macOS desktop / mobile).
  static String get autosavePathCopiedHint {
    if (isAppleMobile) {
      return 'Autosave path copied. Keep “Export backup file” for a copy you control in Files.';
    }
    return 'Autosave path copied to clipboard.';
  }
}
