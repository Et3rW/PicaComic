// Adapted from Panelglass (https://github.com/smnexstudio/Panelglass),
// Apache License 2.0: TextEraser.kt and Raster.kt.
// Changes: ported to Dart, operates directly on RgbaImage, uses BubbleShape's
// interior mask for container erasure with per-pixel local background sampling
// on gradient/halftone bubbles, adds connected-component bubble erasure and
// cover fallback so bubble text is never left unerased, includes glyph
// outlines in free-text masks, returns minimal modified patches rather than
// full-page buffers, and runs in a background isolate via TransferableTypedData.

import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'bubble_shape.dart';
import 'ocr_types.dart';

/// How a block's original glyphs were erased (or handled).
enum EraseMethod {
  none,
  containerFill,
  containerLocal,
  containerComponents,
  haloFill,
  inpaint,
  inpaintFallback,
  lineBacking,
  fallbackCover,
}

/// Minimal RGBA pixel patch for the modified bounding box of one block.
class ErasePatch {
  const ErasePatch({required this.rect, required this.rgba});

  final PixelRect rect;
  final Uint8List rgba;
}

/// Result of erasing one block.
class EraseResult {
  const EraseResult({
    required this.erased,
    required this.method,
    required this.inkRatio,
    this.patch,
    this.fallbackToCover = false,
    this.useLineBacking = false,
    this.forceStroke = false,
  });

  final bool erased;
  final EraseMethod method;
  final double inkRatio;
  final ErasePatch? patch;

  /// True when a bubble block could not be erased cleanly even via connected
  /// components and should fall back to the legacy cover plate.
  final bool fallbackToCover;

  /// True when free-text inpainting was too poor and every original line
  /// should be covered by an opaque rounded backing strip instead.
  final bool useLineBacking;

  /// True when free-text used smear-fallback inpainting and the translation
  /// should be drawn with a strong outline stroke.
  final bool forceStroke;
}

/// Per-block output of background shape analysis and erasing.
class BlockPrepData {
  const BlockPrepData({
    required this.shape,
    required this.erased,
    required this.method,
    required this.inkRatio,
    this.patchRect,
    this.patchOffset = 0,
    this.patchLength = 0,
    this.fallbackToCover = false,
    this.useLineBacking = false,
    this.forceStroke = false,
    this.clearLeftPx,
    this.clearRightPx,
    this.failed = false,
  });

  final BubbleShapeData shape;
  final bool erased;
  final EraseMethod method;
  final double inkRatio;
  final PixelRect? patchRect;
  final int patchOffset;
  final int patchLength;
  final bool fallbackToCover;
  final bool useLineBacking;
  final bool forceStroke;
  final double? clearLeftPx;
  final double? clearRightPx;
  final bool failed;
}

/// Compact isolate-transferable result for one page.
class PagePrepTransfer {
  const PagePrepTransfer({required this.blocks, this.patchBytes});

  final List<BlockPrepData> blocks;
  final TransferableTypedData? patchBytes;
}

/// Materialized per-block preparation data on the main isolate.
class PreparedBlock {
  const PreparedBlock({
    required this.shape,
    required this.erased,
    required this.method,
    required this.inkRatio,
    this.patch,
    this.fallbackToCover = false,
    this.useLineBacking = false,
    this.forceStroke = false,
    this.clearLeftPx,
    this.clearRightPx,
    this.failed = false,
  });

  final BubbleShape shape;
  final bool erased;
  final EraseMethod method;
  final double inkRatio;
  final ErasePatch? patch;
  final bool fallbackToCover;
  final bool useLineBacking;
  final bool forceStroke;
  final double? clearLeftPx;
  final double? clearRightPx;
  final bool failed;
}

List<PreparedBlock> _materializeTransfer(PagePrepTransfer transfer) {
  var allBytes = transfer.patchBytes?.materialize().asUint8List();
  return [
    for (var b in transfer.blocks)
      PreparedBlock(
        shape: b.shape.materialize(),
        erased: b.erased,
        method: b.method,
        inkRatio: b.inkRatio,
        fallbackToCover: b.fallbackToCover,
        useLineBacking: b.useLineBacking,
        forceStroke: b.forceStroke,
        clearLeftPx: b.clearLeftPx,
        clearRightPx: b.clearRightPx,
        failed: b.failed,
        patch: b.patchRect != null && b.patchLength > 0 && allBytes != null
            ? ErasePatch(
                rect: b.patchRect!,
                rgba: Uint8List.sublistView(
                    allBytes, b.patchOffset, b.patchOffset + b.patchLength),
              )
            : null,
      ),
  ];
}

/// Runs bubble shape analysis and text erasing for [blocks] in a background
/// isolate, passing pixels via [TransferableTypedData] and returning only the
/// compact shapes and modified small patches.
Future<List<PreparedBlock>> preparePageInIsolate(
  RgbaImage image,
  List<BlockRegion> blocks, {
  bool preferLineBackingOnSmear = false,
}) async {
  if (blocks.isEmpty) return const [];
  var width = image.width;
  var height = image.height;
  var transferIn = TransferableTypedData.fromList([image.pixels]);

  var transferOut = await Isolate.run(() {
    var pixels = transferIn.materialize().asUint8List();
    return _prepareOnCurrentIsolate(
      RgbaImage(width, height, pixels),
      blocks,
      preferLineBackingOnSmear: preferLineBackingOnSmear,
    );
  });
  return _materializeTransfer(transferOut);
}

/// Synchronous preparation on the current isolate (also used in tests).
List<PreparedBlock> preparePageSync(
  RgbaImage image,
  List<BlockRegion> blocks, {
  bool preferLineBackingOnSmear = false,
}) {
  if (blocks.isEmpty) return const [];
  return _materializeTransfer(_prepareOnCurrentIsolate(
    image,
    blocks,
    preferLineBackingOnSmear: preferLineBackingOnSmear,
  ));
}

PagePrepTransfer _prepareOnCurrentIsolate(
  RgbaImage image,
  List<BlockRegion> blocks, {
  bool preferLineBackingOnSmear = false,
}) {
  var shapes = analyzeBubbleShapes(image, blocks);
  var patchChunks = <Uint8List>[];
  var totalPatchBytes = 0;
  var outBlocks = <BlockPrepData>[];

  for (var i = 0; i < blocks.length; i++) {
    try {
      // Protect other blocks' individual line boxes (falling back to their
      // outer rect only when lineRects is empty) so empty corners of a nearby
      // block's bounding rect never block erasing stray glyphs.
      var protected = <PixelRect>[
        for (var j = 0; j < blocks.length; j++)
          if (j != i)
            ...(blocks[j].lineRects.isNotEmpty
                ? blocks[j].lineRects
                : [blocks[j].rect]),
      ];

      var result = eraseBlock(
        image,
        blocks[i],
        shapes[i],
        protectedRects: protected,
        preferLineBackingOnSmear: preferLineBackingOnSmear,
      );

      double? clearLeft;
      double? clearRight;
      if (!shapes[i].isBubble) {
        (clearLeft, clearRight) =
            _measureSideClearance(image, blocks[i], shapes[i].backgroundColor);
      }

      var patch = result.patch;
      var offset = totalPatchBytes;
      var len = 0;
      if (patch != null && patch.rgba.isNotEmpty) {
        patchChunks.add(patch.rgba);
        len = patch.rgba.length;
        totalPatchBytes += len;
      }
      outBlocks.add(BlockPrepData(
        shape: shapes[i].toTransferData(),
        erased: result.erased,
        method: result.method,
        inkRatio: result.inkRatio,
        patchRect: patch?.rect,
        patchOffset: offset,
        patchLength: len,
        fallbackToCover: result.fallbackToCover,
        useLineBacking: result.useLineBacking,
        forceStroke: result.forceStroke,
        clearLeftPx: clearLeft,
        clearRightPx: clearRight,
      ));
    } catch (_) {
      outBlocks.add(BlockPrepData(
        shape: shapes[i].toTransferData(),
        erased: false,
        method: EraseMethod.none,
        inkRatio: 0.0,
        failed: true,
      ));
    }
  }

  return PagePrepTransfer(
    blocks: outBlocks,
    patchBytes: patchChunks.isEmpty
        ? null
        : TransferableTypedData.fromList(patchChunks),
  );
}

/// Scans left and right of a free-text block's rect to find how many pixels of
/// clean background exist before hitting artwork ink (used to avoid widening
/// onto characters or panel lines).
(double, double) _measureSideClearance(
    RgbaImage image, BlockRegion block, int bgColor) {
  var r = block.rect;
  var bgR = (bgColor >> 16) & 0xFF;
  var bgG = (bgColor >> 8) & 0xFF;
  var bgB = bgColor & 0xFF;
  var top = r.top.clamp(0, image.height);
  var bot = r.bottom.clamp(0, image.height);
  if (bot <= top) return (0.0, 0.0);
  var maxScan = math.min(image.width, (r.width * 1.5).round());
  const stripW = 4;

  double scanDir(int dir) {
    var clear = 0;
    for (var d = 2; d < maxScan; d += stripW) {
      var x0 = dir < 0 ? r.left - d - stripW : r.right + d;
      var x1 = x0 + stripW;
      if (x0 < 2 || x1 > image.width - 2) break;
      var ink = 0;
      var total = 0;
      for (var y = top; y < bot; y += 2) {
        var row = y * image.width;
        for (var x = x0; x < x1; x++) {
          var p = (row + x) * 4;
          if (colorDist(image.pixels[p], image.pixels[p + 1],
                  image.pixels[p + 2], bgR, bgG, bgB) >
              38) {
            ink++;
          }
          total++;
        }
      }
      if (total > 0 && ink / total > 0.08) break;
      clear = d + stripW;
    }
    return clear.toDouble();
  }

  return (scanDir(-1), scanDir(1));
}

/// Erases [block]'s original glyphs on [image] using [shape].
EraseResult eraseBlock(
  RgbaImage image,
  BlockRegion block,
  BubbleShape shape, {
  List<PixelRect> protectedRects = const [],
  bool preferLineBackingOnSmear = false,
}) {
  var fontSize = estimateOriginalFontSize(block);
  var hasBubble = shape.isBubble || effectiveBubbleOf(block) != null;

  if (hasBubble) {
    // 1) Closed flood-filled container path.
    if (shape.hasDetectedShape &&
        shape.rawInsideMask != null &&
        shape.reachedMask != null) {
      var container = _eraseContainer(image, block, shape, fontSize);
      if (container != null) return container;
    }
    // 2) Connected-component erasure inside the text+furigana box: erases ink
    //    components wholly contained inside the box while preserving bubble
    //    outlines and artwork lines extending outside.
    var comp = _eraseBubbleComponents(
        image, block, shape, fontSize, protectedRects);
    if (comp != null) return comp;

    // 3) Still not cleanly erasable: fall back to the legacy opaque cover
    //    plate rather than ever drawing translation over visible source ink.
    return const EraseResult(
      erased: false,
      method: EraseMethod.fallbackCover,
      inkRatio: 1.0,
      fallbackToCover: true,
    );
  }

  return _eraseFree(
    image,
    block,
    fontSize,
    protectedRects,
    preferLineBackingOnSmear: preferLineBackingOnSmear,
  );
}

// ---- Container erasing (inside detected bubble / caption shape) -------------

const _containerFloodTol = 28;
const _minInkCovered = 0.65;
const _flatBgStdDevMax = 6.0;
const _flatBgRangeMax = 24;
const _gradientStdDevMax = 18.0;

(int, int) _furiganaPad(BlockRegion block, double fontSize) {
  var padBase = (fontSize * 0.45).round().clamp(6, 20);
  var padX = block.vertical
      ? math.max(padBase, (fontSize * 0.55).round().clamp(8, 26))
      : padBase;
  return (padX, padBase);
}

EraseResult? _eraseContainer(
  RgbaImage image,
  BlockRegion block,
  BubbleShape shape,
  double fontSize,
) {
  var win = shape.window;
  var w = win.width;
  var h = win.height;
  var rawInside = shape.rawInsideMask!;
  var reached = shape.reachedMask!;
  if (w < 2 || h < 2) return null;

  var localRect = PixelRect(block.rect.left - win.left, block.rect.top - win.top,
          block.rect.right - win.left, block.rect.bottom - win.top)
      .clamp(w, h);
  if (localRect.width < 1 || localRect.height < 1) return null;

  var (padX, padY) = _furiganaPad(block, fontSize);
  var eraseRect = PixelRect(localRect.left - padX, localRect.top - padY,
          localRect.right + padX, localRect.bottom + padY)
      .clamp(w, h);

  var crop = _copyRgbaRect(image.pixels, image.width, win.left, win.top, w, h);
  var gray = _toGray(crop, w, h);

  var holes = Uint8List(w * h);
  for (var y = eraseRect.top; y < eraseRect.bottom; y++) {
    var row = y * w;
    for (var x = eraseRect.left; x < eraseRect.right; x++) {
      var idx = row + x;
      if (rawInside[idx] != 0 && reached[idx] == 0) holes[idx] = 1;
    }
  }

  var dilRadius = (fontSize / 12.0).round().clamp(1, 3);
  var fillMask = _clipMask(dilateMask(holes, w, h, dilRadius), w, h, eraseRect, rawInside);
  _addStrokesOnOutline(
      fillMask, reached, gray, w, h, win, block, localRect, fontSize);

  var bgLum = colorLum(shape.backgroundColor);
  var ink = 0, inkCovered = 0;
  for (var y = localRect.top; y < localRect.bottom; y++) {
    var row = y * w;
    for (var x = localRect.left; x < localRect.right; x++) {
      var idx = row + x;
      if ((gray[idx] - bgLum).abs() <= 2 * _containerFloodTol) continue;
      ink++;
      if (fillMask[idx] != 0) inkCovered++;
    }
  }
  var inkRatio = localRect.area > 0 ? ink / localRect.area : 0.0;
  if (ink > 0 && inkCovered < ink * _minInkCovered) return null;

  var bgStats = _cleanBgStats(crop, gray, rawInside, fillMask, w, h, eraseRect);
  var isFlat = bgStats.count >= 16 &&
      bgStats.lumStdDev <= _flatBgStdDevMax &&
      bgStats.maxChannelRange <= _flatBgRangeMax;

  var out = Uint8List(w * h * 4);
  var bounds = _ModBounds(w, h);

  if (isFlat) {
    var bgR = bgStats.medianR, bgG = bgStats.medianG, bgB = bgStats.medianB;
    for (var y = eraseRect.top; y < eraseRect.bottom; y++) {
      var row = y * w;
      for (var x = eraseRect.left; x < eraseRect.right; x++) {
        var idx = row + x;
        var paint = fillMask[idx] != 0;
        if (!paint && rawInside[idx] == 0) continue;
        if (!paint &&
            x >= localRect.left &&
            x < localRect.right &&
            y >= localRect.top &&
            y < localRect.bottom &&
            _strictlyInterior(rawInside, w, h, x, y)) {
          var p = idx * 4;
          if (colorDist(crop[p], crop[p + 1], crop[p + 2], bgR, bgG, bgB) > 10) {
            paint = true;
          }
        }
        if (paint) {
          var p = idx * 4;
          out[p] = bgR;
          out[p + 1] = bgG;
          out[p + 2] = bgB;
          out[p + 3] = 255;
          bounds.record(x, y);
        }
      }
    }
    return EraseResult(
      erased: true,
      method: EraseMethod.containerFill,
      inkRatio: inkRatio,
      patch: bounds.extract(out, w, win),
    );
  }

  if (bgStats.count < 16 || bgStats.lumStdDev > 42.0) return null;

  var localFill =
      _clipMask(dilateMask(holes, w, h, math.max(2, dilRadius)), w, h, eraseRect, rawInside);
  _inpaintInsideMask(
    crop,
    out,
    w,
    h,
    localFill,
    rawInside,
    useWeightedMean: bgStats.lumStdDev <= _gradientStdDevMax,
    fallbackRgb: shape.backgroundColor,
    onModified: bounds.record,
  );
  return EraseResult(
    erased: true,
    method: EraseMethod.containerLocal,
    inkRatio: inkRatio,
    patch: bounds.extract(out, w, win),
  );
}

/// Adds to [fillMask] the strokes that touch the bubble's edge, as lettering
/// does next to the spikes of a jagged bubble. They are not closed in by
/// background, so the flood fill takes them for part of the outline. A stroke
/// counts when it has the ink's colour, lies inside a line of text, is no
/// larger than a character and borders the bubble's background.
void _addStrokesOnOutline(
  Uint8List fillMask,
  Uint8List reached,
  Uint8List gray,
  int w,
  int h,
  PixelRect win,
  BlockRegion block,
  PixelRect localRect,
  double fontSize,
) {
  var inkLum = colorLum(block.foreground);
  var bgLum = colorLum(block.background);
  var tolerance = (bgLum - inkLum).abs() * 0.4;
  if (tolerance < 20) return;
  var lines = [
    for (var l in block.lineRects.isEmpty ? [block.rect] : block.lineRects)
      PixelRect(l.left - win.left, l.top - win.top, l.right - win.left,
              l.bottom - win.top)
          .clamp(w, h),
  ];
  var largest = fontSize * 1.4;
  var seen = Uint8List(w * h);
  bool isInk(int i) => (gray[i] - inkLum).abs() <= tolerance;

  for (var y = localRect.top; y < localRect.bottom; y++) {
    for (var x = localRect.left; x < localRect.right; x++) {
      var start = y * w + x;
      if (seen[start] != 0 || fillMask[start] != 0 || !isInk(start)) continue;
      seen[start] = 1;
      var part = <int>[start];
      var left = x, right = x, top = y, bottom = y;
      var onBackground = false;
      for (var n = 0; n < part.length; n++) {
        var px = part[n] % w, py = part[n] ~/ w;
        left = math.min(left, px);
        right = math.max(right, px);
        top = math.min(top, py);
        bottom = math.max(bottom, py);
        for (var d = 0; d < 8; d++) {
          var nx = px + _dx8[d], ny = py + _dy8[d];
          if (nx < 0 || ny < 0 || nx >= w || ny >= h) continue;
          var i = ny * w + nx;
          if (reached[i] != 0) onBackground = true;
          if (seen[i] != 0 || !isInk(i)) continue;
          seen[i] = 1;
          part.add(i);
        }
      }
      if (!onBackground ||
          right - left > largest ||
          bottom - top > largest ||
          !lines.any((l) =>
              left >= l.left &&
              right < l.right &&
              top >= l.top &&
              bottom < l.bottom)) {
        continue;
      }
      // One pixel around it, for the soft edge.
      for (var i in part) {
        fillMask[i] = 1;
        var px = i % w, py = i ~/ w;
        for (var d = 0; d < 8; d++) {
          var nx = px + _dx8[d], ny = py + _dy8[d];
          if (nx >= 0 && ny >= 0 && nx < w && ny < h) {
            fillMask[ny * w + nx] = 1;
          }
        }
      }
    }
  }
}

// ---- Connected-component bubble erasing (fallback when shape failed) --------

const _dx8 = [-1, 0, 1, -1, 1, -1, 0, 1];
const _dy8 = [-1, -1, -1, 0, 0, 1, 1, 1];

EraseResult? _eraseBubbleComponents(
  RgbaImage image,
  BlockRegion block,
  BubbleShape shape,
  double fontSize,
  List<PixelRect> protectedRects,
) {
  var (padX, padY) = _furiganaPad(block, fontSize);
  var rawErase = PixelRect(
    block.rect.left - padX,
    block.rect.top - padY,
    block.rect.right + padX,
    block.rect.bottom + padY,
  ).clamp(image.width, image.height);

  // Clip eraseRect to bubble union rect so we don't grab unrelated distant ink.
  var bub = effectiveBubbleOf(block);
  if (bub != null) {
    var limit = bub.union(block.rect);
    rawErase = PixelRect(
      math.max(rawErase.left, limit.left),
      math.max(rawErase.top, limit.top),
      math.min(rawErase.right, limit.right),
      math.min(rawErase.bottom, limit.bottom),
    ).clamp(image.width, image.height);
  }
  if (rawErase.width < 2 || rawErase.height < 2) return null;

  // Probe window extends outside eraseRect so bubble outlines and artwork lines
  // clearly extend past eraseRect and get classified as "keep".
  var probePad = math.max(16, (fontSize * 0.85).round());
  var probeRect = PixelRect(
    rawErase.left - probePad,
    rawErase.top - probePad,
    rawErase.right + probePad,
    rawErase.bottom + probePad,
  );
  if (bub != null) probeRect = probeRect.union(bub);
  probeRect = probeRect.clamp(image.width, image.height);

  var w = probeRect.width;
  var h = probeRect.height;
  var localRect = PixelRect(
    block.rect.left - probeRect.left,
    block.rect.top - probeRect.top,
    block.rect.right - probeRect.left,
    block.rect.bottom - probeRect.top,
  ).clamp(w, h);
  var eraseLocal = PixelRect(
    rawErase.left - probeRect.left,
    rawErase.top - probeRect.top,
    rawErase.right - probeRect.left,
    rawErase.bottom - probeRect.top,
  ).clamp(w, h);

  var crop = _copyRgbaRect(
      image.pixels, image.width, probeRect.left, probeRect.top, w, h);
  var gray = _toGray(crop, w, h);

  // Refine bubble background colour from the dominant side of localRect.
  var thr = _otsuThresholdRect(gray, w, localRect);
  var darkInk = colorLum(block.foreground) < colorLum(block.background);
  var bgR = (shape.backgroundColor >> 16) & 0xFF;
  var bgG = (shape.backgroundColor >> 8) & 0xFF;
  var bgB = shape.backgroundColor & 0xFF;
  var bgLum = colorLum(shape.backgroundColor);

  // Check whether most pixels in localRect actually match the opposite polarity.
  var brightN = 0, darkN = 0;
  for (var y = localRect.top; y < localRect.bottom; y++) {
    var row = y * w;
    for (var x = localRect.left; x < localRect.right; x++) {
      if (gray[row + x] > thr) {
        brightN++;
      } else {
        darkN++;
      }
    }
  }
  if ((darkInk && darkN > brightN * 2) || (!darkInk && brightN > darkN * 2)) {
    darkInk = brightN >= darkN;
  }

  // Re-estimate median background colour from background-side pixels in localRect.
  var bgRs = <int>[], bgGs = <int>[], bgBs = <int>[];
  for (var y = localRect.top; y < localRect.bottom; y++) {
    var row = y * w;
    for (var x = localRect.left; x < localRect.right; x++) {
      var idx = row + x;
      if (darkInk ? gray[idx] > thr : gray[idx] <= thr) {
        var p = idx * 4;
        bgRs.add(crop[p]);
        bgGs.add(crop[p + 1]);
        bgBs.add(crop[p + 2]);
      }
    }
  }
  if (bgRs.length >= 16) {
    bgRs.sort();
    bgGs.sort();
    bgBs.sort();
    var m = bgRs.length ~/ 2;
    bgR = bgRs[m];
    bgG = bgGs[m];
    bgB = bgBs[m];
    bgLum = rgbLum(bgR, bgG, bgB);
  }

  // Ink mask across probeRect.
  var inkThr = darkInk
      ? math.min(thr, bgLum - 26).clamp(0, 255)
      : math.max(thr, bgLum + 26).clamp(0, 255);
  var inkMask = Uint8List(w * h);
  for (var i = 0; i < w * h; i++) {
    var v = gray[i];
    var p = i * 4;
    if ((darkInk ? v <= inkThr : v >= inkThr) ||
        colorDist(crop[p], crop[p + 1], crop[p + 2], bgR, bgG, bgB) >= 44) {
      inkMask[i] = 1;
    }
  }

  // Mark protected pixels belonging to other blocks.
  var protMask = _buildProtectedMask(protectedRects, probeRect, w, h);

  // 8-connected component analysis: erase only components wholly inside
  // eraseLocal (and not touching another block's protected box).
  var visited = Uint8List(w * h);
  var toErase = Uint8List(w * h);
  var keepMask = Uint8List(w * h);
  var stack = Int32List(w * h);
  var compPixels = <int>[];

  for (var y = 0; y < h; y++) {
    var row = y * w;
    for (var x = 0; x < w; x++) {
      var start = row + x;
      if (inkMask[start] == 0 || visited[start] != 0) continue;

      var sp = 0;
      stack[sp++] = start;
      visited[start] = 1;
      compPixels.clear();
      var touchesErase = false;
      var escapesErase = false;
      var touchesProt = false;

      while (sp > 0) {
        var idx = stack[--sp];
        compPixels.add(idx);
        var cx = idx % w;
        var cy = idx ~/ w;
        var inErase = cx >= eraseLocal.left &&
            cx < eraseLocal.right &&
            cy >= eraseLocal.top &&
            cy < eraseLocal.bottom;
        if (inErase) {
          touchesErase = true;
        } else {
          escapesErase = true;
        }
        if (protMask != null && protMask[idx] != 0) touchesProt = true;

        for (var d = 0; d < 8; d++) {
          var nx = cx + _dx8[d];
          var ny = cy + _dy8[d];
          if (nx < 0 || ny < 0 || nx >= w || ny >= h) continue;
          var ni = ny * w + nx;
          if (inkMask[ni] != 0 && visited[ni] == 0) {
            visited[ni] = 1;
            stack[sp++] = ni;
          }
        }
      }

      if (touchesErase && !escapesErase && !touchesProt) {
        for (var pi in compPixels) {
          toErase[pi] = 1;
        }
      } else {
        for (var pi in compPixels) {
          keepMask[pi] = 1;
        }
      }
    }
  }

  // Verify coverage of ink inside localRect.
  var totalInk = 0, coveredInk = 0;
  for (var y = localRect.top; y < localRect.bottom; y++) {
    var row = y * w;
    for (var x = localRect.left; x < localRect.right; x++) {
      var idx = row + x;
      if (inkMask[idx] == 0) continue;
      totalInk++;
      if (toErase[idx] != 0) coveredInk++;
    }
  }
  var inkRatio = localRect.area > 0 ? totalInk / localRect.area : 0.0;
  if (totalInk > 0 && coveredInk < totalInk * 0.72) return null;

  // Dilate slightly for anti-aliased fringes while never touching kept lines
  // (or their immediate 1px anti-aliased fringe).
  var keepGuard = dilateMask(keepMask, w, h, 1);
  var dilR = (fontSize / 12.0).round().clamp(1, 3);
  var fillMask = dilateMask(toErase, w, h, dilR);
  for (var y = 0; y < h; y++) {
    var row = y * w;
    var inY = y >= eraseLocal.top && y < eraseLocal.bottom;
    for (var x = 0; x < w; x++) {
      var idx = row + x;
      if (!inY ||
          x < eraseLocal.left ||
          x >= eraseLocal.right ||
          keepGuard[idx] != 0 ||
          (protMask != null && protMask[idx] != 0)) {
        fillMask[idx] = 0;
      }
    }
  }

  // Allowed background region = everything inside probeRect except kept ink.
  var allowed = Uint8List(w * h);
  for (var i = 0; i < w * h; i++) {
    allowed[i] = keepGuard[i] == 0 ? 1 : 0;
  }

  var bgStats = _cleanBgStats(crop, gray, allowed, fillMask, w, h, eraseLocal);
  var isFlat = bgStats.count >= 16 &&
      bgStats.lumStdDev <= 8.0 &&
      bgStats.maxChannelRange <= 28;

  var out = Uint8List(w * h * 4);
  var bounds = _ModBounds(w, h);

  if (isFlat) {
    var fr = bgStats.medianR, fg = bgStats.medianG, fb = bgStats.medianB;
    for (var y = eraseLocal.top; y < eraseLocal.bottom; y++) {
      var row = y * w;
      for (var x = eraseLocal.left; x < eraseLocal.right; x++) {
        var idx = row + x;
        if (fillMask[idx] == 0) continue;
        var p = idx * 4;
        out[p] = fr;
        out[p + 1] = fg;
        out[p + 2] = fb;
        out[p + 3] = 255;
        bounds.record(x, y);
      }
    }
  } else {
    _inpaintInsideMask(
      crop,
      out,
      w,
      h,
      fillMask,
      allowed,
      useWeightedMean: bgStats.lumStdDev <= _gradientStdDevMax,
      fallbackRgb: (bgR << 16) | (bgG << 8) | bgB,
      onModified: bounds.record,
    );
  }

  return EraseResult(
    erased: true,
    method: EraseMethod.containerComponents,
    inkRatio: inkRatio,
    patch: bounds.extract(out, w, probeRect),
  );
}

// ---- Free-text erasing (text directly on artwork) ---------------------------

const _glyphDilateMin = 2;
const _outlineOfGlyph = 0.08;
const _maxOutlinePx = 8;
const _haloDilate = 5;
const _haloStdDevMax = 18.0;
const _smearRatioMax = 2.5;
const _smearRatioMin = 0.6;
const _smearVarLoss = 0.5;
const _texturedMean = 20.0;

EraseResult _eraseFree(
  RgbaImage image,
  BlockRegion block,
  double fontSize,
  List<PixelRect> protectedRects, {
  bool preferLineBackingOnSmear = false,
}) {
  var reach = math
      .max(_glyphDilateMin, (fontSize * _outlineOfGlyph).round())
      .clamp(_glyphDilateMin, _maxOutlinePx);
  var outlineR = (fontSize * 0.14).round().clamp(3, 10);
  var pad = math.max(18, reach + outlineR + _haloDilate + 6);
  var cropRect = PixelRect(
    block.rect.left - pad,
    block.rect.top - pad,
    block.rect.right + pad,
    block.rect.bottom + pad,
  ).clamp(image.width, image.height);
  var w = cropRect.width;
  var h = cropRect.height;
  if (w < 4 || h < 4) {
    return const EraseResult(
        erased: false, method: EraseMethod.none, inkRatio: 0.0);
  }

  var local = PixelRect(
    block.rect.left - cropRect.left,
    block.rect.top - cropRect.top,
    block.rect.right - cropRect.left,
    block.rect.bottom - cropRect.top,
  ).clamp(w, h);
  if (local.width < 2 || local.height < 2) {
    return const EraseResult(
        erased: false, method: EraseMethod.none, inkRatio: 0.0);
  }

  var crop =
      _copyRgbaRect(image.pixels, image.width, cropRect.left, cropRect.top, w, h);
  var gray = _toGray(crop, w, h);

  // Build per-line (or whole-block) text zones so multi-column free text over
  // busy artwork does not swallow artwork between columns.
  var zones = block.lineRects.isNotEmpty
      ? [
          for (var l in block.lineRects)
            PixelRect(
              l.left - cropRect.left - 3,
              l.top - cropRect.top - 3,
              l.right - cropRect.left + 3,
              l.bottom - cropRect.top + 3,
            ).clamp(w, h),
        ]
      : [local];

  var darkText = colorLum(block.foreground) < colorLum(block.background);
  var core = Uint8List(w * h);
  var zoneMask = Uint8List(w * h);
  var glyphCount = 0;
  var zoneArea = 0;
  var sumThr = 0;

  for (var z in zones) {
    if (z.width < 2 || z.height < 2) continue;
    var thr = _otsuThresholdRect(gray, w, z);
    sumThr += thr;
    for (var y = z.top; y < z.bottom; y++) {
      var row = y * w;
      for (var x = z.left; x < z.right; x++) {
        var idx = row + x;
        if (zoneMask[idx] == 0) {
          zoneMask[idx] = 1;
          zoneArea++;
        }
        var v = gray[idx];
        if (darkText ? v <= thr : v > thr) {
          if (core[idx] == 0) {
            core[idx] = 1;
            glyphCount++;
          }
        }
      }
    }
  }
  var avgThr = zones.isNotEmpty ? sumThr ~/ zones.length : 127;
  var inkRatio = zoneArea > 0 ? glyphCount / zoneArea : 0.0;
  if (glyphCount < 4) {
    return EraseResult(
        erased: false, method: EraseMethod.none, inkRatio: inkRatio);
  }

  // Include enclosed glyph interiors (e.g. white fill inside black-outlined
  // SFX like "BAM!" or "Clap") and contrasting white/black outlines hugging
  // the core strokes.
  var glyph = Uint8List.fromList(core);
  _fillSmallEnclosedHoles(glyph, w, h, zoneMask,
      maxHoleArea: math.max(120, (fontSize * fontSize * 1.4).round()));
  _absorbContrastingOutlines(
      glyph, core, gray, w, h, zoneMask, outlineR, darkText, avgThr);

  var glyphDil = dilateMask(glyph, w, h, reach);

  // Protect other blocks' line rects.
  var protMask = _buildProtectedMask(protectedRects, cropRect, w, h);
  if (protMask != null) {
    for (var i = 0; i < glyphDil.length; i++) {
      if (protMask[i] != 0) glyphDil[i] = 0;
    }
  }

  var halo = dilateMask(glyphDil, w, h, _haloDilate);
  var ring = _ring(halo, glyphDil);
  var ringStats = _maskStats(gray, ring);

  // 1) Flat-halo check: clean uniform surround (e.g. text in white page margin).
  var ringOnBgSide = darkText ? ringStats.mean > avgThr : ringStats.mean < avgThr;
  if (ringStats.count > 12 &&
      ringStats.stdDev <= _haloStdDevMax &&
      ringOnBgSide) {
    var (r, g, b) = _meanColor(crop, ring);
    var out = Uint8List(w * h * 4);
    var bounds = _ModBounds(w, h);
    for (var y = 0; y < h; y++) {
      var row = y * w;
      for (var x = 0; x < w; x++) {
        var idx = row + x;
        if (glyphDil[idx] == 0) continue;
        var p = idx * 4;
        out[p] = r;
        out[p + 1] = g;
        out[p + 2] = b;
        out[p + 3] = 255;
        bounds.record(x, y);
      }
    }
    return EraseResult(
      erased: true,
      method: EraseMethod.haloFill,
      inkRatio: inkRatio,
      patch: bounds.extract(out, w, cropRect),
    );
  }

  // 2) Ray inpainting across the stroke+outline mask.
  var maxRay = (fontSize * 1.6).round().clamp(24, 68);
  var fullOut = Uint8List.fromList(crop);
  var patchOut = Uint8List(w * h * 4);
  var bounds = _ModBounds(w, h);
  var totalMasked = 0;
  var unreached = 0;

  _inpaintInsideMask(
    crop,
    fullOut,
    w,
    h,
    glyphDil,
    null,
    useWeightedMean: false,
    fallbackRgb: block.background,
    maxRay: maxRay,
    onPixel: (reached) {
      totalMasked++;
      if (!reached) unreached++;
    },
    onModified: (x, y) {
      var p = (y * w + x) * 4;
      patchOut[p] = fullOut[p];
      patchOut[p + 1] = fullOut[p + 1];
      patchOut[p + 2] = fullOut[p + 2];
      patchOut[p + 3] = 255;
      bounds.record(x, y);
    },
  );

  var unreachedRatio = totalMasked > 0 ? unreached / totalMasked : 1.0;

  var outGray = _toGray(fullOut, w, h);
  var inside = _maskStats(_sobelMagnitude(outGray, w, h), glyphDil);
  var around = _maskStats(_sobelMagnitude(gray, w, h), ring);
  var varRatio = inside.variance / math.max(1.0, around.variance);
  var meanRatio = inside.mean / math.max(1.0, around.mean);
  var smeared = unreachedRatio > 0.05 ||
      varRatio > _smearRatioMax ||
      around.mean > 45.0 ||
      (around.mean > 12.0 && meanRatio < 0.45) ||
      (around.mean > _texturedMean &&
          (meanRatio < _smearRatioMin ||
              varRatio < _smearVarLoss ||
              ringStats.stdDev > 48.0));

  if (!smeared && bounds.hasAny) {
    return EraseResult(
      erased: true,
      method: EraseMethod.inpaint,
      inkRatio: inkRatio,
      patch: bounds.extract(patchOut, w, cropRect),
    );
  }

  // Smear check did not pass: never leave original glyphs exposed beneath the
  // translation. Either fall back to per-line opaque backing strips (when
  // rays mostly failed or line-backing mode is selected), or keep the ray
  // inpaint patch and add a bold stroke to the translation.
  var veryPoorInpaint = !bounds.hasAny || unreachedRatio > 0.25;
  if (preferLineBackingOnSmear || veryPoorInpaint) {
    return EraseResult(
      erased: false,
      method: EraseMethod.lineBacking,
      inkRatio: inkRatio,
      useLineBacking: true,
    );
  }
  // Rays across busy artwork leave star-shaped streaks; blurred, the area
  // reads as haze and the translation stands out from it.
  _blurMasked(fullOut, patchOut, w, h, glyphDil,
      (fontSize * 0.2).round().clamp(3, 16));
  return EraseResult(
    erased: true,
    method: EraseMethod.inpaintFallback,
    inkRatio: inkRatio,
    patch: bounds.extract(patchOut, w, cropRect),
    forceStroke: true,
  );
}

/// Fills enclosed holes inside [mask] that stay wholly inside [zoneMask] and
/// do not exceed [maxHoleArea] (captures hollow letter fills like white SFX
/// interiors surrounded by black outlines without swallowing background).
void _fillSmallEnclosedHoles(
  Uint8List mask,
  int w,
  int h,
  Uint8List zoneMask, {
  required int maxHoleArea,
}) {
  var visited = Uint8List(w * h);
  var stack = Int32List(w * h);
  var pixels = <int>[];
  const dx4 = [-1, 1, 0, 0];
  const dy4 = [0, 0, -1, 1];

  for (var i = 0; i < w * h; i++) {
    if (mask[i] != 0 || zoneMask[i] == 0 || visited[i] != 0) continue;
    var sp = 0;
    stack[sp++] = i;
    visited[i] = 1;
    pixels.clear();
    var escapesZone = false;

    while (sp > 0) {
      var cur = stack[--sp];
      pixels.add(cur);
      var x = cur % w;
      var y = cur ~/ w;
      if (zoneMask[cur] == 0 || x == 0 || y == 0 || x == w - 1 || y == h - 1) {
        escapesZone = true;
      }
      for (var d = 0; d < 4; d++) {
        var nx = x + dx4[d];
        var ny = y + dy4[d];
        if (nx < 0 || ny < 0 || nx >= w || ny >= h) continue;
        var ni = ny * w + nx;
        if (mask[ni] == 0 && visited[ni] == 0) {
          visited[ni] = 1;
          stack[sp++] = ni;
        }
      }
    }
    if (!escapesZone && pixels.length <= maxHoleArea) {
      for (var p in pixels) {
        mask[p] = 1;
      }
    }
  }
}

/// Expands [mask] from [core] into immediately adjacent high-contrast white or
/// black stroke outlines (e.g. white halo around black manga text on dark art).
void _absorbContrastingOutlines(
  Uint8List mask,
  Uint8List core,
  Uint8List gray,
  int w,
  int h,
  Uint8List zoneMask,
  int outlineR,
  bool darkText,
  int thr,
) {
  var nearZone = dilateMask(zoneMask, w, h, outlineR);
  var nearCore = dilateMask(core, w, h, outlineR);
  var brightCutoff = math.max(192, math.min(235, thr + 55));
  var darkCutoff = math.min(68, math.max(25, thr - 55));

  // Only absorb contrasting outline pixels that are actually connected to the
  // core strokes within [outlineR] so bright/dark background patches nearby
  // are not pulled in unless they hug the lettering.
  var dist = Int16List(w * h)..fillRange(0, w * h, -1);
  var queue = Int32List(w * h);
  var head = 0, tail = 0;
  for (var i = 0; i < w * h; i++) {
    if (mask[i] != 0) {
      dist[i] = 0;
      queue[tail++] = i;
    }
  }
  while (head < tail) {
    var cur = queue[head++];
    var cd = dist[cur];
    if (cd >= outlineR) continue;
    var x = cur % w;
    var y = cur ~/ w;
    for (var d = 0; d < 8; d++) {
      var nx = x + _dx8[d];
      var ny = y + _dy8[d];
      if (nx < 0 || ny < 0 || nx >= w || ny >= h) continue;
      var ni = ny * w + nx;
      if (dist[ni] >= 0 || nearZone[ni] == 0 || nearCore[ni] == 0) continue;
      var v = gray[ni];
      var isOutline = darkText ? v >= brightCutoff : v <= darkCutoff;
      if (isOutline) {
        dist[ni] = cd + 1;
        mask[ni] = 1;
        queue[tail++] = ni;
      }
    }
  }
}

// ---- 8-ray inpainting -------------------------------------------------------

const _rayDx = [1, -1, 0, 0, 1, 1, -1, -1];
const _rayDy = [0, 0, 1, -1, 1, -1, 1, -1];

/// Box-blurs [pixels] twice and writes the result to [out] where [mask] is
/// set. The rest of [out] keeps its values.
void _blurMasked(Uint8List pixels, Uint8List out, int w, int h, Uint8List mask,
    int radius) {
  var current = pixels;
  for (var pass = 0; pass < 2; pass++) {
    var next = Uint8List.fromList(current);
    for (var ch = 0; ch < 3; ch++) {
      // Summed-area table: the cost does not depend on the radius.
      var sums = Int32List((w + 1) * (h + 1));
      for (var y = 0; y < h; y++) {
        var line = 0;
        for (var x = 0; x < w; x++) {
          line += current[(y * w + x) * 4 + ch];
          sums[(y + 1) * (w + 1) + x + 1] = sums[y * (w + 1) + x + 1] + line;
        }
      }
      for (var y = 0; y < h; y++) {
        var y0 = math.max(0, y - radius), y1 = math.min(h, y + radius + 1);
        for (var x = 0; x < w; x++) {
          if (mask[y * w + x] == 0) continue;
          var x0 = math.max(0, x - radius), x1 = math.min(w, x + radius + 1);
          var sum = sums[y1 * (w + 1) + x1] -
              sums[y0 * (w + 1) + x1] -
              sums[y1 * (w + 1) + x0] +
              sums[y0 * (w + 1) + x0];
          next[(y * w + x) * 4 + ch] = sum ~/ ((y1 - y0) * (x1 - x0));
        }
      }
    }
    current = next;
  }
  for (var i = 0; i < w * h; i++) {
    if (mask[i] == 0) continue;
    for (var ch = 0; ch < 3; ch++) {
      out[i * 4 + ch] = current[i * 4 + ch];
    }
  }
}

void _inpaintInsideMask(
  Uint8List src,
  Uint8List dst,
  int w,
  int h,
  Uint8List fillMask,
  Uint8List? allowedMask, {
  required bool useWeightedMean,
  required int fallbackRgb,
  required void Function(int x, int y) onModified,
  void Function(bool reached)? onPixel,
  int maxRay = 64,
}) {
  var rs = Int32List(8);
  var gs = Int32List(8);
  var bs = Int32List(8);
  var weights = Float64List(8);

  for (var y = 0; y < h; y++) {
    var row = y * w;
    for (var x = 0; x < w; x++) {
      var idx = row + x;
      if (fillMask[idx] == 0) continue;
      if (allowedMask != null && allowedMask[idx] == 0) continue;

      var n = 0;
      for (var d = 0; d < 8; d++) {
        var cx = x, cy = y, dist = 0;
        while (dist < maxRay) {
          cx += _rayDx[d];
          cy += _rayDy[d];
          dist++;
          if (cx < 0 || cy < 0 || cx >= w || cy >= h) break;
          var ci = cy * w + cx;
          if (allowedMask != null && allowedMask[ci] == 0) break;
          if (fillMask[ci] == 0) {
            var p = ci * 4;
            rs[n] = src[p];
            gs[n] = src[p + 1];
            bs[n] = src[p + 2];
            weights[n] = 1.0 / dist;
            n++;
            break;
          }
        }
      }

      int r, g, b;
      onPixel?.call(n > 0);
      if (n == 0) {
        r = (fallbackRgb >> 16) & 0xFF;
        g = (fallbackRgb >> 8) & 0xFF;
        b = fallbackRgb & 0xFF;
      } else if (useWeightedMean) {
        var wr = 0.0, wg = 0.0, wb = 0.0, wt = 0.0;
        for (var i = 0; i < n; i++) {
          var wtI = weights[i];
          wr += rs[i] * wtI;
          wg += gs[i] * wtI;
          wb += bs[i] * wtI;
          wt += wtI;
        }
        r = (wr / wt).round().clamp(0, 255);
        g = (wg / wt).round().clamp(0, 255);
        b = (wb / wt).round().clamp(0, 255);
      } else {
        r = _weightedMedian(rs, weights, n);
        g = _weightedMedian(gs, weights, n);
        b = _weightedMedian(bs, weights, n);
      }

      var p = idx * 4;
      dst[p] = r;
      dst[p + 1] = g;
      dst[p + 2] = b;
      dst[p + 3] = 255;
      onModified(x, y);
    }
  }
}

int _weightedMedian(Int32List vals, Float64List weights, int n) {
  var order = Int32List(n);
  var total = 0.0;
  for (var i = 0; i < n; i++) {
    order[i] = i;
    total += weights[i];
  }
  for (var i = 1; i < n; i++) {
    var key = order[i];
    var kv = vals[key];
    var j = i - 1;
    while (j >= 0 && vals[order[j]] > kv) {
      order[j + 1] = order[j];
      j--;
    }
    order[j + 1] = key;
  }
  var half = total * 0.5;
  var acc = 0.0;
  for (var i = 0; i < n; i++) {
    var idx = order[i];
    acc += weights[idx];
    if (acc >= half) return vals[idx];
  }
  return vals[order[n - 1]];
}

// ---- Small helpers ----------------------------------------------------------

class _ModBounds {
  _ModBounds(int w, int h)
      : minX = w,
        minY = h;

  int minX;
  int minY;
  int maxX = -1;
  int maxY = -1;

  bool get hasAny => maxX >= minX && maxY >= minY;

  void record(int x, int y) {
    if (x < minX) minX = x;
    if (x > maxX) maxX = x;
    if (y < minY) minY = y;
    if (y > maxY) maxY = y;
  }

  ErasePatch? extract(Uint8List buf, int bufW, PixelRect origin) {
    if (!hasAny) return null;
    var pw = maxX - minX + 1;
    var ph = maxY - minY + 1;
    return ErasePatch(
      rect: PixelRect(origin.left + minX, origin.top + minY,
          origin.left + maxX + 1, origin.top + maxY + 1),
      rgba: _copyRgbaRect(buf, bufW, minX, minY, pw, ph),
    );
  }
}

Uint8List _copyRgbaRect(
    Uint8List src, int srcW, int x0, int y0, int w, int h) {
  var out = Uint8List(w * h * 4);
  var stride = srcW * 4;
  var rowBytes = w * 4;
  for (var y = 0; y < h; y++) {
    var srcOff = (y0 + y) * stride + x0 * 4;
    out.setRange(y * rowBytes, (y + 1) * rowBytes, src, srcOff);
  }
  return out;
}

Uint8List _clipMask(
    Uint8List mask, int w, int h, PixelRect rect, Uint8List allowed) {
  for (var y = 0; y < h; y++) {
    var row = y * w;
    var inY = y >= rect.top && y < rect.bottom;
    for (var x = 0; x < w; x++) {
      var idx = row + x;
      if (!inY || x < rect.left || x >= rect.right || allowed[idx] == 0) {
        mask[idx] = 0;
      }
    }
  }
  return mask;
}

Uint8List? _buildProtectedMask(
    List<PixelRect> rects, PixelRect origin, int w, int h) {
  if (rects.isEmpty) return null;
  Uint8List? mask;
  for (var r in rects) {
    var ol = (r.left - origin.left).clamp(0, w);
    var ot = (r.top - origin.top).clamp(0, h);
    var or = (r.right - origin.left).clamp(0, w);
    var ob = (r.bottom - origin.top).clamp(0, h);
    if (or <= ol || ob <= ot) continue;
    mask ??= Uint8List(w * h);
    for (var y = ot; y < ob; y++) {
      var row = y * w;
      for (var x = ol; x < or; x++) {
        mask[row + x] = 1;
      }
    }
  }
  return mask;
}

bool _strictlyInterior(Uint8List mask, int w, int h, int x, int y) {
  if (x <= 0 || y <= 0 || x >= w - 1 || y >= h - 1) return false;
  var idx = y * w + x;
  return mask[idx - 1] != 0 &&
      mask[idx + 1] != 0 &&
      mask[idx - w] != 0 &&
      mask[idx + w] != 0;
}

class _BgStats {
  const _BgStats({
    required this.count,
    required this.lumStdDev,
    required this.maxChannelRange,
    required this.medianR,
    required this.medianG,
    required this.medianB,
  });

  final int count;
  final double lumStdDev;
  final int maxChannelRange;
  final int medianR;
  final int medianG;
  final int medianB;
}

_BgStats _cleanBgStats(
  Uint8List rgba,
  Uint8List gray,
  Uint8List allowed,
  Uint8List fillMask,
  int w,
  int h,
  PixelRect eraseRect,
) {
  var l = math.max(0, eraseRect.left - 6);
  var t = math.max(0, eraseRect.top - 6);
  var r = math.min(w, eraseRect.right + 6);
  var b = math.min(h, eraseRect.bottom + 6);
  var rs = <int>[], gs = <int>[], bs = <int>[];
  var sum = 0.0, sum2 = 0.0;
  var n = 0;

  for (var y = t; y < b; y++) {
    var row = y * w;
    for (var x = l; x < r; x++) {
      var idx = row + x;
      if (allowed[idx] == 0 || fillMask[idx] != 0) continue;
      if (!_strictlyInterior(allowed, w, h, x, y)) continue;
      var v = gray[idx].toDouble();
      sum += v;
      sum2 += v * v;
      n++;
      var p = idx * 4;
      rs.add(rgba[p]);
      gs.add(rgba[p + 1]);
      bs.add(rgba[p + 2]);
    }
  }
  if (n == 0) {
    return const _BgStats(
        count: 0,
        lumStdDev: 255.0,
        maxChannelRange: 255,
        medianR: 255,
        medianG: 255,
        medianB: 255);
  }
  var mean = sum / n;
  rs.sort();
  gs.sort();
  bs.sort();
  var lo = (n * 0.05).floor();
  var hi = math.max(lo, (n * 0.95).floor() - 1);
  var maxRange = math.max(
      rs[hi] - rs[lo], math.max(gs[hi] - gs[lo], bs[hi] - bs[lo]));
  var mid = n ~/ 2;
  return _BgStats(
    count: n,
    lumStdDev: math.sqrt(math.max(0.0, sum2 / n - mean * mean)),
    maxChannelRange: maxRange,
    medianR: rs[mid],
    medianG: gs[mid],
    medianB: bs[mid],
  );
}

Uint8List _toGray(Uint8List rgba, int w, int h) {
  var out = Uint8List(w * h);
  for (var i = 0; i < out.length; i++) {
    var p = i * 4;
    out[i] = rgbLum(rgba[p], rgba[p + 1], rgba[p + 2]);
  }
  return out;
}

int _otsuThresholdRect(Uint8List gray, int w, PixelRect local) {
  var hist = Int32List(256);
  var total = 0;
  for (var y = local.top; y < local.bottom; y++) {
    var row = y * w;
    for (var x = local.left; x < local.right; x++) {
      hist[gray[row + x]]++;
      total++;
    }
  }
  if (total == 0) return 127;
  var sum = 0.0;
  for (var i = 0; i < 256; i++) {
    sum += i * hist[i];
  }
  var sumB = 0.0, wB = 0, best = -1.0, thr = 127;
  for (var t = 0; t < 256; t++) {
    wB += hist[t];
    if (wB == 0) continue;
    var wF = total - wB;
    if (wF == 0) break;
    sumB += t * hist[t];
    var mB = sumB / wB;
    var mF = (sum - sumB) / wF;
    var between = wB.toDouble() * wF * (mB - mF) * (mB - mF);
    if (between > best) {
      best = between;
      thr = t;
    }
  }
  return thr;
}

Uint8List _ring(Uint8List outer, Uint8List inner) {
  var out = Uint8List(outer.length);
  for (var i = 0; i < out.length; i++) {
    if (outer[i] != 0 && inner[i] == 0) out[i] = 1;
  }
  return out;
}

Uint8List _sobelMagnitude(Uint8List gray, int w, int h) {
  var out = Uint8List(w * h);
  if (w < 3 || h < 3) return out;
  for (var y = 1; y < h - 1; y++) {
    var prev = (y - 1) * w, curr = y * w, next = (y + 1) * w;
    for (var x = 1; x < w - 1; x++) {
      var gx = -gray[prev + x - 1] -
          2 * gray[curr + x - 1] -
          gray[next + x - 1] +
          gray[prev + x + 1] +
          2 * gray[curr + x + 1] +
          gray[next + x + 1];
      var gy = -gray[prev + x - 1] -
          2 * gray[prev + x] -
          gray[prev + x + 1] +
          gray[next + x - 1] +
          2 * gray[next + x] +
          gray[next + x + 1];
      var m = (gx.abs() + gy.abs()) >> 2;
      out[curr + x] = m > 255 ? 255 : m;
    }
  }
  return out;
}

class _Stats {
  const _Stats(this.mean, this.variance, this.count);
  final double mean;
  final double variance;
  final int count;
  double get stdDev => math.sqrt(variance);
}

_Stats _maskStats(Uint8List gray, Uint8List mask) {
  var n = 0;
  var s = 0.0, s2 = 0.0;
  for (var i = 0; i < mask.length; i++) {
    if (mask[i] == 0) continue;
    var v = gray[i].toDouble();
    n++;
    s += v;
    s2 += v * v;
  }
  if (n == 0) return const _Stats(0.0, 0.0, 0);
  var mean = s / n;
  return _Stats(mean, math.max(0.0, s2 / n - mean * mean), n);
}

(int, int, int) _meanColor(Uint8List rgba, Uint8List mask) {
  var n = 0, sr = 0, sg = 0, sb = 0;
  for (var i = 0; i < mask.length; i++) {
    if (mask[i] == 0) continue;
    var p = i * 4;
    sr += rgba[p];
    sg += rgba[p + 1];
    sb += rgba[p + 2];
    n++;
  }
  return n == 0 ? (255, 255, 255) : (sr ~/ n, sg ~/ n, sb ~/ n);
}
