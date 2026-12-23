// Lettering engine for page translation (horizontal and vertical).
// Rules informed by Koharu's lettering and room layout
// (https://github.com/koharu-rs/koharu, Apache-2.0 / MIT): shared line axis,
// page-wide median font size with shout preservation, margin-tightening and
// overflow cascade, balanced line breaking, and CJK vertical punctuation.

import 'dart:math' as math;
import 'dart:typed_data';

import 'bubble_shape.dart';
import 'ocr_types.dart';

/// Measures the horizontal advance width of [text] at [fontSize] pixels.
typedef TextWidthMeasurer = double Function(String text, double fontSize);

/// Caches width measurements per quantized font size so binary searches do not
/// rebuild `TextPainter`s repeatedly.
class CachedTextMeasurer {
  CachedTextMeasurer(this._measure);

  final TextWidthMeasurer _measure;
  final _cache = <int, Map<String, double>>{};

  double call(String text, double fontSize) {
    if (text.isEmpty) return 0.0;
    var bucket = (fontSize * 4.0).round();
    var map = _cache[bucket] ??= <String, double>{};
    return map[text] ??= _measure(text, bucket / 4.0);
  }
}

/// Pure-Dart axis-aligned rectangle in floating-point page coordinates.
class LayoutRect {
  const LayoutRect(this.left, this.top, this.right, this.bottom);

  factory LayoutRect.fromPixelRect(PixelRect r) => LayoutRect(
        r.left.toDouble(),
        r.top.toDouble(),
        r.right.toDouble(),
        r.bottom.toDouble(),
      );

  final double left;
  final double top;
  final double right;
  final double bottom;

  double get width => math.max(0.0, right - left);
  double get height => math.max(0.0, bottom - top);
  bool get isEmpty => right <= left || bottom <= top;

  bool overlaps(LayoutRect other) =>
      left < other.right &&
      right > other.left &&
      top < other.bottom &&
      bottom > other.top;

  double overlapArea(LayoutRect other) {
    var l = math.max(left, other.left);
    var t = math.max(top, other.top);
    var r = math.min(right, other.right);
    var b = math.min(bottom, other.bottom);
    return (r > l && b > t) ? (r - l) * (b - t) : 0.0;
  }

  LayoutRect inflate(double dx, [double? dy]) {
    var vy = dy ?? dx;
    return LayoutRect(left - dx, top - vy, right + dx, bottom + vy);
  }

  LayoutRect shift(double dx, double dy) =>
      LayoutRect(left + dx, top + dy, right + dx, bottom + dy);
}

/// How [page_renderer.dart] draws a [PlacedGlyph].
enum GlyphKind {
  text,
  verticalEllipsis,
  cornerPunct,
  centerPunct,
}

/// One positioned piece of text ready to be painted onto a canvas.
class PlacedGlyph {
  const PlacedGlyph({
    required this.text,
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    required this.fontSize,
    this.rotation = 0.0,
    this.scaleX = 1.0,
    this.kind = GlyphKind.text,
  });

  final String text;
  final double x;
  final double y;
  final double width;
  final double height;
  final double fontSize;
  final double rotation;
  final double scaleX;
  final GlyphKind kind;

  double get right => x + width;
  double get bottom => y + height;
  double get centerX => x + width / 2.0;
  double get centerY => y + height / 2.0;
}

/// Input for laying out one block on a page.
class LetteringBlock {
  const LetteringBlock({
    required this.region,
    required this.shape,
    required this.translation,
    required this.erased,
    required this.inkRatio,
    this.useLineBacking = false,
    this.forceStroke = false,
    this.clearLeftPx,
    this.clearRightPx,
  });

  final BlockRegion region;
  final BubbleShape shape;
  final String translation;
  final bool erased;
  final double inkRatio;
  final bool useLineBacking;
  final bool forceStroke;

  /// Clean background clearance (in pixels) scanned to the left/right of a
  /// free-text block so widening never runs onto artwork. Null means unmeasured.
  final double? clearLeftPx;
  final double? clearRightPx;
}

/// Complete layout for one block.
class BlockTypeset {
  const BlockTypeset({
    required this.glyphs,
    required this.bounds,
    required this.fontSize,
    required this.vertical,
    required this.needsStroke,
    required this.strokeWidth,
    required this.backingRects,
    required this.overflowed,
    required this.textColor,
    required this.backgroundColor,
    required this.strokeColor,
  });

  final List<PlacedGlyph> glyphs;
  final LayoutRect bounds;
  final double fontSize;
  final bool vertical;
  final bool needsStroke;
  final double strokeWidth;

  /// Per-line opaque rounded backing strips covering every original line
  /// when free-text erasing fell back to line backing.
  final List<LayoutRect> backingRects;
  final bool overflowed;
  final int textColor;
  final int backgroundColor;
  final int strokeColor;
}

/// Page-level layout result.
class PageTypeset {
  const PageTypeset({required this.blocks, required this.pageFontSize});

  final List<BlockTypeset> blocks;
  final double pageFontSize;
}

// ---- Script & punctuation helpers -------------------------------------------

/// Whether [text] may be set vertically when the original block is vertical:
/// primarily Han/Kana, or pure punctuation/ellipsis with no Latin/Hangul.
bool isVerticalCjkEligible(String text) {
  var cjk = 0, other = 0, nonSpace = 0;
  for (var rune in text.runes) {
    if (rune <= 0x20) continue;
    nonSpace++;
    if (_isHanOrKana(rune)) {
      cjk++;
    } else if (_isLatinLetter(rune) || _isHangul(rune)) {
      other++;
    }
  }
  return cjk > 0 ? cjk >= other : (nonSpace > 0 && other == 0);
}

bool _isHanOrKana(int r) =>
    (r >= 0x4E00 && r <= 0x9FFF) ||
    (r >= 0x3400 && r <= 0x4DBF) ||
    (r >= 0xF900 && r <= 0xFAFF) ||
    (r >= 0x3040 && r <= 0x30FF) ||
    (r >= 0x31F0 && r <= 0x31FF);

bool _isHangul(int r) =>
    (r >= 0xAC00 && r <= 0xD7AF) || (r >= 0x3130 && r <= 0x318F);

bool _isLatinLetter(int r) =>
    (r >= 0x41 && r <= 0x5A) ||
    (r >= 0x61 && r <= 0x7A) ||
    (r >= 0xC0 && r <= 0x024F && r != 0xD7 && r != 0xF7);

bool _isAsciiDigit(int r) => r >= 0x30 && r <= 0x39;

/// Normalizes half-width `!?,.:;` and `...` in CJK translations before layout.
String normalizeCjkPunctuation(String text) {
  if (!isVerticalCjkEligible(text)) return text;
  var runes = text.replaceAll(RegExp(r'\.{3,}'), '……').runes.toList();
  var out = StringBuffer();
  for (var i = 0; i < runes.length; i++) {
    var r = runes[i];
    var prev = i > 0 ? runes[i - 1] : 0;
    var next = i + 1 < runes.length ? runes[i + 1] : 0;
    var betweenDigits = _isAsciiDigit(prev) && _isAsciiDigit(next);
    var betweenLatin = _isLatinLetter(prev) && _isLatinLetter(next);
    switch (r) {
      case 0x21:
        out.write('！');
      case 0x3F:
        out.write('？');
      case 0x2C:
        out.write(betweenDigits ? ',' : '，');
      case 0x2E:
        out.write((betweenDigits || betweenLatin) ? '.' : '。');
      case 0x3A:
        out.write(betweenDigits ? ':' : '：');
      case 0x3B:
        out.write('；');
      default:
        out.writeCharCode(r);
    }
  }
  return out.toString();
}

const _noLineStartChars =
    '，。、；：！？…—）」』】》”’〉〕〗〙〛）］｝.,;:!?)]}·・ー～~'
    'っゃゅょぁぃぅぇぉッャュョァィゥェォ';
const _noLineEndChars = '（「『【《“‘〈〔〖〗〘〚（［｛([{';
const _strongBreakPunct = '。！？…—!?';
const _softBreakPunct = '，、；：,;」』”’）】》';

bool _isNoLineStart(String tok) =>
    tok.isNotEmpty && _noLineStartChars.contains(String.fromCharCode(tok.runes.first));

bool _isNoLineEnd(String tok) =>
    tok.isNotEmpty && _noLineEndChars.contains(String.fromCharCode(tok.runes.last));

enum _TokenKind {
  cjk,
  latinWord,
  digits,
  pairedBangQuestion,
  ellipsisPair,
  dashPair,
  space,
  newline,
  other,
}

class _Token {
  const _Token(this.text, this.kind);
  final String text;
  final _TokenKind kind;
  bool get isBreakableSpace => kind == _TokenKind.space;
  bool get isNewline => kind == _TokenKind.newline;
}

List<_Token> _tokenize(String text) {
  var chars = [for (var r in text.runes) String.fromCharCode(r)];
  var tokens = <_Token>[];
  var i = 0;

  while (i < chars.length) {
    var ch = chars[i];
    var r = ch.runes.first;
    if (ch == '\r') {
      i++;
      continue;
    }
    if (ch == '\n') {
      if (tokens.isNotEmpty && !tokens.last.isNewline) {
        tokens.add(const _Token('\n', _TokenKind.newline));
      }
      i++;
      continue;
    }
    if (ch == ' ' || ch == '\t') {
      while (i < chars.length && (chars[i] == ' ' || chars[i] == '\t')) {
        i++;
      }
      tokens.add(const _Token(' ', _TokenKind.space));
      continue;
    }
    if (ch == '…' && i + 1 < chars.length && chars[i + 1] == '…') {
      tokens.add(const _Token('……', _TokenKind.ellipsisPair));
      i += 2;
      continue;
    }
    if (ch == '—' && i + 1 < chars.length && chars[i + 1] == '—') {
      tokens.add(const _Token('——', _TokenKind.dashPair));
      i += 2;
      continue;
    }
    if ((ch == '！' || ch == '？' || ch == '!' || ch == '?') &&
        i + 1 < chars.length &&
        (chars[i + 1] == '！' ||
            chars[i + 1] == '？' ||
            chars[i + 1] == '!' ||
            chars[i + 1] == '?')) {
      tokens.add(_Token(ch + chars[i + 1], _TokenKind.pairedBangQuestion));
      i += 2;
      continue;
    }
    if (_isAsciiDigit(r)) {
      var buf = StringBuffer(ch);
      i++;
      while (i < chars.length) {
        var nr = chars[i].runes.first;
        if (_isAsciiDigit(nr)) {
          buf.write(chars[i++]);
        } else if ((chars[i] == '.' || chars[i] == ',' || chars[i] == ':') &&
            i + 1 < chars.length &&
            _isAsciiDigit(chars[i + 1].runes.first)) {
          buf.write(chars[i++]);
        } else {
          break;
        }
      }
      tokens.add(_Token(buf.toString(), _TokenKind.digits));
      continue;
    }
    if (_isLatinLetter(r)) {
      var buf = StringBuffer(ch);
      i++;
      while (i < chars.length) {
        var nr = chars[i].runes.first;
        if (_isLatinLetter(nr) || _isAsciiDigit(nr)) {
          buf.write(chars[i++]);
        } else if ((chars[i] == "'" || chars[i] == '’' || chars[i] == '-') &&
            i + 1 < chars.length &&
            _isLatinLetter(chars[i + 1].runes.first)) {
          buf.write(chars[i++]);
        } else {
          break;
        }
      }
      tokens.add(_Token(buf.toString(), _TokenKind.latinWord));
      continue;
    }
    tokens.add(_Token(ch, _isHanOrKana(r) ? _TokenKind.cjk : _TokenKind.other));
    i++;
  }
  return tokens;
}

List<_Token> _splitOversizedTokens(
  List<_Token> tokens,
  double maxExtent,
  double fontSize,
  CachedTextMeasurer measure, {
  required bool vertical,
}) {
  if (maxExtent <= 0) return tokens;
  var out = <_Token>[];
  for (var tok in tokens) {
    if (tok.isNewline || tok.isBreakableSpace || tok.text.runes.length <= 1) {
      out.add(tok);
      continue;
    }
    var extent = vertical
        ? _verticalTokenHeight(tok, fontSize, measure)
        : measure(tok.text, fontSize);
    if (extent <= maxExtent ||
        tok.kind == _TokenKind.ellipsisPair ||
        tok.kind == _TokenKind.dashPair ||
        tok.kind == _TokenKind.pairedBangQuestion) {
      out.add(tok);
      continue;
    }
    var cur = StringBuffer();
    for (var r in tok.text.runes) {
      var ch = String.fromCharCode(r);
      if (cur.isNotEmpty && measure(cur.toString() + ch, fontSize) > maxExtent) {
        out.add(_Token(cur.toString(), tok.kind));
        cur = StringBuffer(ch);
      } else {
        cur.write(ch);
      }
    }
    if (cur.isNotEmpty) out.add(_Token(cur.toString(), tok.kind));
  }
  return out;
}

// ---- Colour refinement & contrast helpers -----------------------------------

double _linearize(int ch) {
  var c = ch / 255.0;
  return c <= 0.03928 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4).toDouble();
}

double _relativeLuminance(int rgb) =>
    0.2126 * _linearize((rgb >> 16) & 0xFF) +
    0.7152 * _linearize((rgb >> 8) & 0xFF) +
    0.0722 * _linearize(rgb & 0xFF);

/// WCAG contrast ratio between two 0xRRGGBB colours (1.0 .. 21.0).
double contrastRatio(int a, int b) {
  var la = _relativeLuminance(a);
  var lb = _relativeLuminance(b);
  return (math.max(la, lb) + 0.05) / (math.min(la, lb) + 0.05);
}

int _packRgb(int r, int g, int b) =>
    (r.clamp(0, 255) << 16) | (g.clamp(0, 255) << 8) | b.clamp(0, 255);

/// Refines OCR-sampled [preferred] foreground colour so anti-aliased dark/light
/// strokes render crisply (near `#111111` or `#FAFAFA`) instead of muddy grey,
/// while preserving hue for chromatic text darkened/lightened for readability.
int readableTextColor(int preferred, int background) {
  var r = (preferred >> 16) & 0xFF;
  var g = (preferred >> 8) & 0xFF;
  var b = preferred & 0xFF;
  var maxC = math.max(r, math.max(g, b));
  var minC = math.min(r, math.min(g, b));
  var chroma = maxC - minC;
  var lum = rgbLum(r, g, b);
  var bgLum = colorLum(background);

  int bestNeutral() => contrastRatio(0x111111, background) >=
          contrastRatio(0xFAFAFA, background)
      ? 0x111111
      : 0xFAFAFA;

  // Near-neutral colours (greyscale ink softened by anti-aliasing): snap to
  // crisp near-black or near-white.
  if (chroma <= 28) {
    var darkCandidate = lum <= bgLum;
    var snapped = darkCandidate ? 0x111111 : 0xFAFAFA;
    if (contrastRatio(snapped, background) >= 4.5) return snapped;
    return bestNeutral();
  }

  // Chromatic text: preserve hue, darkening on light backgrounds or lightening
  // on dark backgrounds until contrast is crisp (>= 4.5).
  var wantDark = bgLum >= 128;
  var targetContrast = 4.5;
  if (contrastRatio(preferred, background) >= targetContrast &&
      (wantDark ? lum <= 135 : lum >= 145)) {
    return preferred;
  }

  // Binary search blend factor toward black (wantDark) or white (!wantDark).
  var lo = 0.0, hi = 1.0;
  int? bestColor;
  for (var i = 0; i < 10; i++) {
    var t = (lo + hi) / 2.0;
    var cand = wantDark
        ? _packRgb((r * (1.0 - t)).round(), (g * (1.0 - t)).round(),
            (b * (1.0 - t)).round())
        : _packRgb((r + (255 - r) * t).round(), (g + (255 - g) * t).round(),
            (b + (255 - b) * t).round());
    if (contrastRatio(cand, background) >= targetContrast) {
      bestColor = cand;
      hi = t;
    } else {
      lo = t;
    }
  }
  return bestColor ?? bestNeutral();
}

/// Stroke colour: prefers [background], falling back to black/white opposite
/// to [textColor] if contrast is too weak.
int readableStrokeColor(int textColor, int background) {
  if (contrastRatio(textColor, background) >= 2.8) return background;
  return contrastRatio(0xFFFFFF, textColor) >=
          contrastRatio(0x000000, textColor)
      ? 0xFFFFFF
      : 0x000000;
}

// ---- Main page layout entry point -------------------------------------------

const _lineHeightFactor = 1.2;
const _verticalColPitchFactor = 1.25;
const _defaultMarginRatio = 0.35;
const _tightMarginRatio = 0.15;
const _shoutRatio = 1.3;
const _overflowTriggerRatio = 0.8;

/// Lays out all [blocks] on a page of size `[pageWidth] x [pageHeight]`.
PageTypeset layoutPage(
  List<LetteringBlock> blocks, {
  required double pageWidth,
  required double pageHeight,
  required TextWidthMeasurer measureText,
  bool allowVertical = true,
  bool useVerticalQuoteForms = true,
}) {
  if (blocks.isEmpty) {
    return const PageTypeset(blocks: [], pageFontSize: 16.0);
  }

  var measure = CachedTextMeasurer(measureText);
  var minFontSize = math.max(9.0, pageWidth * 0.011);
  var allOriginalRects = [
    for (var b in blocks) LayoutRect.fromPixelRect(b.region.rect),
  ];

  // First pass: measure max-fit inside each block's own shape (no speculative
  // widening yet — free-text widening only triggers after pageFontSize is known).
  var prepared = <_WorkingBlock>[];
  for (var i = 0; i < blocks.length; i++) {
    var b = blocks[i];
    var text = normalizeCjkPunctuation(b.translation.trim());
    var tokens = _tokenize(text);
    var shape = b.shape;
    var vertical = allowVertical &&
        b.region.vertical &&
        isVerticalCjkEligible(text) &&
        shape.bounds.height > 0 &&
        shape.bounds.width <= shape.bounds.height * 1.6;
    var origSize = estimateOriginalFontSize(b.region);
    var fit = _findMaxFit(
      tokens: tokens,
      shape: shape,
      vertical: vertical,
      maxFontSize: origSize,
      marginRatio: _defaultMarginRatio,
      measure: measure,
      useVerticalQuoteForms: useVerticalQuoteForms,
    );
    prepared.add(_WorkingBlock(
      index: i,
      input: b,
      shape: shape,
      tokens: tokens,
      vertical: vertical,
      origFontSize: origSize,
      fit: fit,
    ));
  }

  var bubbleFits = [
    for (var w in prepared)
      if (w.input.shape.isBubble) w.fit,
  ];
  var fitPool = bubbleFits.isNotEmpty
      ? bubbleFits
      : [for (var w in prepared) w.fit];
  var pageFontSize = math.max(minFontSize, _median(fitPool));

  var results = List<BlockTypeset?>.filled(blocks.length, null);
  var occupied = <LayoutRect>[];
  var deferred = <_WorkingBlock>[];

  // Pass 1: fitting bubble blocks.
  for (var wb in prepared) {
    if (!wb.input.shape.isBubble) {
      deferred.add(wb);
      continue;
    }
    var isShout = wb.origFontSize >= pageFontSize * _shoutRatio;
    var desired = isShout
        ? math.min(wb.fit, wb.origFontSize)
        : math.min(wb.fit, pageFontSize);

    if (!isShout && wb.fit < pageFontSize) {
      var tightFit = _findMaxFit(
        tokens: wb.tokens,
        shape: wb.shape,
        vertical: wb.vertical,
        maxFontSize: pageFontSize,
        marginRatio: _tightMarginRatio,
        measure: measure,
        useVerticalQuoteForms: useVerticalQuoteForms,
      );
      if (tightFit >= pageFontSize * _overflowTriggerRatio) {
        var size = math.min(tightFit, pageFontSize);
        var placed = _layoutInShape(
          tokens: wb.tokens,
          shape: wb.shape,
          vertical: wb.vertical,
          fontSize: size,
          marginRatio: _tightMarginRatio,
          measure: measure,
          useVerticalQuoteForms: useVerticalQuoteForms,
          strictKinsoku: true,
        );
        if (placed != null) {
          var ts = _buildTypeset(wb, placed, size, overflowed: false);
          results[wb.index] = ts;
          occupied.add(ts.bounds);
          continue;
        }
      }
      deferred.add(wb);
      continue;
    }

    var placed = _layoutInShape(
      tokens: wb.tokens,
      shape: wb.shape,
      vertical: wb.vertical,
      fontSize: desired,
      marginRatio: _defaultMarginRatio,
      measure: measure,
      useVerticalQuoteForms: useVerticalQuoteForms,
      strictKinsoku: true,
    );
    if (placed != null) {
      var ts = _buildTypeset(wb, placed, desired, overflowed: false);
      results[wb.index] = ts;
      occupied.add(ts.bounds);
    } else {
      deferred.add(wb);
    }
  }

  // Pass 2: overflowing bubbles and free-text blocks.
  for (var wb in deferred) {
    var obstacles = <LayoutRect>[
      for (var j = 0; j < allOriginalRects.length; j++)
        if (j != wb.index) allOriginalRects[j],
      ...occupied,
    ];

    if (wb.input.shape.isBubble) {
      var ts = _layoutOverflowingBlock(
        wb: wb,
        startSize: math.max(minFontSize, pageFontSize * _overflowTriggerRatio),
        minFontSize: minFontSize,
        pageWidth: pageWidth,
        pageHeight: pageHeight,
        obstacles: obstacles,
        measure: measure,
        useVerticalQuoteForms: useVerticalQuoteForms,
      );
      results[wb.index] = ts;
      occupied.add(ts.bounds);
      continue;
    }

    // Free-text block: only widen a narrow vertical box set horizontally when
    // the original rect fits smaller than 0.8 * pageFontSize, widening only as
    // much as needed and never entering artwork ink or neighbour rects.
    var layoutShape = wb.shape;
    var fit = wb.fit;
    var rect = wb.input.region.rect;
    if (!wb.vertical &&
        rect.height > rect.width * 1.2 &&
        fit < pageFontSize * _overflowTriggerRatio) {
      var (widened, widenedFit) = _widenFreeTextIfNeeded(
        wb: wb,
        targetSize: math.min(wb.origFontSize, pageFontSize),
        minAccept: pageFontSize * _overflowTriggerRatio,
        pageWidth: pageWidth,
        obstacles: obstacles,
        measure: measure,
        useVerticalQuoteForms: useVerticalQuoteForms,
      );
      if (widened != null && widenedFit > fit) {
        layoutShape = widened;
        fit = widenedFit;
      }
    }

    var isShout = wb.origFontSize >= pageFontSize * _shoutRatio;
    var desired = isShout
        ? math.min(fit, wb.origFontSize)
        : math.min(fit, pageFontSize);
    if (desired >= minFontSize) {
      var placed = _layoutInShape(
        tokens: wb.tokens,
        shape: layoutShape,
        vertical: wb.vertical,
        fontSize: desired,
        marginRatio: 0.08,
        measure: measure,
        useVerticalQuoteForms: useVerticalQuoteForms,
        strictKinsoku: true,
      );
      if (placed != null && !_collidesAny(placed.bounds, obstacles)) {
        var ts = _buildTypeset(wb, placed, desired, overflowed: false);
        results[wb.index] = ts;
        occupied.add(ts.bounds);
        continue;
      }
    }

    var ts = _layoutOverflowingBlock(
      wb: wb,
      shapeOverride: layoutShape,
      startSize: math.max(minFontSize, math.min(pageFontSize, wb.origFontSize)),
      minFontSize: minFontSize,
      pageWidth: pageWidth,
      pageHeight: pageHeight,
      obstacles: obstacles,
      measure: measure,
      useVerticalQuoteForms: useVerticalQuoteForms,
    );
    results[wb.index] = ts;
    occupied.add(ts.bounds);
  }

  return PageTypeset(
    blocks: [for (var r in results) r!],
    pageFontSize: pageFontSize,
  );
}

class _WorkingBlock {
  _WorkingBlock({
    required this.index,
    required this.input,
    required this.shape,
    required this.tokens,
    required this.vertical,
    required this.origFontSize,
    required this.fit,
  });

  final int index;
  final LetteringBlock input;
  final BubbleShape shape;
  final List<_Token> tokens;
  final bool vertical;
  final double origFontSize;
  final double fit;
}

BlockTypeset _buildTypeset(
  _WorkingBlock wb,
  _PlacedResult placed,
  double fontSize, {
  required bool overflowed,
}) {
  var bg = wb.input.shape.backgroundColor;
  var textColor = readableTextColor(wb.input.region.foreground, bg);
  var strokeColor = readableStrokeColor(textColor, bg);

  var useLineBacking = wb.input.useLineBacking;
  var backingRects = <LayoutRect>[];
  if (useLineBacking) {
    var lines = wb.input.region.lineRects;
    if (lines.isNotEmpty) {
      backingRects = [for (var l in lines) LayoutRect.fromPixelRect(l)];
    } else {
      backingRects = [LayoutRect.fromPixelRect(wb.input.region.rect)];
    }
  }

  var isFreeText = !wb.input.shape.isBubble;
  var forceStroke = wb.input.forceStroke;
  var needsStroke =
      overflowed || forceStroke || (isFreeText && !useLineBacking);
  var strokeWidth = 0.0;
  if (forceStroke) {
    strokeWidth = fontSize * 0.22;
  } else if (overflowed) {
    strokeWidth = fontSize * 0.16;
  } else if (isFreeText && !useLineBacking) {
    strokeWidth = fontSize * 0.14;
  }

  return BlockTypeset(
    glyphs: placed.glyphs,
    bounds: placed.bounds,
    fontSize: fontSize,
    vertical: wb.vertical,
    needsStroke: needsStroke,
    strokeWidth: strokeWidth,
    backingRects: backingRects,
    overflowed: overflowed,
    textColor: textColor,
    backgroundColor: bg,
    strokeColor: strokeColor,
  );
}

double _median(List<double> values) {
  if (values.isEmpty) return 16.0;
  var sorted = List<double>.from(values)..sort();
  var mid = sorted.length ~/ 2;
  return sorted.length.isOdd
      ? sorted[mid]
      : (sorted[mid - 1] + sorted[mid]) / 2.0;
}

/// Gradually widens a narrow vertical free-text box horizontally, stopping at
/// the smallest width that reaches [targetSize] (or [minAccept]), respecting
/// scanned artwork clearance and neighbour obstacles.
(BubbleShape?, double) _widenFreeTextIfNeeded({
  required _WorkingBlock wb,
  required double targetSize,
  required double minAccept,
  required double pageWidth,
  required List<LayoutRect> obstacles,
  required CachedTextMeasurer measure,
  required bool useVerticalQuoteForms,
}) {
  var rect = wb.input.region.rect;
  var maxTotalW = math.min(rect.width * 2.5, rect.height.toDouble());
  var maxExtraTotal = math.max(0.0, maxTotalW - rect.width);
  if (maxExtraTotal < 6.0) return (null, wb.fit);

  // Determine how far left and right are free of page borders, obstacles, and
  // artwork ink.
  var availL = math.min(maxExtraTotal, rect.left - 2.0);
  var availR = math.min(maxExtraTotal, pageWidth - 2.0 - rect.right);
  if (wb.input.clearLeftPx != null) {
    availL = math.min(availL, wb.input.clearLeftPx!);
  }
  if (wb.input.clearRightPx != null) {
    availR = math.min(availR, wb.input.clearRightPx!);
  }
  for (var o in obstacles) {
    if (o.bottom <= rect.top || o.top >= rect.bottom) continue;
    if (o.right <= rect.left) {
      availL = math.min(availL, math.max(0.0, rect.left - o.right - 2.0));
    }
    if (o.left >= rect.right) {
      availR = math.min(availR, math.max(0.0, o.left - rect.right - 2.0));
    }
  }
  if (availL + availR < 6.0) return (null, wb.fit);

  BubbleShape? bestShape;
  var bestFit = wb.fit;
  var goal = math.max(minAccept, targetSize);
  const steps = 6;
  var capExtra = math.min(maxExtraTotal, availL + availR);

  for (var s = 1; s <= steps; s++) {
    var extra = capExtra * (s / steps);
    // Distribute symmetrically up to each side's available room, spilling the
    // remainder to whichever side still has space.
    var half = extra / 2.0;
    var addL = math.min(availL, half);
    var addR = math.min(availR, extra - addL);
    if (addL + addR < extra) addL = math.min(availL, extra - addR);

    var r = PixelRect(
      (rect.left - addL).round(),
      rect.top,
      (rect.right + addR).round(),
      rect.bottom,
    );
    if (r.width <= rect.width) continue;
    var cand = BubbleShape(
      window: r,
      bounds: r,
      centroidX: r.centerX,
      centroidY: r.centerY,
      backgroundColor: wb.shape.backgroundColor,
      hasDetectedShape: false,
      hasBubbleFallback: false,
    );
    var candFit = _findMaxFit(
      tokens: wb.tokens,
      shape: cand,
      vertical: false,
      maxFontSize: wb.origFontSize,
      marginRatio: 0.08,
      measure: measure,
      useVerticalQuoteForms: useVerticalQuoteForms,
    );
    if (candFit > bestFit) {
      bestFit = candFit;
      bestShape = cand;
    }
    if (bestFit >= goal) break;
  }
  return (bestShape, bestFit);
}

// ---- Max-fit binary search --------------------------------------------------

double _findMaxFit({
  required List<_Token> tokens,
  required BubbleShape shape,
  required bool vertical,
  required double maxFontSize,
  required double marginRatio,
  required CachedTextMeasurer measure,
  required bool useVerticalQuoteForms,
}) {
  if (tokens.isEmpty) return maxFontSize;
  var hi = math.max(1.0, maxFontSize);
  bool fits(double s) =>
      _layoutInShape(
        tokens: tokens,
        shape: shape,
        vertical: vertical,
        fontSize: s,
        marginRatio: marginRatio,
        measure: measure,
        useVerticalQuoteForms: useVerticalQuoteForms,
        strictKinsoku: true,
      ) !=
      null;

  if (fits(hi)) return hi;
  var lo = 1.0, best = 1.0;
  for (var iter = 0; iter < 12 && hi - lo > 0.25; iter++) {
    var mid = (lo + hi) / 2.0;
    if (fits(mid)) {
      best = mid;
      lo = mid;
    } else {
      hi = mid;
    }
  }
  return best;
}

// ---- Overflow layout & collision avoidance ----------------------------------

bool _collidesAny(LayoutRect rect, List<LayoutRect> obstacles) {
  var padded = rect.inflate(1.0);
  for (var o in obstacles) {
    if (padded.overlaps(o)) return true;
  }
  return false;
}

double _totalOverlap(LayoutRect rect, List<LayoutRect> obstacles) {
  var sum = 0.0;
  for (var o in obstacles) {
    sum += rect.overlapArea(o);
  }
  return sum;
}

BlockTypeset _layoutOverflowingBlock({
  required _WorkingBlock wb,
  BubbleShape? shapeOverride,
  required double startSize,
  required double minFontSize,
  required double pageWidth,
  required double pageHeight,
  required List<LayoutRect> obstacles,
  required CachedTextMeasurer measure,
  required bool useVerticalQuoteForms,
}) {
  var shape = shapeOverride ?? wb.shape;
  var baseWidth = shape.bounds.width.toDouble();
  var midSpans =
      shape.spansHorizontal(shape.centroidY - 2.0, shape.centroidY + 2.0);
  if (midSpans.isNotEmpty) {
    var widest = midSpans.reduce((a, b) => (a.$2 - a.$1) >= (b.$2 - b.$1) ? a : b);
    if (widest.$2 - widest.$1 >= baseWidth * 0.5) baseWidth = widest.$2 - widest.$1;
  }
  baseWidth = math.max(baseWidth, minFontSize * 2.5);

  _PlacedResult? placeAt(double s, double boxW) => wb.vertical
      ? _layoutVerticalOverflow(
          wb.tokens,
          centerX: shape.centroidX,
          centerY: shape.centroidY,
          maxWidth: boxW,
          maxHeight: pageHeight - 4.0,
          fontSize: s,
          measure: measure,
          useVerticalQuoteForms: useVerticalQuoteForms,
        )
      : _layoutHorizontalOverflow(
          wb.tokens,
          centerX: shape.centroidX,
          centerY: shape.centroidY,
          maxWidth: boxW,
          fontSize: s,
          measure: measure,
        );

  _PlacedResult? tryOverflowAt(double s) {
    var factors = wb.vertical ? const [1.0, 1.25, 1.5] : const [1.0, 1.2, 1.45];
    for (var wf in factors) {
      var placed = placeAt(s, math.min(pageWidth - 4.0, baseWidth * wf));
      if (placed == null) continue;
      placed = _clampIntoPage(placed, pageWidth, pageHeight);
      if (placed.bounds.width <= pageWidth - 2.0 &&
          placed.bounds.height <= pageHeight - 2.0 &&
          !_collidesAny(placed.bounds, obstacles)) {
        return placed;
      }
    }
    return null;
  }

  var hi = math.max(minFontSize, startSize);
  if (tryOverflowAt(hi) case var atHi?) {
    return _buildTypeset(wb, atHi, hi, overflowed: true);
  }

  var lo = minFontSize;
  if (tryOverflowAt(lo) case var bestClean?) {
    var bestCleanSize = lo;
    for (var iter = 0; iter < 8 && hi - lo > 0.4; iter++) {
      var mid = (lo + hi) / 2.0;
      var cand = tryOverflowAt(mid);
      if (cand != null) {
        bestClean = cand;
        bestCleanSize = mid;
        lo = mid;
      } else {
        hi = mid;
      }
    }
    return _buildTypeset(wb, bestClean, bestCleanSize, overflowed: true);
  }

  var fallback = placeAt(minFontSize, math.min(pageWidth - 4.0, baseWidth)) ??
      _PlacedResult(
        glyphs: [
          PlacedGlyph(
            text: wb.input.translation.trim(),
            x: shape.bounds.left.toDouble(),
            y: shape.bounds.top.toDouble(),
            width: shape.bounds.width.toDouble(),
            height: minFontSize,
            fontSize: minFontSize,
          ),
        ],
        bounds: LayoutRect.fromPixelRect(shape.bounds),
        score: 0.0,
      );
  fallback = _clampIntoPage(fallback, pageWidth, pageHeight);

  var bestResult = fallback;
  var bestOverlap = _totalOverlap(fallback.bounds, obstacles);
  if (bestOverlap > 0) {
    var step = minFontSize;
    for (var dy in [-step, step, -2 * step, 2 * step, 0.0]) {
      for (var dx in [0.0, -step, step]) {
        if (dx == 0 && dy == 0) continue;
        var shifted =
            _clampIntoPage(_shiftPlaced(fallback, dx, dy), pageWidth, pageHeight);
        var ov = _totalOverlap(shifted.bounds, obstacles);
        if (ov < bestOverlap) {
          bestOverlap = ov;
          bestResult = shifted;
        }
      }
    }
  }
  return _buildTypeset(wb, bestResult, minFontSize, overflowed: true);
}

_PlacedResult _shiftPlaced(_PlacedResult p, double dx, double dy) {
  if (dx == 0 && dy == 0) return p;
  return _PlacedResult(
    glyphs: [
      for (var g in p.glyphs)
        PlacedGlyph(
          text: g.text,
          x: g.x + dx,
          y: g.y + dy,
          width: g.width,
          height: g.height,
          fontSize: g.fontSize,
          rotation: g.rotation,
          scaleX: g.scaleX,
          kind: g.kind,
        ),
    ],
    bounds: p.bounds.shift(dx, dy),
    score: p.score,
  );
}

_PlacedResult _clampIntoPage(
    _PlacedResult p, double pageWidth, double pageHeight) {
  const pad = 2.0;
  var dx = p.bounds.left < pad
      ? pad - p.bounds.left
      : (p.bounds.right > pageWidth - pad
          ? (pageWidth - pad) - p.bounds.right
          : 0.0);
  var dy = p.bounds.top < pad
      ? pad - p.bounds.top
      : (p.bounds.bottom > pageHeight - pad
          ? (pageHeight - pad) - p.bounds.bottom
          : 0.0);
  return _shiftPlaced(p, dx, dy);
}

// ---- Core shape layout (horizontal & vertical) ------------------------------

class _PlacedResult {
  const _PlacedResult({
    required this.glyphs,
    required this.bounds,
    required this.score,
  });

  final List<PlacedGlyph> glyphs;
  final LayoutRect bounds;
  final double score;
}

/// Evaluates how balanced the whitespace around [placed] is inside [shape]:
/// favours equal horizontal/vertical margin ratios and larger minimum clearance
/// over cramming into the fewest lines/columns.
double _paddingBalanceCost(
    BubbleShape shape, LayoutRect placed, double fontSize) {
  var midX = (placed.left + placed.right) / 2.0;
  var midY = (placed.top + placed.bottom) / 2.0;

  var availL = shape.bounds.left.toDouble();
  var availR = shape.bounds.right.toDouble();
  var hSpan = holdingSpan(
      shape.spansHorizontal(midY - 1.0, midY + 1.0), midX);
  if (hSpan != null) {
    availL = hSpan.$1;
    availR = hSpan.$2;
  }

  var availT = shape.bounds.top.toDouble();
  var availB = shape.bounds.bottom.toDouble();
  var vSpan = holdingSpan(
      shape.spansVertical(midX - 1.0, midX + 1.0), midY);
  if (vSpan != null) {
    availT = vSpan.$1;
    availB = vSpan.$2;
  }

  var spanW = math.max(1.0, availR - availL);
  var spanH = math.max(1.0, availB - availT);
  var padL = math.max(0.0, placed.left - availL);
  var padR = math.max(0.0, availR - placed.right);
  var padT = math.max(0.0, placed.top - availT);
  var padB = math.max(0.0, availB - placed.bottom);

  var fracX = (padL + padR) / spanW;
  var fracY = (padT + padB) / spanH;
  var minPad = math.min(math.min(padL, padR), math.min(padT, padB));
  var refPad = math.max(fontSize * 0.75, math.min(spanW, spanH) * 0.16);
  var edgeTight = math.max(0.0, 1.0 - minPad / math.max(1.0, refPad));

  return (fracX - fracY).abs() * 1.6 + edgeTight * 0.85;
}

LayoutRect _glyphBounds(List<PlacedGlyph> glyphs) {
  double minX = double.infinity, minY = double.infinity;
  double maxX = double.negativeInfinity, maxY = double.negativeInfinity;
  for (var g in glyphs) {
    if (g.x < minX) minX = g.x;
    if (g.y < minY) minY = g.y;
    if (g.right > maxX) maxX = g.right;
    if (g.bottom > maxY) maxY = g.bottom;
  }
  return LayoutRect(minX, minY, maxX, maxY);
}

_PlacedResult? _layoutInShape({
  required List<_Token> tokens,
  required BubbleShape shape,
  required bool vertical,
  required double fontSize,
  required double marginRatio,
  required CachedTextMeasurer measure,
  required bool useVerticalQuoteForms,
  required bool strictKinsoku,
}) =>
    vertical
        ? _layoutVerticalInShape(
            tokens: tokens,
            shape: shape,
            fontSize: fontSize,
            marginRatio: marginRatio,
            measure: measure,
            useVerticalQuoteForms: useVerticalQuoteForms,
            strictKinsoku: strictKinsoku,
          )
        : _layoutHorizontalInShape(
            tokens: tokens,
            shape: shape,
            fontSize: fontSize,
            marginRatio: marginRatio,
            measure: measure,
            strictKinsoku: strictKinsoku,
          );

_PlacedResult? _layoutHorizontalInShape({
  required List<_Token> tokens,
  required BubbleShape shape,
  required double fontSize,
  required double marginRatio,
  required CachedTextMeasurer measure,
  required bool strictKinsoku,
}) {
  var lineHeight = fontSize * _lineHeightFactor;
  var margin = shape.isBubble
      ? fontSize * marginRatio
      : math.min(2.0, fontSize * marginRatio);
  var bounds = shape.bounds;
  var availH = bounds.height - 2 * margin;
  if (availH < fontSize * 0.8) return null;

  var maxLines = ((availH + fontSize * (_lineHeightFactor - 1.0)) / lineHeight)
      .floor()
      .clamp(1, 16);
  var baseCenterY = shape.centroidY;
  var boundsCenterY = bounds.centerY;
  _PlacedResult? best;

  for (var lineCount = 1; lineCount <= maxLines; lineCount++) {
    var blockH = (lineCount - 1) * lineHeight + fontSize;
    var slack = math.max(0.0, availH - blockH);
    var candidatesY = <double>[
      baseCenterY - blockH / 2.0,
      if ((boundsCenterY - baseCenterY).abs() > 2.0)
        boundsCenterY - blockH / 2.0,
      if (slack > 4.0) baseCenterY - blockH / 2.0 - slack * 0.15,
      if (slack > 4.0) baseCenterY - blockH / 2.0 + slack * 0.15,
    ];

    for (var startY in candidatesY) {
      var bandSpans = <List<Span>>[];
      var valid = true;
      for (var i = 0; i < lineCount; i++) {
        var y0 = startY + i * lineHeight;
        var spans = shape.paddedSpansHorizontal(y0, y0 + fontSize, margin);
        if (spans.isEmpty) {
          valid = false;
          break;
        }
        bandSpans.add(spans);
      }
      if (!valid) continue;

      var axisX = sharedAxisForBands(bandSpans);
      if (axisX == null) continue;
      var widths = <double>[];
      for (var spans in bandSpans) {
        var r = symmetricReach(spans, axisX);
        if (r == null || r.$2 - r.$1 < fontSize * 0.5) {
          valid = false;
          break;
        }
        widths.add(r.$2 - r.$1);
      }
      if (!valid) continue;

      var splitToks = _splitOversizedTokens(
          tokens, widths.reduce(math.max), fontSize, measure,
          vertical: false);
      var broken = _breakTokensBalanced(
        splitToks,
        capacities: widths,
        fontSize: fontSize,
        measure: measure,
        vertical: false,
        strictKinsoku: strictKinsoku,
        exactLineCount: true,
      );
      if (broken == null || broken.lines.isEmpty) continue;

      var glyphs = [
        for (var i = 0; i < broken.lines.length; i++)
          PlacedGlyph(
            text: broken.lines[i].text,
            x: axisX - broken.lines[i].extent / 2.0,
            y: startY + i * lineHeight,
            width: broken.lines[i].extent,
            height: fontSize,
            fontSize: fontSize,
          ),
      ];
      var rect = _glyphBounds(glyphs);
      var centerPenalty =
          ((rect.top + rect.bottom) / 2.0 - baseCenterY).abs() /
              math.max(1.0, availH);
      var score = broken.cost / lineCount +
          _paddingBalanceCost(shape, rect, fontSize) +
          centerPenalty * 0.4 +
          lineCount * 0.002;
      if (best == null || score < best.score) {
        best = _PlacedResult(glyphs: glyphs, bounds: rect, score: score);
      }
    }
  }
  return best;
}

_PlacedResult? _layoutVerticalInShape({
  required List<_Token> tokens,
  required BubbleShape shape,
  required double fontSize,
  required double marginRatio,
  required CachedTextMeasurer measure,
  required bool useVerticalQuoteForms,
  required bool strictKinsoku,
}) {
  var colPitch = fontSize * _verticalColPitchFactor;
  var margin = shape.isBubble
      ? fontSize * marginRatio
      : math.min(2.0, fontSize * marginRatio);
  var bounds = shape.bounds;
  var availW = bounds.width - 2 * margin;
  if (availW < fontSize * 0.8) return null;

  var maxCols =
      ((availW + fontSize * (_verticalColPitchFactor - 1.0)) / colPitch)
          .floor()
          .clamp(1, 16);
  if (tokens.length <= 2) maxCols = 1;

  var baseCenterX = shape.centroidX;
  var boundsCenterX = bounds.centerX;
  _PlacedResult? best;

  for (var colCount = 1; colCount <= maxCols; colCount++) {
    var totalW = (colCount - 1) * colPitch + fontSize;
    var slack = math.max(0.0, availW - totalW);
    var candidatesX = <double>[
      baseCenterX,
      if ((boundsCenterX - baseCenterX).abs() > 2.0) boundsCenterX,
      if (slack > 4.0) baseCenterX - slack * 0.15,
      if (slack > 4.0) baseCenterX + slack * 0.15,
    ];

    for (var cx in candidatesX) {
      var colSpans = <List<Span>>[];
      var colLefts = <double>[];
      var valid = true;
      for (var c = 0; c < colCount; c++) {
        var x1 = cx + totalW / 2.0 - c * colPitch;
        var x0 = x1 - fontSize;
        var spans = shape.paddedSpansVertical(x0, x1, margin);
        if (spans.isEmpty) {
          valid = false;
          break;
        }
        colSpans.add(spans);
        colLefts.add(x0);
      }
      if (!valid) continue;

      var axisY = sharedAxisForBands(colSpans);
      if (axisY == null) continue;
      var spanTops = <double>[];
      var spanBots = <double>[];
      var heights = <double>[];
      for (var spans in colSpans) {
        var s = holdingSpan(spans, axisY);
        if (s == null || s.$2 - s.$1 < fontSize * 0.8) {
          valid = false;
          break;
        }
        spanTops.add(s.$1);
        spanBots.add(s.$2);
        heights.add(s.$2 - s.$1);
      }
      if (!valid) continue;

      var splitToks = _splitOversizedTokens(
          tokens, heights.reduce(math.max), fontSize, measure,
          vertical: true);
      var broken = _breakTokensBalanced(
        splitToks,
        capacities: heights,
        fontSize: fontSize,
        measure: measure,
        vertical: true,
        strictKinsoku: strictKinsoku,
        exactLineCount: true,
      );
      if (broken == null || broken.lines.isEmpty) continue;

      var maxUsedH = 0.0;
      var minSpanTop = spanTops.first;
      var maxCommonTop = double.infinity;
      for (var c = 0; c < colCount; c++) {
        var uh = broken.lines[c].extent;
        if (uh > maxUsedH) maxUsedH = uh;
        if (spanTops[c] < minSpanTop) minSpanTop = spanTops[c];
        maxCommonTop = math.min(maxCommonTop, spanBots[c] - uh);
      }
      var commonTop = (axisY - maxUsedH / 2.0)
          .clamp(minSpanTop, math.max(minSpanTop, maxCommonTop));

      var glyphs = <PlacedGlyph>[];
      for (var c = 0; c < colCount; c++) {
        var col = broken.lines[c];
        var colTop = commonTop
            .clamp(spanTops[c], math.max(spanTops[c], spanBots[c] - col.extent))
            .toDouble();
        glyphs.addAll(_emitVerticalColumn(
          col.tokens,
          x0: colLefts[c],
          y0: colTop,
          fontSize: fontSize,
          measure: measure,
          useVerticalQuoteForms: useVerticalQuoteForms,
        ));
      }
      if (glyphs.isEmpty) continue;

      var rect = _glyphBounds(glyphs);
      var centerPenalty =
          ((rect.left + rect.right) / 2.0 - baseCenterX).abs() /
              math.max(1.0, availW);
      var score = broken.cost / colCount +
          _paddingBalanceCost(shape, rect, fontSize) +
          centerPenalty * 0.4 +
          colCount * 0.002;
      if (best == null || score < best.score) {
        best = _PlacedResult(glyphs: glyphs, bounds: rect, score: score);
      }
    }
  }
  return best;
}

_PlacedResult? _layoutHorizontalOverflow(
  List<_Token> tokens, {
  required double centerX,
  required double centerY,
  required double maxWidth,
  required double fontSize,
  required CachedTextMeasurer measure,
}) {
  var splitToks = _splitOversizedTokens(tokens, maxWidth, fontSize, measure,
      vertical: false);
  var lineHeight = fontSize * _lineHeightFactor;
  var greedy = _greedyLineCount(splitToks, maxWidth, fontSize, measure,
      vertical: false);
  _BreakResult? broken;
  for (var k = greedy; k <= math.min(24, greedy + 1); k++) {
    broken = _breakTokensBalanced(
      splitToks,
      capacities: List<double>.filled(k, maxWidth),
      fontSize: fontSize,
      measure: measure,
      vertical: false,
      strictKinsoku: true,
    );
    if (broken != null) break;
  }
  broken ??= _breakTokensBalanced(
    splitToks,
    capacities: List<double>.filled(math.max(1, greedy + 2), maxWidth),
    fontSize: fontSize,
    measure: measure,
    vertical: false,
    strictKinsoku: false,
  );
  if (broken == null || broken.lines.isEmpty) return null;

  var blockH = (broken.lines.length - 1) * lineHeight + fontSize;
  var startY = centerY - blockH / 2.0;
  var glyphs = [
    for (var i = 0; i < broken.lines.length; i++)
      PlacedGlyph(
        text: broken.lines[i].text,
        x: centerX - broken.lines[i].extent / 2.0,
        y: startY + i * lineHeight,
        width: broken.lines[i].extent,
        height: fontSize,
        fontSize: fontSize,
      ),
  ];
  return _PlacedResult(
      glyphs: glyphs, bounds: _glyphBounds(glyphs), score: broken.cost);
}

_PlacedResult? _layoutVerticalOverflow(
  List<_Token> tokens, {
  required double centerX,
  required double centerY,
  required double maxWidth,
  required double maxHeight,
  required double fontSize,
  required CachedTextMeasurer measure,
  required bool useVerticalQuoteForms,
}) {
  var colPitch = fontSize * _verticalColPitchFactor;
  var maxCols = math.max(
      1, ((maxWidth + fontSize * 0.25) / colPitch).floor().clamp(1, 20));
  var splitToks = _splitOversizedTokens(tokens, maxHeight, fontSize, measure,
      vertical: true);
  var totalLen = 0.0;
  for (var t in splitToks) {
    if (!t.isBreakableSpace && !t.isNewline) {
      totalLen += _verticalTokenHeight(t, fontSize, measure);
    }
  }
  var colH =
      math.min(maxHeight, math.max(fontSize * 3.0, totalLen / maxCols * 1.15));
  var k = math.min(
      maxCols,
      math.max(
          1, _greedyLineCount(splitToks, colH, fontSize, measure, vertical: true)));
  var broken = _breakTokensBalanced(
        splitToks,
        capacities: List<double>.filled(k, maxHeight),
        fontSize: fontSize,
        measure: measure,
        vertical: true,
        strictKinsoku: true,
      ) ??
      _breakTokensBalanced(
        splitToks,
        capacities: List<double>.filled(math.max(k, maxCols), maxHeight),
        fontSize: fontSize,
        measure: measure,
        vertical: true,
        strictKinsoku: false,
      );
  if (broken == null || broken.lines.isEmpty) return null;

  var colCount = broken.lines.length;
  var totalW = (colCount - 1) * colPitch + fontSize;
  var commonTop =
      centerY - broken.lines.map((l) => l.extent).reduce(math.max) / 2.0;
  var glyphs = <PlacedGlyph>[];
  for (var c = 0; c < colCount; c++) {
    var x0 = centerX + totalW / 2.0 - c * colPitch - fontSize;
    glyphs.addAll(_emitVerticalColumn(
      broken.lines[c].tokens,
      x0: x0,
      y0: commonTop,
      fontSize: fontSize,
      measure: measure,
      useVerticalQuoteForms: useVerticalQuoteForms,
    ));
  }
  if (glyphs.isEmpty) return null;
  return _PlacedResult(
      glyphs: glyphs, bounds: _glyphBounds(glyphs), score: broken.cost);
}

// ---- Vertical token metrics & glyph emission --------------------------------

const _verticalCornerPunct = '，。、';
const _verticalCenterPunct = '：；';
const _verticalRotateChars = '—～~ー（）()【】《》「」『』〈〉〔〕[]{}';
const _verticalQuoteMap = {'“': '﹁', '”': '﹂', '‘': '﹃', '’': '﹄'};

bool _isTwoDigitTateChuYoko(_Token tok) =>
    tok.kind == _TokenKind.digits &&
    tok.text.length <= 2 &&
    tok.text.runes.every(_isAsciiDigit);

double _verticalTokenHeight(
    _Token tok, double fontSize, CachedTextMeasurer measure) {
  if (tok.isNewline) return 0.0;
  if (tok.isBreakableSpace) return fontSize * 0.4;
  return switch (tok.kind) {
    _TokenKind.ellipsisPair || _TokenKind.dashPair => fontSize * 2.0,
    _TokenKind.digits when !_isTwoDigitTateChuYoko(tok) =>
      math.max(fontSize, measure(tok.text, fontSize)),
    _TokenKind.latinWord => math.max(fontSize, measure(tok.text, fontSize)),
    _ => fontSize,
  };
}

List<PlacedGlyph> _emitVerticalColumn(
  List<_Token> tokens, {
  required double x0,
  required double y0,
  required double fontSize,
  required CachedTextMeasurer measure,
  required bool useVerticalQuoteForms,
}) {
  var glyphs = <PlacedGlyph>[];
  var y = y0;

  void emit(String text,
      {double? h,
      double rot = 0.0,
      double sx = 1.0,
      GlyphKind kind = GlyphKind.text}) {
    var cellH = h ?? fontSize;
    glyphs.add(PlacedGlyph(
      text: text,
      x: x0,
      y: y,
      width: fontSize,
      height: cellH,
      fontSize: fontSize,
      rotation: rot,
      scaleX: sx,
      kind: kind,
    ));
    y += cellH;
  }

  for (var tok in tokens) {
    if (tok.isNewline) continue;
    if (tok.isBreakableSpace) {
      y += fontSize * 0.4;
      continue;
    }
    switch (tok.kind) {
      case _TokenKind.ellipsisPair:
        emit('…', kind: GlyphKind.verticalEllipsis);
        emit('…', kind: GlyphKind.verticalEllipsis);
      case _TokenKind.dashPair:
        emit('——', h: fontSize * 2.0, rot: math.pi / 2.0);
      case _TokenKind.pairedBangQuestion:
        // Use two half-width ASCII glyphs (`!!`, `!?`) side-by-side at full
        // weight and height instead of squashing full-width glyphs horizontally.
        var half = tok.text.replaceAll('！', '!').replaceAll('？', '?');
        var w = measure(half, fontSize);
        var sx = w > fontSize * 1.05 ? (fontSize / w).clamp(0.78, 1.0) : 1.0;
        emit(half, sx: sx);
      case _TokenKind.digits:
        if (_isTwoDigitTateChuYoko(tok)) {
          var w = measure(tok.text, fontSize);
          emit(tok.text, sx: w > fontSize ? (fontSize / w).clamp(0.55, 1.0) : 1.0);
        } else {
          emit(tok.text,
              h: math.max(fontSize, measure(tok.text, fontSize)),
              rot: math.pi / 2.0);
        }
      case _TokenKind.latinWord:
        emit(tok.text,
            h: math.max(fontSize, measure(tok.text, fontSize)),
            rot: math.pi / 2.0);
      case _TokenKind.cjk || _TokenKind.other:
        var ch = tok.text;
        if (ch == '…') {
          emit('…', kind: GlyphKind.verticalEllipsis);
        } else if (_verticalCornerPunct.contains(ch)) {
          emit(ch, kind: GlyphKind.cornerPunct);
        } else if (_verticalCenterPunct.contains(ch)) {
          emit(ch, kind: GlyphKind.centerPunct);
        } else if (_verticalQuoteMap.containsKey(ch)) {
          if (useVerticalQuoteForms) {
            emit(_verticalQuoteMap[ch]!);
          } else {
            emit(ch, rot: math.pi / 2.0);
          }
        } else if (_verticalRotateChars.contains(ch)) {
          emit(ch, rot: math.pi / 2.0);
        } else {
          emit(ch);
        }
      case _TokenKind.space || _TokenKind.newline:
        break;
    }
  }
  return glyphs;
}

// ---- Balanced DP line / column breaker --------------------------------------

class _BrokenLine {
  const _BrokenLine(this.tokens, this.text, this.extent);
  final List<_Token> tokens;
  final String text;
  final double extent;
}

class _BreakResult {
  const _BreakResult(this.lines, this.cost);
  final List<_BrokenLine> lines;
  final double cost;
}

int _greedyLineCount(
  List<_Token> tokens,
  double capacity,
  double fontSize,
  CachedTextMeasurer measure, {
  required bool vertical,
}) {
  var lines = 1;
  var cur = 0.0;
  for (var tok in tokens) {
    if (tok.isNewline) {
      lines++;
      cur = 0.0;
      continue;
    }
    if (tok.isBreakableSpace && cur == 0.0) continue;
    var ext = vertical
        ? _verticalTokenHeight(tok, fontSize, measure)
        : measure(tok.text, fontSize);
    if (cur > 0 && cur + ext > capacity + 0.5) {
      lines++;
      cur = tok.isBreakableSpace ? 0.0 : ext;
    } else {
      cur += ext;
    }
  }
  return lines;
}

double _breakBoundaryPenalty(_Token lastTok, bool brokeOnSpace) {
  if (lastTok.kind == _TokenKind.pairedBangQuestion ||
      lastTok.kind == _TokenKind.ellipsisPair ||
      lastTok.kind == _TokenKind.dashPair) {
    return 0.0;
  }
  if (lastTok.text.isNotEmpty) {
    var tail = String.fromCharCode(lastTok.text.runes.last);
    if (_strongBreakPunct.contains(tail)) return 0.0;
    if (_softBreakPunct.contains(tail)) return 0.04;
  }
  return brokeOnSpace ? 0.06 : 0.38;
}

/// Texts with more tokens are broken by the sum of their tokens' widths.
/// Measuring every candidate line runs on the UI isolate and would freeze it
/// for seconds.
const _maxMeasuredTokens = 80;

_BreakResult? _breakTokensBalanced(
  List<_Token> tokens, {
  required List<double> capacities,
  required double fontSize,
  required CachedTextMeasurer measure,
  required bool vertical,
  required bool strictKinsoku,
  bool exactLineCount = false,
}) {
  var startIdx = 0, endIdx = tokens.length;
  while (startIdx < endIdx &&
      (tokens[startIdx].isBreakableSpace || tokens[startIdx].isNewline)) {
    startIdx++;
  }
  while (endIdx > startIdx &&
      (tokens[endIdx - 1].isBreakableSpace || tokens[endIdx - 1].isNewline)) {
    endIdx--;
  }
  if (startIdx >= endIdx) return const _BreakResult([], 0.0);

  var toks = tokens.sublist(startIdx, endIdx);
  var n = toks.length;
  var k = capacities.length;

  var tokExt = Float64List(n);
  var totalExtent = 0.0;
  for (var i = 0; i < n; i++) {
    var t = toks[i];
    tokExt[i] = t.isNewline
        ? 0.0
        : (vertical
            ? _verticalTokenHeight(t, fontSize, measure)
            : measure(t.text, fontSize));
    if (!t.isBreakableSpace && !t.isNewline) totalExtent += tokExt[i];
  }
  var totalCap = capacities.reduce((a, b) => a + b);
  if (totalExtent > totalCap + k * 0.5) return null;

  var targetFill = (totalExtent / math.max(1.0, totalCap)).clamp(0.1, 1.0);
  var prefix = Float64List(n + 1);
  for (var i = 0; i < n; i++) {
    prefix[i + 1] = prefix[i] + tokExt[i];
  }
  var nextNewline = Int32List(n + 1);
  var nl = n;
  nextNewline[n] = n;
  for (var i = n - 1; i >= 0; i--) {
    if (toks[i].isNewline) nl = i;
    nextNewline[i] = nl;
  }

  const inf = 1e18;
  var dp = List<Float64List>.generate(
      k + 1, (_) => Float64List(n + 1)..fillRange(0, n + 1, inf));
  var prevPos = List<Int32List>.generate(
      k + 1, (_) => Int32List(n + 1)..fillRange(0, n + 1, -1));
  dp[0][0] = 0.0;

  for (var line = 0; line < k; line++) {
    var cap = capacities[line];
    var dpCur = dp[line], dpNext = dp[line + 1], prevNext = prevPos[line + 1];

    for (var s = 0; s < n; s++) {
      if (dpCur[s] >= inf * 0.5) continue;
      var effS = s;
      while (effS < n && toks[effS].isBreakableSpace) {
        effS++;
      }
      if (effS >= n) continue;

      var limit = nextNewline[effS];
      for (var e = effS + 1; e <= limit; e++) {
        var effE = e;
        while (effE > effS && toks[effE - 1].isBreakableSpace) {
          effE--;
        }
        if (effE <= effS) continue;

        var approxExt = prefix[effE] - prefix[effS];
        if (approxExt > cap + 1.5) break;

        var nextS = e;
        var forcedBreak = e == limit && e < n && toks[e].isNewline;
        if (forcedBreak) nextS = e + 1;
        var hadSpace = effE < e;
        while (nextS < n && toks[nextS].isBreakableSpace) {
          hadSpace = true;
          nextS++;
        }

        var isLastLine = nextS >= n;
        var nextTok = !isLastLine ? toks[nextS] : null;
        var prevTok = toks[effE - 1];
        // Allow an ellipsis/dash starting a new sentence after terminal
        // punctuation (e.g. "比赛结束了！ / ……快逃命吧！").
        var sentenceLeadingDash = nextTok != null &&
            (nextTok.kind == _TokenKind.ellipsisPair ||
                nextTok.kind == _TokenKind.dashPair) &&
            (prevTok.kind == _TokenKind.pairedBangQuestion ||
                (prevTok.text.isNotEmpty &&
                    '。！？!?'.contains(
                        String.fromCharCode(prevTok.text.runes.last))));
        var kinsokuBad = !isLastLine &&
            !forcedBreak &&
            ((!sentenceLeadingDash && _isNoLineStart(nextTok!.text)) ||
                _isNoLineEnd(prevTok.text));
        if (kinsokuBad && strictKinsoku) continue;

        var ext = approxExt;
        if (!vertical && n <= _maxMeasuredTokens && approxExt > cap * 0.85) {
          var buf = StringBuffer();
          for (var t = effS; t < effE; t++) {
            buf.write(toks[t].text);
          }
          ext = measure(buf.toString(), fontSize);
          if (ext > cap + 0.5) break;
        } else if (ext > cap + 0.5) {
          break;
        }

        var diff = ext / math.max(1.0, cap) - targetFill;
        var lineCost = diff * diff;

        // Strongly prefer breaking right after punctuation rather than splitting
        // mid-phrase, even when line lengths differ slightly.
        if (!isLastLine && !forcedBreak) {
          lineCost += _breakBoundaryPenalty(toks[effE - 1], hadSpace);
        }

        // Heavily penalize a lone single-character last line or vertical column.
        var tokenCount = effE - effS;
        if (isLastLine && line > 0 && tokenCount == 1 && ext <= fontSize * 1.2) {
          lineCost += 1.5;
        } else if (vertical && k > 1 && tokenCount == 1 && ext <= fontSize * 1.2) {
          lineCost += 1.5;
        }
        if (kinsokuBad) lineCost += 10.0;

        var totalCost = dpCur[s] + lineCost;
        if (totalCost < dpNext[nextS]) {
          dpNext[nextS] = totalCost;
          prevNext[nextS] = s;
        }
      }
    }
  }

  var bestLines = -1;
  var bestCost = inf;
  if (exactLineCount) {
    if (dp[k][n] < inf * 0.5) {
      bestLines = k;
      bestCost = dp[k][n];
    }
  } else {
    for (var line = 1; line <= k; line++) {
      if (dp[line][n] < bestCost) {
        bestCost = dp[line][n];
        bestLines = line;
      }
    }
  }
  if (bestLines < 0) return null;

  var ranges = <(int, int)>[];
  var cur = n;
  for (var line = bestLines; line >= 1; line--) {
    var start = prevPos[line][cur];
    if (start < 0) return null;
    ranges.add((start, cur));
    cur = start;
  }

  var resultLines = <_BrokenLine>[];
  for (var i = ranges.length - 1; i >= 0; i--) {
    var (rs, re) = ranges[i];
    var effS = rs, effE = re;
    while (effS < re && (toks[effS].isBreakableSpace || toks[effS].isNewline)) {
      effS++;
    }
    while (effE > effS &&
        (toks[effE - 1].isBreakableSpace || toks[effE - 1].isNewline)) {
      effE--;
    }
    var lineToks = toks.sublist(effS, effE);
    var text = [for (var t in lineToks) t.text].join();
    var ext = vertical
        ? lineToks.fold(0.0, (s, t) => s + _verticalTokenHeight(t, fontSize, measure))
        : measure(text, fontSize);
    resultLines.add(_BrokenLine(lineToks, text, ext));
  }
  return _BreakResult(resultLines, bestCost);
}
