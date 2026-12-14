import 'package:flutter/material.dart';

import '../format/memo_text_format.dart';

/// Horizontal strip of tab photos (below the text field on iPhone).
class MemoTabImageGallery extends StatelessWidget {
  const MemoTabImageGallery({
    required this.imageDataUris,
    required this.onRemoveAt,
    super.key,
  });

  final List<String> imageDataUris;
  final ValueChanged<int> onRemoveAt;

  static const double thumbSize = 148;

  @override
  Widget build(BuildContext context) {
    if (imageDataUris.isEmpty) {
      return const SizedBox.shrink();
    }
    return SizedBox(
      height: thumbSize + 16,
      child: ListView.separated(
        padding: const EdgeInsets.fromLTRB(0, 8, 0, 8),
        scrollDirection: Axis.horizontal,
        itemCount: imageDataUris.length,
        separatorBuilder: (_, int _) => const SizedBox(width: 10),
        itemBuilder: (context, int index) {
          final uri = imageDataUris[index];
          final bytes = memoDecodeDataUriImage(uri);
          return Stack(
            clipBehavior: Clip.none,
            children: <Widget>[
              ClipRRect(
                borderRadius: BorderRadius.circular(10),
                child: bytes == null
                    ? _errorThumb()
                    : Image.memory(
                        bytes,
                        width: thumbSize,
                        height: thumbSize,
                        fit: BoxFit.cover,
                        gaplessPlayback: true,
                        errorBuilder: (_, Object? _, StackTrace? _) =>
                            _errorThumb(),
                      ),
              ),
              Positioned(
                top: 4,
                right: 4,
                child: Material(
                  color: Colors.black.withValues(alpha: 0.55),
                  shape: const CircleBorder(),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: () => onRemoveAt(index),
                    child: const Padding(
                      padding: EdgeInsets.all(4),
                      child: Icon(
                        Icons.close_rounded,
                        size: 18,
                        color: Colors.white,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _errorThumb() {
    return Container(
      width: thumbSize,
      height: thumbSize,
      alignment: Alignment.center,
      color: Colors.black.withValues(alpha: 0.06),
      child: Icon(
        Icons.broken_image_outlined,
        color: Colors.black.withValues(alpha: 0.35),
      ),
    );
  }
}
