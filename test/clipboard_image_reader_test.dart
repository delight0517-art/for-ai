import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:memo_squares/services/clipboard_image_reader.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('appmemo/clipboard_image');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final previousPlatform = debugDefaultTargetPlatformOverride;

  setUp(() => debugDefaultTargetPlatformOverride = TargetPlatform.macOS);
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    debugDefaultTargetPlatformOverride = previousPlatform;
  });

  test('reads all clipboard image byte representations in order', () async {
    final first = Uint8List.fromList([1, 2]);
    final second = <int>[3, 4];
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'getImages');
      return [first, second, null, <int>[]];
    });

    final images = await ClipboardImageReader.readImages();

    expect(images, [first, Uint8List.fromList(second)]);
    expect(await ClipboardImageReader.readImage(), first);
  });

  test('falls back to the legacy single image method', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'getImages') {
        throw PlatformException(code: 'notImplemented');
      }
      expect(call.method, 'getImage');
      return Uint8List.fromList([9]);
    });

    expect(await ClipboardImageReader.readImages(), [
      Uint8List.fromList([9]),
    ]);
  });
}
