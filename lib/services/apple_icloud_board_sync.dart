import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../data/memo_safety_net.dart';

/// Reads/writes the memo board backup JSON in the app's iCloud Drive container
/// (iOS + macOS). Same schema as file export / Google backup (`version` 2, etc.).
class AppleICloudBoardSync {
  AppleICloudBoardSync._();

  static const MethodChannel _channel = MethodChannel('appmemo/icloud_board');

  static bool get supported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.iOS || defaultTargetPlatform == TargetPlatform.macOS);

  static Future<bool> isAvailable() async {
    if (!supported) {
      return false;
    }
    try {
      final v = await _channel.invokeMethod<bool>('isAvailable');
      return v == true;
    } on MissingPluginException {
      return false;
    } catch (_) {
      return false;
    }
  }

  /// Milliseconds since epoch of the board file's content modification date, or `null` if missing.
  static Future<int?> lastModifiedMillis() async {
    if (!supported) {
      return null;
    }
    try {
      final v = await _channel.invokeMethod<int>('lastModifiedMillis');
      if (v == null || v < 0) {
        return null;
      }
      return v;
    } catch (_) {
      return null;
    }
  }

  static Future<String?> readBoardJson() async {
    if (!supported) {
      return null;
    }
    try {
      final v = await _channel.invokeMethod<String>('readText');
      if (v == null || v.isEmpty) {
        return null;
      }
      return v;
    } catch (_) {
      return null;
    }
  }

  static Future<bool> writeBoardJson(String text) async {
    if (!supported) {
      return false;
    }
    try {
      final v = await _channel.invokeMethod<bool>('writeText', text);
      return v == true;
    } on PlatformException catch (e) {
      await MemoSafetyNet.appendLog(
        'icloud write failed: ${e.code} ${e.message ?? ''}',
      );
      return false;
    } catch (e) {
      await MemoSafetyNet.appendLog('icloud write failed: $e');
      return false;
    }
  }

  /// Human-visible path under iCloud Drive (`Documents/memo_squares_board.json`).
  /// Open in the Files app on iPhone: iCloud Drive → MemoSquare (app folder).
  static Future<String?> boardFilePath() async {
    if (!supported) {
      return null;
    }
    try {
      final v = await _channel.invokeMethod<String>('boardFilePath');
      if (v == null || v.trim().isEmpty) {
        return null;
      }
      return v.trim();
    } catch (_) {
      return null;
    }
  }

  /// Debug/support: why iCloud file sync may be unavailable on this install.
  static Future<Map<String, dynamic>> diagnostics() async {
    if (!supported) {
      return <String, dynamic>{'supported': false};
    }
    try {
      final raw = await _channel.invokeMethod<Object?>('diagnostics');
      if (raw is Map) {
        return Map<String, dynamic>.from(raw);
      }
    } catch (_) {}
    final avail = await isAvailable();
    final path = await boardFilePath();
    final ms = await lastModifiedMillis();
    return <String, dynamic>{
      'supported': true,
      'containerAvailable': avail,
      'boardFilePath': path,
      'lastModifiedMillis': ms,
    };
  }
}
