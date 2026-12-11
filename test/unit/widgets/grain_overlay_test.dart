// Grain overlay visual-equivalence contract (task 1.2 of
// ui-perf-battery-polish): the pre-rendered texture must be (a) deterministic,
// (b) pixel-identical to the original per-cell painter's output, and
// (c) statistically consistent with the old algorithm's density/alpha.
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:curatedfeeds/widgets/grain_overlay.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<ui.Image> rasterize(Future<ui.Image> Function() make) {
    // toImage is a real (non-test) rasterizer call.
    return TestWidgetsFlutterBinding.ensureInitialized()
        .runAsync<ui.Image>(make)
        .then((value) => value!);
  }

  Future<List<int>> pngOrRgbaBytes(ui.Image image) async {
    final data = await rasterize(() async => image).then((img) async {
      return img.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
    });
    return data!.buffer.asUint8List().toList();
  }

  /// The ORIGINAL painter algorithm (pre-refactor), kept verbatim here as the
  /// equivalence reference: same seed, cell size, traversal and draw calls.
  Future<ui.Image> originalPainterTexture(double opacity, int w, int h) {
    return rasterize(() async {
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      final random = math.Random(42);
      final paint = Paint();
      const cellSize = 4.0;
      final cols = (w / cellSize).ceil();
      final rows = (h / cellSize).ceil();
      for (var y = 0; y < rows; y++) {
        for (var x = 0; x < cols; x++) {
          final value = random.nextDouble();
          if (value > 0.5) {
            paint.color = Colors.white.withValues(
              alpha: (random.nextDouble() * opacity).clamp(0.0, 1.0),
            );
            canvas.drawCircle(
              Offset(
                x * cellSize + random.nextDouble() * cellSize,
                y * cellSize + random.nextDouble() * cellSize,
              ),
              0.5 + random.nextDouble() * 0.5,
              paint,
            );
          }
        }
      }
      final picture = recorder.endRecording();
      final image = await picture.toImage(w, h);
      picture.dispose();
      return image;
    });
  }

  group('GrainOverlay noise texture', () {
    const size = 64;

    testWidgets('widget caches a texture of the layout size', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: size.toDouble(),
              height: size.toDouble(),
              child: const GrainOverlay(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final state = tester.state(find.byType(GrainOverlay)) as dynamic;
      final ui.Image? texture = state.debugTexture as ui.Image?;
      expect(texture, isNotNull);
      // The texture is sized to the screen (the overlay always fills it in
      // the app) and must at least cover the painted area.
      expect(texture!.width, greaterThanOrEqualTo(size));
      expect(texture.height, greaterThanOrEqualTo(size));
    });

    test('rendering is deterministic for the same inputs', () async {
      final a = await rasterize(
        () => GrainOverlay.renderNoiseTexture(
          opacity: 0.04,
          width: size,
          height: size,
        ),
      );
      final b = await rasterize(
        () => GrainOverlay.renderNoiseTexture(
          opacity: 0.04,
          width: size,
          height: size,
        ),
      );
      expect(
        await pngOrRgbaBytes(a),
        await pngOrRgbaBytes(b),
        reason: 'same seed and geometry must produce identical bytes',
      );
    });

    test('texture is pixel-identical to the original painter output', () async {
      final ref = await originalPainterTexture(0.04, size, size);
      final tex = await rasterize(
        () => GrainOverlay.renderNoiseTexture(
          opacity: 0.04,
          width: size,
          height: size,
        ),
      );
      expect(
        await pngOrRgbaBytes(tex),
        await pngOrRgbaBytes(ref),
        reason: 'pre-render must reproduce the old per-cell circle drawing',
      );
    });

    test('density and alpha match the algorithm contract', () async {
      final tex = await rasterize(
        () => GrainOverlay.renderNoiseTexture(
          opacity: 0.04,
          width: size,
          height: size,
        ),
      );
      final bytes = await pngOrRgbaBytes(tex);
      // RGBA straight: every 4th byte is alpha.
      var nonTransparent = 0;
      var maxAlpha = 0;
      for (var i = 3; i < bytes.length; i += 4) {
        final a = bytes[i];
        if (a > 0) nonTransparent++;
        if (a > maxAlpha) maxAlpha = a;
      }
      final covered = nonTransparent / (size * size);
      // ~50% of 16px^2 cells draw one circle (avg radius 0.75 -> ~1.8px^2
      // area), and anti-aliased edges spread alpha to neighbouring pixels:
      // measured coverage lands near 11%. Assert the observed band.
      expect(covered, greaterThan(0.05));
      expect(covered, lessThan(0.20));
      // Max alpha must never exceed the configured opacity.
      expect(maxAlpha, lessThanOrEqualTo((0.04 * 255).ceil()));
      // And it must not be blank.
      expect(nonTransparent, greaterThan(0));
    });
  });
}
