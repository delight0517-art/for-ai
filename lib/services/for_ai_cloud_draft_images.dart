import 'dart:convert';
import 'dart:io';

import 'package:uuid/uuid.dart';

typedef ForAiCloudDraftImageBytes = ({String mimeType, List<int> bytes});
typedef RestoredForAiCloudDraftImage = ({String mimeType, String path});

List<ForAiCloudDraftImageBytes> decodeForAiCloudDraftImages(Object? value) {
  if (value != null && value is! List) {
    throw const FormatException('Invalid cloud draft images.');
  }
  final rows = (value as List?) ?? const [];
  if (rows.length > 5) {
    throw const FormatException('Cloud draft has too many images.');
  }
  final decoded = <ForAiCloudDraftImageBytes>[];
  var encodedLength = 0;
  for (final row in rows) {
    if (row is! Map) {
      throw const FormatException('Invalid cloud draft image.');
    }
    final image = Map<String, dynamic>.from(row);
    final mimeType = image['mimeType'] as String? ?? 'image/jpeg';
    if (!const <String>{
      'image/jpeg',
      'image/png',
      'image/webp',
      'image/heic',
    }.contains(mimeType)) {
      throw const FormatException('Unsupported cloud draft image type.');
    }
    final dataUri = image['dataUri'] as String?;
    final prefix = 'data:$mimeType;base64,';
    if (dataUri == null || !dataUri.startsWith(prefix)) {
      throw const FormatException('Invalid cloud draft image data.');
    }
    final encoded = dataUri.substring(prefix.length);
    encodedLength += encoded.length;
    if (encoded.isEmpty || encodedLength > 3500000) {
      throw const FormatException('Cloud draft images exceed the limit.');
    }
    decoded.add((mimeType: mimeType, bytes: base64Decode(encoded)));
  }
  return decoded;
}

Future<List<RestoredForAiCloudDraftImage>> restoreForAiCloudDraftImages(
  Object? value,
  Future<Directory> Function() resolveAttachmentDirectory,
) async {
  final decoded = decodeForAiCloudDraftImages(value);
  if (decoded.isEmpty) return const [];
  final attachmentDirectory = await resolveAttachmentDirectory();
  await attachmentDirectory.create(recursive: true);
  final restored = <RestoredForAiCloudDraftImage>[];
  final createdFiles = <File>[];
  try {
    for (final image in decoded) {
      final extension = switch (image.mimeType) {
        'image/png' => 'png',
        'image/webp' => 'webp',
        'image/heic' => 'heic',
        _ => 'jpg',
      };
      final file = File(
        '${attachmentDirectory.path}/${const Uuid().v4()}.$extension',
      );
      createdFiles.add(file);
      await file.writeAsBytes(image.bytes, flush: true);
      restored.add((mimeType: image.mimeType, path: file.path));
    }
  } catch (_) {
    for (final file in createdFiles) {
      if (await file.exists()) await file.delete();
    }
    rethrow;
  }
  return restored;
}
