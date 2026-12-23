// Adapted from Panelglass (https://github.com/smnexstudio/Panelglass),
// Apache License 2.0: BalloonFit.kt and Raster.kt.
// Changes: ported to Dart, generalized flood-fill beyond white paper to any
// sampled bubble background (including dark bubbles), added interior-edge leak
// checks for page-edge bubbles, strict shape validation for bubble-less blocks,
// morphological opening to trim tails/spikes, Voronoi-style partitioning for
// shared bubbles, superellipse fallback, and multi-row/column band span queries
// (inspired by Koharu room.rs).

import 'dart:math' as math;
import 'dart:typed_data';

import 'ocr_types.dart';

/// A 1D open interval `[start, end]` in page pixel coordinates.
typedef Span = (double start, double end);

// Shared lightweight raster utilities reused by text_eraser.dart.

int rgbLum(int r, int g, int b) => (r * 77 + g * 151 + b * 28) >> 8;

int colorLum(int rgb) =>
    rgbLum((rgb >> 16) & 0xFF, (rgb >> 8) & 0xFF, rgb & 0xFF);

int colorDist(int r1, int g1, int b1, int r2, int g2, int b2) => math.max(
      (r1 - r2).abs(),
      math.max((g1 - g2).abs(), (b1 - b2).abs()),
    );

/// Separable square dilation (`dilate: true`) or erosion (`dilate: false`).
Uint8List morphMask(Uint8List mask, int w, int h, int radius,
    {required bool dilate}) {
  if (radius <= 0) return Uint8List.fromList(mask);
  var tmp = Uint8List(w * h);
  var out = Uint8List(w * h);

  // Horizontal pass.
  for (var y = 0; y < h; y++) {
    var row = y * w;
    var last = -radius - 1;
    for (var x = 0; x < w; x++) {
      var hit = dilate ? mask[row + x] != 0 : mask[row + x] == 0;
      if (hit) last = x;
      tmp[row + x] = dilate
          ? (x - last <= radius ? 1 : 0)
          : (x - last > radius ? 1 : 0);
    }
    last = w + radius;
    for (var x = w - 1; x >= 0; x--) {
      var hit = dilate ? mask[row + x] != 0 : mask[row + x] == 0;
      if (hit) last = x;
      if (last - x <= radius) tmp[row + x] = dilate ? 1 : 0;
    }
  }
  // Vertical pass.
  for (var x = 0; x < w; x++) {
    var last = -radius - 1;
    for (var y = 0; y < h; y++) {
      var hit = dilate ? tmp[y * w + x] != 0 : tmp[y * w + x] == 0;
      if (hit) last = y;
      out[y * w + x] = dilate
          ? (y - last <= radius ? 1 : 0)
          : (y - last > radius ? 1 : 0);
    }
    last = h + radius;
    for (var y = h - 1; y >= 0; y--) {
      var hit = dilate ? tmp[y * w + x] != 0 : tmp[y * w + x] == 0;
      if (hit) last = y;
      if (last - y <= radius) out[y * w + x] = dilate ? 1 : 0;
    }
  }
  return out;
}

Uint8List dilateMask(Uint8List mask, int w, int h, int radius) =>
    morphMask(mask, w, h, radius, dilate: true);

Uint8List erodeMask(Uint8List mask, int w, int h, int radius) =>
    morphMask(mask, w, h, radius, dilate: false);

/// Pure-Dart description of one text block needed for shape analysis and
/// pixel erasing (no `dart:ui` dependency so it can run inside `Isolate.run`).
class BlockRegion {
  const BlockRegion({
    required this.rect,
    required this.lineRects,
    required this.vertical,
    required this.background,
    required this.foreground,
    this.bubble,
    this.original = '',
  });

  final PixelRect rect;
  final List<PixelRect> lineRects;
  final bool vertical;

  /// Initial 0xRRGGBB estimates from OCR.
  final int background;
  final int foreground;

  /// Enclosing speech bubble box when detected by the bubble model.
  final PixelRect? bubble;

  final String original;
}

/// Estimated original lettering height in pixels for [block].
double estimateOriginalFontSize(BlockRegion block) {
  if (block.lineRects.isNotEmpty) {
    var sum = 0.0;
    for (var line in block.lineRects) {
      sum += block.vertical ? line.width : line.height;
    }
    return ((sum / block.lineRects.length) * 0.85).clamp(10.0, 96.0);
  }
  var chars = 0;
  for (var rune in block.original.runes) {
    if (rune > 0x20) chars++;
  }
  chars = math.max(1, chars);
  var w = math.max(1, block.rect.width).toDouble();
  var h = math.max(1, block.rect.height).toDouble();
  var est = math.sqrt((w * h) / chars);
  var upper = math.max(10.0, (block.vertical ? w : h) * 0.85);
  return est.clamp(10.0, math.min(96.0, upper));
}

/// Measured usable area for one block: either a flood-filled bubble mask, a
/// conservative superellipse fallback (when [BlockRegion.bubble] encloses the
/// block but flood fill failed), or the text box itself (free text on artwork).
class BubbleShape {
  BubbleShape({
    required this.window,
    required this.bounds,
    required this.centroidX,
    required this.centroidY,
    required this.backgroundColor,
    required this.hasDetectedShape,
    required this.hasBubbleFallback,
    this.rawInsideMask,
    this.reachedMask,
    this.layoutMask,
  }) {
    if (layoutMask != null) {
      _buildSpans(layoutMask!);
    }
  }

  final PixelRect window;
  final PixelRect bounds;
  final double centroidX;
  final double centroidY;
  final int backgroundColor;
  final bool hasDetectedShape;
  final bool hasBubbleFallback;
  final Uint8List? rawInsideMask;
  final Uint8List? reachedMask;
  final Uint8List? layoutMask;

  bool get isBubble => hasDetectedShape || hasBubbleFallback;

  List<List<Span>>? _rowSpans;
  List<List<Span>>? _colSpans;

  void _buildSpans(Uint8List mask) {
    var w = window.width;
    var h = window.height;
    var ox = window.left.toDouble();
    var oy = window.top.toDouble();

    _rowSpans = List<List<Span>>.generate(h, (y) {
      var spans = <Span>[];
      var base = y * w;
      var x = 0;
      while (x < w) {
        while (x < w && mask[base + x] == 0) {
          x++;
        }
        if (x >= w) break;
        var start = x;
        while (x < w && mask[base + x] != 0) {
          x++;
        }
        spans.add((ox + start, ox + x));
      }
      return spans;
    }, growable: false);

    _colSpans = List<List<Span>>.generate(w, (x) {
      var spans = <Span>[];
      var y = 0;
      while (y < h) {
        while (y < h && mask[y * w + x] == 0) {
          y++;
        }
        if (y >= h) break;
        var start = y;
        while (y < h && mask[y * w + x] != 0) {
          y++;
        }
        spans.add((oy + start, oy + y));
      }
      return spans;
    }, growable: false);
  }

  /// Whether `(x, y)` in page coordinates is inside the layout shape.
  bool containsLayout(int x, int y) {
    var mask = layoutMask;
    if (mask == null) {
      return x >= bounds.left &&
          x < bounds.right &&
          y >= bounds.top &&
          y < bounds.bottom;
    }
    var lx = x - window.left;
    var ly = y - window.top;
    if (lx < 0 || ly < 0 || lx >= window.width || ly >= window.height) {
      return false;
    }
    return mask[ly * window.width + lx] != 0;
  }

  List<Span> spansHorizontal(double y0, double y1) => _bandSpans(
        _rowSpans,
        y0,
        y1,
        window.top,
        bounds.top.toDouble(),
        bounds.bottom.toDouble(),
        (bounds.left.toDouble(), bounds.right.toDouble()),
      );

  List<Span> paddedSpansHorizontal(double y0, double y1, double margin) =>
      _paddedBandSpans(
        _rowSpans,
        y0,
        y1,
        margin,
        window.top,
        bounds.top.toDouble(),
        bounds.bottom.toDouble(),
        (bounds.left.toDouble(), bounds.right.toDouble()),
      );

  List<Span> spansVertical(double x0, double x1) => _bandSpans(
        _colSpans,
        x0,
        x1,
        window.left,
        bounds.left.toDouble(),
        bounds.right.toDouble(),
        (bounds.top.toDouble(), bounds.bottom.toDouble()),
      );

  List<Span> paddedSpansVertical(double x0, double x1, double margin) =>
      _paddedBandSpans(
        _colSpans,
        x0,
        x1,
        margin,
        window.left,
        bounds.left.toDouble(),
        bounds.right.toDouble(),
        (bounds.top.toDouble(), bounds.bottom.toDouble()),
      );

  List<Span> _bandSpans(
    List<List<Span>>? table,
    double a0,
    double a1,
    int origin,
    double bMin,
    double bMax,
    Span fallback,
  ) {
    if (a1 <= a0) return const [];
    if (table == null) {
      if (a0 < bMin - 1e-6 || a1 > bMax + 1e-6) return const [];
      return [fallback];
    }
    var i0 = (a0 - origin).floor();
    var i1 = (a1 - 1e-6 - origin).floor();
    if (i0 < 0 || i1 >= table.length || i1 < i0) return const [];
    var spans = table[i0];
    for (var i = i0 + 1; i <= i1 && spans.isNotEmpty; i++) {
      spans = intersectSpans(spans, table[i]);
    }
    return spans;
  }

  List<Span> _paddedBandSpans(
    List<List<Span>>? table,
    double a0,
    double a1,
    double margin,
    int origin,
    double bMin,
    double bMax,
    Span fallback,
  ) {
    var spans = _shrinkSpans(
        _bandSpans(table, a0, a1, origin, bMin, bMax, fallback), margin);
    if (margin <= 0 || spans.isEmpty) return spans;
    if (table == null) {
      if (a0 - margin < bMin - 1e-6 || a1 + margin > bMax + 1e-6) {
        return const [];
      }
      return spans;
    }
    const samples = 6;
    for (var part = 0; part < samples && spans.isNotEmpty; part++) {
      var d = margin * (part + 0.5) / samples;
      var chord = math.sqrt(math.max(0.0, margin * margin - d * d));
      var lo = (a0 - d - origin).floor();
      var hi = (a1 + d - origin).floor();
      if (lo < 0 || hi >= table.length) return const [];
      spans = intersectSpans(spans, _shrinkSpans(table[lo], chord));
      if (spans.isEmpty) return const [];
      spans = intersectSpans(spans, _shrinkSpans(table[hi], chord));
    }
    var outerLo = (a0 - margin - origin).floor();
    var outerHi = (a1 + margin - 1e-6 - origin).floor();
    if (outerLo < 0 || outerHi >= table.length) return const [];
    spans = intersectSpans(spans, table[outerLo]);
    if (spans.isEmpty) return const [];
    return intersectSpans(spans, table[outerHi]);
  }

  BubbleShapeData toTransferData() => BubbleShapeData(
        window: window,
        bounds: bounds,
        centroidX: centroidX,
        centroidY: centroidY,
        backgroundColor: backgroundColor,
        hasDetectedShape: hasDetectedShape,
        hasBubbleFallback: hasBubbleFallback,
        layoutMask: layoutMask,
      );
}

/// Lightweight transfer representation of [BubbleShape] returned from a
/// background isolate to the main isolate for lettering.
class BubbleShapeData {
  const BubbleShapeData({
    required this.window,
    required this.bounds,
    required this.centroidX,
    required this.centroidY,
    required this.backgroundColor,
    required this.hasDetectedShape,
    required this.hasBubbleFallback,
    this.layoutMask,
  });

  final PixelRect window;
  final PixelRect bounds;
  final double centroidX;
  final double centroidY;
  final int backgroundColor;
  final bool hasDetectedShape;
  final bool hasBubbleFallback;
  final Uint8List? layoutMask;

  BubbleShape materialize() => BubbleShape(
        window: window,
        bounds: bounds,
        centroidX: centroidX,
        centroidY: centroidY,
        backgroundColor: backgroundColor,
        hasDetectedShape: hasDetectedShape,
        hasBubbleFallback: hasBubbleFallback,
        layoutMask: layoutMask,
      );
}

/// Intersection of two sorted span lists.
List<Span> intersectSpans(List<Span> a, List<Span> b) {
  if (a.isEmpty || b.isEmpty) return const [];
  var out = <Span>[];
  var i = 0, j = 0;
  while (i < a.length && j < b.length) {
    var start = math.max(a[i].$1, b[j].$1);
    var end = math.min(a[i].$2, b[j].$2);
    if (end > start) out.add((start, end));
    if (a[i].$2 < b[j].$2) {
      i++;
    } else {
      j++;
    }
  }
  return out;
}

List<Span> _shrinkSpans(List<Span> spans, double by) {
  if (by <= 0 || spans.isEmpty) return spans;
  var out = <Span>[];
  for (var s in spans) {
    var start = s.$1 + by;
    var end = s.$2 - by;
    if (end > start) out.add((start, end));
  }
  return out;
}

Span? holdingSpan(List<Span> spans, double axis) {
  for (var s in spans) {
    if (axis >= s.$1 && axis <= s.$2) return s;
  }
  return null;
}

Span? symmetricReach(List<Span> spans, double axis) {
  var span = holdingSpan(spans, axis);
  if (span == null) return null;
  var reach = math.min(axis - span.$1, span.$2 - axis);
  if (reach <= 0) return null;
  return (axis - reach, axis + reach);
}

/// Chooses one shared centre axis across [bands]: the span midpoint held by the
/// most bands, breaking ties by total symmetric width across those bands.
double? sharedAxisForBands(List<List<Span>> bands) {
  double? bestAxis;
  var bestCount = 0;
  var bestLength = -1.0;

  for (var band in bands) {
    for (var span in band) {
      var candidate = (span.$1 + span.$2) / 2.0;
      var count = 0;
      var length = 0.0;
      for (var other in bands) {
        var r = symmetricReach(other, candidate);
        if (r != null) {
          count++;
          length += r.$2 - r.$1;
        }
      }
      if (count > bestCount || (count == bestCount && length > bestLength)) {
        bestCount = count;
        bestLength = length;
        bestAxis = candidate;
      }
    }
  }
  return bestAxis;
}

/// Returns the effective bubble box for [block], discarding detections that
/// barely overlap the text box (e.g. a neighbouring bubble mis-associated with
/// margin text).
PixelRect? effectiveBubbleOf(BlockRegion block) {
  var b = block.bubble;
  if (b == null) return null;
  var l = math.max(block.rect.left, b.left);
  var t = math.max(block.rect.top, b.top);
  var r = math.min(block.rect.right, b.right);
  var bt = math.min(block.rect.bottom, b.bottom);
  if (r <= l || bt <= t) return null;
  var inter = (r - l) * (bt - t);
  if (block.rect.area > 0 && inter / block.rect.area < 0.55) return null;
  return b;
}

/// Computes bubble shapes for all [blocks] on [image], handling shared bubbles
/// (partitioned by nearest text box) and ensuring no shape enters another
/// block's `rect`.
List<BubbleShape> analyzeBubbleShapes(
    RgbaImage image, List<BlockRegion> blocks) {
  if (blocks.isEmpty) return const [];

  var effBubbles = [for (var b in blocks) effectiveBubbleOf(b)];
  var rawResults = [
    for (var i = 0; i < blocks.length; i++)
      _detectSingle(image, blocks[i], effBubbles[i]),
  ];

  // Symmetric sharing groups: blocks with matching effective bubble boxes, or
  // where one block's flood-filled mask covers another block's text centre.
  var shared = List<Set<int>>.generate(blocks.length, (_) => <int>{});
  for (var i = 0; i < blocks.length; i++) {
    for (var j = i + 1; j < blocks.length; j++) {
      if (_blocksShareBubble(blocks[i], effBubbles[i], rawResults[i],
          blocks[j], effBubbles[j], rawResults[j])) {
        shared[i].add(j);
        shared[j].add(i);
      }
    }
  }

  return [
    for (var i = 0; i < blocks.length; i++)
      _finalizeShape(i, blocks, rawResults[i], shared[i]),
  ];
}

BubbleShape analyzeBubbleShape(RgbaImage image, BlockRegion block) =>
    analyzeBubbleShapes(image, [block]).first;

class _RawShape {
  _RawShape({
    required this.window,
    required this.backgroundColor,
    required this.hasDetectedShape,
    required this.hasBubbleFallback,
    this.rawInsideMask,
    this.reachedMask,
  });

  final PixelRect window;
  final int backgroundColor;
  final bool hasDetectedShape;
  final bool hasBubbleFallback;
  final Uint8List? rawInsideMask;
  final Uint8List? reachedMask;

  bool contains(double px, double py) {
    var mask = rawInsideMask;
    if (mask == null) return false;
    var lx = px.floor() - window.left;
    var ly = py.floor() - window.top;
    if (lx < 0 || ly < 0 || lx >= window.width || ly >= window.height) {
      return false;
    }
    return mask[ly * window.width + lx] != 0;
  }
}

const _floodTolerance = 28;
const _seedMaxDist = 52;
const _globalColorCap = 72;
const _maxInteriorLeakRatio = 0.22;
const _maxBubblelessLeakRatio = 0.08;
const _maxFullBorderLeakRatio = 0.65;
const _dx4 = [-1, 1, 0, 0];
const _dy4 = [0, 0, -1, 1];

PixelRect _windowFor(BlockRegion block, PixelRect? bubble, int pageW, int pageH) {
  if (bubble != null) {
    var expandedBubble =
        PixelRect(bubble.left - 6, bubble.top - 6, bubble.right + 6, bubble.bottom + 6);
    var expandedRect = PixelRect(block.rect.left - 4, block.rect.top - 4,
        block.rect.right + 4, block.rect.bottom + 4);
    return expandedBubble.union(expandedRect).clamp(pageW, pageH);
  }
  var thickness = block.lineRects.isNotEmpty
      ? block.lineRects
              .map((l) => block.vertical ? l.width : l.height)
              .reduce((a, b) => a + b) /
          block.lineRects.length
      : estimateOriginalFontSize(block) / 0.85;
  var pad = (thickness * 2.0).round().clamp(24, 220);
  return PixelRect(
    block.rect.left - pad,
    block.rect.top - pad,
    block.rect.right + pad,
    block.rect.bottom + pad,
  ).clamp(pageW, pageH);
}

_RawShape _detectSingle(RgbaImage image, BlockRegion block, PixelRect? bubble) {
  var pageW = image.width;
  var pageH = image.height;
  var window = _windowFor(block, bubble, pageW, pageH);
  var w = window.width;
  var h = window.height;
  if (w < 8 || h < 8) {
    return _fallbackRaw(block, bubble, block.background);
  }

  var localRect = PixelRect(
    block.rect.left - window.left,
    block.rect.top - window.top,
    block.rect.right - window.left,
    block.rect.bottom - window.top,
  ).clamp(w, h);
  if (localRect.width < 2 || localRect.height < 2) {
    return _fallbackRaw(block, bubble, block.background);
  }

  var localLines = [
    for (var l in block.lineRects)
      PixelRect(l.left - window.left, l.top - window.top,
              l.right - window.left, l.bottom - window.top)
          .clamp(w, h),
  ];

  var rArr = Uint8List(w * h);
  var gArr = Uint8List(w * h);
  var bArr = Uint8List(w * h);
  var pixels = image.pixels;
  for (var y = 0; y < h; y++) {
    var srcRow = (window.top + y) * pageW + window.left;
    var dstRow = y * w;
    for (var x = 0; x < w; x++) {
      var p = (srcRow + x) * 4;
      rArr[dstRow + x] = pixels[p];
      gArr[dstRow + x] = pixels[p + 1];
      bArr[dstRow + x] = pixels[p + 2];
    }
  }

  var interiorSeeds = _interiorSeeds(localRect, localLines, w);
  var ringSeeds = _ringSeeds(localRect, w, h, bubble, window);
  var (bgR, bgG, bgB, darkInk, splitLum) =
      _estimateBackground(rArr, gArr, bArr, interiorSeeds, ringSeeds, block);
  var bgColor = (bgR << 16) | (bgG << 8) | bgB;
  var hasInkSplit = (colorLum(block.background) - colorLum(block.foreground)).abs() >= 30;

  bool isSeedBg(int idx) {
    var r = rArr[idx], g = gArr[idx], b = bArr[idx];
    if (colorDist(r, g, b, bgR, bgG, bgB) > _seedMaxDist) return false;
    if (hasInkSplit) {
      var lum = rgbLum(r, g, b);
      if (darkInk ? lum <= splitLum : lum >= splitLum) return false;
    }
    return true;
  }

  var checkTop = window.top > 0;
  var checkBottom = window.bottom < pageH;
  var checkLeft = window.left > 0;
  var checkRight = window.right < pageW;
  var interiorBorderTotal = (checkTop ? w : 0) +
      (checkBottom ? w : 0) +
      (checkLeft ? h : 0) +
      (checkRight ? h : 0);

  var reached = Uint8List(w * h);
  var stack = Int32List(w * h);

  // Areas already flooded. Each is a slice of [stack], which doubles as the
  // queue: areas never overlap, so all of them together fit in it.
  var seen = Uint8List(w * h);
  var used = 0;

  /// Floods the area around [seedIdx] into `stack[used, end)`, returns `end`
  /// and whether the area reaches a window edge that is not the page's edge.
  (int, bool) floodComponent(int seedIdx) {
    var sr = rArr[seedIdx], sg = gArr[seedIdx], sb = bArr[seedIdx];
    var head = used, end = used;
    var touchesEdge = false;
    stack[end++] = seedIdx;
    seen[seedIdx] = 1;
    while (head < end) {
      var i = stack[head++];
      var x = i % w;
      var y = i ~/ w;
      if ((checkTop && y == 0) ||
          (checkBottom && y == h - 1) ||
          (checkLeft && x == 0) ||
          (checkRight && x == w - 1)) {
        touchesEdge = true;
      }
      for (var d = 0; d < 4; d++) {
        var nx = x + _dx4[d];
        var ny = y + _dy4[d];
        if (nx < 0 || ny < 0 || nx >= w || ny >= h) continue;
        var ni = ny * w + nx;
        if (seen[ni] != 0) continue;
        if (colorDist(rArr[ni], gArr[ni], bArr[ni], sr, sg, sb) <= _floodTolerance &&
            colorDist(rArr[ni], gArr[ni], bArr[ni], bgR, bgG, bgB) <= _globalColorCap) {
          seen[ni] = 1;
          stack[end++] = ni;
        }
      }
    }
    return (end, touchesEdge);
  }

  int countBorderHits(Uint8List mask, {required bool interiorOnly}) {
    var hits = 0;
    if (!interiorOnly || checkTop) {
      for (var x = 0; x < w; x++) {
        if (mask[x] != 0) hits++;
      }
    }
    if (!interiorOnly || checkBottom) {
      var base = (h - 1) * w;
      for (var x = 0; x < w; x++) {
        if (mask[base + x] != 0) hits++;
      }
    }
    if (!interiorOnly || checkLeft) {
      for (var y = 0; y < h; y++) {
        if (mask[y * w] != 0) hits++;
      }
    }
    if (!interiorOnly || checkRight) {
      for (var y = 0; y < h; y++) {
        if (mask[y * w + w - 1] != 0) hits++;
      }
    }
    return hits;
  }

  // The largest background area under the text is the bubble. Smaller areas
  // count as part of it only when they are closed in by lettering: one that
  // reaches the window's edge lies outside, where the corners of the text box
  // stick out of a round bubble.
  var reachedCount = 0;
  var mainStart = 0, mainEnd = 0;
  void reach(int start, int end) {
    for (var k = start; k < end; k++) {
      if (reached[stack[k]] == 0) {
        reached[stack[k]] = 1;
        reachedCount++;
      }
    }
  }

  for (var idx in [...interiorSeeds, ...ringSeeds]) {
    if (seen[idx] != 0 || !isSeedBg(idx)) continue;
    var start = used;
    var (end, touchesEdge) = floodComponent(idx);
    used = end;
    if (!touchesEdge) reach(start, end);
    if (end - start > mainEnd - mainStart) {
      mainStart = start;
      mainEnd = end;
    }
  }
  reach(mainStart, mainEnd);

  if (reachedCount == 0) return _fallbackRaw(block, bubble, bgColor);

  // Leakage check.
  var maxLeak = bubble != null ? _maxInteriorLeakRatio : _maxBubblelessLeakRatio;
  if (interiorBorderTotal > 0) {
    if (countBorderHits(reached, interiorOnly: true) / interiorBorderTotal > maxLeak) {
      return _fallbackRaw(block, bubble, bgColor);
    }
  } else {
    var total = 2 * w + 2 * h;
    if (total > 0 &&
        countBorderHits(reached, interiorOnly: false) / total > _maxFullBorderLeakRatio) {
      return _fallbackRaw(block, bubble, bgColor);
    }
  }

  var rawInside = _closeHoles(reached, w, h, stack);
  var filledCount = 0;
  for (var i = 0; i < rawInside.length; i++) {
    if (rawInside[i] != 0) filledCount++;
  }
  var rectCovered = 0;
  for (var y = localRect.top; y < localRect.bottom; y++) {
    var row = y * w;
    for (var x = localRect.left; x < localRect.right; x++) {
      if (rawInside[row + x] != 0) rectCovered++;
    }
  }

  var minRequired = math.max(64, (localRect.area * 0.60).round());
  if (filledCount < minRequired ||
      (localRect.area > 0 && rectCovered / localRect.area < 0.60) ||
      reachedCount < filledCount * (bubble != null ? 0.45 : 0.55)) {
    return _fallbackRaw(block, bubble, bgColor);
  }

  if (bubble != null) {
    if (bubble.area > 0 && filledCount < bubble.area * 0.20) {
      return _fallbackRaw(block, bubble, bgColor);
    }
  } else {
    // Without a bubble-detector box, accept a flood-filled shape only when it
    // looks unmistakably like a closed speech bubble / caption box (uniform
    // background, crisp high-contrast outline, compact regular shape) so free
    // text on artwork never erases ground/sky patches.
    if (filledCount > pageW * pageH * 0.25 ||
        !_passesStrictBubblelessChecks(
          rArr,
          gArr,
          bArr,
          reached,
          rawInside,
          w,
          h,
          window,
          pageW,
          pageH,
          bgR,
          bgG,
          bgB,
          filledCount,
        )) {
      return _fallbackRaw(block, null, bgColor);
    }
  }

  var refinedBg =
      _meanReachedColor(rArr, gArr, bArr, reached, w, h, localRect) ?? bgColor;

  return _RawShape(
    window: window,
    backgroundColor: refinedBg,
    hasDetectedShape: true,
    hasBubbleFallback: false,
    rawInsideMask: rawInside,
    reachedMask: reached,
  );
}

bool _passesStrictBubblelessChecks(
  Uint8List rArr,
  Uint8List gArr,
  Uint8List bArr,
  Uint8List reached,
  Uint8List rawInside,
  int w,
  int h,
  PixelRect win,
  int pageW,
  int pageH,
  int bgR,
  int bgG,
  int bgB,
  int filledCount,
) {
  // 1) Uniform interior background check (rejects gradients / textured ground).
  var rs = <int>[];
  var gs = <int>[];
  var bs = <int>[];
  var sumLum = 0.0;
  var sumLum2 = 0.0;
  var bgN = 0;

  var minX = w, minY = h, maxX = -1, maxY = -1;
  var perim = 0;
  var edgeTotal = 0;
  var edgeSharp = 0;
  var bgLum = rgbLum(bgR, bgG, bgB);

  for (var y = 0; y < h; y++) {
    var row = y * w;
    for (var x = 0; x < w; x++) {
      var idx = row + x;
      if (rawInside[idx] != 0) {
        if (x < minX) minX = x;
        if (x > maxX) maxX = x;
        if (y < minY) minY = y;
        if (y > maxY) maxY = y;

        var isInner = x > 0 &&
            y > 0 &&
            x < w - 1 &&
            y < h - 1 &&
            rawInside[idx - 1] != 0 &&
            rawInside[idx + 1] != 0 &&
            rawInside[idx - w] != 0 &&
            rawInside[idx + w] != 0;
        if (!isInner) perim++;

        if (isInner && reached[idx] != 0) {
          var lum = rgbLum(rArr[idx], gArr[idx], bArr[idx]).toDouble();
          sumLum += lum;
          sumLum2 += lum * lum;
          bgN++;
          // Subsample for quantile range on large regions.
          if ((bgN & 3) == 1) {
            rs.add(rArr[idx]);
            gs.add(gArr[idx]);
            bs.add(bArr[idx]);
          }
        }
      } else {
        // Outer boundary pixel immediately adjacent to rawInside.
        var touches = (x > 0 && rawInside[idx - 1] != 0) ||
            (x + 1 < w && rawInside[idx + 1] != 0) ||
            (y > 0 && rawInside[idx - w] != 0) ||
            (y + 1 < h && rawInside[idx + w] != 0);
        if (!touches) continue;
        // Skip pixels sitting directly on the page border.
        var px = win.left + x;
        var py = win.top + y;
        if (px <= 0 || py <= 0 || px >= pageW - 1 || py >= pageH - 1) continue;
        edgeTotal++;
        var dist = colorDist(rArr[idx], gArr[idx], bArr[idx], bgR, bgG, bgB);
        var dLum = (rgbLum(rArr[idx], gArr[idx], bArr[idx]) - bgLum).abs();
        if (dist >= 42 || dLum >= 36) edgeSharp++;
      }
    }
  }

  if (bgN < 32 || rs.length < 8) return false;
  var meanLum = sumLum / bgN;
  var lumStd = math.sqrt(math.max(0.0, sumLum2 / bgN - meanLum * meanLum));
  if (lumStd > 14.0) return false;

  rs.sort();
  gs.sort();
  bs.sort();
  var lo = (rs.length * 0.05).floor();
  var hi = math.max(lo, (rs.length * 0.95).floor() - 1);
  var maxRange = math.max(
      rs[hi] - rs[lo], math.max(gs[hi] - gs[lo], bs[hi] - bs[lo]));
  if (maxRange > 36) return false;

  // 2) Crisp outline check: at least 60% of the outer rim has strong contrast.
  if (edgeTotal < 16 || edgeSharp / edgeTotal < 0.60) return false;

  // 3) Regularity: solidity and isoperimetric circularity.
  var bboxArea = (maxX - minX + 1) * (maxY - minY + 1);
  if (bboxArea <= 0 || filledCount / bboxArea < 0.50) return false;
  var circularity = perim > 0 ? (4.0 * math.pi * filledCount) / (perim * perim) : 0.0;
  if (circularity < 0.22) return false;

  return true;
}

_RawShape _fallbackRaw(BlockRegion block, PixelRect? bubble, int bgColor) {
  if (bubble == null) {
    return _RawShape(
      window: block.rect,
      backgroundColor: bgColor,
      hasDetectedShape: false,
      hasBubbleFallback: false,
    );
  }
  var b = bubble.union(block.rect);
  var w = b.width;
  var h = b.height;
  if (w < 4 || h < 4) {
    return _RawShape(
      window: block.rect,
      backgroundColor: bgColor,
      hasDetectedShape: false,
      hasBubbleFallback: false,
    );
  }
  var mask = Uint8List(w * h);
  var rx = math.max(2.0, b.width * 0.42);
  var ry = math.max(2.0, b.height * 0.42);
  var cx = b.width / 2.0;
  var cy = b.height / 2.0;

  // Superellipse (exponent 3): conservative in oval corners, roomy in boxes.
  for (var y = 0; y < h; y++) {
    var dy = ((y + 0.5 - cy) / ry).abs();
    if (dy > 1.0) continue;
    var dy3 = dy * dy * dy;
    var row = y * w;
    for (var x = 0; x < w; x++) {
      var dx = ((x + 0.5 - cx) / rx).abs();
      if (dx <= 1.0 && dx * dx * dx + dy3 <= 1.0) mask[row + x] = 1;
    }
  }
  return _RawShape(
    window: b,
    backgroundColor: bgColor,
    hasDetectedShape: false,
    hasBubbleFallback: true,
    rawInsideMask: mask,
  );
}

List<int> _interiorSeeds(
    PixelRect localRect, List<PixelRect> localLines, int w) {
  var out = <int>[];
  var step = math.max(3, math.min(localRect.width, localRect.height) ~/ 10);
  var gapStep = math.max(2, step ~/ 2);

  if (localLines.isNotEmpty) {
    for (var y = localRect.top + gapStep ~/ 2; y < localRect.bottom; y += gapStep) {
      for (var x = localRect.left + gapStep ~/ 2; x < localRect.right; x += gapStep) {
        var inLine = false;
        for (var l in localLines) {
          if (x >= l.left && x < l.right && y >= l.top && y < l.bottom) {
            inLine = true;
            break;
          }
        }
        if (!inLine) out.add(y * w + x);
      }
    }
  }
  for (var y = localRect.top + step ~/ 2; y < localRect.bottom; y += step) {
    for (var x = localRect.left + step ~/ 2; x < localRect.right; x += step) {
      out.add(y * w + x);
    }
  }
  if (out.isEmpty) {
    out.add(((localRect.top + localRect.bottom) ~/ 2) * w +
        (localRect.left + localRect.right) ~/ 2);
  }
  return out;
}

List<int> _ringSeeds(
    PixelRect localRect, int w, int h, PixelRect? bubble, PixelRect window) {
  var out = <int>[];
  var step = math.max(4, math.min(localRect.width, localRect.height) ~/ 6);
  var bLeft = bubble != null ? bubble.left - window.left : 0;
  var bTop = bubble != null ? bubble.top - window.top : 0;
  var bRight = bubble != null ? bubble.right - window.left : w;
  var bBottom = bubble != null ? bubble.bottom - window.top : h;

  void addIfValid(int x, int y) {
    if (x >= 0 && y >= 0 && x < w && y < h &&
        x >= bLeft && x < bRight && y >= bTop && y < bBottom) {
      out.add(y * w + x);
    }
  }

  for (var d in const [2, 5]) {
    var l = localRect.left - d;
    var t = localRect.top - d;
    var r = localRect.right - 1 + d;
    var b = localRect.bottom - 1 + d;
    for (var x = l; x <= r; x += step) {
      addIfValid(x, t);
      addIfValid(x, b);
    }
    for (var y = t; y <= b; y += step) {
      addIfValid(l, y);
      addIfValid(r, y);
    }
  }
  return out;
}

(int, int, int, bool, int) _estimateBackground(
  Uint8List rArr,
  Uint8List gArr,
  Uint8List bArr,
  List<int> interiorSeeds,
  List<int> ringSeeds,
  BlockRegion block,
) {
  var bgLum0 = colorLum(block.background);
  var fgLum0 = colorLum(block.foreground);
  var darkInk = fgLum0 < bgLum0;
  var splitLum = (bgLum0 + fgLum0) ~/ 2;
  var hasContrast = (bgLum0 - fgLum0).abs() >= 30;
  var samples = interiorSeeds.length >= 16
      ? interiorSeeds
      : [...interiorSeeds, ...ringSeeds];

  var rs = <int>[];
  var gs = <int>[];
  var bs = <int>[];
  if (hasContrast) {
    for (var idx in samples) {
      var lum = rgbLum(rArr[idx], gArr[idx], bArr[idx]);
      if (darkInk ? lum > splitLum : lum < splitLum) {
        rs.add(rArr[idx]);
        gs.add(gArr[idx]);
        bs.add(bArr[idx]);
      }
    }
  }
  if (rs.length < 4 && samples.isNotEmpty) {
    rs.clear();
    gs.clear();
    bs.clear();
    var hist = Int32List(16);
    for (var idx in samples) {
      hist[rgbLum(rArr[idx], gArr[idx], bArr[idx]) >> 4]++;
    }
    var bestBin = 0;
    for (var b = 1; b < 16; b++) {
      if (hist[b] > hist[bestBin]) bestBin = b;
    }
    var modeCenter = bestBin * 16 + 8;
    for (var idx in samples) {
      if ((rgbLum(rArr[idx], gArr[idx], bArr[idx]) - modeCenter).abs() <= 24) {
        rs.add(rArr[idx]);
        gs.add(gArr[idx]);
        bs.add(bArr[idx]);
      }
    }
    darkInk = modeCenter > 127;
    splitLum = darkInk
        ? math.max(40, modeCenter - 45)
        : math.min(215, modeCenter + 45);
  }
  if (rs.isEmpty) {
    return (
      (block.background >> 16) & 0xFF,
      (block.background >> 8) & 0xFF,
      block.background & 0xFF,
      darkInk,
      splitLum,
    );
  }
  rs.sort();
  gs.sort();
  bs.sort();
  var mid = rs.length ~/ 2;
  return (rs[mid], gs[mid], bs[mid], darkInk, splitLum);
}

Uint8List _closeHoles(Uint8List reached, int w, int h, Int32List stack) {
  var outside = Uint8List(w * h);
  var sp = 0;
  void seed(int i) {
    if (reached[i] == 0 && outside[i] == 0) {
      outside[i] = 1;
      stack[sp++] = i;
    }
  }

  for (var x = 0; x < w; x++) {
    seed(x);
    seed((h - 1) * w + x);
  }
  for (var y = 0; y < h; y++) {
    seed(y * w);
    seed(y * w + w - 1);
  }
  while (sp > 0) {
    var i = stack[--sp];
    var x = i % w;
    var y = i ~/ w;
    for (var d = 0; d < 4; d++) {
      var nx = x + _dx4[d];
      var ny = y + _dy4[d];
      if (nx >= 0 && ny >= 0 && nx < w && ny < h) seed(ny * w + nx);
    }
  }
  var inside = Uint8List(w * h);
  for (var i = 0; i < inside.length; i++) {
    inside[i] = outside[i] == 0 ? 1 : 0;
  }
  return inside;
}

int? _meanReachedColor(Uint8List rArr, Uint8List gArr, Uint8List bArr,
    Uint8List reached, int w, int h, PixelRect localRect) {
  var l = math.max(0, localRect.left - 8);
  var t = math.max(0, localRect.top - 8);
  var r = math.min(w, localRect.right + 8);
  var b = math.min(h, localRect.bottom + 8);
  var sr = 0, sg = 0, sb = 0, n = 0;
  for (var y = t; y < b; y++) {
    var row = y * w;
    for (var x = l; x < r; x++) {
      if (reached[row + x] != 0) {
        sr += rArr[row + x];
        sg += gArr[row + x];
        sb += bArr[row + x];
        n++;
      }
    }
  }
  if (n < 16) return null;
  return ((sr ~/ n) << 16) | ((sg ~/ n) << 8) | (sb ~/ n);
}

bool _blocksShareBubble(
  BlockRegion a,
  PixelRect? ba,
  _RawShape ra,
  BlockRegion b,
  PixelRect? bb,
  _RawShape rb,
) {
  if (ba != null && bb != null && _rectIoU(ba, bb) >= 0.7) return true;
  if (ra.hasDetectedShape && ra.contains(b.rect.centerX, b.rect.centerY)) {
    return true;
  }
  if (rb.hasDetectedShape && rb.contains(a.rect.centerX, a.rect.centerY)) {
    return true;
  }
  return false;
}

double _rectIoU(PixelRect a, PixelRect b) {
  var l = math.max(a.left, b.left);
  var t = math.max(a.top, b.top);
  var r = math.min(a.right, b.right);
  var bt = math.min(a.bottom, b.bottom);
  if (r <= l || bt <= t) return 0.0;
  var inter = (r - l) * (bt - t);
  var union = a.area + b.area - inter;
  return union <= 0 ? 0.0 : inter / union;
}

double _distSqToRect(double px, double py, PixelRect rect) {
  var dx = px < rect.left
      ? rect.left - px
      : (px > rect.right ? px - rect.right : 0.0);
  var dy = py < rect.top
      ? rect.top - py
      : (py > rect.bottom ? py - rect.bottom : 0.0);
  return dx * dx + dy * dy;
}

double _distSqToCenter(double px, double py, PixelRect rect) {
  var dx = px - rect.centerX;
  var dy = py - rect.centerY;
  return dx * dx + dy * dy;
}

BubbleShape _rectOnlyShape(BlockRegion block, int bgColor) => BubbleShape(
      window: block.rect,
      bounds: block.rect,
      centroidX: block.rect.centerX,
      centroidY: block.rect.centerY,
      backgroundColor: bgColor,
      hasDetectedShape: false,
      hasBubbleFallback: false,
    );

BubbleShape _finalizeShape(
  int index,
  List<BlockRegion> blocks,
  _RawShape raw,
  Set<int> sharedIndices,
) {
  var block = blocks[index];
  if (raw.rawInsideMask == null) {
    return _rectOnlyShape(block, raw.backgroundColor);
  }

  var win = raw.window;
  var w = win.width;
  var h = win.height;
  var rawMask = Uint8List.fromList(raw.rawInsideMask!);
  var reachedMask =
      raw.reachedMask != null ? Uint8List.fromList(raw.reachedMask!) : null;

  if (blocks.length > 1) {
    for (var ly = 0; ly < h; ly++) {
      var py = win.top + ly + 0.5;
      var pyInt = win.top + ly;
      var row = ly * w;
      for (var lx = 0; lx < w; lx++) {
        if (rawMask[row + lx] == 0) continue;
        var px = win.left + lx + 0.5;
        var pxInt = win.left + lx;
        var drop = false;
        var inOwnRect = pxInt >= block.rect.left &&
            pxInt < block.rect.right &&
            pyInt >= block.rect.top &&
            pyInt < block.rect.bottom;

        for (var j = 0; j < blocks.length; j++) {
          if (j == index) continue;
          var other = blocks[j].rect;
          if (pxInt >= other.left &&
              pxInt < other.right &&
              pyInt >= other.top &&
              pyInt < other.bottom) {
            if (!inOwnRect ||
                _distSqToCenter(px, py, other) <
                    _distSqToCenter(px, py, block.rect)) {
              drop = true;
              break;
            }
          }
        }
        if (!drop && sharedIndices.isNotEmpty) {
          var ownDist = _distSqToRect(px, py, block.rect);
          for (var j in sharedIndices) {
            var other = blocks[j].rect;
            var otherDist = _distSqToRect(px, py, other);
            if (otherDist < ownDist ||
                (otherDist == ownDist &&
                    _distSqToCenter(px, py, other) <
                        _distSqToCenter(px, py, block.rect))) {
              drop = true;
              break;
            }
          }
        }
        if (drop) {
          rawMask[row + lx] = 0;
          if (reachedMask != null) reachedMask[row + lx] = 0;
        }
      }
    }
  }

  var ownCovered = 0;
  var lr = PixelRect(block.rect.left - win.left, block.rect.top - win.top,
          block.rect.right - win.left, block.rect.bottom - win.top)
      .clamp(w, h);
  for (var ly = lr.top; ly < lr.bottom; ly++) {
    var row = ly * w;
    for (var lx = lr.left; lx < lr.right; lx++) {
      if (rawMask[row + lx] != 0) ownCovered++;
    }
  }
  if (block.rect.area > 0 && ownCovered < block.rect.area * 0.45) {
    return _rectOnlyShape(block, block.background);
  }

  var layoutMask = raw.hasDetectedShape ? _openForLayout(rawMask, w, h, win) : rawMask;
  var (bounds, cx, cy, count) = _maskStats(layoutMask, w, h, win);
  if (count < 16) {
    var (rBounds, rCx, rCy, rCount) = _maskStats(rawMask, w, h, win);
    if (rCount < 16) return _rectOnlyShape(block, raw.backgroundColor);
    layoutMask = rawMask;
    bounds = rBounds;
    cx = rCx;
    cy = rCy;
  }

  return BubbleShape(
    window: win,
    bounds: bounds,
    centroidX: cx,
    centroidY: cy,
    backgroundColor: raw.backgroundColor,
    hasDetectedShape: raw.hasDetectedShape,
    hasBubbleFallback: raw.hasBubbleFallback,
    rawInsideMask: rawMask,
    reachedMask: reachedMask,
    layoutMask: layoutMask,
  );
}

Uint8List _openForLayout(Uint8List mask, int w, int h, PixelRect win) {
  var (bounds, _, _, origCount) = _maskStats(mask, w, h, win);
  if (origCount < 64) return mask;
  var radius = (math.min(bounds.width, bounds.height) * 0.045).round().clamp(2, 8);
  for (var r in [radius, if (radius > 2) math.max(1, radius ~/ 2)]) {
    var opened = dilateMask(erodeMask(mask, w, h, r), w, h, r);
    var count = 0;
    for (var v in opened) {
      if (v != 0) count++;
    }
    if (count >= origCount * 0.5) return opened;
  }
  return mask;
}

(PixelRect, double, double, int) _maskStats(
    Uint8List mask, int w, int h, PixelRect win) {
  var minX = w, minY = h, maxX = -1, maxY = -1;
  var sx = 0.0, sy = 0.0, count = 0;
  for (var y = 0; y < h; y++) {
    var row = y * w;
    for (var x = 0; x < w; x++) {
      if (mask[row + x] != 0) {
        if (x < minX) minX = x;
        if (x > maxX) maxX = x;
        if (y < minY) minY = y;
        if (y > maxY) maxY = y;
        sx += x + 0.5;
        sy += y + 0.5;
        count++;
      }
    }
  }
  if (count == 0) return (win, win.centerX, win.centerY, 0);
  return (
    PixelRect(win.left + minX, win.top + minY, win.left + maxX + 1, win.top + maxY + 1),
    win.left + sx / count,
    win.top + sy / count,
    count,
  );
}
