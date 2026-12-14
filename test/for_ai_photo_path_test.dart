import 'package:flutter_test/flutter_test.dart';
import 'package:memo_squares/ui/for_ai_mac_notes_screen.dart';

void main() {
  test('normalizes supported photo extensions from Mac and Windows paths', () {
    expect(forAiSafePickedPhotoExtension('/photos/Trip.HEIC'), 'heic');
    expect(forAiSafePickedPhotoExtension(r'C:\photos\Trip.PNG'), 'png');
  });

  test('uses a safe default for missing or unsupported extensions', () {
    expect(forAiSafePickedPhotoExtension('/photos/Trip'), 'jpg');
    expect(forAiSafePickedPhotoExtension('/photos/Trip.exe'), 'jpg');
    expect(forAiSafePickedPhotoExtension('/photos/Trip.'), 'jpg');
  });
}
