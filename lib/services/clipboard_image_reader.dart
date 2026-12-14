import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Reads an image from the OS pasteboard (iOS UIPasteboard / macOS
/// NSPasteboard). Returns raw PNG bytes, or `null` when the clipboard has no
/// image / the platform isn't supported.
///
/// On unsupported platforms (web, Android, Windows, Linux) we just return
/// `null` so callers can gracefully fall back to text-only paste.
class ClipboardImageReader {
  ClipboardImageReader._();

  static const MethodChannel _channel = MethodChannel(
    'appmemo/clipboard_image',
  );

  static bool get _supported =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.macOS);

  /// Cheap "does the pasteboard have any image at all?" check. Useful for
  /// deciding whether to even show a Paste-image option.
  static Future<bool> hasImage() async {
    if (!_supported) {
      return false;
    }
    try {
      final v = await _channel.invokeMethod<bool>('hasImage');
      return v == true;
    } on MissingPluginException {
      return false;
    } catch (_) {
      return false;
    }
  }

  /// Returns the pasteboard image as PNG bytes, or `null` when none is
  /// available. Always wrapped in try/catch — pasting must never crash.
  static Future<Uint8List?> readImage() async {
    final images = await readImages();
    return images.isEmpty ? null : images.first;
  }

  /// Returns every image represented on the pasteboard in copy order.
  /// Older native runners that only implement `getImage` remain supported.
  static Future<List<Uint8List>> readImages() async {
    if (!_supported) {
      return const [];
    }
    try {
      final values = await _channel.invokeMethod<Object?>('getImages');
      if (values is List) {
        return values
            .map(_asBytes)
            .whereType<Uint8List>()
            .where((bytes) => bytes.isNotEmpty)
            .toList(growable: false);
      }

      final value = await _channel.invokeMethod<Object?>('getImage');
      final bytes = _asBytes(value);
      return bytes == null || bytes.isEmpty ? const [] : [bytes];
    } on MissingPluginException {
      return _readLegacySingleImage();
    } on PlatformException catch (error) {
      if (error.code != 'notImplemented') return const [];
      return _readLegacySingleImage();
    } catch (_) {
      return const [];
    }
  }

  static Future<List<Uint8List>> _readLegacySingleImage() async {
    try {
      final value = await _channel.invokeMethod<Object?>('getImage');
      final bytes = _asBytes(value);
      if (bytes != null && bytes.isNotEmpty) return [bytes];
    } catch (_) {}
    return const [];
  }

  static Uint8List? _asBytes(Object? value) {
    if (value is Uint8List) return value;
    if (value is List && value.every((byte) => byte is int)) {
      return Uint8List.fromList(value.cast<int>());
    }
    return null;
  }
}
