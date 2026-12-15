import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:pica_comic/foundation/page_translation/ocr_engine.dart';
import 'package:pica_comic/foundation/page_translation/ocr_types.dart';
import 'package:pica_comic/foundation/page_translation/ort.dart';
import 'package:pica_comic/foundation/page_translation/page_renderer.dart';
import 'package:pica_comic/foundation/page_translation/text_recognizer.dart';
import 'package:pica_comic/foundation/page_translation/translation_settings.dart';

// Runs the real models on the sample page (both legacy and bubble-first
// pipelines), and optionally compares the Dart bubble-first pipeline against
// reference JSON outputs. Needs a desktop build of ONNX Runtime and model
// files, neither of which is in the repository:
//
//   PICA_ORT_LIB=/path/to/libonnxruntime.dylib \
//   PICA_OCR_MODELS=/path/to/models \
//   flutter test test/page_translation_ocr_test.dart
//
// The models directory holds bubble.onnx, det6.onnx, rec_zh.onnx, dict_zh.txt
// (and det.onnx for the legacy pipeline test). Set PICA_OCR_PAGES to a
// directory containing page PNG/JPG files alongside their reference JSON files
// to run the manual comparison printout.
void main() {
  final lib = Platform.environment['PICA_ORT_LIB'];
  final models = Platform.environment['PICA_OCR_MODELS'];
  final pagesDir = Platform.environment['PICA_OCR_PAGES'];
  final skip = lib == null || models == null
      ? 'set PICA_ORT_LIB and PICA_OCR_MODELS to run'
      : null;

  RgbaImage loadImage(String path) {
    final decoded = img.decodeImage(File(path).readAsBytesSync())!;
    final rgba = decoded.convert(numChannels: 4);
    return RgbaImage(
        rgba.width, rgba.height, rgba.getBytes(order: img.ChannelOrder.rgba));
  }

  void expectSamplePageText(List<TextBlock> blocks) {
    final text = blocks.map((b) => b.text.toUpperCase()).join('\n');
    expect(text, contains('WHAT ARE YOU'));
    expect(text, contains('DOING HERE'));
    expect(text, contains('今天天气真好'));
    expect(text, contains('我们去散步吧'));
    expect(text, contains('LATER THAT DAY'));
    // Vertical Japanese columns.
    expect(text, contains('こんにちは'));
    expect(text, contains('元気ですか'));
  }

  test('legacy pipeline reads the sample page', () {
    OrtRuntime.libraryPath = lib;
    final engine = OcrEngine(OcrModelPaths(
      detector: '$models/det.onnx',
      recognizer: '$models/rec_zh.onnx',
      dictionary: '$models/dict_zh.txt',
    ));
    addTearDown(engine.close);

    final page = loadImage('test/fixtures/page_translation/sample_page.png');
    final watch = Stopwatch()..start();
    final blocks = engine.read(page);
    // ignore: avoid_print
    print('legacy: ${blocks.length} blocks in ${watch.elapsedMilliseconds} ms');
    for (final block in blocks) {
      // ignore: avoid_print
      print('  ${block.rect} vertical=${block.vertical} "${block.text}"');
    }
    expectSamplePageText(blocks);
  }, skip: skip);

  test('new bubble-first pipeline reads the sample page', () {
    OrtRuntime.libraryPath = lib;
    final engine = OcrEngine(OcrModelPaths(
      detector: '$models/det6.onnx',
      recognizer: '$models/rec_zh.onnx',
      dictionary: '$models/dict_zh.txt',
      bubbleDetector: '$models/bubble.onnx',
    ));
    addTearDown(engine.close);

    final page = loadImage('test/fixtures/page_translation/sample_page.png');
    final watch = Stopwatch()..start();
    final blocks = engine.read(page);
    // ignore: avoid_print
    print('new: ${blocks.length} blocks in ${watch.elapsedMilliseconds} ms');
    for (final block in blocks) {
      // ignore: avoid_print
      print('  ${block.rect} bubble=${block.bubble} '
          'vertical=${block.vertical} lines=${block.lines.length} "${block.text}"');
    }
    expect(engine.takeWarning(), isNull);
    expectSamplePageText(blocks);
    expect(blocks.any((b) => b.bubble != null), isTrue);
  }, skip: skip);

  final skipCompare = lib == null || models == null || pagesDir == null
      ? 'set PICA_ORT_LIB, PICA_OCR_MODELS and PICA_OCR_PAGES to run'
      : null;

  test('compares new pipeline against reference JSON outputs', () {
    OrtRuntime.libraryPath = lib;
    final engine = OcrEngine(OcrModelPaths(
      detector: '$models/det6.onnx',
      recognizer: '$models/rec_zh.onnx',
      dictionary: '$models/dict_zh.txt',
      bubbleDetector: '$models/bubble.onnx',
    ));
    addTearDown(engine.close);

    final entries = Directory(pagesDir!).listSync().whereType<File>().where(
      (f) {
        final lower = f.path.toLowerCase();
        return lower.endsWith('.png') ||
            lower.endsWith('.jpg') ||
            lower.endsWith('.jpeg');
      },
    ).toList()
      ..sort((a, b) => a.path.compareTo(b.path));

    var totalRef = 0;
    var totalDart = 0;
    for (final imgFile in entries) {
      final name = imgFile.uri.pathSegments.last;
      final stem = name.replaceFirst(RegExp(r'\.[^.]+$'), '');
      final jsonFile = File('${imgFile.parent.path}/$stem.json');
      if (!jsonFile.existsSync()) continue;

      final payload =
          jsonDecode(jsonFile.readAsStringSync()) as Map<String, dynamic>;
      final refV6 = payload['new_v6t'] as Map<String, dynamic>;
      final refBlocks = [
        for (final b in refV6['blocks'] as List)
          if ((b as Map)['dropped'] == false) b,
      ];

      final watch = Stopwatch()..start();
      final page = loadImage(imgFile.path);
      final dartBlocks = engine.read(page);
      final ms = watch.elapsedMilliseconds;

      totalRef += refBlocks.length;
      totalDart += dartBlocks.length;

      final refTexts = [for (final b in refBlocks) b['text'] as String];
      final dartTexts = [for (final b in dartBlocks) b.text];
      final delta = dartBlocks.length - refBlocks.length;
      // ignore: avoid_print
      print('$name: ref=${refBlocks.length} dart=${dartBlocks.length} '
          '(delta=${delta >= 0 ? '+$delta' : '$delta'}, ${ms}ms)');

      if (refTexts.join('\n') != dartTexts.join('\n')) {
        final refSet = refTexts.toSet();
        final dartSet = dartTexts.toSet();
        for (final b in refBlocks) {
          final text = b['text'] as String;
          if (!dartSet.contains(text)) {
            // ignore: avoid_print
            print('  - ref only: kind=${b['kind']} bub=${b['bubble']} '
                'conf=${b['conf']} rect=${b['rect']} "$text"');
          }
        }
        for (final b in dartBlocks) {
          if (!refSet.contains(b.text)) {
            // ignore: avoid_print
            print('  + dart only: bubble=${b.bubble} '
                'rect=${b.rect.toList()} lines=${b.lines.length} "${b.text}"');
          }
        }
      }
    }
    // ignore: avoid_print
    print('TOTAL: ref=$totalRef dart=$totalDart '
        '(delta=${totalDart - totalRef})');
  }, skip: skipCompare);

  final renderDir = Platform.environment['PICA_RENDER_DIR'];
  final skipRender = lib == null || models == null || renderDir == null
      ? 'set PICA_ORT_LIB, PICA_OCR_MODELS and PICA_RENDER_DIR to run'
      : null;

  test('renders old vs new comparison PNGs for real pages', () async {
    TestWidgetsFlutterBinding.ensureInitialized();
    const testFontFamily = 'PicaTestNotoSC';
    final fontBytes =
        await File('fonts/NotoSansSC-Regular.ttf').readAsBytes();
    final loader = FontLoader(testFontFamily)
      ..addFont(Future.value(ByteData.sublistView(fontBytes)));
    await loader.load();

    OrtRuntime.libraryPath = lib;
    final engine = OcrEngine(OcrModelPaths(
      detector: '$models/det6.onnx',
      recognizer: '$models/rec_zh.onnx',
      dictionary: '$models/dict_zh.txt',
      bubbleDetector: '$models/bubble.onnx',
    ));
    addTearDown(engine.close);

    final runtime = OrtRuntime.open();
    final reReader = TextRecognizer(
      runtime.openSession('$models/rec_zh.onnx', threads: 2),
      File('$models/dict_zh.txt').readAsLinesSync(),
    );
    addTearDown(reReader.close);

    bool containsKana(String s) {
      for (final r in s.runes) {
        if ((r >= 0x3041 && r <= 0x3096) ||
            (r >= 0x30A1 && r <= 0x30FA) ||
            (r >= 0x31F0 && r <= 0x31FF)) {
          return true;
        }
      }
      return false;
    }

    final dumpOcr = Platform.environment['PICA_RENDER_DUMP_OCR'] == '1';
    final preferLineBacking =
        Platform.environment['PICA_RENDER_LINE_BACKING'] == '1';
    final onlyPages = Platform.environment['PICA_RENDER_ONLY']
        ?.split(',')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toSet();
    final entries = Directory(renderDir!).listSync().whereType<File>().where(
      (f) {
        final name = f.uri.pathSegments.last.toLowerCase();
        if (!name.endsWith('.png') ||
            name.endsWith('.old.png') ||
            name.endsWith('.new.png') ||
            name.endsWith('.linebg.png')) {
          return false;
        }
        if (onlyPages != null && onlyPages.isNotEmpty) {
          final stem =
              f.uri.pathSegments.last.replaceFirst(RegExp(r'\.[^.]+$'), '');
          return onlyPages.contains(stem);
        }
        return true;
      },
    ).toList()
      ..sort((a, b) => a.path.compareTo(b.path));

    for (final imgFile in entries) {
      final name = imgFile.uri.pathSegments.last;
      final stem = name.replaceFirst(RegExp(r'\.[^.]+$'), '');
      final zhFile = File('${imgFile.parent.path}/$stem.zh.json');

      final rawBytes = imgFile.readAsBytesSync();
      final decoded = await decodePage(rawBytes);
      try {
        final ocrBlocks = engine.read(decoded.rgba);
        if (!zhFile.existsSync()) {
          if (dumpOcr) {
            final ocrOut = File('${imgFile.parent.path}/$stem.ocr.json');
            ocrOut.writeAsStringSync(const JsonEncoder.withIndent('  ').convert([
              for (var i = 0; i < ocrBlocks.length; i++)
                {
                  'index': i,
                  'rect': ocrBlocks[i].rect.toList(),
                  'bubble': ocrBlocks[i].bubble?.toList(),
                  'vertical': ocrBlocks[i].vertical,
                  'lines': ocrBlocks[i].lines.length,
                  'text': ocrBlocks[i].text,
                },
            ]));
            // ignore: avoid_print
            print('$name: dumped ${ocrBlocks.length} OCR blocks');
          } else {
            // ignore: avoid_print
            print('$name: skipped (missing $stem.zh.json)');
          }
          continue;
        }

        final zhList = (jsonDecode(zhFile.readAsStringSync()) as List)
            .map((e) => e as String)
            .toList();
        expect(zhList.length, ocrBlocks.length,
            reason: '$stem.zh.json count must match OCR blocks');

        final translatedBlocks = [
          for (var i = 0; i < ocrBlocks.length; i++)
            TranslatedBlock(
              rect: ocrBlocks[i].rect,
              lineRects: [for (var l in ocrBlocks[i].lines) l.rect],
              original: ocrBlocks[i].text,
              translation: zhList[i],
              vertical: ocrBlocks[i].vertical,
              background: ocrBlocks[i].background,
              foreground: ocrBlocks[i].foreground,
              bubble: ocrBlocks[i].bubble,
            ),
        ];

        final oldTiming = RenderTiming();
        final oldBytes = await renderTranslatedPage(
          decoded.image,
          translatedBlocks,
          rgba: decoded.rgba,
          mode: TranslationLetteringMode.cover,
          orientation: TranslationOrientation.followOriginal,
          targetLanguageCode: 'zh',
          fontFamily: testFontFamily,
          timing: oldTiming,
        );
        File('${imgFile.parent.path}/$stem.old.png').writeAsBytesSync(oldBytes);

        final newTiming = RenderTiming();
        final newBytes = await renderTranslatedPage(
          decoded.image,
          translatedBlocks,
          rgba: decoded.rgba,
          mode: TranslationLetteringMode.erase,
          orientation: TranslationOrientation.followOriginal,
          targetLanguageCode: 'zh',
          fontFamily: testFontFamily,
          timing: newTiming,
          preferLineBackingOnSmear: preferLineBacking,
        );
        final outSuffix = preferLineBacking ? '.linebg.png' : '.new.png';
        File('${imgFile.parent.path}/$stem$outSuffix')
            .writeAsBytesSync(newBytes);

        // Automated post-render verification: re-read each translated block
        // location with the recognizer and report any remaining Japanese kana
        // (Chinese translations should not leave source kana readable).
        final reDecoded = await decodePage(newBytes);
        final kanaHits = <String>[];
        try {
          for (var i = 0; i < translatedBlocks.length; i++) {
            final b = translatedBlocks[i];
            if (b.translation.trim().isEmpty) continue;
            final boxes =
                b.lineRects.isNotEmpty ? b.lineRects : [b.rect];
            for (final box in boxes) {
              final read = reReader.read(reDecoded.rgba, box);
              if (containsKana(read.text)) {
                kanaHits.add(
                    'block[$i] line=${box.toList()} read="${read.text}" (orig="${b.original}" zh="${b.translation}")');
              }
            }
          }
        } finally {
          reDecoded.dispose();
        }

        // ignore: avoid_print
        print('$name: blocks=${translatedBlocks.length} '
            'old=${oldTiming.encodeMs}ms '
            'new(erase=${newTiming.eraseMs}ms layout=${newTiming.layoutMs}ms encode=${newTiming.encodeMs}ms)'
            '${kanaHits.isEmpty ? '' : ' KANA_HITS=${kanaHits.length}'}');
        for (final hit in kanaHits) {
          // ignore: avoid_print
          print('  [KANA] $hit');
        }
      } finally {
        decoded.dispose();
      }
    }
  }, skip: skipRender, timeout: const Timeout(Duration(minutes: 5)));
}
