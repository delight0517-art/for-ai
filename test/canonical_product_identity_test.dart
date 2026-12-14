import 'package:flutter_test/flutter_test.dart';
import 'package:memo_squares/config/canonical_product_identity.dart';

void main() {
  test('canonical iOS bundle is dfbeta12 (memo data container)', () {
    expect(kCanonicalIosBundleId, 'com.rogan.memosquare.dfbeta12');
    expect(kCanonicalIosDisplayName, 'MemoSky');
    expect(kCanonicalRepoFolderName, '22appmemosquare');
  });

  test('forbidden sibling repos are listed', () {
    expect(kForbiddenSiblingRepoFolderNames, contains('18Note'));
  });
}
