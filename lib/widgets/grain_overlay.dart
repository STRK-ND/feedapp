import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

/// Subtle grain/noise overlay that breaks flat digital sterility.
///
/// The noise is rendered ONCE into a cached `ui.Image` (same seed, same cell
/// size and alpha distribution as the original per-cell painter) and then
/// drawn with a single `drawImageRect`. The previous implementation drew one
/// `drawCircle` per accepted cell — roughly ten thousand calls per paint on a
/// phone — and re-rasterized the layer on every resize (first frame,
/// keyboard, rotation). The cached texture keeps the identical visual output
/// while making the layer's paint cost one draw call.
/// Cell size of the noise grid, in logical pixels.
const double kGrainCellSize = 4.0;

class GrainOverlay extends StatefulWidget {
  final double opacity;

  const GrainOverlay({super.key, this.opacity = 0.04});

  @override
  State<GrainOverlay> createState() => _GrainOverlayState();

  /// Renders the noise texture. Static so tests can generate the reference
  /// image with the exact same code the widget uses.
  @visibleForTesting
  static Future<ui.Image> renderNoiseTexture({
    required double opacity,
    required int width,
    required int height,
  }) async {
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    final random = math.Random(42);
    final paint = ui.Paint();
    // Identical traversal and random-draw sequence to the original per-cell
    // painter, so the rendered noise is pixel-equivalent to it.
    final cols = (width / kGrainCellSize).ceil();
    final rows = (height / kGrainCellSize).ceil();
    for (var y = 0; y < rows; y++) {
      for (var x = 0; x < cols; x++) {
        final value = random.nextDouble();
        if (value > 0.5) {
          paint.color = Colors.white.withValues(
            alpha: (random.nextDouble() * opacity).clamp(0.0, 1.0),
          );
          canvas.drawCircle(
            Offset(
              x * kGrainCellSize + random.nextDouble() * kGrainCellSize,
              y * kGrainCellSize + random.nextDouble() * kGrainCellSize,
            ),
            0.5 + random.nextDouble() * 0.5,
            paint,
          );
        }
      }
    }
    final picture = recorder.endRecording();
    final image = await picture.toImage(width, height);
    picture.dispose();
    return image;
  }
}

class _GrainOverlayState extends State<GrainOverlay> {
  ui.Image? _texture;
  Size _textureSize = Size.zero;
  double _textureOpacity = -1;
  int _generation = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _ensureTexture(MediaQuery.sizeOf(context));
  }

  @override
  void didUpdateWidget(GrainOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.opacity != widget.opacity) {
      final size = _textureSize;
      _disposeTexture();
      _ensureTexture(size);
    }
  }

  void _ensureTexture(Size size) {
    if (_texture != null &&
        _textureOpacity == widget.opacity &&
        _textureSize.width >= size.width &&
        _textureSize.height >= size.height) {
      return;
    }
    _disposeTexture();
    final generation = ++_generation;
    final width = size.width.ceil().clamp(1, 4096);
    final height = size.height.ceil().clamp(1, 4096);
    _renderTexture(width, height, generation);
  }

  Future<void> _renderTexture(int width, int height, int generation) async {
    final image = await GrainOverlay.renderNoiseTexture(
      opacity: widget.opacity,
      width: width,
      height: height,
    );
    if (!mounted || generation != _generation) {
      // Superseded while rendering (resize/opacity change raced the await).
      image.dispose();
      return;
    }
    _texture?.dispose();
    setState(() {
      _texture = image;
      _textureSize = Size(width.toDouble(), height.toDouble());
      _textureOpacity = widget.opacity;
    });
  }

  /// Test hook: the currently cached texture.
  @visibleForTesting
  ui.Image? get debugTexture => _texture;

  void _disposeTexture() {
    _texture?.dispose();
    _texture = null;
  }

  @override
  void dispose() {
    _generation++;
    _disposeTexture();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) {
      return const SizedBox.shrink();
    }
    return RepaintBoundary(
      child: CustomPaint(
        painter: _GrainPainter(texture: _texture),
        size: Size.infinite,
      ),
    );
  }
}

class _GrainPainter extends CustomPainter {
  final ui.Image? texture;

  _GrainPainter({required this.texture});

  @override
  void paint(Canvas canvas, Size size) {
    final image = texture;
    if (image == null) return;
    // One draw call replaces the per-cell circle loop. The texture is rendered
    // at logical scale (the previous painter also worked in logical coords),
    // so compositing scales it exactly as the circles were scaled before.
    canvas.drawImageRect(
      image,
      Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
      Offset.zero & size,
      Paint(),
    );
  }

  @override
  bool shouldRepaint(_GrainPainter oldDelegate) =>
      oldDelegate.texture != texture;
}
