import 'dart:math' as math;
import 'dart:typed_data';

import 'ocr_types.dart';
import 'ort.dart';

/// Axis along which a long comic strip is cut into overlapping tiles.
enum TileAxis { y, x }

/// One box predicted by the bubble/text-region model.
///
/// Labels produced by comic-text-and-bubble-detector:
/// - 0 ([BubbleDetector.bubbleLabel]): speech bubble
/// - 1 ([BubbleDetector.bubbleTextLabel]): text inside a bubble
/// - 2 ([BubbleDetector.freeTextLabel]): text outside a bubble
class BubbleDetection {
  const BubbleDetection(this.label, this.rect, this.score);

  final int label;
  final PixelRect rect;
  final double score;
}

/// Area of the overlap between [a] and [b], or 0 when they do not intersect.
int rectIntersectionArea(PixelRect a, PixelRect b) {
  var left = math.max(a.left, b.left);
  var top = math.max(a.top, b.top);
  var right = math.min(a.right, b.right);
  var bottom = math.min(a.bottom, b.bottom);
  if (right <= left || bottom <= top) return 0;
  return (right - left) * (bottom - top);
}

/// Intersection-over-union of [a] and [b].
double rectIou(PixelRect a, PixelRect b) {
  var inter = rectIntersectionArea(a, b);
  if (inter <= 0) return 0.0;
  var areaA = math.max(0, a.width) * math.max(0, a.height);
  var areaB = math.max(0, b.width) * math.max(0, b.height);
  var union = areaA + areaB - inter;
  return union > 0 ? inter / union : 0.0;
}

/// Pages narrower or longer than this are not worth cutting into tiles.
const _minTiledSide = 64;
const _maxTiledRatio = 50;

/// Computes overlapping tiles along the long axis when a page's aspect ratio
/// exceeds [BubbleDetector.longAspectRatio]. Returns `null` axis when the page
/// should be run in one piece.
(TileAxis?, List<(int, int)>) computeLongTiles(int width, int height) {
  if (width <= 0 || height <= 0) return (null, [(0, height)]);
  TileAxis axis;
  int shortSide;
  int longSide;
  if (height > width * BubbleDetector.longAspectRatio) {
    axis = TileAxis.y;
    shortSide = width;
    longSide = height;
  } else if (width > height * BubbleDetector.longAspectRatio) {
    axis = TileAxis.x;
    shortSide = height;
    longSide = width;
  } else {
    return (null, [(0, height)]);
  }

  // A divider line or a sliver of a strip holds no readable text, but would be
  // cut into hundreds of tiles that keep the one OCR worker busy for minutes.
  if (shortSide < _minTiledSide || longSide > shortSide * _maxTiledRatio) {
    return (null, [(0, height)]);
  }

  var win = math.max(1, (shortSide * BubbleDetector.tileLengthRatio).round());
  if (win >= longSide) return (null, [(0, longSide)]);
  var stride =
      math.max(1, (win * (1.0 - BubbleDetector.tileOverlapRatio)).round());

  var tiles = <(int, int)>[];
  var pos = 0;
  while (true) {
    if (pos + win >= longSide) {
      var start = math.max(0, longSide - win);
      if (tiles.isEmpty || tiles.last != (start, longSide)) {
        tiles.add((start, longSide));
      }
      break;
    }
    tiles.add((pos, pos + win));
    pos += stride;
  }
  return (axis, tiles);
}

/// Crops [image] to `[start, end)` along [axis]. Vertical slices share the
/// underlying pixel buffer without copying.
RgbaImage cropTile(RgbaImage image, TileAxis axis, int start, int end) {
  if (axis == TileAxis.y) {
    var byteStart = start * image.width * 4;
    var byteEnd = end * image.width * 4;
    return RgbaImage(
      image.width,
      end - start,
      Uint8List.sublistView(image.pixels, byteStart, byteEnd),
    );
  }
  var cropW = end - start;
  var cropH = image.height;
  var out = Uint8List(cropW * cropH * 4);
  var srcStride = image.width * 4;
  var dstStride = cropW * 4;
  var srcOffset = start * 4;
  for (var y = 0; y < cropH; y++) {
    var s = y * srcStride + srcOffset;
    out.setRange(y * dstStride, (y + 1) * dstStride, image.pixels, s);
  }
  return RgbaImage(cropW, cropH, out);
}

class _TileItem {
  _TileItem({
    required this.tile,
    required this.label,
    required this.rect,
    required this.score,
    required this.touchStart,
    required this.touchEnd,
  });

  final int tile;
  final int label;
  PixelRect rect;
  double score;
  bool touchStart;
  bool touchEnd;
  bool dropped = false;
}

/// Stitches per-tile detections (already shifted to full-page coordinates).
///
/// Boxes clipped by an internal cut edge are dropped when an adjacent tile has
/// a more complete same-class box covering them; remaining halves touching
/// across consecutive tiles are merged, chaining across three or more tiles.
List<BubbleDetection> stitchTiledDetections(
  List<List<BubbleDetection>> perTile,
  List<(int, int)> tiles,
  TileAxis axis,
  int longSide,
  int shortSide,
) {
  int longStart(PixelRect r) => axis == TileAxis.y ? r.top : r.left;
  int longEnd(PixelRect r) => axis == TileAxis.y ? r.bottom : r.right;
  int orthoStart(PixelRect r) => axis == TileAxis.y ? r.left : r.top;
  int orthoEnd(PixelRect r) => axis == TileAxis.y ? r.right : r.bottom;

  var edgeTol = math.max(4, (shortSide * 0.01).round());
  var mergeGap = math.max(edgeTol * 2, 10);

  var items = <_TileItem>[];
  for (var tileIdx = 0; tileIdx < tiles.length; tileIdx++) {
    var (tStart, tEnd) = tiles[tileIdx];
    var hasCutStart = tStart > 0;
    var hasCutEnd = tEnd < longSide;
    for (var det in perTile[tileIdx]) {
      items.add(_TileItem(
        tile: tileIdx,
        label: det.label,
        rect: det.rect,
        score: det.score,
        touchStart: hasCutStart && longStart(det.rect) <= tStart + edgeTol,
        touchEnd: hasCutEnd && longEnd(det.rect) >= tEnd - edgeTol,
      ));
    }
  }

  // Pass 1: drop cut-touching boxes covered by a more complete same-class box
  // in an adjacent tile.
  for (var cur in items) {
    if (!cur.touchStart && !cur.touchEnd) continue;
    var areaCur = math.max(0, cur.rect.width) * math.max(0, cur.rect.height);
    if (areaCur <= 0) {
      cur.dropped = true;
      continue;
    }
    var prevTile = cur.touchStart ? cur.tile - 1 : -1;
    var nextTile = cur.touchEnd ? cur.tile + 1 : -1;

    for (var other in items) {
      if ((other.tile != prevTile && other.tile != nextTile) ||
          other.label != cur.label) {
        continue;
      }
      var inter = rectIntersectionArea(cur.rect, other.rect);
      if (inter / areaCur < 0.7) continue;

      var moreComplete = false;
      if (cur.touchEnd && other.tile == cur.tile + 1) {
        var coversTop = !other.touchStart ||
            longStart(other.rect) <= longStart(cur.rect) + edgeTol;
        var extendsBottom = !other.touchEnd ||
            longEnd(other.rect) > longEnd(cur.rect) + edgeTol;
        if (coversTop &&
            extendsBottom &&
            longEnd(other.rect) >= longEnd(cur.rect)) {
          moreComplete = true;
        }
      }
      if (cur.touchStart && other.tile == cur.tile - 1) {
        var coversBottom = !other.touchEnd ||
            longEnd(other.rect) >= longEnd(cur.rect) - edgeTol;
        var extendsTop = !other.touchStart ||
            longStart(other.rect) < longStart(cur.rect) - edgeTol;
        if (coversBottom &&
            extendsTop &&
            longStart(other.rect) <= longStart(cur.rect)) {
          moreComplete = true;
        }
      }
      if (moreComplete) {
        cur.dropped = true;
        break;
      }
    }
  }

  // Pass 2: merge remaining adjacent cut-touching halves from start to end so
  // boxes spanning three or more tiles chain into the next tile.
  var active = [for (var it in items) if (!it.dropped) it];
  var byTile = List<List<_TileItem>>.generate(tiles.length, (_) => []);
  for (var it in active) {
    byTile[it.tile].add(it);
  }

  for (var t = 0; t < tiles.length - 1; t++) {
    for (var a in byTile[t]) {
      if (a.dropped || !a.touchEnd) continue;
      _TileItem? bestB;
      var bestOverlap = 0.0;
      for (var b in byTile[t + 1]) {
        if (b.dropped || b.label != a.label) continue;
        if (!b.touchStart && longStart(b.rect) > longEnd(a.rect) + mergeGap) {
          continue;
        }
        var gapLong = math.max(longStart(a.rect), longStart(b.rect)) -
            math.min(longEnd(a.rect), longEnd(b.rect));
        if (gapLong > mergeGap) continue;
        var oInter = math.min(orthoEnd(a.rect), orthoEnd(b.rect)) -
            math.max(orthoStart(a.rect), orthoStart(b.rect));
        var oMin = math.min(orthoEnd(a.rect) - orthoStart(a.rect),
            orthoEnd(b.rect) - orthoStart(b.rect));
        if (oMin <= 0) continue;
        var ratio = oInter / oMin;
        if (ratio >= 0.5 && ratio > bestOverlap) {
          bestOverlap = ratio;
          bestB = b;
        }
      }
      if (bestB != null) {
        bestB.rect = a.rect.union(bestB.rect);
        bestB.score = math.max(a.score, bestB.score);
        bestB.touchStart = a.touchStart;
        a.dropped = true;
      }
    }
  }

  return [
    for (var it in active)
      if (!it.dropped) BubbleDetection(it.label, it.rect, it.score),
  ];
}

/// Deduplicates bubble and text detections:
/// 1. Same-class NMS (`IoU > iouThreshold` keeps the higher score).
/// 2. Same-class containment suppression (drops a smaller box >= 90% covered by
///    a strictly larger box of the same class, skipped for bubbles / class 0).
/// 3. Cross-class NMS between class 1 and class 2 (`IoU > iouThreshold`).
List<BubbleDetection> dedupBubbleDetections(
  List<BubbleDetection> boxes, {
  double iouThreshold = BubbleDetector.dedupIouThreshold,
  double containThreshold = BubbleDetector.dedupContainThreshold,
}) {
  var byLabel = <int, List<BubbleDetection>>{};
  for (var item in boxes) {
    byLabel.putIfAbsent(item.label, () => []).add(item);
  }

  var afterSame = <int, List<BubbleDetection>>{};
  for (var entry in byLabel.entries) {
    var sorted = List<BubbleDetection>.of(entry.value)
      ..sort((a, b) => b.score.compareTo(a.score));
    var kept = <BubbleDetection>[];
    for (var cand in sorted) {
      var duplicate = false;
      for (var prev in kept) {
        if (rectIou(cand.rect, prev.rect) > iouThreshold) {
          duplicate = true;
          break;
        }
      }
      if (!duplicate) kept.add(cand);
    }
    afterSame[entry.key] = kept;
  }

  for (var label in afterSame.keys.toList()) {
    if (label == BubbleDetector.bubbleLabel) continue;
    var items = afterSame[label]!;
    var filtered = <BubbleDetection>[];
    for (var i = 0; i < items.length; i++) {
      var cand = items[i];
      var areaC = math.max(0, cand.rect.width) * math.max(0, cand.rect.height);
      if (areaC <= 0) continue;
      var contained = false;
      for (var j = 0; j < items.length; j++) {
        if (i == j) continue;
        var other = items[j];
        var areaO =
            math.max(0, other.rect.width) * math.max(0, other.rect.height);
        if (areaO > areaC &&
            rectIntersectionArea(cand.rect, other.rect) / areaC >=
                containThreshold) {
          contained = true;
          break;
        }
      }
      if (!contained) filtered.add(cand);
    }
    afterSame[label] = filtered;
  }

  var textItems = <BubbleDetection>[
    ...?afterSame[BubbleDetector.bubbleTextLabel],
    ...?afterSame[BubbleDetector.freeTextLabel],
  ]..sort((a, b) => b.score.compareTo(a.score));
  var keptText = <BubbleDetection>[];
  for (var cand in textItems) {
    var duplicate = false;
    for (var prev in keptText) {
      if (rectIou(cand.rect, prev.rect) > iouThreshold) {
        duplicate = true;
        break;
      }
    }
    if (!duplicate) keptText.add(cand);
  }

  return [
    ...?afterSame[BubbleDetector.bubbleLabel],
    ...keptText,
  ];
}

PixelRect _shiftRect(PixelRect r, TileAxis axis, int offset) =>
    axis == TileAxis.y
        ? PixelRect(r.left, r.top + offset, r.right, r.bottom + offset)
        : PixelRect(r.left + offset, r.top, r.right + offset, r.bottom);

/// Runs a single-tile bubble detector across [image], tiling long strips,
/// stitching across cuts and deduplicating.
List<BubbleDetection> runTiledBubbleDetect(
  RgbaImage image,
  List<BubbleDetection> Function(RgbaImage tile) detectSingle,
) {
  var (axis, tiles) = computeLongTiles(image.width, image.height);
  if (axis == null) {
    return dedupBubbleDetections(detectSingle(image));
  }
  var perTile = <List<BubbleDetection>>[];
  for (var (start, end) in tiles) {
    var crop = cropTile(image, axis, start, end);
    var raw = detectSingle(crop);
    perTile.add([
      for (var d in raw)
        BubbleDetection(d.label, _shiftRect(d.rect, axis, start), d.score),
    ]);
  }
  var longSide = axis == TileAxis.y ? image.height : image.width;
  var shortSide = axis == TileAxis.y ? image.width : image.height;
  var stitched =
      stitchTiledDetections(perTile, tiles, axis, longSide, shortSide);
  return dedupBubbleDetections(stitched);
}

/// Runs a single-tile DB text detector across [image], sharing the long-strip
/// tiling, stitching and deduplication logic with bubble detection.
List<(PixelRect, double)> runTiledLineDetect(
  RgbaImage image,
  List<(PixelRect, double)> Function(RgbaImage tile) detectSingle,
) {
  var (axis, tiles) = computeLongTiles(image.width, image.height);
  if (axis == null) return detectSingle(image);

  var perTile = <List<BubbleDetection>>[];
  for (var (start, end) in tiles) {
    var crop = cropTile(image, axis, start, end);
    var raw = detectSingle(crop);
    perTile.add([
      for (var (rect, score) in raw)
        BubbleDetection(
          BubbleDetector.bubbleTextLabel,
          _shiftRect(rect, axis, start),
          score,
        ),
    ]);
  }
  var longSide = axis == TileAxis.y ? image.height : image.width;
  var shortSide = axis == TileAxis.y ? image.width : image.height;
  var stitched =
      stitchTiledDetections(perTile, tiles, axis, longSide, shortSide);
  var deduped = dedupBubbleDetections(stitched);
  return [for (var d in deduped) (d.rect, d.score)];
}

/// Finds speech bubbles and text regions with comic-text-and-bubble-detector
/// (RT-DETR). Long strips are sliced into overlapping tiles automatically.
class BubbleDetector {
  BubbleDetector(this._session, {this.scoreThreshold = defaultScoreThreshold});

  final OrtSession _session;
  final double scoreThreshold;

  static const inputSize = 640;
  static const defaultScoreThreshold = 0.3;
  static const longAspectRatio = 2.2;
  static const tileLengthRatio = 1.5;
  static const tileOverlapRatio = 0.25;
  static const dedupIouThreshold = 0.6;
  static const dedupContainThreshold = 0.9;

  static const bubbleLabel = 0;
  static const bubbleTextLabel = 1;
  static const freeTextLabel = 2;

  List<BubbleDetection> detect(RgbaImage image) =>
      runTiledBubbleDetect(image, detectSingle);

  List<BubbleDetection> detectSingle(RgbaImage image) {
    var input = prepare(image, inputSize);
    var origSize = Int64List.fromList([image.width, image.height]);
    var outputs = _session.runNamed({
      'images': OrtTensor(input, [1, 3, inputSize, inputSize]),
      'orig_target_sizes': OrtInt64Tensor(origSize, [1, 2]),
    }, const ['labels', 'boxes', 'scores']);

    var labels = outputs['labels'];
    var boxes = outputs['boxes'];
    var scores = outputs['scores'];
    if (labels is! OrtInt64Tensor ||
        boxes is! OrtTensor ||
        scores is! OrtTensor) {
      throw OrtException('unexpected output types from bubble detector');
    }
    return decodeOutputs(
      labels.data,
      boxes.data,
      scores.data,
      image.width,
      image.height,
      scoreThreshold: scoreThreshold,
    );
  }

  /// Resizes [image] to [size] x [size] as planar R, G, B floats in 0..1.
  static Float32List prepare(RgbaImage image, [int size = inputSize]) {
    var out = Float32List(3 * size * size);
    var plane = size * size;
    var sx = image.width / size;
    var sy = image.height / size;
    var src = image.pixels;
    for (var y = 0; y < size; y++) {
      var fy = (y + 0.5) * sy - 0.5;
      var y0 = fy.floor().clamp(0, image.height - 1);
      var y1 = math.min(y0 + 1, image.height - 1);
      var wy = (fy - y0).clamp(0.0, 1.0);
      for (var x = 0; x < size; x++) {
        var fx = (x + 0.5) * sx - 0.5;
        var x0 = fx.floor().clamp(0, image.width - 1);
        var x1 = math.min(x0 + 1, image.width - 1);
        var wx = (fx - x0).clamp(0.0, 1.0);
        var a = (y0 * image.width + x0) * 4;
        var b = (y0 * image.width + x1) * 4;
        var c = (y1 * image.width + x0) * 4;
        var d = (y1 * image.width + x1) * 4;
        var i = y * size + x;
        for (var ch = 0; ch < 3; ch++) {
          var top = src[a + ch] * (1 - wx) + src[b + ch] * wx;
          var bottom = src[c + ch] * (1 - wx) + src[d + ch] * wx;
          out[ch * plane + i] = (top * (1 - wy) + bottom * wy) / 255.0;
        }
      }
    }
    return out;
  }

  /// Filters raw model outputs by [scoreThreshold] and clamps boxes to the
  /// image bounds.
  static List<BubbleDetection> decodeOutputs(
    Int64List labels,
    Float32List boxes,
    Float32List scores,
    int imageWidth,
    int imageHeight, {
    double scoreThreshold = defaultScoreThreshold,
  }) {
    var count = math.min(labels.length, math.min(scores.length, boxes.length ~/ 4));
    var out = <BubbleDetection>[];
    for (var i = 0; i < count; i++) {
      var score = scores[i];
      if (!score.isFinite || score < scoreThreshold) continue;
      var o = i * 4;
      var x1 = boxes[o];
      var y1 = boxes[o + 1];
      var x2 = boxes[o + 2];
      var y2 = boxes[o + 3];
      if (!x1.isFinite || !y1.isFinite || !x2.isFinite || !y2.isFinite) {
        continue;
      }
      var rect = PixelRect(x1.round(), y1.round(), x2.round(), y2.round())
          .clamp(imageWidth, imageHeight);
      if (rect.width <= 0 || rect.height <= 0) continue;
      out.add(BubbleDetection(labels[i], rect, score));
    }
    return out;
  }

  void close() => _session.close();
}
