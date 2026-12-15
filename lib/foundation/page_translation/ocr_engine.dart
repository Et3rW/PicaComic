import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:pica_comic/foundation/log.dart';

import 'bubble_detector.dart';
import 'ocr_types.dart';
import 'ort.dart';
import 'text_blocks.dart';
import 'text_detector.dart';
import 'text_recognizer.dart';

/// The model files one OCR run needs. When [bubbleDetector] is set, [detector]
/// is the PP-OCRv6 tiny model and the bubble-first pipeline runs; otherwise
/// [detector] is the legacy PP-OCRv4 model and the original pipeline runs.
class OcrModelPaths {
  const OcrModelPaths({
    required this.detector,
    required this.recognizer,
    required this.dictionary,
    this.bubbleDetector,
  });

  final String detector;
  final String recognizer;
  final String dictionary;
  final String? bubbleDetector;

  bool get hasBubbleDetector => bubbleDetector != null;

  List<String?> toList() => [detector, recognizer, dictionary, bubbleDetector];

  static OcrModelPaths fromList(List<dynamic> list) => OcrModelPaths(
        detector: list[0] as String,
        recognizer: list[1] as String,
        dictionary: list[2] as String,
        bubbleDetector: list.length > 3 ? list[3] as String? : null,
      );
}

/// Detection, recognition and grouping for one page. Blocking: runs inside
/// [OcrWorker]'s isolate (or directly in a test).
class OcrEngine {
  factory OcrEngine(OcrModelPaths paths, {int threads = 2}) {
    var runtime = OrtRuntime.open();
    var useNew = paths.hasBubbleDetector;
    var detector = useNew
        ? TextDetector(
            runtime.openSession(paths.detector, threads: threads),
            pixelThreshold: TextDetector.v6PixelThreshold,
            boxThreshold: TextDetector.v6BoxThreshold,
            unclipRatio: TextDetector.v6UnclipRatio,
          )
        : TextDetector(runtime.openSession(paths.detector, threads: threads));
    TextRecognizer recognizer;
    try {
      recognizer = TextRecognizer(
        runtime.openSession(paths.recognizer, threads: threads),
        File(paths.dictionary).readAsLinesSync(),
      );
    } catch (_) {
      detector.close();
      rethrow;
    }
    BubbleDetector? bubbleDetector;
    String? initWarning;
    if (useNew) {
      try {
        bubbleDetector = BubbleDetector(
            runtime.openSession(paths.bubbleDetector!, threads: threads));
      } catch (e) {
        initWarning =
            'Bubble detector failed to load, falling back to text detection: $e';
      }
    }
    return OcrEngine._(
      detector: detector,
      recognizer: recognizer,
      bubbleDetector: bubbleDetector,
      detectLines: detector.detect,
      detectTiledLines: detector.detectTiled,
      recognizeLine: recognizer.read,
      detectBubbles: bubbleDetector?.detect,
      initialWarning: initWarning,
    );
  }

  @visibleForTesting
  OcrEngine.forTest({
    required List<PixelRect> Function(RgbaImage) detectLines,
    List<PixelRect> Function(RgbaImage)? detectTiledLines,
    required TextLine Function(RgbaImage, PixelRect) recognizeLine,
    List<BubbleDetection> Function(RgbaImage)? detectBubbles,
    String? initialWarning,
  }) : this._(
          detectLines: detectLines,
          detectTiledLines: detectTiledLines ?? detectLines,
          recognizeLine: recognizeLine,
          detectBubbles: detectBubbles,
          initialWarning: initialWarning,
        );

  OcrEngine._({
    TextDetector? detector,
    TextRecognizer? recognizer,
    BubbleDetector? bubbleDetector,
    required List<PixelRect> Function(RgbaImage) detectLines,
    required List<PixelRect> Function(RgbaImage) detectTiledLines,
    required TextLine Function(RgbaImage, PixelRect) recognizeLine,
    required List<BubbleDetection> Function(RgbaImage)? detectBubbles,
    String? initialWarning,
  })  : _detector = detector,
        _recognizer = recognizer,
        _bubbleDetector = bubbleDetector,
        _detectLines = detectLines,
        _detectTiledLines = detectTiledLines,
        _recognizeLine = recognizeLine,
        _detectBubbles = detectBubbles,
        _pendingWarning = initialWarning,
        _reportedBubbleError = initialWarning != null;

  final TextDetector? _detector;
  final TextRecognizer? _recognizer;
  final BubbleDetector? _bubbleDetector;

  final List<PixelRect> Function(RgbaImage) _detectLines;
  final List<PixelRect> Function(RgbaImage) _detectTiledLines;
  final TextLine Function(RgbaImage, PixelRect) _recognizeLine;
  final List<BubbleDetection> Function(RgbaImage)? _detectBubbles;

  String? _pendingWarning;
  bool _reportedBubbleError;

  /// Lines the recognizer is less sure of than this are noise more often than
  /// text in the legacy pipeline: screentone, hair, speed lines.
  static const minConfidence = 0.6;

  /// Confidence thresholds for the bubble-first pipeline.
  static const bubbleBlockMinConfidence = 0.5;
  static const freeTextMinConfidence = 0.7;
  static const extraBlockMinConfidence = 0.75;
  static const lineTextMinConfidence = 0.4;

  /// Returns and clears the first bubble-detector fallback warning, if any.
  String? takeWarning() {
    var warning = _pendingWarning;
    _pendingWarning = null;
    return warning;
  }

  List<TextBlock> read(RgbaImage image) {
    if (_detectBubbles == null) return _readLegacy(image);
    List<BubbleDetection> detections;
    try {
      detections = _detectBubbles(image);
    } catch (e) {
      if (!_reportedBubbleError) {
        _reportedBubbleError = true;
        _pendingWarning =
            'Bubble detection failed, falling back to text detection: $e';
      }
      return _readLegacy(image);
    }
    return _readWithBubbles(image, detections);
  }

  List<TextBlock> _readLegacy(RgbaImage image) {
    var lines = <TextLine>[];
    for (var box in _detectLines(image)) {
      var line = _recognizeLine(image, box);
      if (line.text.isNotEmpty && line.confidence >= minConfidence) {
        lines.add(line);
      }
    }
    return [
      for (var block in groupLines(image, lines))
        if (isWorthTranslating(block.text)) block,
    ];
  }

  List<TextBlock> _readWithBubbles(
      RgbaImage image, List<BubbleDetection> detections) {
    var lineBoxes = _detectTiledLines(image);
    var candidates = buildBubbleBlocks(detections, lineBoxes);

    var blocks = <TextBlock>[];
    for (var candidate in candidates) {
      bool vertical;
      List<TextLine> lines;
      String text;
      double meanConfidence;

      if (candidate.lineRects.isNotEmpty) {
        vertical = isVerticalBlock(candidate.lineRects, candidate.rect);
        var ordered = orderLineRects(candidate.lineRects, vertical);
        lines = [for (var rect in ordered) _recognizeLine(image, rect)];
        // Lines below lineTextMinConfidence stay in lineRects for layout/erasing
        // but are excluded from the text sent to translation.
        var kept = [
          for (var line in lines)
            if (line.text.isNotEmpty &&
                line.confidence >= lineTextMinConfidence)
              line,
        ];
        text = joinLines([for (var line in kept) line.text]);
        meanConfidence = kept.isEmpty
            ? 0.0
            : kept.fold(0.0, (sum, line) => sum + line.confidence) /
                kept.length;
      } else {
        vertical = candidate.rect.isVertical;
        var whole = _recognizeLine(image, candidate.rect);
        lines = const [];
        text = whole.text;
        meanConfidence = whole.confidence;
      }

      var threshold = switch (candidate.kind) {
        BlockCandidateKind.bubbleText => bubbleBlockMinConfidence,
        BlockCandidateKind.freeText => freeTextMinConfidence,
        BlockCandidateKind.bubbleExtra ||
        BlockCandidateKind.freeExtra =>
          extraBlockMinConfidence,
      };
      if (meanConfidence < threshold || !isWorthTranslating(text)) continue;

      var (background, foreground) = sampleColours(image, candidate.rect);
      blocks.add(TextBlock(
        rect: candidate.rect,
        lines: lines,
        text: text,
        vertical: vertical,
        background: background,
        foreground: foreground,
        bubble: candidate.bubble,
      ));
    }

    blocks.sort((a, b) => compareBlockRects(a.rect, b.rect));
    return blocks;
  }

  void close() {
    _bubbleDetector?.close();
    _detector?.close();
    _recognizer?.close();
  }
}

/// Page numbers, lone letters and runs of punctuation are not dialogue.
bool isWorthTranslating(String text) {
  var letters = 0;
  for (var rune in text.runes) {
    var isCjk = rune >= 0x2E80;
    var isLatinLetter = (rune >= 0x41 && rune <= 0x5A) ||
        (rune >= 0x61 && rune <= 0x7A) ||
        (rune >= 0xC0 && rune < 0x2E80 && rune != 0xD7 && rune != 0xF7);
    if (isCjk) return true;
    if (isLatinLetter) letters++;
  }
  return letters >= 2;
}

Map<String, dynamic> _blockToMap(TextBlock block) => {
      'rect': block.rect.toList(),
      'lines': [for (var line in block.lines) line.rect.toList()],
      'text': block.text,
      'vertical': block.vertical,
      'background': block.background,
      'foreground': block.foreground,
      if (block.bubble != null) 'bubble': block.bubble!.toList(),
    };

/// What the worker returns for one block: a [TextBlock] without the
/// per-line text, which nothing needs after grouping.
class OcrBlock {
  OcrBlock({
    required this.rect,
    required this.lineRects,
    required this.text,
    required this.vertical,
    required this.background,
    required this.foreground,
    this.bubble,
  });

  final PixelRect rect;
  final List<PixelRect> lineRects;
  final String text;
  final bool vertical;
  final int background;
  final int foreground;
  final PixelRect? bubble;

  static OcrBlock fromMap(Map<dynamic, dynamic> map) => OcrBlock(
        rect: PixelRect.fromList(map['rect'] as List),
        lineRects: [
          for (var rect in map['lines'] as List)
            PixelRect.fromList(rect as List),
        ],
        text: map['text'] as String,
        vertical: map['vertical'] as bool,
        background: map['background'] as int,
        foreground: map['foreground'] as int,
        bubble: map['bubble'] != null
            ? PixelRect.fromList(map['bubble'] as List)
            : null,
      );
}

/// Runs [OcrEngine] on its own isolate so the reader stays responsive, one
/// page at a time. The models stay loaded between pages and are dropped by
/// [release].
class OcrWorker {
  OcrWorker._();

  static final instance = OcrWorker._();

  Isolate? _isolate;
  SendPort? _commands;
  Future<void>? _starting;
  final _pending = <int, Completer<List<OcrBlock>>>{};
  var _nextId = 0;

  Future<void> _start() {
    return _starting ??= () async {
      var replies = ReceivePort();
      var ready = Completer<SendPort>();
      replies.listen((message) {
        if (message is SendPort) {
          ready.complete(message);
          return;
        }
        var reply = message as List;
        if (reply.length > 3 && reply[3] != null) {
          Log.warning('Page Translation', reply[3] as String);
        }
        var completer = _pending.remove(reply[0] as int);
        if (completer == null) return;
        if (reply[1] != null) {
          completer.completeError(OcrException(reply[1] as String));
        } else {
          completer.complete(
              [for (var map in reply[2] as List) OcrBlock.fromMap(map as Map)]);
        }
      });
      _isolate = await Isolate.spawn(
          _main, [replies.sendPort, OrtRuntime.libraryPath],
          debugName: 'PageTranslationOcr');
      _commands = await ready.future;
    }();
  }

  /// Reads the text on [image]. The pixel buffer is handed over to the
  /// worker, so [image] must not be used afterwards.
  Future<List<OcrBlock>> read(RgbaImage image, OcrModelPaths paths) async {
    await _start();
    var id = _nextId++;
    var completer = Completer<List<OcrBlock>>();
    _pending[id] = completer;
    _commands!.send([
      id,
      paths.toList(),
      image.width,
      image.height,
      TransferableTypedData.fromList([image.pixels]),
    ]);
    return completer.future;
  }

  /// Stops the isolate and frees the models. A page in progress fails.
  void release() {
    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
    _commands = null;
    _starting = null;
    for (var completer in _pending.values) {
      completer.completeError(OcrException('the OCR worker was stopped'));
    }
    _pending.clear();
  }

  static void _main(List<dynamic> args) {
    var replies = args[0] as SendPort;
    OrtRuntime.libraryPath = args[1] as String?;
    var commands = ReceivePort();
    replies.send(commands.sendPort);
    OcrEngine? engine;
    String? loaded;
    commands.listen((message) {
      var command = message as List;
      var id = command[0] as int;
      try {
        var paths = OcrModelPaths.fromList(command[1] as List);
        var signature = paths.toList().map((e) => e ?? '').join('\n');
        if (engine == null || loaded != signature) {
          engine?.close();
          engine = null;
          loaded = null;
          engine = OcrEngine(paths);
          loaded = signature;
        }
        var image = RgbaImage(
          command[2] as int,
          command[3] as int,
          (command[4] as TransferableTypedData).materialize().asUint8List(),
        );
        var blocks = [for (var block in engine!.read(image)) _blockToMap(block)];
        replies.send([id, null, blocks, engine!.takeWarning()]);
      } catch (e) {
        replies.send([id, '$e', null, null]);
      }
    });
  }
}

class OcrException implements Exception {
  OcrException(this.message);

  final String message;

  @override
  String toString() => 'OcrException: $message';
}
