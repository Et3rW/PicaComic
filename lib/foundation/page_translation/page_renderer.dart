import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/painting.dart';

import 'bubble_shape.dart';
import 'lettering.dart';
import 'ocr_types.dart';
import 'text_eraser.dart';
import 'translation_settings.dart';

/// One block of a page with its translation: everything needed to draw the
/// translated page again without running OCR or a translation request.
class TranslatedBlock {
  TranslatedBlock({
    required this.rect,
    required this.lineRects,
    required this.original,
    required this.translation,
    required this.vertical,
    required this.background,
    required this.foreground,
    this.bubble,
  });

  final PixelRect rect;
  final List<PixelRect> lineRects;
  final String original;
  final String translation;
  final bool vertical;

  /// 0xRRGGBB.
  final int background;
  final int foreground;

  /// Enclosing speech bubble box when detected by the bubble model.
  final PixelRect? bubble;

  BlockRegion toRegion() => BlockRegion(
        rect: rect,
        lineRects: lineRects,
        vertical: vertical,
        background: background,
        foreground: foreground,
        bubble: bubble,
        original: original,
      );

  Map<String, dynamic> toJson() => {
        'rect': rect.toList(),
        'lines': [for (var line in lineRects) line.toList()],
        'original': original,
        'translation': translation,
        'vertical': vertical,
        'background': background,
        'foreground': foreground,
        if (bubble != null) 'bubble': bubble!.toList(),
      };

  static TranslatedBlock fromJson(Map<dynamic, dynamic> json) =>
      TranslatedBlock(
        rect: PixelRect.fromList(json['rect'] as List),
        lineRects: [
          for (var line in json['lines'] as List)
            PixelRect.fromList(line as List),
        ],
        original: json['original'] as String,
        translation: json['translation'] as String,
        vertical: json['vertical'] as bool,
        background: json['background'] as int,
        foreground: json['foreground'] as int,
        bubble: json['bubble'] != null
            ? PixelRect.fromList(json['bubble'] as List)
            : null,
      );
}

/// A page decoded for OCR and drawing. Call [dispose] when done.
class DecodedPage {
  DecodedPage(this.image, this.rgba);

  final ui.Image image;
  final RgbaImage rgba;

  void dispose() => image.dispose();
}

/// Optional timing breakdown filled by [renderTranslatedPage] for diagnostics.
class RenderTiming {
  int eraseMs = 0;
  int layoutMs = 0;
  int encodeMs = 0;
}

/// Largest page worked on, in pixels. Bigger ones (long strips) are scaled
/// down first: OCR and drawing both hold the whole page in memory.
const _maxPixels = 10 * 1000 * 1000;
const _maxSide = 6000;

/// Size [width] x [height] is worked on at.
(int, int) workingSize(int width, int height) {
  var scale = 1.0;
  if (width * height > _maxPixels) {
    scale = math.sqrt(_maxPixels / (width * height));
  }
  if (math.max(width, height) * scale > _maxSide) {
    scale = _maxSide / math.max(width, height);
  }
  if (scale >= 1.0) return (width, height);
  return (
    math.max(1, (width * scale).round()),
    math.max(1, (height * scale).round()),
  );
}

Future<DecodedPage> decodePage(Uint8List bytes) async {
  var buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
  var descriptor = await ui.ImageDescriptor.encoded(buffer);
  ui.Codec? codec;
  try {
    var (w, h) = workingSize(descriptor.width, descriptor.height);
    codec = await descriptor.instantiateCodec(targetWidth: w, targetHeight: h);
    var image = (await codec.getNextFrame()).image;
    var data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    if (data == null) {
      image.dispose();
      throw Exception('cannot read the pixels of this image');
    }
    return DecodedPage(
        image, RgbaImage(image.width, image.height, data.buffer.asUint8List()));
  } finally {
    codec?.dispose();
    descriptor.dispose();
    buffer.dispose();
  }
}

/// Maps a [TargetLanguage] code to a Flutter [ui.Locale] so CJK fonts choose
/// the right glyph variants (Simplified vs Traditional Chinese vs Japanese).
ui.Locale? localeForTarget(String? code) => switch (code) {
      'zh' => const ui.Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hans'),
      'zh-TW' =>
        const ui.Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant'),
      'ja' => const ui.Locale('ja'),
      'ko' => const ui.Locale('ko'),
      'en' => const ui.Locale('en'),
      _ => null,
    };

/// Where and how large one block's translation is drawn in the legacy
/// cover-with-background mode.
class BlockLayout {
  BlockLayout(this.plate, this.painter);

  /// The area covered with the bubble colour.
  final ui.Rect plate;

  /// Laid out, to be painted centred in [plate].
  final TextPainter painter;
}

/// Legacy layout: fits [block]'s translation into its text box covered by a
/// solid plate. Kept for the "cover with background" option and as a per-block
/// fallback when the erase/shape pipeline fails.
BlockLayout layoutBlock(
  TranslatedBlock block,
  ui.Size pageSize, {
  ui.Locale? locale,
  String? fontFamily,
}) {
  var rect = ui.Rect.fromLTRB(
      block.rect.left.toDouble(),
      block.rect.top.toDouble(),
      block.rect.right.toDouble(),
      block.rect.bottom.toDouble());
  var margin = math.max(2.0, rect.shortestSide * 0.04);
  var page = ui.Offset.zero & pageSize;
  var plate = rect.inflate(margin).intersect(page);
  var padding = math.max(2.0, plate.shortestSide * 0.05);
  var maxWidth = math.max(8.0, plate.width - padding * 2);

  // The original lettering's size: the thickness of its lines.
  var thickness = block.lineRects.isEmpty
      ? rect.shortestSide
      : block.lineRects
              .map((line) => block.vertical ? line.width : line.height)
              .reduce((a, b) => a + b) /
          block.lineRects.length;
  var largest = (thickness * 0.85).clamp(10.0, 72.0);
  const smallest = 9.0;

  var inkColor = readableTextColor(block.foreground, block.background);

  TextPainter paint(double size) {
    return TextPainter(
      text: TextSpan(
        text: block.translation,
        style: TextStyle(
          color: ui.Color(0xFF000000 | inkColor),
          fontSize: size,
          height: 1.2,
          fontWeight: FontWeight.w500,
          fontFamily: fontFamily,
          locale: locale,
        ),
      ),
      textAlign: TextAlign.center,
      textDirection: TextDirection.ltr,
    )..layout(maxWidth: maxWidth);
  }

  bool fits(TextPainter painter) =>
      painter.height <= plate.height - padding * 2 &&
      painter.width <= maxWidth + 0.5;

  var low = smallest, high = largest;
  var best = paint(low);
  if (fits(best)) {
    for (var i = 0; i < 7 && high - low > 0.5; i++) {
      var mid = (low + high) / 2;
      var candidate = paint(mid);
      if (fits(candidate)) {
        best = candidate;
        low = mid;
      } else {
        high = mid;
      }
    }
    var top = paint(largest);
    if (fits(top)) best = top;
  } else {
    // Too much text for the bubble: let the plate grow.
    var needed = best.height + padding * 2;
    plate = ui.Rect.fromCenter(
            center: plate.center, width: plate.width, height: needed)
        .intersect(page);
    if (plate.height < needed) {
      // Against the page edge: slide instead of clipping.
      var topEdge = (plate.top + plate.height - needed).clamp(0.0, plate.top);
      plate = ui.Rect.fromLTWH(plate.left, topEdge, plate.width,
          math.min(needed, pageSize.height));
    }
  }
  return BlockLayout(plate, best);
}

void _drawLegacyBlock(
  ui.Canvas canvas,
  TranslatedBlock block,
  ui.Size size, {
  ui.Locale? locale,
  String? fontFamily,
}) {
  var layout = layoutBlock(block, size, locale: locale, fontFamily: fontFamily);
  var plate = layout.plate;
  canvas.drawRRect(
    ui.RRect.fromRectAndRadius(
        plate, ui.Radius.circular(plate.shortestSide * 0.12)),
    ui.Paint()..color = ui.Color(0xFF000000 | block.background),
  );
  layout.painter.paint(
    canvas,
    ui.Offset(
      plate.left + (plate.width - layout.painter.width) / 2,
      plate.top + (plate.height - layout.painter.height) / 2,
    ),
  );
  layout.painter.dispose();
}

/// Draws [blocks] over [base] and returns the result as PNG bytes.
///
/// In [TranslationLetteringMode.erase] (default), bubble shapes and erased
/// patches are computed on a background isolate, then translations are typeset
/// and painted on the main isolate. Any single block that fails falls back to
/// the legacy cover-plate drawing without failing the whole page.
Future<Uint8List> renderTranslatedPage(
  ui.Image base,
  List<TranslatedBlock> blocks, {
  RgbaImage? rgba,
  TranslationLetteringMode mode = TranslationLetteringMode.erase,
  TranslationOrientation orientation = TranslationOrientation.followOriginal,
  String targetLanguageCode = 'zh',
  String? fontFamily,
  RenderTiming? timing,
  @visibleForTesting bool preferLineBackingOnSmear = false,
  @visibleForTesting
  void Function(int index, TranslatedBlock block)? beforeDrawBlock,
}) async {
  var size = ui.Size(base.width.toDouble(), base.height.toDouble());
  var locale = localeForTarget(targetLanguageCode);
  var active = [
    for (var b in blocks)
      if (b.translation.trim().isNotEmpty) b,
  ];

  if (mode == TranslationLetteringMode.cover || rgba == null || active.isEmpty) {
    return _renderCoverPage(
      base,
      active,
      size,
      locale: locale,
      fontFamily: fontFamily,
      timing: timing,
    );
  }

  // 1) Background isolate: measure bubble shapes and erase original strokes.
  var watch = Stopwatch()..start();
  List<PreparedBlock> prepared;
  try {
    prepared = await preparePageInIsolate(
      rgba,
      [for (var b in active) b.toRegion()],
      preferLineBackingOnSmear: preferLineBackingOnSmear,
    );
  } catch (_) {
    // Entire isolate step failed unexpectedly: fall back to cover mode.
    return _renderCoverPage(
      base,
      active,
      size,
      locale: locale,
      fontFamily: fontFamily,
      timing: timing,
    );
  }
  timing?.eraseMs = watch.elapsedMilliseconds;

  // 2) Main isolate: typeset all active blocks together for consistent sizing.
  watch
    ..reset()
    ..start();
  var letteringInputs = [
    for (var i = 0; i < active.length; i++)
      LetteringBlock(
        region: active[i].toRegion(),
        shape: prepared[i].shape,
        translation: active[i].translation,
        erased: prepared[i].erased,
        inkRatio: prepared[i].inkRatio,
        useLineBacking: prepared[i].useLineBacking,
        forceStroke: prepared[i].forceStroke,
        clearLeftPx: prepared[i].clearLeftPx,
        clearRightPx: prepared[i].clearRightPx,
      ),
  ];

  double measureText(String text, double fontSize) {
    var painter = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          fontSize: fontSize,
          fontWeight: FontWeight.w500,
          fontFamily: fontFamily,
          locale: locale,
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    var w = painter.width;
    painter.dispose();
    return w;
  }

  PageTypeset? pageTypeset;
  try {
    pageTypeset = layoutPage(
      letteringInputs,
      pageWidth: size.width,
      pageHeight: size.height,
      measureText: measureText,
      allowVertical: orientation == TranslationOrientation.followOriginal,
    );
  } catch (_) {
    pageTypeset = null;
  }
  timing?.layoutMs = watch.elapsedMilliseconds;

  // 3) Decode erased patches and paint everything onto the canvas.
  watch
    ..reset()
    ..start();
  var patchImages = List<ui.Image?>.filled(active.length, null);
  try {
    for (var i = 0; i < active.length; i++) {
      var p = prepared[i];
      if (!p.failed && !p.fallbackToCover && p.erased && p.patch != null) {
        try {
          patchImages[i] = await _decodeRgbaPatch(
            p.patch!.rgba,
            p.patch!.rect.width,
            p.patch!.rect.height,
          );
        } catch (_) {
          patchImages[i] = null;
        }
      }
    }

    var recorder = ui.PictureRecorder();
    var canvas = ui.Canvas(recorder, ui.Offset.zero & size);
    canvas.drawImage(base, ui.Offset.zero, ui.Paint());

    // Pass 1: draw erased patches first so no patch can overlap another
    // block's freshly painted translation.
    var fallbackBlocks = List<bool>.filled(active.length, false);
    for (var i = 0; i < active.length; i++) {
      if (prepared[i].failed || prepared[i].fallbackToCover || pageTypeset == null) {
        fallbackBlocks[i] = true;
        continue;
      }
      var img = patchImages[i];
      var patch = prepared[i].patch;
      if (img != null && patch != null) {
        canvas.drawImage(
          img,
          ui.Offset(patch.rect.left.toDouble(), patch.rect.top.toDouble()),
          ui.Paint(),
        );
      }
    }

    // Pass 2: draw translucent backings (if needed) and typeset text per block.
    for (var i = 0; i < active.length; i++) {
      if (fallbackBlocks[i]) {
        _drawLegacyBlock(canvas, active[i], size,
            locale: locale, fontFamily: fontFamily);
        continue;
      }
      try {
        beforeDrawBlock?.call(i, active[i]);
        var typeset = pageTypeset!.blocks[i];
        _drawTypesetBlock(
          canvas,
          typeset,
          size,
          locale: locale,
          fontFamily: fontFamily,
        );
      } catch (_) {
        _drawLegacyBlock(canvas, active[i], size,
            locale: locale, fontFamily: fontFamily);
      }
    }

    var picture = recorder.endRecording();
    var image = await picture.toImage(base.width, base.height);
    try {
      var data = await image.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) throw Exception('cannot encode the translated page');
      timing?.encodeMs = watch.elapsedMilliseconds;
      return data.buffer.asUint8List();
    } finally {
      image.dispose();
      picture.dispose();
    }
  } finally {
    for (var img in patchImages) {
      img?.dispose();
    }
  }
}

Future<Uint8List> _renderCoverPage(
  ui.Image base,
  List<TranslatedBlock> blocks,
  ui.Size size, {
  ui.Locale? locale,
  String? fontFamily,
  RenderTiming? timing,
}) async {
  var watch = Stopwatch()..start();
  var recorder = ui.PictureRecorder();
  var canvas = ui.Canvas(recorder, ui.Offset.zero & size);
  canvas.drawImage(base, ui.Offset.zero, ui.Paint());
  for (var block in blocks) {
    _drawLegacyBlock(canvas, block, size,
        locale: locale, fontFamily: fontFamily);
  }
  var picture = recorder.endRecording();
  var image = await picture.toImage(base.width, base.height);
  try {
    var data = await image.toByteData(format: ui.ImageByteFormat.png);
    if (data == null) throw Exception('cannot encode the translated page');
    timing?.encodeMs = watch.elapsedMilliseconds;
    return data.buffer.asUint8List();
  } finally {
    image.dispose();
    picture.dispose();
  }
}

Future<ui.Image> _decodeRgbaPatch(Uint8List rgba, int width, int height) {
  var completer = Completer<ui.Image>();
  ui.decodeImageFromPixels(
      rgba, width, height, ui.PixelFormat.rgba8888, completer.complete);
  return completer.future;
}

void _drawTypesetBlock(
  ui.Canvas canvas,
  BlockTypeset typeset,
  ui.Size pageSize, {
  ui.Locale? locale,
  String? fontFamily,
}) {
  if (typeset.backingRects.isNotEmpty) {
    var pad = math.max(3.0, typeset.fontSize * 0.18);
    // Opaque rounded backing per original line/column so every original
    // glyph is cleanly hidden even when translation occupies fewer lines.
    var paint = ui.Paint()
      ..color = ui.Color(0xFF000000 | typeset.backgroundColor);
    for (var r in typeset.backingRects) {
      if (r.isEmpty) continue;
      var strip = ui.Rect.fromLTRB(
        (r.left - pad).clamp(0.0, pageSize.width),
        (r.top - pad).clamp(0.0, pageSize.height),
        (r.right + pad).clamp(0.0, pageSize.width),
        (r.bottom + pad).clamp(0.0, pageSize.height),
      );
      var radius = math.min(12.0, strip.shortestSide * 0.22);
      canvas.drawRRect(
        ui.RRect.fromRectAndRadius(strip, ui.Radius.circular(radius)),
        paint,
      );
    }
  }

  for (var glyph in typeset.glyphs) {
    _drawGlyph(
      canvas,
      glyph,
      typeset,
      locale: locale,
      fontFamily: fontFamily,
    );
  }
}

void _drawGlyph(
  ui.Canvas canvas,
  PlacedGlyph glyph,
  BlockTypeset typeset, {
  ui.Locale? locale,
  String? fontFamily,
}) {
  var fillColor = ui.Color(0xFF000000 | typeset.textColor);
  var strokeColor = ui.Color(0xFF000000 | typeset.strokeColor);

  if (glyph.kind == GlyphKind.verticalEllipsis) {
    var r = math.max(1.1, glyph.fontSize * 0.078);
    const positions = [0.22, 0.50, 0.78];
    if (typeset.needsStroke && typeset.strokeWidth > 0) {
      var strokePaint = ui.Paint()..color = strokeColor;
      var sr = r + typeset.strokeWidth * 0.5;
      for (var f in positions) {
        canvas.drawCircle(
          ui.Offset(glyph.centerX, glyph.y + glyph.height * f),
          sr,
          strokePaint,
        );
      }
    }
    var fillPaint = ui.Paint()..color = fillColor;
    for (var f in positions) {
      canvas.drawCircle(
        ui.Offset(glyph.centerX, glyph.y + glyph.height * f),
        r,
        fillPaint,
      );
    }
    return;
  }

  TextPainter buildPainter({required bool stroke}) {
    var style = TextStyle(
      fontSize: glyph.fontSize,
      height: 1.0,
      fontWeight: FontWeight.w500,
      fontFamily: fontFamily,
      locale: locale,
      color: stroke ? null : fillColor,
      foreground: stroke
          ? (ui.Paint()
            ..style = ui.PaintingStyle.stroke
            ..strokeWidth = typeset.strokeWidth
            ..strokeJoin = ui.StrokeJoin.round
            ..strokeCap = ui.StrokeCap.round
            ..color = strokeColor)
          : null,
    );
    return TextPainter(
      text: TextSpan(text: glyph.text, style: style),
      textDirection: TextDirection.ltr,
    )..layout();
  }

  var fillPainter = buildPainter(stroke: false);
  var strokePainter = (typeset.needsStroke && typeset.strokeWidth > 0)
      ? buildPainter(stroke: true)
      : null;

  try {
    var dx = 0.0;
    var dy = 0.0;
    var isHant = locale?.scriptCode == 'Hant';
    if (glyph.kind == GlyphKind.cornerPunct && !isHant) {
      // Shift bottom-left horizontal punctuation (`，。、`) into the upper-right
      // quadrant of the cell (Simplified Chinese / Japanese convention).
      // Traditional Chinese (`zh-TW`) fonts centre these glyphs already.
      dx = glyph.fontSize * 0.54;
      dy = -glyph.fontSize * 0.52;
    } else if (glyph.kind == GlyphKind.centerPunct && !isHant) {
      // Centre left-aligned horizontal colon/semicolon (`：；`) in the column.
      dx = glyph.fontSize * 0.22;
      dy = -glyph.fontSize * 0.05;
    }

    if (glyph.rotation != 0.0 || glyph.scaleX != 1.0) {
      canvas.save();
      canvas.translate(glyph.centerX + dx, glyph.centerY + dy);
      if (glyph.rotation != 0.0) canvas.rotate(glyph.rotation);
      if (glyph.scaleX != 1.0) canvas.scale(glyph.scaleX, 1.0);
      var offset = ui.Offset(-fillPainter.width / 2, -fillPainter.height / 2);
      strokePainter?.paint(canvas, offset);
      fillPainter.paint(canvas, offset);
      canvas.restore();
    } else {
      var offset = ui.Offset(
        glyph.centerX - fillPainter.width / 2 + dx,
        glyph.centerY - fillPainter.height / 2 + dy,
      );
      strokePainter?.paint(canvas, offset);
      fillPainter.paint(canvas, offset);
    }
  } finally {
    strokePainter?.dispose();
    fillPainter.dispose();
  }
}
