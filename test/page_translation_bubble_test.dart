import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/foundation/page_translation/bubble_detector.dart';
import 'package:pica_comic/foundation/page_translation/ocr_engine.dart';
import 'package:pica_comic/foundation/page_translation/ocr_types.dart';
import 'package:pica_comic/foundation/page_translation/text_blocks.dart';
import 'package:pica_comic/foundation/page_translation/text_detector.dart';

void main() {
  RgbaImage blank(int w, int h, [int grey = 255]) {
    final pixels = Uint8List(w * h * 4);
    for (var i = 0; i < pixels.length; i += 4) {
      pixels[i] = grey;
      pixels[i + 1] = grey;
      pixels[i + 2] = grey;
      pixels[i + 3] = 255;
    }
    return RgbaImage(w, h, pixels);
  }

  group('bubble output decoding and preprocessing', () {
    test('prepare outputs planar RGB in 0..1', () {
      final img = RgbaImage(2, 2, Uint8List.fromList([
        255, 0, 128, 255, 255, 0, 128, 255,
        255, 0, 128, 255, 255, 0, 128, 255,
      ]));
      final tensor = BubbleDetector.prepare(img, 4);
      expect(tensor, hasLength(3 * 4 * 4));
      // Plane 0 = R (1.0), Plane 1 = G (0.0), Plane 2 = B (128/255).
      expect(tensor[0], closeTo(1.0, 1e-5));
      expect(tensor[16], closeTo(0.0, 1e-5));
      expect(tensor[32], closeTo(128 / 255.0, 1e-5));
    });

    test('decodeOutputs filters by score, clamps and drops empty boxes', () {
      final labels = Int64List.fromList([0, 1, 2, 1, 0]);
      final boxes = Float32List.fromList([
        -10.2, 5.6, 100.4, 210.0, // clamped to [0, 6, 100, 200]
        10, 10, 50, 50, // score below threshold -> dropped
        20, 20, 20, 40, // zero width -> dropped
        double.nan, 0, 50, 50, // non-finite -> dropped
        10, 20, 80, 90, // valid
      ]);
      final scores = Float32List.fromList([0.85, 0.25, 0.9, 0.9, 0.3]);

      final dets = BubbleDetector.decodeOutputs(
        labels,
        boxes,
        scores,
        100,
        200,
        scoreThreshold: 0.3,
      );
      expect(dets, hasLength(2));
      expect(dets[0].label, 0);
      expect(dets[0].rect.toList(), [0, 6, 100, 200]);
      expect(dets[1].label, 0);
      expect(dets[1].rect.toList(), [10, 20, 80, 90]);
    });
  });

  group('deduplication', () {
    test('same-class NMS keeps higher score and drops overlapping box', () {
      final out = dedupBubbleDetections([
        const BubbleDetection(1, PixelRect(10, 10, 110, 110), 0.7),
        const BubbleDetection(1, PixelRect(12, 12, 112, 112), 0.9),
        const BubbleDetection(1, PixelRect(200, 10, 300, 110), 0.6),
      ]);
      expect(out, hasLength(2));
      expect(out.first.score, 0.9);
      expect(out.last.rect.left, 200);
    });

    test('same-class containment drops nested text box but keeps nested bubble',
        () {
      final out = dedupBubbleDetections([
        // Nested class 1: smaller is 100% covered -> dropped.
        const BubbleDetection(1, PixelRect(0, 0, 100, 100), 0.8),
        const BubbleDetection(1, PixelRect(10, 10, 50, 50), 0.95),
        // Nested class 0 (bubble): containment does NOT suppress bubbles.
        const BubbleDetection(0, PixelRect(0, 0, 200, 200), 0.8),
        const BubbleDetection(0, PixelRect(10, 10, 90, 90), 0.9),
      ]);
      final bubbles = out.where((d) => d.label == 0).toList();
      final texts = out.where((d) => d.label == 1).toList();
      expect(bubbles, hasLength(2));
      expect(texts, hasLength(1));
      expect(texts.single.rect.toList(), [0, 0, 100, 100]);
    });

    test('cross-class NMS resolves overlap between class 1 and class 2', () {
      final out = dedupBubbleDetections([
        const BubbleDetection(1, PixelRect(10, 10, 110, 110), 0.85),
        const BubbleDetection(2, PixelRect(14, 14, 112, 112), 0.70),
        // Class 0 overlapping class 1 is kept (bubble + its text).
        const BubbleDetection(0, PixelRect(10, 10, 110, 110), 0.80),
      ]);
      expect(out.where((d) => d.label == 0), hasLength(1));
      final texts = out.where((d) => d.label != 0).toList();
      expect(texts, hasLength(1));
      expect(texts.single.label, 1);
      expect(texts.single.score, 0.85);
    });
  });

  group('long-strip tiling and stitching', () {
    test('normal pages are not tiled; strips beyond 2.2 aspect ratio are', () {
      final (axisNormal, _) = computeLongTiles(800, 1760); // 2.2 exactly
      expect(axisNormal, isNull);

      final (axisTall, tilesTall) = computeLongTiles(800, 3000);
      expect(axisTall, TileAxis.y);
      expect(tilesTall.length, greaterThan(1));
      expect(tilesTall.first.$1, 0);
      expect(tilesTall.last.$2, 3000);
      // Consecutive tiles overlap.
      for (var i = 0; i < tilesTall.length - 1; i++) {
        expect(tilesTall[i].$2, greaterThan(tilesTall[i + 1].$1));
      }

      final (axisWide, tilesWide) = computeLongTiles(3000, 800);
      expect(axisWide, TileAxis.x);
      expect(tilesWide.first.$1, 0);
      expect(tilesWide.last.$2, 3000);
    });

    test('slivers are not cut into hundreds of tiles', () {
      for (final (w, h) in [(2000, 4), (6000, 1), (4, 2000), (90, 6000)]) {
        final (axis, tiles) = computeLongTiles(w, h);
        expect(axis, isNull, reason: '$w x $h');
        expect(tiles, [(0, h)]);
      }
      final (axis, tiles) = computeLongTiles(320, 6000);
      expect(axis, TileAxis.y);
      expect(tiles.length, lessThan(50));
    });

    test('box spanning two tiles is merged across the cut', () {
      const tiles = [(0, 1200), (900, 2100)];
      final perTile = [
        [const BubbleDetection(0, PixelRect(100, 1000, 300, 1200), 0.8)],
        [const BubbleDetection(0, PixelRect(105, 1195, 295, 1450), 0.9)],
      ];
      final stitched =
          stitchTiledDetections(perTile, tiles, TileAxis.y, 2100, 800);
      expect(stitched, hasLength(1));
      expect(stitched.single.rect.toList(), [100, 1000, 300, 1450]);
      expect(stitched.single.score, 0.9);
    });

    test('box spanning three tiles chains into one box', () {
      const tiles = [(0, 1200), (900, 2100), (1800, 3000)];
      final perTile = [
        [const BubbleDetection(1, PixelRect(50, 1050, 250, 1200), 0.7)],
        [const BubbleDetection(1, PixelRect(55, 1195, 245, 2100), 0.8)],
        [const BubbleDetection(1, PixelRect(52, 2095, 248, 2400), 0.9)],
      ];
      final stitched =
          stitchTiledDetections(perTile, tiles, TileAxis.y, 3000, 800);
      expect(stitched, hasLength(1));
      expect(stitched.single.rect.toList(), [50, 1050, 250, 2400]);
      expect(stitched.single.score, 0.9);
    });

    test('cut-touching fragment covered by complete box in next tile is dropped',
        () {
      const tiles = [(0, 1200), (900, 2100)];
      final perTile = [
        // Truncated at y=1200 (tile 0's end cut).
        [const BubbleDetection(0, PixelRect(100, 1050, 300, 1200), 0.75)],
        // Complete box in tile 1 covering [1050..1200] and extending to 1350.
        [const BubbleDetection(0, PixelRect(98, 1045, 302, 1350), 0.92)],
      ];
      final stitched =
          stitchTiledDetections(perTile, tiles, TileAxis.y, 2100, 800);
      expect(stitched, hasLength(1));
      expect(stitched.single.rect.toList(), [98, 1045, 302, 1350]);
    });

    test('runTiledLineDetect shares tiling and stitching across cuts', () {
      final strip = blank(100, 300); // ratio 3.0 > 2.2
      var calls = 0;
      final out = runTiledLineDetect(strip, (tile) {
        calls++;
        // Tile 0: [0, 150), Tile 1: [113, 263), Tile 2: [150, 300)
        // Return a line right inside tile 1 completely, and truncated in tile 0.
        if (calls == 1) {
          return [(const PixelRect(10, 126, 90, 150), 0.7)];
        }
        if (calls == 2) {
          return [(const PixelRect(10, 13, 90, 58), 0.9)]; // global y: 126..171
        }
        return const [];
      });
      expect(calls, greaterThan(1));
      expect(out, hasLength(1));
      expect(out.single.$1.toList(), [10, 126, 90, 171]);
    });
  });

  group('TextDetector configurable thresholds', () {
    test('custom boxThreshold filters boxes that default threshold keeps', () {
      final map = Float32List(64 * 64);
      for (var y = 10; y < 20; y++) {
        for (var x = 10; x < 50; x++) {
          map[y * 64 + x] = 0.57;
        }
      }
      // Default v4 boxThreshold (0.55) keeps 0.57; v6 (0.6) drops it.
      expect(TextDetector.boxesFromMap(map, 64, 64, 64, 64), hasLength(1));
      expect(
        TextDetector.boxesFromMap(
          map,
          64,
          64,
          64,
          64,
          pixelThreshold: TextDetector.v6PixelThreshold,
          boxThreshold: TextDetector.v6BoxThreshold,
          unclipRatio: TextDetector.v6UnclipRatio,
        ),
        isEmpty,
      );
    });
  });

  group('bubble-first block building and merging', () {
    test('assigns lines, creates bubbleExtra and freeExtra candidates', () {
      final detections = [
        const BubbleDetection(0, PixelRect(10, 10, 210, 210), 0.9),
        const BubbleDetection(1, PixelRect(30, 30, 190, 150), 0.9),
        const BubbleDetection(0, PixelRect(250, 10, 450, 210), 0.9),
      ];
      final lines = [
        // Inside primary text box.
        const PixelRect(40, 40, 180, 70),
        const PixelRect(40, 80, 180, 110),
        // Inside second bubble without a primary text box -> bubbleExtra.
        const PixelRect(270, 50, 420, 80),
        // Outside every bubble -> freeExtra (two nearby lines grouped).
        const PixelRect(500, 50, 700, 80),
        const PixelRect(500, 85, 700, 115),
      ];

      final cands = buildBubbleBlocks(detections, lines);
      expect(cands, hasLength(3));

      final primary =
          cands.singleWhere((c) => c.kind == BlockCandidateKind.bubbleText);
      expect(primary.lineRects, hasLength(2));
      expect(primary.bubble?.toList(), [10, 10, 210, 210]);

      final bubExtra =
          cands.singleWhere((c) => c.kind == BlockCandidateKind.bubbleExtra);
      expect(bubExtra.lineRects, hasLength(1));
      expect(bubExtra.bubble?.toList(), [250, 10, 450, 210]);

      final freeExtra =
          cands.singleWhere((c) => c.kind == BlockCandidateKind.freeExtra);
      expect(freeExtra.lineRects, hasLength(2));
      expect(freeExtra.bubble, isNull);
    });

    test('a block covers the lines that stick out of its text box', () {
      final cands = buildBubbleBlocks(
        [const BubbleDetection(1, PixelRect(30, 30, 190, 150), 0.9)],
        [const PixelRect(20, 40, 200, 70), const PixelRect(40, 125, 180, 158)],
      );
      expect(cands.single.rect.toList(), [20, 30, 200, 158]);
    });

    test('merges two stacked horizontal text boxes in the same bubble', () {
      final detections = [
        const BubbleDetection(0, PixelRect(0, 0, 300, 200), 0.9),
        const BubbleDetection(1, PixelRect(40, 20, 240, 80), 0.9),
        const BubbleDetection(1, PixelRect(50, 95, 230, 155), 0.9),
      ];
      final lines = [
        const PixelRect(45, 25, 235, 50), // height 25
        const PixelRect(45, 52, 235, 77), // height 25
        const PixelRect(55, 100, 225, 125), // gap 95-80 = 15 < 25, overlap > 50%
        const PixelRect(55, 127, 225, 152),
      ];
      final cands = buildBubbleBlocks(detections, lines);
      expect(cands, hasLength(1));
      expect(cands.single.rect.toList(), [40, 20, 240, 155]);
      expect(cands.single.lineRects, hasLength(4));
      expect(cands.single.bubble?.toList(), [0, 0, 300, 200]);
    });

    test('merges two adjacent vertical text boxes in the same bubble', () {
      final detections = [
        const BubbleDetection(0, PixelRect(0, 0, 220, 300), 0.9),
        const BubbleDetection(1, PixelRect(120, 30, 190, 250), 0.9),
        const BubbleDetection(1, PixelRect(40, 40, 105, 240), 0.9),
      ];
      final lines = [
        const PixelRect(155, 35, 185, 245), // width 30
        const PixelRect(122, 35, 152, 245), // width 30
        const PixelRect(72, 45, 102, 235), // gap 120-105 = 15 < 30, y-overlap > 50%
        const PixelRect(42, 45, 70, 235),
      ];
      final cands = buildBubbleBlocks(detections, lines);
      expect(cands, hasLength(1));
      expect(cands.single.rect.toList(), [40, 30, 190, 250]);
      expect(cands.single.lineRects, hasLength(4));
    });

    test('does not merge text boxes in separate conjoined bubbles', () {
      // Two touching/overlapping conjoined bubbles with distinct class 0 boxes.
      final detections = [
        const BubbleDetection(0, PixelRect(10, 10, 210, 130), 0.9),
        const BubbleDetection(0, PixelRect(10, 115, 210, 240), 0.9),
        const BubbleDetection(1, PixelRect(40, 30, 180, 100), 0.9),
        const BubbleDetection(1, PixelRect(40, 120, 180, 190), 0.9),
      ];
      final lines = [
        const PixelRect(45, 35, 175, 65),
        const PixelRect(45, 68, 175, 98),
        const PixelRect(45, 125, 175, 155),
        const PixelRect(45, 158, 175, 188),
      ];
      final cands = buildBubbleBlocks(detections, lines);
      expect(cands, hasLength(2));
      expect(cands[0].bubble?.toList(), [10, 10, 210, 130]);
      expect(cands[1].bubble?.toList(), [10, 115, 210, 240]);
    });

    test('does not merge far-apart text boxes inside one large bubble', () {
      final detections = [
        const BubbleDetection(0, PixelRect(0, 0, 300, 400), 0.9),
        const BubbleDetection(1, PixelRect(40, 20, 240, 80), 0.9),
        const BubbleDetection(1, PixelRect(40, 220, 240, 280), 0.9),
      ];
      final lines = [
        const PixelRect(45, 25, 235, 50), // height 25; gap = 140 >> 25
        const PixelRect(45, 225, 235, 250),
      ];
      final cands = buildBubbleBlocks(detections, lines);
      expect(cands, hasLength(2));
    });
  });

  group('OcrEngine new pipeline thresholds, legacy mode and fallback', () {
    final page = blank(800, 800);

    test('applies per-kind confidence thresholds and drops low-conf single lines',
        () {
      // Map each recognized rect to (text, confidence).
      final map = <String, (String, double)>{
        // Bubble 1 (class 1): mean of kept lines >= 0.5 -> kept; line2 (< 0.4)
        // excluded from text but its rect remains in block.lines!
        '20,20,180,50': ('Hello', 0.85),
        '20,55,180,85': ('noise', 0.35),
        '20,90,180,120': ('world', 0.80),
        // Bubble 2 (class 1): mean < 0.5 -> dropped.
        '220,20,380,50': ('Bad bubble', 0.45),
        // Class 2 inside bubble 3: treated as bubbleText (0.55 >= 0.5 -> kept).
        '420,20,580,50': ('Inside bubble', 0.55),
        // Class 2 outside every bubble: 0.65 < 0.7 -> dropped.
        '20,220,180,250': ('Low free', 0.65),
        // Class 2 outside every bubble: 0.75 >= 0.7 -> kept.
        '220,220,380,250': ('Good free', 0.75),
        // Extra line outside bubbles: 0.70 < 0.75 -> dropped.
        '20,420,180,450': ('Low extra', 0.70),
        // Extra line inside bubble 4: 0.80 >= 0.75 -> kept.
        '220,420,380,450': ('Good extra', 0.80),
        // Whole-block fallback (no DB lines): kept.
        '420,420,580,460': ('Whole box', 0.70),
        // Punctuation only: dropped by isWorthTranslating.
        '620,420,760,450': ('...?!', 0.99),
      };

      final engine = OcrEngine.forTest(
        detectLines: (_) => const [],
        detectTiledLines: (_) => [
          const PixelRect(20, 20, 180, 50),
          const PixelRect(20, 55, 180, 85),
          const PixelRect(20, 90, 180, 120),
          const PixelRect(220, 20, 380, 50),
          const PixelRect(420, 20, 580, 50),
          const PixelRect(20, 220, 180, 250),
          const PixelRect(220, 220, 380, 250),
          const PixelRect(20, 420, 180, 450),
          const PixelRect(220, 420, 380, 450),
          const PixelRect(620, 420, 760, 450),
        ],
        detectBubbles: (_) => const [
          BubbleDetection(0, PixelRect(10, 10, 190, 130), 0.9),
          BubbleDetection(1, PixelRect(15, 15, 185, 125), 0.9),
          BubbleDetection(0, PixelRect(210, 10, 390, 100), 0.9),
          BubbleDetection(1, PixelRect(215, 15, 385, 60), 0.9),
          BubbleDetection(0, PixelRect(410, 10, 590, 100), 0.9),
          BubbleDetection(2, PixelRect(415, 15, 585, 60), 0.9),
          BubbleDetection(2, PixelRect(15, 215, 185, 255), 0.9),
          BubbleDetection(2, PixelRect(215, 215, 385, 255), 0.9),
          BubbleDetection(0, PixelRect(210, 410, 390, 470), 0.9),
          BubbleDetection(1, PixelRect(420, 420, 580, 460), 0.9),
          BubbleDetection(1, PixelRect(615, 415, 765, 455), 0.9),
        ],
        recognizeLine: (_, rect) {
          final key = rect.toList().join(',');
          final entry = map[key] ?? ('', 0.0);
          return TextLine(rect, entry.$1, entry.$2);
        },
      );

      final blocks = engine.read(page);
      expect(
        blocks.map((b) => b.text).toSet(),
        {'Hello world', 'Inside bubble', 'Good free', 'Good extra', 'Whole box'},
      );

      final hello = blocks.singleWhere((b) => b.text == 'Hello world');
      // All 3 lines stay in lines (including the < 0.4 noise line), while text
      // only joins the two lines >= 0.4.
      expect(hello.lines, hasLength(3));
      expect(hello.bubble?.toList(), [10, 10, 190, 130]);

      final inside = blocks.singleWhere((b) => b.text == 'Inside bubble');
      expect(inside.bubble?.toList(), [410, 10, 590, 100]);

      final free = blocks.singleWhere((b) => b.text == 'Good free');
      expect(free.bubble, isNull);

      final whole = blocks.singleWhere((b) => b.text == 'Whole box');
      expect(whole.lines, isEmpty);
    });

    test('legacy mode runs unchanged when bubble detector is absent', () {
      final engine = OcrEngine.forTest(
        detectLines: (_) => const [
          PixelRect(50, 50, 250, 80),
          PixelRect(50, 85, 250, 115),
          PixelRect(50, 200, 250, 230),
        ],
        recognizeLine: (_, rect) => switch (rect.top) {
          50 => TextLine(rect, 'Legacy', 0.9),
          85 => TextLine(rect, 'mode', 0.85),
          _ => TextLine(rect, 'dropped', 0.55), // < 0.6 legacy threshold
        },
      );

      final blocks = engine.read(page);
      expect(blocks, hasLength(1));
      expect(blocks.single.text, 'Legacy mode');
      expect(blocks.single.bubble, isNull);
      expect(engine.takeWarning(), isNull);
    });

    test('bubble detector failure falls back to legacy mode and warns once',
        () {
      final engine = OcrEngine.forTest(
        detectLines: (_) => const [PixelRect(50, 50, 250, 80)],
        detectBubbles: (_) => throw StateError('ORT boom'),
        recognizeLine: (_, rect) => TextLine(rect, 'Fallback ok', 0.9),
      );

      final first = engine.read(page);
      expect(first, hasLength(1));
      expect(first.single.text, 'Fallback ok');
      expect(first.single.bubble, isNull);
      expect(engine.takeWarning(), contains('ORT boom'));

      // Second failure still falls back, without repeating the warning.
      final second = engine.read(page);
      expect(second, hasLength(1));
      expect(engine.takeWarning(), isNull);
    });
  });
}
