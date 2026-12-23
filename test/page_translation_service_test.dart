import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/foundation/cache_manager.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/foundation/page_translation/model_store.dart';
import 'package:pica_comic/foundation/page_translation/ocr_engine.dart';
import 'package:pica_comic/foundation/page_translation/ocr_types.dart';
import 'package:pica_comic/foundation/page_translation/page_renderer.dart';
import 'package:pica_comic/foundation/page_translation/page_translation_service.dart';
import 'package:pica_comic/foundation/page_translation/translation_settings.dart';
import 'package:pica_comic/foundation/page_translation/translation_store.dart';
import 'package:pica_comic/foundation/page_translation/translator.dart';

import 'support/fake_http.dart';

class _InstalledModels extends ModelStore {
  _InstalledModels(super.directory);

  bool installed = true;

  @override
  bool get isInstalled => installed;
}

// The whole path of one page except the models: the recognized text is
// supplied by the test, the translation service is faked, decoding and
// drawing are real.
void main() {
  final http = useFakeHttp();
  late Directory root;
  late TranslationSettings settings;
  late _InstalledModels models;
  late PageTranslationService service;
  late List<OcrBlock> recognized;
  var ocrRuns = 0;
  final page = File('test/fixtures/page_translation/sample_page.png')
      .readAsBytesSync();

  OcrBlock block(List<int> rect, String text, {bool vertical = false}) =>
      OcrBlock(
        rect: PixelRect.fromList(rect),
        lineRects: [PixelRect.fromList(rect)],
        text: text,
        vertical: vertical,
        background: 0xFFFFFF,
        foreground: 0x0A0A0A,
      );

  void answerWith(List<String> translations) {
    http.text('llm.example/v1/chat/completions', jsonEncode({
      'choices': [
        {
          'message': {
            'content': jsonEncode({'translations': translations}),
          },
        },
      ],
    }));
  }

  int requests() =>
      http.urls.where((url) => url.contains('llm.example')).length;

  setUp(() {
    root = Directory.systemTemp.createTempSync('pica_translation_test');
    settings = TranslationSettings(File('${root.path}/settings.json'))
      ..saveProvider(const TranslatorProvider(
        id: 'p1',
        name: 'test',
        kind: TranslatorKind.openai,
        url: 'https://llm.example/v1',
        key: 'k',
        model: 'm',
      ));
    models = _InstalledModels('${root.path}/models');
    recognized = [
      block([119, 130, 385, 212], 'WHAT ARE YOU DOING HERE?'),
      block([441, 421, 669, 515], '今天天气真好我们去散步吧'),
      block([490, 730, 730, 756], 'LATER THAT DAY'),
    ];
    ocrRuns = 0;
    PageTranslationService.isSupported = true;
    service = PageTranslationService(
      settings: settings,
      models: models,
      store: TranslationStore('${root.path}/store.db'),
      readText: (page, paths) async {
        ocrRuns++;
        return recognized;
      },
    );
  });

  tearDown(() {
    service.store.close();
    root.deleteSync(recursive: true);
  });

  Future<ui.Image> decode(Uint8List bytes) async {
    final codec = await ui.instantiateImageCodec(bytes);
    return (await codec.getNextFrame()).image;
  }

  test('a page is recognized, translated, drawn and kept', () async {
    answerWith(['你在这里做什么？', '当天晚些时候']);
    final before = requests();
    final result = await service.translate(page, 'comic/1/0');

    // Only the text that is not Chinese already was sent.
    final sent = jsonDecode(
        (http.requests.last.data as Map)['messages'][1]['content'] as String);
    expect(sent, {
      'lines': ['WHAT ARE YOU DOING HERE?', 'LATER THAT DAY'],
    });
    expect(requests() - before, 1);

    // A different image of the same size.
    expect(result, isNot(page));
    final image = await decode(result);
    expect([image.width, image.height], [800, 1100]);

    expect(service.statusOf('comic/1/0')!.state, PageTranslationState.done);
    final stored = service.store.get(service.keyFor('comic/1/0'))!;
    expect(stored.blocks.map((b) => b.translation), ['你在这里做什么？', '当天晚些时候']);
    expect(stored.blocks.first.original, 'WHAT ARE YOU DOING HERE?');

    // Showing the page again costs nothing.
    final again = await service.translate(page, 'comic/1/0');
    expect(again, result);
    expect(requests() - before, 1);
    expect(ocrRuns, 1);
  });

  test('the drawn page is rebuilt from the kept text when the image is gone',
      () async {
    answerWith(['甲', '乙']);
    final first = await service.translate(page, 'comic/1/1');
    final before = requests();
    await CacheManager().delete(service.renderKeyFor('comic/1/1'));
    final second = await service.translate(page, 'comic/1/1');
    expect(second, first);
    expect(requests(), before);
    expect(ocrRuns, 1);
  });

  test('a page with nothing to translate is shown as it is, and remembered',
      () async {
    recognized = [block([441, 421, 669, 515], '今天天气真好我们去散步吧')];
    final before = requests();
    expect(await service.translate(page, 'comic/1/2'), page);
    expect(service.statusOf('comic/1/2')!.state, PageTranslationState.noText);
    expect(await service.translate(page, 'comic/1/2'), page);
    expect(requests(), before);
    expect(ocrRuns, 1);
  });

  test('another target language is another translation', () async {
    answerWith(['甲', '乙']);
    await service.translate(page, 'comic/1/3');
    settings.setTarget('ja');
    // For Japanese the Chinese bubble is translated too.
    answerWith(['一', '二', '三']);
    await service.translate(page, 'comic/1/3');
    expect(ocrRuns, 2);
    expect(service.store.get(service.keyFor('comic/1/3'))!.blocks, hasLength(3));
    expect(service.store.count, 2);
  });

  group('in the reader', () {
    Stream<DownloadProgress> source() async* {
      yield const DownloadProgress(0, 100, 'u', '');
      yield const DownloadProgress(500, 1000, 'u', '');
      yield DownloadProgress(page.length, page.length, 'u', '', page, 'png');
    }

    test('loading progress passes through, then the translated page', () async {
      answerWith(['甲', '乙']);
      final events = await service.wrap(source(), 'comic/2/0').toList();
      expect(events.where((e) => e.finished), hasLength(1));
      expect(events.first.currentBytes, 0);
      expect(events.last.finished, isTrue);
      expect(events.last.data, isNot(page));
      expect(service.hasFailures, isFalse);
    });

    test('a failed translation shows the original and says why', () async {
      http.on('llm.example/v1/chat/completions', (_) => FakeResponse(
          '{"error":{"message":"Incorrect API key"}}', status: 401));
      final events = await service.wrap(source(), 'comic/2/1').toList();
      expect(events.last.finished, isTrue);
      expect(events.last.data, page);
      final status = service.statusOf('comic/2/1')!;
      expect(status.state, PageTranslationState.failed);
      expect(status.message,
          '${PageTranslationService.keyRejected}HTTP 401: Incorrect API key');
      // A batch stops at once on it instead of failing every page.
      expect(PageTranslationService.isKeyRejected(status.message), isTrue);
      expect(service.hasFailures, isTrue);

      // Nothing was kept, so fixing the key is enough to try again.
      expect(service.store.get(service.keyFor('comic/2/1')), isNull);
      answerWith(['甲', '乙']);
      final retry = await service.wrap(source(), 'comic/2/1').toList();
      expect(retry.last.data, isNot(page));
      expect(service.statusOf('comic/2/1')!.state, PageTranslationState.done);
    });

    test('a refusal is a failure of that page only', () async {
      http.text('llm.example/v1/chat/completions', jsonEncode({
        'choices': [
          {'finish_reason': 'content_filter', 'message': {'content': ''}},
        ],
      }));
      final events = await service.wrap(source(), 'comic/2/2').toList();
      expect(events.last.data, page);
      expect(service.statusOf('comic/2/2')!.state, PageTranslationState.failed);
    });

    test('a page translated ahead of the reader is ready when it is shown',
        () async {
      answerWith(['甲', '乙']);
      expect(await service.translateInBackground(source(), 'comic/3/0'),
          isNull);
      final before = requests();
      final events = await service.wrap(source(), 'comic/3/0').toList();
      expect(events.last.data, isNot(page));
      expect(requests(), before);
      expect(ocrRuns, 1);
    });

    test('translating ahead reports why a page failed', () async {
      http.on('llm.example/v1/chat/completions', (_) => FakeResponse(
          '{"error":{"message":"Incorrect API key"}}', status: 401));
      expect(await service.translateInBackground(source(), 'comic/3/1'),
          '${PageTranslationService.keyRejected}HTTP 401: Incorrect API key');

      Stream<DownloadProgress> broken() async* {
        yield const DownloadProgress(0, 100, 'u', '');
        throw Exception('connection reset');
      }

      expect(await service.translateInBackground(broken(), 'comic/3/2'),
          contains('connection reset'));
    });

    test('redoing a page translates it again', () async {
      answerWith(['甲', '乙']);
      await service.translate(page, 'comic/2/3');
      await service.redo(['comic/2/3']);
      expect(service.statusOf('comic/2/3'), isNull);
      answerWith(['丙', '丁']);
      await service.translate(page, 'comic/2/3');
      expect(ocrRuns, 2);
      expect(
          service.store
              .get(service.keyFor('comic/2/3'))!
              .blocks
              .map((b) => b.translation),
          ['丙', '丁']);
      // Done: it is not translated once more.
      await service.translate(page, 'comic/2/3');
      expect(ocrRuns, 2);
    });

    Iterable<String> kept(String pageKey) => service.store
        .get(service.keyFor(pageKey))!
        .blocks
        .map((b) => b.translation);

    test('a page that fails to be redone keeps its translation', () async {
      const key = 'comic@1@0';
      answerWith(['甲', '乙']);
      final old = await service.translate(page, key);
      await service.redo([key]);
      http.on('llm.example/v1/chat/completions',
          (_) => FakeResponse('no quota', status: 429));
      expect(await service.translateInBackground(source(), key), isNotNull);
      expect(service.statusOf(key)!.state, PageTranslationState.failed);
      expect(kept(key), ['甲', '乙']);
      // Shown with the translation it has, not as the original.
      final shown = await service.translate(page, key);
      expect(shown, old);

      // Trying again still asks the service.
      answerWith(['丙', '丁']);
      expect(await service.translateInBackground(source(), key), isNull);
      expect(kept(key), ['丙', '丁']);
    });

    test('a page that failed to be redone is not paid for again when shown',
        () async {
      const key = 'comic@4@0';
      answerWith(['甲', '乙']);
      await service.translate(page, key);
      await service.redo([key]);
      http.on('llm.example/v1/chat/completions',
          (_) => FakeResponse('no quota', status: 429));
      await service.translate(page, key);
      expect(service.statusOf(key)!.state, PageTranslationState.failed);
      final before = requests();
      final runs = ocrRuns;
      await service.translate(page, key);
      await service.translate(page, key);
      expect(requests(), before);
      expect(ocrRuns, runs);

      // Given up: starting the chapter again does not redo it either.
      service.stopRedo('comic@4@');
      expect(await service.translateInBackground(source(), key), isNull);
      expect(requests(), before);
      expect(kept(key), ['甲', '乙']);
    });

    test('redoing a chapter covers all its pages, and can be given up',
        () async {
      const keys = ['comic@3@0', 'comic@3@1', 'comic@3@2'];
      answerWith(['甲', '乙']);
      for (final key in keys) {
        await service.translate(page, key);
      }
      expect(ocrRuns, 3);
      await service.redo(keys);
      answerWith(['丙', '丁']);
      expect(await service.translateInBackground(source(), keys[0]), isNull);
      expect(ocrRuns, 4);
      // Cancelled after the first page: the others are only drawn again.
      service.stopRedo('comic@3@');
      for (final key in keys.skip(1)) {
        expect(await service.translateInBackground(source(), key), isNull);
      }
      expect(ocrRuns, 4);
      expect(kept(keys[0]), ['丙', '丁']);
      expect(kept(keys[1]), ['甲', '乙']);
    });

    test('a drawing of the old translation still going on is not kept',
        () async {
      const key = 'comic@2@0';
      answerWith(['甲', '乙']);
      await service.translate(page, key);
      await CacheManager().delete(service.renderKeyFor(key));
      final drawing = service.translate(page, key);
      await service.redo([key]);
      // Other lengths: the test font draws every character as the same box.
      answerWith(['丙丙丙', '丁丁丁丁']);
      await Future.wait([drawing, service.translate(page, key)]);
      expect(ocrRuns, 2);
      expect(kept(key), ['丙丙丙', '丁丁丁丁']);
      final shown = await service.translate(page, key);
      expect(shown, isNot(await drawing));
    });
  });

  group('what stands in the way', () {
    test('in order: platform, models, service', () {
      expect(service.problem, isNull);
      settings.removeProvider('p1');
      expect(service.problem, TranslationProblem.noProvider);
      models.installed = false;
      expect(service.problem, TranslationProblem.modelsMissing);
      PageTranslationService.isSupported = false;
      expect(service.problem, TranslationProblem.unsupported);
    });

    test('a service that is not filled in does not count', () {
      settings.saveProvider(const TranslatorProvider(
          id: 'p1', name: 'x', kind: TranslatorKind.anthropic, model: 'm'));
      expect(service.problem, TranslationProblem.noProvider);
    });
  });

  group('skipping text already in the target language', () {
    test('scripts', () {
      expect(scriptOf('今天天气真好'), TextScript.chinese);
      expect(scriptOf('元気ですか'), TextScript.japanese);
      expect(scriptOf('カタカナ'), TextScript.japanese);
      expect(scriptOf('안녕하세요'), TextScript.korean);
      expect(scriptOf('Hello there'), TextScript.latin);
      expect(scriptOf('OK 走吧'), TextScript.chinese);
      expect(scriptOf('?!…'), TextScript.other);
    });

    test('by target', () {
      final zh = TargetLanguage.of('zh'), en = TargetLanguage.of('en');
      expect(alreadyIn('今天天气真好', zh), isTrue);
      expect(alreadyIn('今天天气真好', TargetLanguage.of('zh-TW')), isTrue);
      expect(alreadyIn('元気ですか', zh), isFalse);
      expect(alreadyIn('元気ですか', TargetLanguage.of('ja')), isTrue);
      // Latin script may be any language, so it is always sent.
      expect(alreadyIn('Bonjour', en), isFalse);
    });
  });

  group('fitting a translation into its bubble', () {
    TranslatedBlock translated(List<int> rect, String text) => TranslatedBlock(
          rect: PixelRect.fromList(rect),
          lineRects: [
            PixelRect(rect[0], rect[1], rect[2], rect[1] + 40),
            PixelRect(rect[0], rect[1] + 45, rect[2], rect[1] + 85),
          ],
          original: 'x',
          translation: text,
          vertical: false,
          background: 0xFFFFFF,
          foreground: 0,
        );
    const pageSize = ui.Size(800, 1100);

    test('short text stays inside and is no larger than the lettering', () {
      final layout =
          layoutBlock(translated([100, 100, 500, 300], '你好'), pageSize);
      expect(layout.painter.height, lessThanOrEqualTo(layout.plate.height));
      expect(layout.painter.width, lessThanOrEqualTo(layout.plate.width));
      final size = layout.painter.text!.style!.fontSize!;
      expect(size, lessThanOrEqualTo(40 * 0.85 + 0.01));
      expect(size, greaterThan(20));
      // The plate covers the original lettering.
      expect(layout.plate.left, lessThanOrEqualTo(100));
      expect(layout.plate.bottom, greaterThanOrEqualTo(300));
    });

    test('long text gets smaller type', () {
      final short = layoutBlock(translated([100, 100, 400, 190], '好'), pageSize);
      final long = layoutBlock(
          translated([100, 100, 400, 190], '这是一段比较长的译文' * 4), pageSize);
      expect(long.painter.text!.style!.fontSize!,
          lessThan(short.painter.text!.style!.fontSize!));
      expect(long.painter.height, lessThanOrEqualTo(long.plate.height));
    });

    test('text that cannot fit grows the plate but stays on the page', () {
      final layout = layoutBlock(
          translated([100, 1000, 300, 1090], '很长很长的译文' * 30), pageSize);
      expect(layout.plate.height, greaterThan(100));
      expect(layout.plate.top, greaterThanOrEqualTo(0));
      expect(layout.plate.bottom, lessThanOrEqualTo(1100));
      expect(layout.painter.text!.style!.fontSize, 9);
    });
  });

  group('TranslatedBlock bubble field persistence and scaling', () {
    test('toJson writes bubble only when set and reads legacy records', () {
      final withBubble = TranslatedBlock(
        rect: const PixelRect(20, 30, 120, 90),
        lineRects: const [PixelRect(25, 35, 115, 60)],
        original: 'Hi',
        translation: '你好',
        vertical: false,
        background: 0xFFFFFF,
        foreground: 0x000000,
        bubble: const PixelRect(10, 15, 140, 110),
      );
      final encoded = withBubble.toJson();
      expect(encoded['bubble'], [10, 15, 140, 110]);
      final decoded = TranslatedBlock.fromJson(encoded);
      expect(decoded.bubble?.toList(), [10, 15, 140, 110]);

      final withoutBubble = TranslatedBlock(
        rect: const PixelRect(20, 30, 120, 90),
        lineRects: const [PixelRect(25, 35, 115, 60)],
        original: 'Hi',
        translation: '你好',
        vertical: false,
        background: 0xFFFFFF,
        foreground: 0x000000,
      );
      final legacyJson = withoutBubble.toJson();
      expect(legacyJson.containsKey('bubble'), isFalse);
      expect(TranslatedBlock.fromJson(legacyJson).bubble, isNull);
    });

    test('service keeps bubble in TranslationStore and scales it with page',
        () async {
      recognized = [
        OcrBlock(
          rect: const PixelRect(120, 130, 380, 210),
          lineRects: const [PixelRect(120, 130, 380, 160)],
          text: 'WHAT ARE YOU DOING?',
          vertical: false,
          background: 0xFFFFFF,
          foreground: 0x0A0A0A,
          bubble: const PixelRect(100, 100, 400, 240),
        ),
        block([490, 730, 730, 756], 'LATER THAT DAY'),
      ];
      answerWith(['你在做什么？', '当天晚些时候']);
      await service.translate(page, 'comic/bubble/0');

      final stored = service.store.get(service.keyFor('comic/bubble/0'))!;
      expect(stored.blocks, hasLength(2));
      expect(stored.blocks[0].bubble?.toList(), [100, 100, 400, 240]);
      expect(stored.blocks[1].bubble, isNull);

      final half = PageTranslationService.scaled(
        stored,
        stored.width ~/ 2,
        stored.height ~/ 2,
      );
      expect(half[0].rect.toList(), [60, 65, 190, 105]);
      expect(half[0].bubble?.toList(), [50, 50, 200, 120]);
      expect(half[1].bubble, isNull);
    });
  });

  group('render cache invalidation, settings and per-block fallback', () {
    test('legacy cached image under keyFor is redrawn without OCR or API calls',
        () async {
      // Simulate an older app version that saved translations in store and
      // cached the rendered PNG under the legacy `keyFor` cache key.
      const pageKey = 'comic/legacy/0';
      final storeKey = service.keyFor(pageKey);
      service.store.put(
        storeKey,
        StoredPage(800, 1100, [
          TranslatedBlock(
            rect: const PixelRect(119, 130, 385, 212),
            lineRects: const [PixelRect(119, 130, 385, 170)],
            original: 'WHAT ARE YOU DOING HERE?',
            translation: '你在这里做什么？',
            vertical: false,
            background: 0xFFFFFF,
            foreground: 0x0A0A0A,
            // Legacy record: no bubble box.
            bubble: null,
          ),
        ]),
      );
      final staleBytes = Uint8List.fromList([1, 2, 3, 4]);
      await CacheManager().writeCache(storeKey, staleBytes);

      final before = requests();
      final rendered = await service.translate(page, pageKey);
      expect(rendered, isNot(staleBytes));
      expect(rendered, isNot(page));
      // Neither OCR nor the translation service ran.
      expect(ocrRuns, 0);
      expect(requests(), before);

      final decoded = await decode(rendered);
      expect([decoded.width, decoded.height], [800, 1100]);
      decoded.dispose();
    });

    test('changing orientation or lettering mode redraws without OCR or API calls and redo clears all variants',
        () async {
      const pageKey = 'comic/settings/0';
      recognized = [
        OcrBlock(
          rect: const PixelRect(119, 130, 385, 212),
          lineRects: const [PixelRect(119, 130, 385, 170)],
          text: 'WHAT ARE YOU DOING HERE?',
          vertical: true,
          background: 0xFFFFFF,
          foreground: 0x0A0A0A,
          bubble: const PixelRect(95, 105, 410, 240),
        ),
      ];
      answerWith(['你在这里做什么？']);

      final before = requests();
      final eraseAuto = await service.translate(page, pageKey);
      expect(ocrRuns, 1);
      expect(requests() - before, 1);

      // Switch to cover mode: redrawn from stored text, no OCR or API call.
      settings.setLetteringMode(TranslationLetteringMode.cover);
      final coverAuto = await service.translate(page, pageKey);
      expect(coverAuto, isNot(eraseAuto));
      expect(ocrRuns, 1);
      expect(requests() - before, 1);

      // Switch orientation to always horizontal: redrawn again, no OCR or API.
      settings.setLetteringMode(TranslationLetteringMode.erase);
      settings.setOrientation(TranslationOrientation.horizontal);
      final eraseHoriz = await service.translate(page, pageKey);
      expect(ocrRuns, 1);
      expect(requests() - before, 1);
      expect(eraseHoriz, isNot(coverAuto));

      // `redo` invalidates every render variant in CacheManager.
      final keyEraseHoriz = service.renderKeyFor(pageKey);
      settings.setLetteringMode(TranslationLetteringMode.cover);
      final keyCoverHoriz = service.renderKeyFor(pageKey);
      settings.setLetteringMode(TranslationLetteringMode.erase);
      settings.setOrientation(TranslationOrientation.followOriginal);
      final keyEraseAuto = service.renderKeyFor(pageKey);

      await service.redo([pageKey]);
      expect(await CacheManager().findCache(keyEraseAuto), isNull);
      expect(await CacheManager().findCache(keyEraseHoriz), isNull);
      expect(await CacheManager().findCache(keyCoverHoriz), isNull);
    });

    test('changing layout settings mid-translation reuses the in-flight OCR and API call',
        () async {
      const pageKey = 'comic/dedup/0';
      final gate = Completer<void>();
      var gatedOcr = 0;
      final gatedService = PageTranslationService(
        settings: settings,
        models: models,
        store: service.store,
        readText: (_, __) async {
          gatedOcr++;
          await gate.future;
          return [
            OcrBlock(
              rect: const PixelRect(119, 130, 385, 212),
              lineRects: const [PixelRect(119, 130, 385, 170)],
              text: 'WHAT ARE YOU DOING HERE?',
              vertical: true,
              background: 0xFFFFFF,
              foreground: 0x0A0A0A,
              bubble: const PixelRect(95, 105, 410, 240),
            ),
          ];
        },
      );
      answerWith(['你在这里做什么？']);
      final before = requests();

      // Start translation in erase + followOriginal mode (pauses at `gate`).
      final first = gatedService.translate(page, pageKey);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      // User changes lettering mode while OCR/translation is still running.
      settings.setLetteringMode(TranslationLetteringMode.cover);
      final second = gatedService.translate(page, pageKey);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      gate.complete();
      final results = await Future.wait([first, second]);
      expect(results[0], isNotEmpty);
      expect(results[1], isNotEmpty);
      expect(results[0], isNot(results[1]));
      // OCR and the paid translation API ran only once for this page.
      expect(gatedOcr, 1);
      expect(requests() - before, 1);
    });

    test('renders both legacy records (no bubble) and bubble records', () async {
      final decoded = await decodePage(page);
      addTearDown(decoded.dispose);
      final blocks = [
        TranslatedBlock(
          rect: const PixelRect(119, 130, 385, 212),
          lineRects: const [PixelRect(119, 130, 385, 170)],
          original: 'WHAT ARE YOU DOING HERE?',
          translation: '你在这里做什么？',
          vertical: false,
          background: 0xFFFFFF,
          foreground: 0x0A0A0A,
          bubble: null,
        ),
        TranslatedBlock(
          rect: const PixelRect(441, 421, 669, 515),
          lineRects: const [PixelRect(441, 421, 669, 465)],
          original: 'HELLO',
          translation: '你好世界！',
          vertical: false,
          background: 0xFFFFFF,
          foreground: 0x0A0A0A,
          bubble: const PixelRect(410, 390, 700, 545),
        ),
      ];
      final out = await renderTranslatedPage(
        decoded.image,
        blocks,
        rgba: decoded.rgba,
        mode: TranslationLetteringMode.erase,
      );
      expect(out, isNotEmpty);
      final img = await decode(out);
      expect([img.width, img.height], [800, 1100]);
      img.dispose();
    });

    test('a single failing block falls back to cover without failing the page',
        () async {
      final decoded = await decodePage(page);
      addTearDown(decoded.dispose);
      final blocks = [
        TranslatedBlock(
          rect: const PixelRect(119, 130, 385, 212),
          lineRects: const [PixelRect(119, 130, 385, 170)],
          original: 'A',
          translation: '第一块',
          vertical: false,
          background: 0xFFFFFF,
          foreground: 0x0A0A0A,
          bubble: const PixelRect(95, 105, 410, 240),
        ),
        TranslatedBlock(
          rect: const PixelRect(441, 421, 669, 515),
          lineRects: const [PixelRect(441, 421, 669, 465)],
          original: 'B',
          translation: '第二块',
          vertical: false,
          background: 0xFFFFFF,
          foreground: 0x0A0A0A,
          bubble: const PixelRect(410, 390, 700, 545),
        ),
      ];

      final drawn = <int>[];
      final withFailure = await renderTranslatedPage(
        decoded.image,
        blocks,
        rgba: decoded.rgba,
        mode: TranslationLetteringMode.erase,
        beforeDrawBlock: (index, _) {
          drawn.add(index);
          if (index == 0) throw StateError('simulated block error');
        },
      );
      expect(drawn, [0, 1]);
      expect(withFailure, isNotEmpty);
      final img = await decode(withFailure);
      expect([img.width, img.height], [800, 1100]);
      img.dispose();
    });
  });
}
