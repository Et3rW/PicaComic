import 'dart:math' as math;

import 'bubble_detector.dart';
import 'ocr_types.dart';

/// Origin of a text block candidate in the bubble-first pipeline, which decides
/// the recognition confidence threshold applied to it.
enum BlockCandidateKind {
  /// Class 1 text box, or class 2 text box whose centre lies inside a bubble.
  bubbleText,

  /// Class 2 text box outside every detected bubble.
  freeText,

  /// Second-pass DB line(s) inside a bubble not covered by a text box.
  bubbleExtra,

  /// Second-pass DB line(s) outside every bubble and text box.
  freeExtra,
}

/// A grouped block ready for recognition in the bubble-first pipeline.
class BlockCandidate {
  BlockCandidate({
    required this.rect,
    required this.kind,
    required this.lineRects,
    this.bubble,
  });

  final PixelRect rect;
  final BlockCandidateKind kind;
  final List<PixelRect> lineRects;
  final PixelRect? bubble;
}

/// Reading-order comparator for blocks on a manga page: top to bottom, and
/// right to left when two blocks start at a similar height.
int compareBlockRects(PixelRect a, PixelRect b) {
  var tolerance = math.min(a.height, b.height) / 2;
  if ((a.top - b.top).abs() > tolerance) {
    return a.top.compareTo(b.top);
  }
  return b.right.compareTo(a.right);
}

/// Groups rectangle indices using the distance-based neighbour rule.
List<List<int>> groupRectsByDistance(List<PixelRect> rects) {
  var parent = List<int>.generate(rects.length, (i) => i);
  int find(int i) {
    while (parent[i] != i) {
      parent[i] = parent[parent[i]];
      i = parent[i];
    }
    return i;
  }

  for (var i = 0; i < rects.length; i++) {
    for (var j = i + 1; j < rects.length; j++) {
      if (_belongTogether(rects[i], rects[j])) {
        parent[find(i)] = find(j);
      }
    }
  }

  var groups = <int, List<int>>{};
  for (var i = 0; i < rects.length; i++) {
    groups.putIfAbsent(find(i), () => []).add(i);
  }
  return groups.values.toList();
}

/// Groups recognized lines into blocks (one speech bubble each), puts the
/// lines of a block in reading order and samples the colours around them.
List<TextBlock> groupLines(RgbaImage image, List<TextLine> lines) {
  var groups = groupRectsByDistance([for (var line in lines) line.rect]);
  var blocks = <TextBlock>[];
  for (var indices in groups) {
    var group = [for (var i in indices) lines[i]];
    var vertical = group.first.rect.isVertical;
    if (vertical) {
      // Columns are read from right to left.
      group.sort((a, b) => b.rect.right.compareTo(a.rect.right));
    } else {
      group.sort((a, b) => a.rect.top.compareTo(b.rect.top));
    }
    var rect = group.map((line) => line.rect).reduce((a, b) => a.union(b));
    var (background, foreground) = sampleColours(image, rect);
    blocks.add(TextBlock(
      rect: rect,
      lines: group,
      text: joinLines([for (var line in group) line.text]),
      vertical: vertical,
      background: background,
      foreground: foreground,
    ));
  }
  blocks.sort((a, b) => compareBlockRects(a.rect, b.rect));
  return blocks;
}

bool _pointInRect(double x, double y, PixelRect rect) =>
    x >= rect.left && x <= rect.right && y >= rect.top && y <= rect.bottom;

int _nonNegativeArea(PixelRect r) =>
    (r.width > 0 ? r.width : 0) * (r.height > 0 ? r.height : 0);

/// Index of the smallest-area bubble containing [rect]'s centre, or null.
int? findSmallestEnclosingBubble(PixelRect rect, List<PixelRect> bubbles) {
  var cx = rect.centerX;
  var cy = rect.centerY;
  int? bestIdx;
  int? bestArea;
  for (var i = 0; i < bubbles.length; i++) {
    var bubble = bubbles[i];
    if (_pointInRect(cx, cy, bubble)) {
      var area = _nonNegativeArea(bubble);
      if (bestArea == null || area < bestArea) {
        bestArea = area;
        bestIdx = i;
      }
    }
  }
  return bestIdx;
}

/// Decides whether a block is vertical by majority vote of its line boxes,
/// breaking ties with the outer [blockRect].
bool isVerticalBlock(List<PixelRect> lineRects, PixelRect blockRect) {
  if (lineRects.isEmpty) return blockRect.isVertical;
  var verticalVotes = 0;
  for (var rect in lineRects) {
    if (rect.isVertical) verticalVotes++;
  }
  if (verticalVotes * 2 > lineRects.length) return true;
  if (verticalVotes * 2 < lineRects.length) return false;
  return blockRect.isVertical;
}

/// Returns [lineRects] ordered in reading order for [vertical] or horizontal
/// writing.
List<PixelRect> orderLineRects(List<PixelRect> lineRects, bool vertical) {
  var ordered = List<PixelRect>.of(lineRects);
  if (vertical) {
    ordered.sort((a, b) => b.right.compareTo(a.right));
  } else {
    ordered.sort((a, b) => a.top.compareTo(b.top));
  }
  return ordered;
}

class _PrimaryBlock {
  _PrimaryBlock({
    required this.rect,
    required this.kind,
    required this.bubbleIndex,
  });

  PixelRect rect;
  final BlockCandidateKind kind;
  final int? bubbleIndex;
  final lineRects = <PixelRect>[];
}

bool _shouldMergeInSameBubble(_PrimaryBlock a, _PrimaryBlock b) {
  var lines = <PixelRect>[
    ...(a.lineRects.isNotEmpty ? a.lineRects : [a.rect]),
    ...(b.lineRects.isNotEmpty ? b.lineRects : [b.rect]),
  ];
  var vertical = isVerticalBlock(lines, a.rect.union(b.rect));
  var thicknessSum = 0;
  for (var r in lines) {
    thicknessSum += vertical ? r.width : r.height;
  }
  var lineThickness = thicknessSum / lines.length;
  if (lineThickness <= 0) return false;

  if (vertical) {
    var gap = math.max(a.rect.left, b.rect.left) -
        math.min(a.rect.right, b.rect.right);
    var overlap = math.min(a.rect.bottom, b.rect.bottom) -
        math.max(a.rect.top, b.rect.top);
    var minSpan = math.min(a.rect.height, b.rect.height);
    return gap < lineThickness && minSpan > 0 && overlap > minSpan * 0.5;
  }

  var gap =
      math.max(a.rect.top, b.rect.top) - math.min(a.rect.bottom, b.rect.bottom);
  var overlap = math.min(a.rect.right, b.rect.right) -
      math.max(a.rect.left, b.rect.left);
  var minSpan = math.min(a.rect.width, b.rect.width);
  return gap < lineThickness && minSpan > 0 && overlap > minSpan * 0.5;
}

/// Combines bubble-model [detections] with second-pass DB [lineBoxes] into
/// block candidates ready for recognition:
/// - Assigns lines to the best covering text box (centre inside or >= 50%
///   area covered).
/// - Merges adjacent text boxes that fall in the same bubble.
/// - Groups uncovered lines inside a bubble as `bubbleExtra`, and outside as
///   `freeExtra` via the distance rule.
List<BlockCandidate> buildBubbleBlocks(
  List<BubbleDetection> detections,
  List<PixelRect> lineBoxes,
) {
  var bubbles = <PixelRect>[];
  var primary = <_PrimaryBlock>[];
  for (var det in detections) {
    if (det.label == BubbleDetector.bubbleLabel) {
      bubbles.add(det.rect);
    }
  }
  for (var det in detections) {
    if (det.label != BubbleDetector.bubbleTextLabel &&
        det.label != BubbleDetector.freeTextLabel) {
      continue;
    }
    var bubbleIdx = findSmallestEnclosingBubble(det.rect, bubbles);
    // Class 2 boxes that actually sit inside a bubble are treated as bubble text.
    var kind = det.label == BubbleDetector.bubbleTextLabel || bubbleIdx != null
        ? BlockCandidateKind.bubbleText
        : BlockCandidateKind.freeText;
    primary.add(_PrimaryBlock(
      rect: det.rect,
      kind: kind,
      bubbleIndex: bubbleIdx,
    ));
  }

  // Assign second-pass lines to primary text boxes, or collect as extras.
  var extraLines = <PixelRect>[];
  for (var lineRect in lineBoxes) {
    var lineArea = _nonNegativeArea(lineRect);
    if (lineArea <= 0) continue;
    var cx = lineRect.centerX;
    var cy = lineRect.centerY;
    int? bestIdx;
    var bestCover = -1.0;
    var bestArea = 0;
    for (var i = 0; i < primary.length; i++) {
      var bRect = primary[i].rect;
      var inter = rectIntersectionArea(lineRect, bRect);
      var cover = inter / lineArea;
      if (_pointInRect(cx, cy, bRect) || cover >= 0.5) {
        var bArea = _nonNegativeArea(bRect);
        if (bestIdx == null ||
            cover > bestCover ||
            (cover == bestCover && bArea < bestArea)) {
          bestIdx = i;
          bestCover = cover;
          bestArea = bArea;
        }
      }
    }
    if (bestIdx != null) {
      primary[bestIdx].lineRects.add(lineRect);
    } else {
      extraLines.add(lineRect);
    }
  }

  // Merge adjacent primary text boxes belonging to the same bubble.
  var byBubble = <int, List<int>>{};
  for (var i = 0; i < primary.length; i++) {
    var bubbleIdx = primary[i].bubbleIndex;
    if (bubbleIdx != null) {
      byBubble.putIfAbsent(bubbleIdx, () => []).add(i);
    }
  }

  var parent = List<int>.generate(primary.length, (i) => i);
  int find(int i) {
    while (parent[i] != i) {
      parent[i] = parent[parent[i]];
      i = parent[i];
    }
    return i;
  }

  for (var indices in byBubble.values) {
    if (indices.length < 2) continue;
    for (var i = 0; i < indices.length; i++) {
      for (var j = i + 1; j < indices.length; j++) {
        var a = indices[i];
        var b = indices[j];
        if (_shouldMergeInSameBubble(primary[a], primary[b])) {
          parent[find(a)] = find(b);
        }
      }
    }
  }

  var mergedPrimary = <int, List<_PrimaryBlock>>{};
  for (var i = 0; i < primary.length; i++) {
    mergedPrimary.putIfAbsent(find(i), () => []).add(primary[i]);
  }

  var candidates = <BlockCandidate>[];
  for (var group in mergedPrimary.values) {
    var rect = group.first.rect;
    var lines = <PixelRect>[...group.first.lineRects];
    for (var i = 1; i < group.length; i++) {
      rect = rect.union(group[i].rect);
      lines.addAll(group[i].lineRects);
    }
    // A line may stick out of the model's text box. The block has to cover it
    // all, or part of the original lettering stays visible.
    for (var line in lines) {
      rect = rect.union(line);
    }
    var bubbleIdx = group.first.bubbleIndex;
    candidates.add(BlockCandidate(
      rect: rect,
      kind: group.first.kind,
      lineRects: lines,
      bubble: bubbleIdx != null ? bubbles[bubbleIdx] : null,
    ));
  }

  // Group uncovered lines: inside a bubble -> bubbleExtra; outside -> freeExtra.
  var bubbleExtras = <int, List<PixelRect>>{};
  var freeExtras = <PixelRect>[];
  for (var lineRect in extraLines) {
    var bubbleIdx = findSmallestEnclosingBubble(lineRect, bubbles);
    if (bubbleIdx != null) {
      bubbleExtras.putIfAbsent(bubbleIdx, () => []).add(lineRect);
    } else {
      freeExtras.add(lineRect);
    }
  }

  for (var entry in bubbleExtras.entries) {
    var group = entry.value;
    candidates.add(BlockCandidate(
      rect: group.reduce((a, b) => a.union(b)),
      kind: BlockCandidateKind.bubbleExtra,
      lineRects: group,
      bubble: bubbles[entry.key],
    ));
  }

  if (freeExtras.isNotEmpty) {
    for (var indices in groupRectsByDistance(freeExtras)) {
      var group = [for (var i in indices) freeExtras[i]];
      candidates.add(BlockCandidate(
        rect: group.reduce((a, b) => a.union(b)),
        kind: BlockCandidateKind.freeExtra,
        lineRects: group,
      ));
    }
  }

  return candidates;
}

/// Whether two lines are neighbours in the same block: same direction, about
/// the same size, next to each other and overlapping along their length.
bool _belongTogether(PixelRect a, PixelRect b) {
  if (a.isVertical != b.isVertical) return false;
  if (a.isVertical) {
    return _neighbours(
      aStart: a.top,
      aEnd: a.bottom,
      bStart: b.top,
      bEnd: b.bottom,
      aNear: a.left,
      aFar: a.right,
      bNear: b.left,
      bFar: b.right,
    );
  }
  return _neighbours(
    aStart: a.left,
    aEnd: a.right,
    bStart: b.left,
    bEnd: b.right,
    aNear: a.top,
    aFar: a.bottom,
    bNear: b.top,
    bFar: b.bottom,
  );
}

/// [aStart]..[aEnd] is a line's extent along its length, [aNear]..[aFar] its
/// thickness; likewise for b.
bool _neighbours({
  required int aStart,
  required int aEnd,
  required int bStart,
  required int bEnd,
  required int aNear,
  required int aFar,
  required int bNear,
  required int bFar,
}) {
  var thicknessA = aFar - aNear, thicknessB = bFar - bNear;
  var thin = math.min(thicknessA, thicknessB);
  var thick = math.max(thicknessA, thicknessB);
  if (thin <= 0 || thick > thin * 1.8) return false;
  // Gap between the two lines across their thickness; negative when they
  // overlap, which the detector's grown boxes often do.
  var gap = math.max(aNear, bNear) - math.min(aFar, bFar);
  if (gap > thin * 0.9) return false;
  var overlap = math.min(aEnd, bEnd) - math.max(aStart, bStart);
  var shorter = math.min(aEnd - aStart, bEnd - bStart);
  return overlap >= shorter * 0.3;
}

/// Joins the lines of a block. Languages written with spaces get one between
/// lines; Chinese and Japanese do not.
String joinLines(List<String> lines) {
  var buffer = StringBuffer();
  for (var line in lines) {
    if (line.isEmpty) continue;
    if (buffer.isNotEmpty) {
      var previous = buffer.toString();
      if (previous.endsWith('-') && _isSpaced(line.runes.first)) {
        // A word broken across lines.
        buffer.clear();
        buffer.write(previous.substring(0, previous.length - 1));
      } else if (_isSpaced(previous.runes.last) || _isSpaced(line.runes.first)) {
        buffer.write(' ');
      }
    }
    buffer.write(line);
  }
  return buffer.toString();
}

/// A character of a script that separates words with spaces: anything below
/// the CJK ranges that is not itself a space, and Korean.
bool _isSpaced(int rune) =>
    (rune > 0x20 && rune < 0x2E80) ||
    (rune >= 0x3130 && rune <= 0x318F) ||
    (rune >= 0xAC00 && rune <= 0xD7AF);

/// The dominant colour inside [rect] and the colour of what stands out from
/// it, as 0xRRGGBB. With lettering on a plain bubble these are the bubble and
/// the ink.
(int background, int foreground) sampleColours(RgbaImage image, PixelRect rect) {
  rect = rect.clamp(image.width, image.height);
  if (rect.width <= 0 || rect.height <= 0) return (0xFFFFFF, 0x000000);
  // Luminance in 16 bins, with the colour sum of each bin.
  var counts = List<int>.filled(16, 0);
  var sums = List<int>.filled(16 * 3, 0);
  var step = math.max(1, math.max(rect.width, rect.height) ~/ 160);
  var pixels = image.pixels;
  for (var y = rect.top; y < rect.bottom; y += step) {
    for (var x = rect.left; x < rect.right; x += step) {
      var i = (y * image.width + x) * 4;
      var r = pixels[i], g = pixels[i + 1], b = pixels[i + 2];
      var bin = ((r * 299 + g * 587 + b * 114) ~/ 1000) >> 4;
      counts[bin]++;
      sums[bin * 3] += r;
      sums[bin * 3 + 1] += g;
      sums[bin * 3 + 2] += b;
    }
  }
  var backgroundBin = 0;
  for (var bin = 1; bin < 16; bin++) {
    if (counts[bin] > counts[backgroundBin]) backgroundBin = bin;
  }
  int colourOf(Iterable<int> bins) {
    var n = 0, r = 0, g = 0, b = 0;
    for (var bin in bins) {
      n += counts[bin];
      r += sums[bin * 3];
      g += sums[bin * 3 + 1];
      b += sums[bin * 3 + 2];
    }
    if (n == 0) return -1;
    return ((r ~/ n) << 16) | ((g ~/ n) << 8) | (b ~/ n);
  }

  var background = colourOf([backgroundBin]);
  // The ink: everything at least six bins (about 96 levels) away.
  var foreground = colourOf([
    for (var bin = 0; bin < 16; bin++)
      if ((bin - backgroundBin).abs() >= 6) bin,
  ]);
  if (foreground < 0) {
    foreground = backgroundBin >= 8 ? 0x000000 : 0xFFFFFF;
  }
  return (background, foreground);
}
