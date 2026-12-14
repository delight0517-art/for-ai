import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:image/image.dart' as img;

typedef ForAiSketchInsert = Future<void> Function(Uint8List pngBytes);

class ForAiSketchPad extends StatefulWidget {
  const ForAiSketchPad({
    required this.onCancel,
    required this.onInsert,
    super.key,
  });

  final VoidCallback onCancel;
  final ForAiSketchInsert onInsert;

  @override
  State<ForAiSketchPad> createState() => _ForAiSketchPadState();
}

class _ForAiSketchPadState extends State<ForAiSketchPad> {
  final List<List<Offset>> _strokes = <List<Offset>>[];
  bool _saving = false;

  Offset _normalized(Offset point, Size size) => Offset(
    (point.dx / size.width).clamp(0, 1),
    (point.dy / size.height).clamp(0, 1),
  );

  Future<void> _insert() async {
    if (_strokes.isEmpty || _saving) return;
    setState(() => _saving = true);
    try {
      final bytes = await renderForAiSketchPng(_strokes);
      await widget.onInsert(bytes);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => SizedBox(
    width: 600,
    height: 500,
    child: Padding(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Expanded(
                child: Text(
                  '손그림 스케치',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
                ),
              ),
              IconButton(
                tooltip: '마지막 획 되돌리기',
                onPressed: _strokes.isEmpty || _saving
                    ? null
                    : () => setState(() => _strokes.removeLast()),
                icon: const Icon(Icons.undo_rounded),
              ),
              IconButton(
                tooltip: '스케치 지우기',
                onPressed: _strokes.isEmpty || _saving
                    ? null
                    : () => setState(_strokes.clear),
                icon: const Icon(Icons.delete_outline_rounded),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final width = constraints.maxWidth
                    .clamp(0, constraints.maxHeight * 1.5)
                    .toDouble();
                final canvasSize = Size(width, width / 1.5);
                return Center(
                  child: SizedBox.fromSize(
                    size: canvasSize,
                    child: GestureDetector(
                      key: const ValueKey('for-ai-sketch-canvas'),
                      behavior: HitTestBehavior.opaque,
                      onPanStart: (details) => setState(() {
                        _strokes.add([
                          _normalized(details.localPosition, canvasSize),
                        ]);
                      }),
                      onPanUpdate: (details) => setState(() {
                        if (_strokes.isNotEmpty) {
                          _strokes.last.add(
                            _normalized(details.localPosition, canvasSize),
                          );
                        }
                      }),
                      child: CustomPaint(
                        painter: _ForAiSketchPainter(
                          _strokes.map(List<Offset>.of).toList(growable: false),
                        ),
                        child: const SizedBox.expand(),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
          const SizedBox(height: 10),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed: _saving ? null : widget.onCancel,
                child: const Text('취소'),
              ),
              const SizedBox(width: 8),
              FilledButton.icon(
                onPressed: _strokes.isEmpty || _saving ? null : _insert,
                icon: _saving
                    ? const SizedBox.square(
                        dimension: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.add_rounded),
                label: const Text('블록에 삽입'),
              ),
            ],
          ),
        ],
      ),
    ),
  );
}

class _ForAiSketchPainter extends CustomPainter {
  const _ForAiSketchPainter(this.strokes);

  final List<List<Offset>> strokes;

  @override
  void paint(Canvas canvas, Size size) {
    _drawForAiStrokes(canvas, size, strokes, size.width * 0.006);
  }

  @override
  bool shouldRepaint(_ForAiSketchPainter oldDelegate) => true;
}

Future<Uint8List> renderForAiSketchPng(
  List<List<Offset>> strokes, {
  Size size = const Size(1200, 800),
}) async {
  final width = size.width.ceil();
  final height = size.height.ceil();
  final output = img.Image(width: width, height: height, numChannels: 4);
  img.fill(output, color: img.ColorRgba8(255, 255, 255, 255));
  final color = img.ColorRgba8(23, 32, 51, 255);
  final thickness = width * 0.006;
  for (final points in strokes) {
    if (points.isEmpty) continue;
    final scaled = points
        .map((point) => Offset(point.dx * width, point.dy * height))
        .toList(growable: false);
    for (var i = 0; i < scaled.length; i++) {
      final from = scaled[i];
      final to = i + 1 < scaled.length ? scaled[i + 1] : from;
      img.drawLine(
        output,
        x1: from.dx.round(),
        y1: from.dy.round(),
        x2: to.dx.round(),
        y2: to.dy.round(),
        color: color,
        antialias: true,
        thickness: thickness,
      );
    }
  }
  return Uint8List.fromList(img.encodePng(output));
}

void _drawForAiStrokes(
  Canvas canvas,
  Size size,
  List<List<Offset>> strokes,
  double strokeWidth,
) {
  canvas.drawColor(Colors.white, BlendMode.src);
  final pen = Paint()
    ..color = const Color(0xFF172033)
    ..strokeWidth = strokeWidth
    ..strokeCap = StrokeCap.round
    ..strokeJoin = StrokeJoin.round
    ..style = PaintingStyle.stroke;
  for (final points in strokes) {
    if (points.isEmpty) continue;
    final scaled = points
        .map((point) => Offset(point.dx * size.width, point.dy * size.height))
        .toList(growable: false);
    if (scaled.length == 1) {
      canvas.drawCircle(
        scaled.single,
        pen.strokeWidth / 2,
        Paint()
          ..color = pen.color
          ..style = PaintingStyle.fill,
      );
      continue;
    }
    final path = Path()..moveTo(scaled.first.dx, scaled.first.dy);
    for (final point in scaled.skip(1)) {
      path.lineTo(point.dx, point.dy);
    }
    canvas.drawPath(path, pen);
  }
}
