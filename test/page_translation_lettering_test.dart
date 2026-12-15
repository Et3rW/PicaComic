import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/foundation/page_translation/bubble_shape.dart';
import 'package:pica_comic/foundation/page_translation/lettering.dart';
import 'package:pica_comic/foundation/page_translation/ocr_types.dart';
import 'package:pica_comic/foundation/page_translation/page_renderer.dart';
import 'package:pica_comic/foundation/page_translation/text_eraser.dart';
import 'package:pica_comic/foundation/page_translation/translation_settings.dart';

// Programmatic RGBA drawing helpers (no real manga pages).
class _Canvas {
  _Canvas(this.width, this.height, [int fillRgb = 0x808080])
      : pixels = Uint8List(width * height * 4) {
    fill(fillRgb);
  }

  final int width;
  final int height;
  final Uint8List pixels;

  RgbaImage toImage() => RgbaImage(width, height, pixels);

  void setPixel(int x, int y, int rgb) {
    if (x < 0 || y < 0 || x >= width || y >= height) return;
    var p = (y * width + x) * 4;
    pixels[p] = (rgb >> 16) & 0xFF;
    pixels[p + 1] = (rgb >> 8) & 0xFF;
    pixels[p + 2] = rgb & 0xFF;
    pixels[p + 3] = 255;
  }

  int getPixel(int x, int y) {
    var p = (y * width + x) * 4;
    return (pixels[p] << 16) | (pixels[p + 1] << 8) | pixels[p + 2];
  }

  void fill(int rgb) {
    var r = (rgb >> 16) & 0xFF;
    var g = (rgb >> 8) & 0xFF;
    var b = rgb & 0xFF;
    for (var i = 0; i < width * height; i++) {
      var p = i * 4;
      pixels[p] = r;
      pixels[p + 1] = g;
      pixels[p + 2] = b;
      pixels[p + 3] = 255;
    }
  }

  void fillRect(int l, int t, int r, int b, int rgb) {
    for (var y = t; y < b; y++) {
      for (var x = l; x < r; x++) {
        setPixel(x, y, rgb);
      }
    }
  }

  void drawRectBubble(int l, int t, int r, int b,
      {int bg = 0xFFFFFF, int border = 0x000000, int stroke = 3}) {
    fillRect(l, t, r, b, border);
    fillRect(l + stroke, t + stroke, r - stroke, b - stroke, bg);
  }

  void drawOvalBubble(double cx, double cy, double rx, double ry,
      {int bg = 0xFFFFFF,
      int border = 0x000000,
      double stroke = 3.0,
      int Function(int x, int y)? bgAt}) {
    var x0 = (cx - rx - stroke - 1).floor();
    var x1 = (cx + rx + stroke + 1).ceil();
    var y0 = (cy - ry - stroke - 1).floor();
    var y1 = (cy + ry + stroke + 1).ceil();
    for (var y = y0; y <= y1; y++) {
      for (var x = x0; x <= x1; x++) {
        var dx = (x + 0.5 - cx) / rx;
        var dy = (y + 0.5 - cy) / ry;
        var dOuter = dx * dx + dy * dy;
        var idx = (x + 0.5 - cx) / math.max(1.0, rx - stroke);
        var idy = (y + 0.5 - cy) / math.max(1.0, ry - stroke);
        var dInner = idx * idx + idy * idy;
        if (dInner <= 1.0) {
          setPixel(x, y, bgAt != null ? bgAt(x, y) : bg);
        } else if (dOuter <= 1.0) {
          setPixel(x, y, border);
        }
      }
    }
  }

  /// Draws synthetic glyph-like bars inside [rect] so there are real strokes
  /// and gaps between them.
  void drawFakeGlyphs(PixelRect rect, {int ink = 0x101010}) {
    var cols = math.max(2, rect.width ~/ 16);
    var rows = math.max(2, rect.height ~/ 18);
    var cellW = rect.width / cols;
    var cellH = rect.height / rows;
    for (var r = 0; r < rows; r++) {
      for (var c = 0; c < cols; c++) {
        var x = (rect.left + c * cellW + cellW * 0.25).round();
        var y = (rect.top + r * cellH + cellH * 0.2).round();
        var gw = math.max(3, (cellW * 0.5).round());
        var gh = math.max(3, (cellH * 0.55).round());
        // Cross stroke inside each cell.
        fillRect(x, y + gh ~/ 2 - 1, x + gw, y + gh ~/ 2 + 2, ink);
        fillRect(x + gw ~/ 2 - 1, y, x + gw ~/ 2 + 2, y + gh, ink);
      }
    }
  }

  /// Draws a tail triangle protruding out of the bottom of an oval bubble.
  void drawTail(int baseLeft, int baseRight, int baseY, int tipX, int tipY,
      {int bg = 0xFFFFFF, int border = 0x000000}) {
    var minY = math.min(baseY, tipY);
    var maxY = math.max(baseY, tipY);
    for (var y = minY; y <= maxY; y++) {
      var t = (y - baseY) / math.max(1, tipY - baseY);
      var xl = (baseLeft + (tipX - baseLeft) * t).round();
      var xr = (baseRight + (tipX - baseRight) * t).round();
      if (xl > xr) {
        var tmp = xl;
        xl = xr;
        xr = tmp;
      }
      for (var x = xl - 2; x <= xr + 2; x++) {
        if (x >= xl && x <= xr && y < maxY - 2) {
          setPixel(x, y, bg);
        } else {
          setPixel(x, y, border);
        }
      }
    }
  }
}

void _applyPatch(_Canvas canvas, ErasePatch patch) {
  var r = patch.rect;
  for (var y = 0; y < r.height; y++) {
    for (var x = 0; x < r.width; x++) {
      var p = (y * r.width + x) * 4;
      if (patch.rgba[p + 3] == 0) continue;
      var rgb =
          (patch.rgba[p] << 16) | (patch.rgba[p + 1] << 8) | patch.rgba[p + 2];
      canvas.setPixel(r.left + x, r.top + y, rgb);
    }
  }
}

/// Simple deterministic fake width measurer: CJK chars = 1.0em, Latin/digits
/// = 0.55em, spaces = 0.35em.
double _fakeMeasure(String text, double fontSize) {
  var w = 0.0;
  for (var r in text.runes) {
    if (r == 0x20) {
      w += fontSize * 0.35;
    } else if (r < 0x80) {
      w += fontSize * 0.55;
    } else {
      w += fontSize;
    }
  }
  return w;
}

void main() {
  group('bubble shape analysis', () {
    test('detects oval bubble interior and keeps bands inside the oval', () {
      final c = _Canvas(400, 400, 0x606060);
      c.drawOvalBubble(200, 200, 120, 90);
      const textRect = PixelRect(140, 160, 260, 240);
      c.drawFakeGlyphs(textRect);

      const block = BlockRegion(
        rect: textRect,
        lineRects: [
          PixelRect(140, 165, 260, 195),
          PixelRect(140, 205, 260, 235),
        ],
        vertical: false,
        background: 0xFFFFFF,
        foreground: 0x101010,
        bubble: PixelRect(80, 110, 320, 290),
      );
      final shape = analyzeBubbleShape(c.toImage(), block);
      expect(shape.hasDetectedShape, isTrue);
      expect(shape.containsLayout(200, 200), isTrue);
      // Corner of bounding box is outside the oval.
      expect(shape.containsLayout(85, 115), isFalse);
      // Middle band is wider than top band.
      final mid = shape.spansHorizontal(190, 210);
      final top = shape.spansHorizontal(125, 145);
      expect(mid, isNotEmpty);
      expect(top, isNotEmpty);
      expect(mid.first.$2 - mid.first.$1, greaterThan(top.first.$2 - top.first.$1));
    });

    test('detects rectangular caption box', () {
      final c = _Canvas(400, 300, 0x707070);
      c.drawRectBubble(60, 50, 340, 230);
      const textRect = PixelRect(90, 90, 310, 190);
      c.drawFakeGlyphs(textRect);

      const block = BlockRegion(
        rect: textRect,
        lineRects: [PixelRect(90, 120, 310, 160)],
        vertical: false,
        background: 0xFFFFFF,
        foreground: 0x101010,
        bubble: PixelRect(60, 50, 340, 230),
      );
      final shape = analyzeBubbleShape(c.toImage(), block);
      expect(shape.hasDetectedShape, isTrue);
      final top = shape.spansHorizontal(65, 85);
      final mid = shape.spansHorizontal(130, 150);
      expect(top, isNotEmpty);
      expect(mid, isNotEmpty);
      // Nearly equal widths across a rectangle.
      expect(((top.first.$2 - top.first.$1) - (mid.first.$2 - mid.first.$1)).abs(),
          lessThan(8.0));
    });

    test('trims narrow tail and ignores inward spikes in band checks', () {
      final c = _Canvas(400, 450, 0x505050);
      c.drawOvalBubble(200, 160, 100, 80);
      // Narrow tail poking down to y=320.
      c.drawTail(195, 205, 235, 200, 320);
      // Inward black spike piercing from the right at y=160.
      c.fillRect(255, 158, 305, 162, 0x000000);
      const textRect = PixelRect(140, 120, 240, 200);
      c.drawFakeGlyphs(textRect);

      const block = BlockRegion(
        rect: textRect,
        lineRects: [PixelRect(140, 140, 240, 180)],
        vertical: false,
        background: 0xFFFFFF,
        foreground: 0x101010,
        bubble: PixelRect(100, 80, 300, 325),
      );
      final shape = analyzeBubbleShape(c.toImage(), block);
      expect(shape.hasDetectedShape, isTrue);
      // Tail tip is trimmed away by opening.
      expect(shape.containsLayout(200, 300), isFalse);
      // Band crossing y=160 respects the inward spike at x=255.
      final spikeBand = shape.spansHorizontal(150, 170);
      expect(spikeBand, isNotEmpty);
      expect(spikeBand.first.$2, lessThanOrEqualTo(256));
    });

    test('detects bubble clipped against the page edge', () {
      final c = _Canvas(400, 400, 0x555555);
      // Half-oval clipped against the left page edge x = 0.
      c.drawOvalBubble(20, 200, 140, 100);
      const textRect = PixelRect(20, 160, 110, 240);
      c.drawFakeGlyphs(textRect);

      const block = BlockRegion(
        rect: textRect,
        lineRects: [PixelRect(20, 180, 110, 220)],
        vertical: false,
        background: 0xFFFFFF,
        foreground: 0x101010,
        bubble: PixelRect(0, 100, 160, 300),
      );
      final shape = analyzeBubbleShape(c.toImage(), block);
      expect(shape.hasDetectedShape, isTrue);
      expect(shape.containsLayout(60, 200), isTrue);
      expect(shape.containsLayout(190, 200), isFalse);
    });

    test('detects black-background white-text bubble', () {
      final c = _Canvas(400, 400, 0xE0E0E0);
      c.drawOvalBubble(200, 200, 110, 85, bg: 0x121212, border: 0xFFFFFF);
      const textRect = PixelRect(140, 165, 260, 235);
      c.drawFakeGlyphs(textRect, ink: 0xF5F5F5);

      const block = BlockRegion(
        rect: textRect,
        lineRects: [PixelRect(140, 180, 260, 220)],
        vertical: false,
        background: 0x121212,
        foreground: 0xF5F5F5,
        bubble: PixelRect(90, 115, 310, 285),
      );
      final shape = analyzeBubbleShape(c.toImage(), block);
      expect(shape.hasDetectedShape, isTrue);
      expect(shape.containsLayout(200, 200), isTrue);
      expect((shape.backgroundColor >> 16) & 0xFF, lessThan(40));
    });

    test('rejects unclosed bubble and falls back to superellipse or rect', () {
      // Open background matching bubble colour (no closed outline).
      final c = _Canvas(400, 400, 0xFFFFFF);
      const textRect = PixelRect(150, 170, 250, 230);
      c.drawFakeGlyphs(textRect);

      const withBubble = BlockRegion(
        rect: textRect,
        lineRects: [PixelRect(150, 185, 250, 215)],
        vertical: false,
        background: 0xFFFFFF,
        foreground: 0x101010,
        bubble: PixelRect(100, 120, 300, 280),
      );
      final fallbackBubble = analyzeBubbleShape(c.toImage(), withBubble);
      expect(fallbackBubble.hasDetectedShape, isFalse);
      expect(fallbackBubble.hasBubbleFallback, isTrue);
      // Superellipse inset ~8%: centre is inside, outer corner is outside.
      expect(fallbackBubble.containsLayout(200, 200), isTrue);
      expect(fallbackBubble.containsLayout(102, 122), isFalse);

      const withoutBubble = BlockRegion(
        rect: textRect,
        lineRects: [PixelRect(150, 185, 250, 215)],
        vertical: false,
        background: 0xFFFFFF,
        foreground: 0x101010,
      );
      final fallbackRect = analyzeBubbleShape(c.toImage(), withoutBubble);
      expect(fallbackRect.hasDetectedShape, isFalse);
      expect(fallbackRect.hasBubbleFallback, isFalse);
      expect(fallbackRect.bounds.toList(), textRect.toList());
    });

    test('partitions a shared bubble between two blocks without entering other rect',
        () {
      final c = _Canvas(500, 400, 0x505050);
      c.drawOvalBubble(250, 200, 190, 110);
      const leftRect = PixelRect(110, 165, 210, 235);
      const rightRect = PixelRect(290, 165, 390, 235);
      c.drawFakeGlyphs(leftRect);
      c.drawFakeGlyphs(rightRect);

      const sharedBox = PixelRect(60, 90, 440, 310);
      final blocks = [
        const BlockRegion(
          rect: leftRect,
          lineRects: [PixelRect(110, 180, 210, 220)],
          vertical: false,
          background: 0xFFFFFF,
          foreground: 0x101010,
          bubble: sharedBox,
        ),
        const BlockRegion(
          rect: rightRect,
          lineRects: [PixelRect(290, 180, 390, 220)],
          vertical: false,
          background: 0xFFFFFF,
          foreground: 0x101010,
          bubble: sharedBox,
        ),
      ];
      final shapes = analyzeBubbleShapes(c.toImage(), blocks);
      expect(shapes[0].hasDetectedShape, isTrue);
      expect(shapes[1].hasDetectedShape, isTrue);
      expect(shapes[0].bounds.right, lessThanOrEqualTo(255));
      expect(shapes[1].bounds.left, greaterThanOrEqualTo(245));
      // Neither shape enters the other block's rect.
      expect(shapes[0].containsLayout(340, 200), isFalse);
      expect(shapes[1].containsLayout(160, 200), isFalse);
    });

    test('finds bubble shape for legacy records without bubble field', () {
      final c = _Canvas(400, 400, 0x454545);
      c.drawOvalBubble(200, 200, 110, 85);
      const textRect = PixelRect(150, 175, 250, 225);
      c.drawFakeGlyphs(textRect);

      const legacy = BlockRegion(
        rect: textRect,
        lineRects: [PixelRect(150, 185, 250, 215)],
        vertical: false,
        background: 0xFFFFFF,
        foreground: 0x101010,
        bubble: null,
      );
      final shape = analyzeBubbleShape(c.toImage(), legacy);
      expect(shape.hasDetectedShape, isTrue);
      expect(shape.bounds.width, greaterThan(textRect.width + 60));
      expect(shape.containsLayout(110, 200), isTrue);
      expect(shape.containsLayout(40, 200), isFalse);
    });
  });

  group('text erasing', () {
    test('erases black text on white bubble cleanly without touching outline',
        () {
      final c = _Canvas(400, 400, 0x505050);
      c.drawOvalBubble(200, 200, 110, 85, bg: 0xFFFFFF, border: 0x000000);
      final beforePixels = Uint8List.fromList(c.pixels);
      const textRect = PixelRect(145, 165, 255, 235);
      c.drawFakeGlyphs(textRect, ink: 0x111111);

      const block = BlockRegion(
        rect: textRect,
        lineRects: [PixelRect(145, 180, 255, 220)],
        vertical: false,
        background: 0xFFFFFF,
        foreground: 0x111111,
        bubble: PixelRect(90, 115, 310, 285),
      );
      final shape = analyzeBubbleShape(c.toImage(), block);
      final res = eraseBlock(c.toImage(), block, shape);
      expect(res.erased, isTrue);
      expect(res.method, EraseMethod.containerFill);
      expect(res.patch, isNotNull);

      _applyPatch(c, res.patch!);
      // No dark ink residue inside textRect.
      for (var y = textRect.top; y < textRect.bottom; y++) {
        for (var x = textRect.left; x < textRect.right; x++) {
          final rgb = c.getPixel(x, y);
          expect((rgb >> 16) & 0xFF, greaterThan(240));
        }
      }
      // Every bubble outline pixel is bit-for-bit identical to before.
      for (var y = 0; y < c.height; y++) {
        for (var x = 0; x < c.width; x++) {
          final p = (y * c.width + x) * 4;
          final wasOutline =
              beforePixels[p] == 0 && beforePixels[p + 1] == 0 && beforePixels[p + 2] == 0;
          if (wasOutline) {
            expect(c.getPixel(x, y), 0x000000);
          }
        }
      }
    });

    test('a text box whose corners stick out of the bubble still finds it', () {
      final c = _Canvas(300, 300, 0xFFFFFF)
        ..drawOvalBubble(150, 150, 80, 100)
        ..fillRect(140, 90, 160, 210, 0x000000);
      // Corners of the box lie on the white page outside the oval.
      const block = BlockRegion(
        rect: PixelRect(72, 56, 228, 244),
        lineRects: [PixelRect(136, 86, 164, 214)],
        bubble: PixelRect(68, 48, 232, 252),
        vertical: true,
        background: 0xFFFFFF,
        foreground: 0x000000,
      );
      final shape = analyzeBubbleShape(c.toImage(), block);
      expect(shape.hasDetectedShape, isTrue);
      expect(eraseBlock(c.toImage(), block, shape).method,
          EraseMethod.containerFill);
    });

    test('a stroke touching the bubble edge is erased with the rest', () {
      final c = _Canvas(300, 200, 0x60A060)
        ..fillRect(40, 40, 260, 160, 0xFFFFFF);
      for (var x = 60; x < 220; x += 30) {
        c.fillRect(x, 80, x + 16, 110, 0x000000);
      }
      // The last stroke runs against the green outside the bubble.
      c.fillRect(246, 80, 262, 110, 0x000000);
      final image = c.toImage();
      const block = BlockRegion(
        rect: PixelRect(50, 72, 270, 118),
        lineRects: [PixelRect(50, 72, 270, 118)],
        bubble: PixelRect(38, 38, 262, 162),
        vertical: false,
        background: 0xFFFFFF,
        foreground: 0x000000,
      );
      final result = eraseBlock(image, block, analyzeBubbleShape(image, block));
      expect(result.method, EraseMethod.containerFill);
      final patch = result.patch!;
      final at = ((95 - patch.rect.top) * patch.rect.width +
              (252 - patch.rect.left)) *
          4;
      expect(patch.rgba[at + 3], 255);
      expect(patch.rgba[at], greaterThan(240));
    });

    test('erases white text on black bubble cleanly without touching outline',
        () {
      final c = _Canvas(400, 400, 0xD0D0D0);
      c.drawOvalBubble(200, 200, 110, 85, bg: 0x141414, border: 0xFFFFFF);
      final beforePixels = Uint8List.fromList(c.pixels);
      const textRect = PixelRect(145, 165, 255, 235);
      c.drawFakeGlyphs(textRect, ink: 0xFAFAFA);

      const block = BlockRegion(
        rect: textRect,
        lineRects: [PixelRect(145, 180, 255, 220)],
        vertical: false,
        background: 0x141414,
        foreground: 0xFAFAFA,
        bubble: PixelRect(90, 115, 310, 285),
      );
      final shape = analyzeBubbleShape(c.toImage(), block);
      final res = eraseBlock(c.toImage(), block, shape);
      expect(res.erased, isTrue);
      expect(res.patch, isNotNull);

      _applyPatch(c, res.patch!);
      for (var y = textRect.top; y < textRect.bottom; y++) {
        for (var x = textRect.left; x < textRect.right; x++) {
          final rgb = c.getPixel(x, y);
          expect((rgb >> 16) & 0xFF, lessThan(35));
        }
      }
      // White outline untouched.
      for (var y = 0; y < c.height; y++) {
        for (var x = 0; x < c.width; x++) {
          final p = (y * c.width + x) * 4;
          if (beforePixels[p] == 255 &&
              beforePixels[p + 1] == 255 &&
              beforePixels[p + 2] == 255) {
            expect(c.getPixel(x, y), 0xFFFFFF);
          }
        }
      }
    });

    test('erases text on a gradient bubble using local per-pixel background',
        () {
      int gradAt(int x, int y) {
        final v = (245 - ((y - 115) * 70 ~/ 170)).clamp(170, 245);
        return (v << 16) | (v << 8) | v;
      }

      final c = _Canvas(400, 400, 0x303030);
      c.drawOvalBubble(200, 200, 115, 85, border: 0x000000, bgAt: gradAt);
      final cleanPixels = Uint8List.fromList(c.pixels);
      const textRect = PixelRect(145, 155, 255, 245);
      c.drawFakeGlyphs(textRect, ink: 0x101010);

      const block = BlockRegion(
        rect: textRect,
        lineRects: [
          PixelRect(145, 165, 255, 195),
          PixelRect(145, 205, 255, 235),
        ],
        vertical: false,
        background: 0xD0D0D0,
        foreground: 0x101010,
        bubble: PixelRect(85, 115, 315, 285),
      );
      final shape = analyzeBubbleShape(c.toImage(), block);
      expect(shape.hasDetectedShape, isTrue);
      final res = eraseBlock(c.toImage(), block, shape);
      expect(res.erased, isTrue);
      expect(res.method, EraseMethod.containerLocal);
      expect(res.patch, isNotNull);

      _applyPatch(c, res.patch!);
      // Every erased pixel stays close to the true local gradient colour (not a
      // single flat colour across top and bottom).
      var maxErr = 0;
      for (var y = textRect.top; y < textRect.bottom; y++) {
        for (var x = textRect.left; x < textRect.right; x++) {
          final p = (y * c.width + x) * 4;
          final err = (c.pixels[p] - cleanPixels[p]).abs();
          if (err > maxErr) maxErr = err;
        }
      }
      expect(maxErr, lessThan(18));
      // Top and bottom inside textRect preserve the gradient slope.
      final topLum = (c.getPixel(200, 162) >> 16) & 0xFF;
      final botLum = (c.getPixel(200, 238) >> 16) & 0xFF;
      expect(topLum - botLum, greaterThan(20));
    });

    test('free text over busy textured artwork uses inpaint fallback or line backing instead of leaving source ink',
        () {
      // High-contrast screentone / checkerboard artwork background.
      final c = _Canvas(300, 300);
      for (var y = 0; y < 300; y++) {
        for (var x = 0; x < 300; x++) {
          final dark = ((x ~/ 3) + (y ~/ 3)).isEven;
          c.setPixel(x, y, dark ? 0x252525 : 0xE5E5E5);
        }
      }
      const textRect = PixelRect(90, 120, 210, 175);
      c.drawFakeGlyphs(textRect, ink: 0x050505);

      const block = BlockRegion(
        rect: textRect,
        lineRects: [PixelRect(90, 125, 210, 170)],
        vertical: false,
        background: 0xCCCCCC,
        foreground: 0x050505,
      );
      final shape = analyzeBubbleShape(c.toImage(), block);
      expect(shape.hasDetectedShape, isFalse);

      final res = eraseBlock(c.toImage(), block, shape);
      expect(res.erased || res.useLineBacking, isTrue);
      if (res.erased) {
        expect(res.method, EraseMethod.inpaintFallback);
        expect(res.forceStroke, isTrue);
        expect(res.patch, isNotNull);
      }

      final resLine = eraseBlock(c.toImage(), block, shape,
          preferLineBackingOnSmear: true);
      expect(resLine.useLineBacking, isTrue);
      expect(resLine.method, EraseMethod.lineBacking);
    });

    test('open bubble uses connected-component erasing and keeps outline intact',
        () {
      // White paper outside + open oval outline (bottom gap), so flood-fill
      // leaks out and hasDetectedShape is false.
      final c = _Canvas(400, 400, 0xFFFFFF);
      c.drawOvalBubble(200, 200, 110, 85, bg: 0xFFFFFF, border: 0x000000);
      // Open a wide gap at the bottom of the bubble outline.
      c.fillRect(165, 275, 235, 295, 0xFFFFFF);
      final beforeOutline = Uint8List.fromList(c.pixels);

      const textRect = PixelRect(145, 165, 255, 235);
      c.drawFakeGlyphs(textRect, ink: 0x101010);

      const block = BlockRegion(
        rect: textRect,
        lineRects: [PixelRect(145, 180, 255, 220)],
        vertical: false,
        background: 0xFFFFFF,
        foreground: 0x101010,
        bubble: PixelRect(90, 115, 310, 285),
      );
      final shape = analyzeBubbleShape(c.toImage(), block);
      expect(shape.hasDetectedShape, isFalse);
      expect(shape.hasBubbleFallback, isTrue);

      final res = eraseBlock(c.toImage(), block, shape);
      expect(res.erased, isTrue);
      expect(res.method, EraseMethod.containerComponents);
      expect(res.patch, isNotNull);

      _applyPatch(c, res.patch!);
      // Every glyph pixel inside textRect is erased cleanly.
      for (var y = textRect.top; y < textRect.bottom; y++) {
        for (var x = textRect.left; x < textRect.right; x++) {
          expect((c.getPixel(x, y) >> 16) & 0xFF, greaterThan(240));
        }
      }
      // Every remaining black bubble outline pixel is untouched.
      for (var y = 0; y < c.height; y++) {
        for (var x = 0; x < c.width; x++) {
          final p = (y * c.width + x) * 4;
          if (beforeOutline[p] == 0 &&
              beforeOutline[p + 1] == 0 &&
              beforeOutline[p + 2] == 0) {
            expect(c.getPixel(x, y), 0x000000);
          }
        }
      }
    });

    test('bubble-less text on non-uniform borderless ground is not mistaken for a bubble',
        () {
      // Smooth brown-to-cyan ground without a crisp black bubble outline.
      final c = _Canvas(400, 400, 0xA08060);
      for (var y = 0; y < 400; y++) {
        for (var x = 0; x < 400; x++) {
          final r = (140 + ((x - 200) * 35 ~/ 200)).clamp(90, 200);
          final g = (120 + ((y - 200) * 40 ~/ 200)).clamp(80, 190);
          final b = (110 + (((x + y) % 19) * 2)).clamp(80, 180);
          c.setPixel(x, y, (r << 16) | (g << 8) | b);
        }
      }
      const textRect = PixelRect(120, 150, 280, 240);
      c.drawFakeGlyphs(textRect, ink: 0x101010);

      const block = BlockRegion(
        rect: textRect,
        lineRects: [PixelRect(120, 175, 280, 215)],
        vertical: false,
        background: 0x908070,
        foreground: 0x101010,
      );
      final shape = analyzeBubbleShape(c.toImage(), block);
      expect(shape.hasDetectedShape, isFalse);
      expect(shape.isBubble, isFalse);
    });

    test('ignores mis-associated bubble box with low overlap', () {
      const marginBlock = BlockRegion(
        rect: PixelRect(107, 13, 228, 58),
        lineRects: [PixelRect(107, 13, 228, 58)],
        vertical: false,
        background: 0xFFFFFF,
        foreground: 0x101010,
        bubble: PixelRect(150, 35, 466, 159),
      );
      expect(effectiveBubbleOf(marginBlock), isNull);
    });
  });

  group('lettering layout', () {
    BubbleShape ovalShape(double cx, double cy, double rx, double ry,
        {int bg = 0xFFFFFF}) {
      final win = PixelRect(
        (cx - rx - 4).floor(),
        (cy - ry - 4).floor(),
        (cx + rx + 4).ceil(),
        (cy + ry + 4).ceil(),
      );
      final w = win.width;
      final h = win.height;
      final mask = Uint8List(w * h);
      for (var y = 0; y < h; y++) {
        for (var x = 0; x < w; x++) {
          final dx = (win.left + x + 0.5 - cx) / rx;
          final dy = (win.top + y + 0.5 - cy) / ry;
          if (dx * dx + dy * dy <= 1.0) mask[y * w + x] = 1;
        }
      }
      return BubbleShape(
        window: win,
        bounds: PixelRect(
          (cx - rx).round(),
          (cy - ry).round(),
          (cx + rx).round(),
          (cy + ry).round(),
        ),
        centroidX: cx,
        centroidY: cy,
        backgroundColor: bg,
        hasDetectedShape: true,
        hasBubbleFallback: false,
        layoutMask: mask,
      );
    }

    BubbleShape rectShape(PixelRect r, {bool isBubble = true}) {
      if (!isBubble) {
        return BubbleShape(
          window: r,
          bounds: r,
          centroidX: r.centerX,
          centroidY: r.centerY,
          backgroundColor: 0xFFFFFF,
          hasDetectedShape: false,
          hasBubbleFallback: false,
        );
      }
      final mask = Uint8List(r.width * r.height)..fillRange(0, r.area, 1);
      return BubbleShape(
        window: r,
        bounds: r,
        centroidX: r.centerX,
        centroidY: r.centerY,
        backgroundColor: 0xFFFFFF,
        hasDetectedShape: true,
        hasBubbleFallback: false,
        layoutMask: mask,
      );
    }

    test('every placed glyph stays inside its oval shape', () {
      final shape = ovalShape(200, 200, 110, 90);
      final block = LetteringBlock(
        region: const BlockRegion(
          rect: PixelRect(130, 160, 270, 240),
          lineRects: [PixelRect(130, 180, 270, 210)],
          vertical: false,
          background: 0xFFFFFF,
          foreground: 0x000000,
          bubble: PixelRect(90, 110, 310, 290),
        ),
        shape: shape,
        translation: '今天天气真不错，我们一起去散步吧！',
        erased: true,
        inkRatio: 0.2,
      );
      final res = layoutPage(
        [block],
        pageWidth: 800,
        pageHeight: 1100,
        measureText: _fakeMeasure,
      );
      final ts = res.blocks.single;
      expect(ts.overflowed, isFalse);
      for (final g in ts.glyphs) {
        // All four corners of every line sit inside the oval mask.
        expect(shape.containsLayout(g.x.floor() + 1, g.y.floor() + 1), isTrue);
        expect(shape.containsLayout(g.right.ceil() - 1, g.y.floor() + 1), isTrue);
        expect(shape.containsLayout(g.x.floor() + 1, g.bottom.ceil() - 1), isTrue);
        expect(shape.containsLayout(g.right.ceil() - 1, g.bottom.ceil() - 1),
            isTrue);
      }
    });

    test('uses uniform page font size across normal bubbles and larger for shouts',
        () {
      // Three bubbles: two normal (~24px original), one large shout (~54px).
      final b1 = LetteringBlock(
        region: const BlockRegion(
          rect: PixelRect(60, 60, 220, 180),
          lineRects: [PixelRect(60, 100, 220, 128)],
          vertical: false,
          background: 0xFFFFFF,
          foreground: 0x000000,
          bubble: PixelRect(40, 40, 240, 200),
        ),
        shape: rectShape(const PixelRect(40, 40, 240, 200)),
        translation: '没问题。',
        erased: true,
        inkRatio: 0.2,
      );
      final b2 = LetteringBlock(
        region: const BlockRegion(
          rect: PixelRect(320, 60, 560, 220),
          lineRects: [PixelRect(320, 100, 560, 130)],
          vertical: false,
          background: 0xFFFFFF,
          foreground: 0x000000,
          bubble: PixelRect(300, 40, 580, 240),
        ),
        shape: rectShape(const PixelRect(300, 40, 580, 240)),
        translation: '我们现在出发吧！',
        erased: true,
        inkRatio: 0.2,
      );
      final shout = LetteringBlock(
        region: const BlockRegion(
          rect: PixelRect(120, 340, 420, 500),
          lineRects: [PixelRect(120, 380, 420, 444)],
          vertical: false,
          background: 0xFFFFFF,
          foreground: 0x000000,
          bubble: PixelRect(80, 300, 460, 540),
        ),
        shape: rectShape(const PixelRect(80, 300, 460, 540)),
        translation: '住手！',
        erased: true,
        inkRatio: 0.2,
      );

      final res = layoutPage(
        [b1, b2, shout],
        pageWidth: 800,
        pageHeight: 1100,
        measureText: _fakeMeasure,
      );
      // Normal bubbles share the same page font size.
      expect(res.blocks[0].fontSize, closeTo(res.blocks[1].fontSize, 0.5));
      // Shout (>= 1.3x page size) is noticeably larger.
      expect(res.blocks[2].fontSize, greaterThan(res.pageFontSize * 1.4));
    });

    test('respects kinsoku and keeps ellipsis, numbers, and words unbroken',
        () {
      final shape = rectShape(const PixelRect(50, 50, 210, 260));
      final block = LetteringBlock(
        region: const BlockRegion(
          rect: PixelRect(60, 60, 200, 250),
          lineRects: [PixelRect(60, 80, 200, 106)],
          vertical: false,
          background: 0xFFFFFF,
          foreground: 0x000000,
          bubble: PixelRect(50, 50, 210, 260),
        ),
        shape: shape,
        translation: '「你好」，第2026年……Hello！',
        erased: true,
        inkRatio: 0.2,
      );
      final res = layoutPage(
        [block],
        pageWidth: 800,
        pageHeight: 1100,
        measureText: _fakeMeasure,
      );
      final lines = [for (final g in res.blocks.single.glyphs) g.text];
      expect(lines.length, greaterThanOrEqualTo(2));
      const badStart = '，。、；：！？…—）」』】》”’';
      const badEnd = '（「『【《“‘';
      for (var i = 0; i < lines.length; i++) {
        final l = lines[i];
        if (i > 0) {
          expect(badStart.contains(l[0]), isFalse,
              reason: 'line "$l" starts with closing punctuation');
        }
        if (i < lines.length - 1) {
          expect(badEnd.contains(l[l.length - 1]), isFalse,
              reason: 'line "$l" ends with opening punctuation');
        }
      }
      final joined = lines.join('\n');
      expect(joined, contains('2026'));
      expect(joined, contains('……'));
      expect(joined, contains('Hello'));
    });

    test('vertical layout orders columns right-to-left with CJK punctuation rules',
        () {
      final shape = rectShape(const PixelRect(100, 80, 260, 360));
      final block = LetteringBlock(
        region: const BlockRegion(
          rect: PixelRect(110, 90, 250, 350),
          lineRects: [
            PixelRect(205, 90, 240, 350),
            PixelRect(155, 90, 190, 350),
          ],
          vertical: true,
          background: 0xFFFFFF,
          foreground: 0x000000,
          bubble: PixelRect(100, 80, 260, 360),
        ),
        shape: shape,
        translation: '你好，现在24点了...真的吗?!第100次——走！',
        erased: true,
        inkRatio: 0.2,
      );
      final res = layoutPage(
        [block],
        pageWidth: 800,
        pageHeight: 1100,
        measureText: _fakeMeasure,
        allowVertical: true,
      );
      final ts = res.blocks.single;
      expect(ts.vertical, isTrue);

      // Group glyphs by column x.
      final colXs = <double>[];
      for (final g in ts.glyphs) {
        if (!colXs.any((x) => (x - g.x).abs() < 1.0)) colXs.add(g.x);
      }
      expect(colXs.length, greaterThanOrEqualTo(2));
      // Right-to-left column order: first column has greater x than second.
      expect(colXs[0], greaterThan(colXs[1]));

      // Columns are top-aligned at the same Y in a rectangular box.
      final firstColTop = ts.glyphs
          .where((g) => (g.x - colXs[0]).abs() < 1.0)
          .map((g) => g.y)
          .reduce(math.min);
      final secondColTop = ts.glyphs
          .where((g) => (g.x - colXs[1]).abs() < 1.0)
          .map((g) => g.y)
          .reduce(math.min);
      expect((firstColTop - secondColTop).abs(), lessThan(1.0));

      // Special vertical glyphs.
      final comma = ts.glyphs.firstWhere((g) => g.text == '，');
      expect(comma.kind, GlyphKind.cornerPunct);
      final ellipses =
          ts.glyphs.where((g) => g.kind == GlyphKind.verticalEllipsis).toList();
      expect(ellipses.length, 2); // `...` converted to `……` (two cells)
      final twoDigit = ts.glyphs.firstWhere((g) => g.text == '24');
      expect(twoDigit.rotation, 0.0);
      expect(twoDigit.scaleX, lessThanOrEqualTo(1.0));
      final threeDigit = ts.glyphs.firstWhere((g) => g.text == '100');
      expect(threeDigit.rotation, closeTo(math.pi / 2, 1e-4));
      final bangQuestion = ts.glyphs.firstWhere((g) => g.text == '?!');
      expect(bangQuestion.rotation, 0.0);
      expect(bangQuestion.scaleX, greaterThanOrEqualTo(0.78));
      final dash = ts.glyphs.firstWhere((g) => g.text == '——');
      expect(dash.rotation, closeTo(math.pi / 2, 1e-4));
    });

    test('wide bubble (>1.6 aspect) stays horizontal even when original is vertical',
        () {
      final wideShape = rectShape(const PixelRect(50, 100, 410, 260));
      final block = LetteringBlock(
        region: const BlockRegion(
          rect: PixelRect(60, 110, 400, 250),
          lineRects: [PixelRect(200, 110, 230, 250)],
          vertical: true,
          background: 0xFFFFFF,
          foreground: 0x000000,
          bubble: PixelRect(50, 100, 410, 260),
        ),
        shape: wideShape,
        translation: '宽气泡保持横排。',
        erased: true,
        inkRatio: 0.2,
      );
      final res = layoutPage(
        [block],
        pageWidth: 800,
        pageHeight: 1100,
        measureText: _fakeMeasure,
        allowVertical: true,
      );
      expect(res.blocks.single.vertical, isFalse);
    });

    test('tight bubble shrinks margin first, overflows with stroke only when <0.8x, avoids neighbours and respects min size',
        () {
      // Reference bubbles set pageFontSize ~ 26px.
      final ref1 = LetteringBlock(
        region: const BlockRegion(
          rect: PixelRect(50, 50, 250, 200),
          lineRects: [PixelRect(50, 100, 250, 130)],
          vertical: false,
          background: 0xFFFFFF,
          foreground: 0x000000,
          bubble: PixelRect(40, 40, 260, 210),
        ),
        shape: rectShape(const PixelRect(40, 40, 260, 210)),
        translation: '好的！',
        erased: true,
        inkRatio: 0.2,
      );
      final ref2 = LetteringBlock(
        region: const BlockRegion(
          rect: PixelRect(500, 50, 720, 200),
          lineRects: [PixelRect(500, 100, 720, 130)],
          vertical: false,
          background: 0xFFFFFF,
          foreground: 0x000000,
          bubble: PixelRect(490, 40, 730, 210),
        ),
        shape: rectShape(const PixelRect(490, 40, 730, 210)),
        translation: '没问题。',
        erased: true,
        inkRatio: 0.2,
      );
      // Small bubble with a lot of text placed above a neighbour block.
      final crammed = LetteringBlock(
        region: const BlockRegion(
          rect: PixelRect(200, 350, 320, 410),
          lineRects: [PixelRect(200, 365, 320, 395)],
          vertical: false,
          background: 0xFFFFFF,
          foreground: 0x000000,
          bubble: PixelRect(190, 340, 330, 420),
        ),
        shape: rectShape(const PixelRect(190, 340, 330, 420)),
        translation: '这是一段非常长但气泡很小放不下的台词需要溢出排版处理',
        erased: true,
        inkRatio: 0.2,
      );
      final neighbour = LetteringBlock(
        region: const BlockRegion(
          rect: PixelRect(180, 460, 350, 560),
          lineRects: [PixelRect(180, 495, 350, 525)],
          vertical: false,
          background: 0xFFFFFF,
          foreground: 0x000000,
          bubble: PixelRect(170, 450, 360, 570),
        ),
        shape: rectShape(const PixelRect(170, 450, 360, 570)),
        translation: '旁边的话',
        erased: true,
        inkRatio: 0.2,
      );

      final res = layoutPage(
        [ref1, ref2, crammed, neighbour],
        pageWidth: 1000,
        pageHeight: 1400,
        measureText: _fakeMeasure,
      );
      final minSize = math.max(9.0, 1000 * 0.011);
      final crammedTs = res.blocks[2];
      final neighbourTs = res.blocks[3];
      expect(crammedTs.overflowed, isTrue);
      expect(crammedTs.needsStroke, isTrue);
      expect(crammedTs.fontSize, greaterThanOrEqualTo(minSize - 0.01));
      // Stays on page and avoids the neighbour's text rect and typeset bounds.
      expect(crammedTs.bounds.left, greaterThanOrEqualTo(0));
      expect(crammedTs.bounds.right, lessThanOrEqualTo(1000));
      expect(crammedTs.bounds.top, greaterThanOrEqualTo(0));
      expect(crammedTs.bounds.bottom, lessThanOrEqualTo(1400));
      expect(
          crammedTs.bounds
              .overlaps(LayoutRect.fromPixelRect(neighbour.region.rect)),
          isFalse);
      expect(crammedTs.bounds.overlaps(neighbourTs.bounds), isFalse);
    });

    test('narrow vertical free-text widens only when <0.8x page size and respects clearance',
        () {
      // Normal bubble sets pageFontSize ~ 34px.
      final refBubble = LetteringBlock(
        region: const BlockRegion(
          rect: PixelRect(40, 40, 240, 160),
          lineRects: [PixelRect(40, 80, 240, 120)],
          vertical: false,
          background: 0xFFFFFF,
          foreground: 0x000000,
          bubble: PixelRect(20, 20, 260, 180),
        ),
        shape: rectShape(const PixelRect(20, 20, 260, 180)),
        translation: '你好！',
        erased: true,
        inkRatio: 0.2,
      );
      // Narrow vertical free-text that fits well below 0.8 * pageFontSize in
      // its 40px rect, with artwork clearance of 0px on left and 60px on right.
      final freeBlock = LetteringBlock(
        region: const BlockRegion(
          rect: PixelRect(300, 200, 340, 420),
          lineRects: [PixelRect(300, 200, 340, 420)],
          vertical: false,
          background: 0xFFFFFF,
          foreground: 0x000000,
        ),
        shape: rectShape(const PixelRect(300, 200, 340, 420), isBubble: false),
        translation: '旁白说明文字内容',
        erased: true,
        inkRatio: 0.18,
        clearLeftPx: 0.0,
        clearRightPx: 60.0,
      );
      final res = layoutPage(
        [refBubble, freeBlock],
        pageWidth: 800,
        pageHeight: 1100,
        measureText: _fakeMeasure,
        allowVertical: false,
      );
      final ts = res.blocks[1];
      // Widened into the clear right side, never encroaching on the blocked left.
      expect(ts.bounds.width, greaterThan(40));
      expect(ts.bounds.width, lessThanOrEqualTo(40 * 2.5 + 2));
      expect(ts.bounds.left, greaterThanOrEqualTo(298));
      expect(ts.needsStroke, isTrue);
    });

    test('prefers even margins across column counts rather than fewest columns',
        () {
      // Caption box (180x240) with 13 CJK chars at ~24px: 2 columns cram top &
      // bottom (7+6 chars = 168px tall, 54px wide), while 3 columns balance all
      // four sides evenly.
      final shape = rectShape(const PixelRect(76, 354, 255, 597));
      final block = LetteringBlock(
        region: const BlockRegion(
          rect: PixelRect(107, 382, 225, 570),
          lineRects: [
            PixelRect(190, 382, 220, 570),
            PixelRect(150, 382, 180, 570),
            PixelRect(110, 382, 140, 570),
          ],
          vertical: true,
          background: 0xFFFFFF,
          foreground: 0x000000,
          bubble: PixelRect(76, 354, 255, 597),
        ),
        shape: shape,
        translation: '还必须通过医师国家考试才行',
        erased: true,
        inkRatio: 0.2,
      );
      final res = layoutPage(
        [block],
        pageWidth: 1000,
        pageHeight: 1500,
        measureText: _fakeMeasure,
        allowVertical: true,
      );
      final colXs = <double>[];
      for (final g in res.blocks.single.glyphs) {
        if (!colXs.any((x) => (x - g.x).abs() < 1.0)) colXs.add(g.x);
      }
      expect(colXs.length, greaterThanOrEqualTo(3));
    });

    test('prefers breaking after punctuation and avoids 1-character widow lines',
        () {
      final shape = rectShape(const PixelRect(900, 1500, 1135, 1620));
      final block = LetteringBlock(
        region: const BlockRegion(
          rect: PixelRect(940, 1520, 1125, 1615),
          lineRects: [
            PixelRect(940, 1520, 1125, 1548),
            PixelRect(940, 1552, 1125, 1580),
          ],
          vertical: false,
          background: 0xFFFFFF,
          foreground: 0x000000,
          bubble: PixelRect(900, 1500, 1135, 1620),
        ),
        shape: shape,
        translation: '比赛结束了！……快逃命吧！',
        erased: true,
        inkRatio: 0.2,
      );
      final res = layoutPage(
        [block],
        pageWidth: 1200,
        pageHeight: 1700,
        measureText: _fakeMeasure,
        allowVertical: false,
      );
      final lines = [for (final g in res.blocks.single.glyphs) g.text];
      expect(lines.first.endsWith('！'), isTrue,
          reason: 'should break after exclamation mark, got $lines');
      expect(lines.last.runes.length, greaterThan(1));
    });

    test('readableTextColor snaps greyscale ink to crisp black/white and deepens chromatic colours',
        () {
      // Anti-aliased grey dark ink on white snaps to near-black.
      expect(readableTextColor(0x4A4A4A, 0xFFFFFF), 0x111111);
      // Anti-aliased light ink on dark snaps to near-white.
      expect(readableTextColor(0xC8C8C8, 0x151515), 0xFAFAFA);
      // Chromatic red stays red-dominant while meeting crisp contrast on white.
      final red = readableTextColor(0xE06060, 0xFFFFFF);
      expect((red >> 16) & 0xFF, greaterThan((red >> 8) & 0xFF));
      expect((red >> 16) & 0xFF, greaterThan(red & 0xFF));
      expect(contrastRatio(red, 0xFFFFFF), greaterThanOrEqualTo(4.5));
    });

    test('vertical comma/period sit in upper-right quadrant for zh and centred for zh-TW',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      const family = 'PicaPunctTestNotoSC';
      final fontBytes =
          await File('fonts/NotoSansSC-Regular.ttf').readAsBytes();
      final loader = FontLoader(family)
        ..addFont(Future.value(ByteData.sublistView(fontBytes)));
      await loader.load();

      Future<(double, double)> measurePunctCentroid(
          String punct, String targetLang) async {
        const w = 220, h = 260;
        final recorder = ui.PictureRecorder();
        final canvas = ui.Canvas(
            recorder, const ui.Rect.fromLTWH(0, 0, 220, 260));
        canvas.drawRect(const ui.Rect.fromLTWH(0, 0, 220, 260),
            ui.Paint()..color = const ui.Color(0xFFFFFFFF));
        final pic = recorder.endRecording();
        final baseImg = await pic.toImage(w, h);
        pic.dispose();
        final rawData =
            await baseImg.toByteData(format: ui.ImageByteFormat.rawRgba);
        final rgba = RgbaImage(w, h, rawData!.buffer.asUint8List());
        try {
          // Draw a 2-char vertical block: "一" then `punct`, so `punct` sits in
          // its own cell right below "一".
          final block = TranslatedBlock(
            rect: const PixelRect(80, 40, 140, 200),
            lineRects: const [PixelRect(85, 45, 135, 195)],
            original: 'あ$punct',
            translation: '一$punct',
            vertical: true,
            background: 0xFFFFFF,
            foreground: 0x000000,
            bubble: const PixelRect(30, 20, 190, 240),
          );
          final png = await renderTranslatedPage(
            baseImg,
            [block],
            rgba: rgba,
            mode: TranslationLetteringMode.erase,
            orientation: TranslationOrientation.followOriginal,
            targetLanguageCode: targetLang,
            fontFamily: family,
          );
          final decoded = await decodePage(png);
          try {
            // Find the ink bounding boxes of the two vertical cells: top cell
            // ("一") and bottom cell (`punct`), separated by empty rows.
            final pixels = decoded.rgba.pixels;
            final rowHasInk = List<bool>.filled(h, false);
            for (var y = 0; y < h; y++) {
              for (var x = 0; x < w; x++) {
                final p = (y * w + x) * 4;
                if (pixels[p] < 180) {
                  rowHasInk[y] = true;
                  break;
                }
              }
            }
            // Locate cell X centre from the top glyph ("一").
            var firstStart = -1, firstEnd = -1;
            var secondStart = -1, secondEnd = -1;
            for (var y = 0; y < h; y++) {
              if (rowHasInk[y]) {
                if (firstStart < 0) {
                  firstStart = y;
                } else if (firstEnd >= 0 && secondStart < 0) {
                  secondStart = y;
                }
              } else {
                if (firstStart >= 0 && firstEnd < 0) {
                  firstEnd = y;
                } else if (secondStart >= 0 && secondEnd < 0) {
                  secondEnd = y;
                }
              }
            }
            if (secondStart >= 0 && secondEnd < 0) secondEnd = h;
            expect(firstStart, greaterThanOrEqualTo(0));
            expect(secondStart, greaterThan(firstEnd));

            // Determine cell box of the first glyph ("一") and infer cell size.
            var firstMinX = w, firstMaxX = 0;
            var firstSumY = 0.0, firstN = 0;
            for (var y = firstStart; y < firstEnd; y++) {
              for (var x = 0; x < w; x++) {
                final p = (y * w + x) * 4;
                if (pixels[p] < 180) {
                  if (x < firstMinX) firstMinX = x;
                  if (x > firstMaxX) firstMaxX = x;
                  firstSumY += y;
                  firstN++;
                }
              }
            }
            final cellCenterX = (firstMinX + firstMaxX) / 2.0;
            final cellSize = (firstMaxX - firstMinX + 1).toDouble();
            // "一" sits vertically centred in cell 0, so cell 1 starts at
            // firstCenterY + cellSize / 2.
            final cell1Top = (firstSumY / firstN) + cellSize / 2.0;
            final cell1Left = cellCenterX - cellSize / 2.0;

            var sx = 0.0, sy = 0.0, wt = 0.0;
            for (var y = secondStart; y < secondEnd; y++) {
              for (var x = 0; x < w; x++) {
                final p = (y * w + x) * 4;
                final darkness = 255 - pixels[p];
                if (darkness > 40) {
                  sx += x * darkness;
                  sy += y * darkness;
                  wt += darkness;
                }
              }
            }
            expect(wt, greaterThan(0));
            return (
              (sx / wt - cell1Left) / cellSize,
              (sy / wt - cell1Top) / cellSize,
            );
          } finally {
            decoded.dispose();
          }
        } finally {
          baseImg.dispose();
        }
      }

      for (final punct in ['，', '。', '、']) {
        final (fx, fy) = await measurePunctCentroid(punct, 'zh');
        expect(fx, greaterThan(0.5),
            reason: 'zh "$punct" ink centroid x=$fx should be in right half');
        expect(fx, lessThan(1.0),
            reason: 'zh "$punct" ink centroid x=$fx should stay inside cell');
        expect(fy, lessThan(0.5),
            reason: 'zh "$punct" ink centroid y=$fy should be in upper half');
        expect(fy, greaterThan(0.0),
            reason: 'zh "$punct" ink centroid y=$fy should stay inside cell');
      }

      // Traditional Chinese (zh-TW) does not shift corner punctuation.
      final (twX, twY) = await measurePunctCentroid('，', 'zh-TW');
      final (scX, scY) = await measurePunctCentroid('，', 'zh');
      expect(scX - twX, greaterThan(0.3));
      expect(twY - scY, greaterThan(0.3));
    });
  });
}
