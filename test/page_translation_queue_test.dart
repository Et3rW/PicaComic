import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/foundation/cache_manager.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/foundation/page_translation/comic_translation_queue.dart';
import 'package:pica_comic/foundation/page_translation/model_store.dart';
import 'package:pica_comic/foundation/page_translation/ocr_engine.dart';
import 'package:pica_comic/foundation/page_translation/ocr_types.dart';
import 'package:pica_comic/foundation/page_translation/page_translation_service.dart';
import 'package:pica_comic/foundation/page_translation/translation_settings.dart';
import 'package:pica_comic/foundation/page_translation/translation_store.dart';
import 'package:pica_comic/foundation/page_translation/translation_tasks.dart';
import 'package:pica_comic/foundation/page_translation/translator.dart';

import 'support/fake_http.dart';

class _InstalledModels extends ModelStore {
  _InstalledModels(super.directory);

  bool installed = true;

  @override
  bool get isInstalled => installed;
}

class _FakeComicSource implements ComicTranslationSource {
  _FakeComicSource({
    required this.comicKey,
    required this.title,
    required this.chapterPages,
    required this.imageBytes,
    this.failingChapters = const {},
    this.onLoadChapter,
    this.onLoadImage,
  });

  @override
  final String comicKey;

  @override
  final String title;

  final Map<int, int> chapterPages;
  final Uint8List imageBytes;
  final Set<int> failingChapters;
  final Future<void> Function(int ep)? onLoadChapter;
  final void Function(int ep, int page)? onLoadImage;

  @override
  List<int> get chapters => chapterPages.keys.toList()..sort();

  @override
  String? chapterName(int ep) => 'Ep $ep';

  @override
  Future<List<String>> loadChapter(int ep) async {
    if (onLoadChapter != null) await onLoadChapter!(ep);
    if (failingChapters.contains(ep)) {
      throw Exception('chapter $ep load failed');
    }
    return List.filled(chapterPages[ep] ?? 0, 'https://img.example/$comicKey/$ep');
  }

  @override
  Stream<DownloadProgress> loadImage(int ep, int page, String url) async* {
    onLoadImage?.call(ep, page);
    yield DownloadProgress(
      imageBytes.length,
      imageBytes.length,
      url,
      '',
      imageBytes,
      'png',
    );
  }
}

void main() {
  final http = useFakeHttp();
  final samplePage = File('test/fixtures/page_translation/sample_page.png')
      .readAsBytesSync();

  late Directory root;
  late TranslationSettings settings;
  late _InstalledModels models;
  late TranslationStore store;
  late PageTranslationService service;
  late TranslationTasks tasks;
  late File queueFile;

  OcrBlock block(String text) => OcrBlock(
        rect: const PixelRect(119, 130, 385, 212),
        lineRects: const [PixelRect(119, 130, 385, 170)],
        text: text,
        vertical: false,
        background: 0xFFFFFF,
        foreground: 0x0A0A0A,
      );

  void answerOk() {
    http.on('llm.example/v1/chat/completions', (req) {
      final msg = (req.data as Map)['messages'][1]['content'] as String;
      final pages = (jsonDecode(msg) as Map)['pages'] as List;
      return FakeResponse(jsonEncode({
        'choices': [
          {
            'message': {
              'content': jsonEncode({
                'pages': [
                  for (final p in pages)
                    [for (final l in p as List) '译:$l'],
                ],
              }),
            },
          },
        ],
      }));
    });
  }

  Future<void> until(bool Function() done, {int maxTicks = 5000}) async {
    for (var i = 0; i < maxTicks && !done(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    expect(done(), isTrue);
  }

  ComicTranslationRequest reqOf(String id, {String? title}) =>
      ComicTranslationRequest(
        comicKey: 'picacg@$id',
        title: title ?? 'Comic $id',
        descriptor: {'kind': 'fake', 'id': id},
      );

  setUp(() {
    root = Directory.systemTemp.createTempSync('pica_queue_test');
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
    store = TranslationStore('${root.path}/store.db');
    PageTranslationService.isSupported = true;
    service = PageTranslationService(
      settings: settings,
      models: models,
      store: store,
      readText: (_, __) async => [block('Hello world')],
      wait: (_) async {},
    );
    tasks = TranslationTasks();
    queueFile = File('${root.path}/translation_queue.json');
    answerOk();
  });

  tearDown(() {
    store.close();
    root.deleteSync(recursive: true);
  });

  test('runs in enqueue order respecting parallelComics limit, chapter by chapter, and fires summary once',
      () async {
    settings.setParallelComics(2);
    final started = <String>[];
    final chapterOrder = <String>[];
    final gates = <String, Completer<void>>{};
    final summaries = <ComicQueueSummary>[];
    var active = 0, maxActive = 0;

    final queue = ComicTranslationQueue(
      file: () => queueFile,
      tasks: () => tasks,
      service: () => service,
      onQueueFinished: summaries.add,
      openSource: (desc) async {
        final id = desc['id'] as String;
        started.add(id);
        active++;
        if (active > maxActive) maxActive = active;
        final gate = gates.putIfAbsent(id, Completer.new);
        await gate.future;
        active--;
        return _FakeComicSource(
          comicKey: 'picacg@$id',
          title: 'Comic $id',
          chapterPages: const {1: 1, 2: 1},
          imageBytes: samplePage,
          onLoadChapter: (ep) async => chapterOrder.add('$id:$ep'),
        );
      },
    );
    addTearDown(queue.dispose);

    expect(queue.enqueue([reqOf('c1'), reqOf('c2'), reqOf('c3')]), 3);
    await until(() => started.length == 2);
    expect(started, ['c1', 'c2']);
    expect(maxActive, 2);
    expect(queue.jobs[2].status, ComicTranslationStatus.waiting);

    gates['c1']!.complete();
    await until(() => queue.jobs[0].status == ComicTranslationStatus.done);
    // c3 starts once c1 finishes.
    await until(() => started.contains('c3'));
    expect(started, ['c1', 'c2', 'c3']);
    // Chapters of c1 ran in order 1 -> 2.
    expect(chapterOrder.where((e) => e.startsWith('c1:')), ['c1:1', 'c1:2']);
    // draw=false: text stored, no rendered PNG written to cache.
    expect(service.hasStored('picacg@c1@1@0'), isTrue);
    expect(
      await CacheManager().findCache(service.renderKeyFor('picacg@c1@1@0')),
      isNull,
    );

    gates['c2']!.complete();
    gates['c3']!.complete();
    await until(() => !queue.hasActive);
    expect(queue.jobs.every((j) => j.status == ComicTranslationStatus.done),
        isTrue);
    expect(summaries, hasLength(1));
    expect(summaries.single.succeeded, 3);
    expect(summaries.single.failed, 0);
  });

  test('already-translated pages and chapters are neither loaded nor billed',
      () async {
    // Pre-populate chapter 1 (all 2 pages) and page 0 of chapter 2.
    for (final key in [
      'picacg@skip@1@0',
      'picacg@skip@1@1',
      'picacg@skip@2@0',
    ]) {
      store.put(service.keyFor(key), StoredPage(800, 1100, const []));
    }
    final loadedImages = <String>[];
    final beforeHttp = http.requests.length;

    final queue = ComicTranslationQueue(
      file: () => queueFile,
      tasks: () => tasks,
      service: () => service,
      openSource: (_) async => _FakeComicSource(
        comicKey: 'picacg@skip',
        title: 'Skip Comic',
        chapterPages: const {1: 2, 2: 2},
        imageBytes: samplePage,
        onLoadImage: (ep, page) => loadedImages.add('$ep:$page'),
      ),
    );
    addTearDown(queue.dispose);

    queue.enqueue([reqOf('skip')]);
    await until(() => !queue.hasActive);
    expect(queue.jobs.single.status, ComicTranslationStatus.done);
    expect(queue.jobs.single.completedChapters, 2);
    // Only ep 2 page 1 was loaded and translated!
    expect(loadedImages, ['2:1']);
    expect(http.requests.length - beforeHttp, 1);
  });

  test('chapter load failure continues to next chapter, marks failed, and retry fills missing only',
      () async {
    var failEp1 = true;
    final loadedImages = <String>[];

    final queue = ComicTranslationQueue(
      file: () => queueFile,
      tasks: () => tasks,
      service: () => service,
      openSource: (_) async => _FakeComicSource(
        comicKey: 'picacg@cherr',
        title: 'Chapter Error',
        chapterPages: const {1: 1, 2: 1},
        imageBytes: samplePage,
        failingChapters: failEp1 ? const {1} : const {},
        onLoadImage: (ep, page) => loadedImages.add('$ep:$page'),
      ),
    );
    addTearDown(queue.dispose);

    queue.enqueue([reqOf('cherr')]);
    await until(() => !queue.hasActive);
    final job = queue.jobs.single;
    expect(job.status, ComicTranslationStatus.failed);
    expect(job.completedChapters, 2);
    expect(job.error, contains('chapter 1 load failed'));
    expect(loadedImages, ['2:0']);

    // Retry: chapter 2 is already stored so only chapter 1 is loaded/translated.
    failEp1 = false;
    loadedImages.clear();
    expect(queue.retry(job), isTrue);
    await until(() => !queue.hasActive);
    expect(job.status, ComicTranslationStatus.done);
    expect(loadedImages, ['1:0']);
  });

  test('consecutive failures stop only that comic; other comics continue',
      () async {
    settings.setParallelComics(2);
    http.on('llm.example/v1/chat/completions', (req) {
      final msg = (req.data as Map)['messages'][1]['content'] as String;
      final pages = (jsonDecode(msg) as Map)['pages'] as List;
      final firstLine = (pages.first as List).first as String;
      if (firstLine.contains('BAD')) {
        return FakeResponse('{"error":{"message":"bad request"}}', status: 400);
      }
      return FakeResponse(jsonEncode({
        'choices': [
          {
            'message': {
              'content': jsonEncode({
                'pages': [
                  for (final p in pages)
                    [for (final _ in p as List) '好'],
                ],
              }),
            },
          },
        ],
      }));
    });

    final ocrService = PageTranslationService(
      settings: settings,
      models: models,
      store: store,
      readText: (_, __) async => [block('GOOD')],
      wait: (_) async {},
    );
    // Use per-comic line by overriding openSource? Better: return BAD text
    // for bad comic by tagging URL / using distinct images? Even simpler:
    // test with a custom service readText that reads page bytes marker!
    final badBytes = Uint8List.fromList(samplePage);
    final goodBytes = Uint8List.fromList(samplePage);
    var badRuns = 0;
    final s2 = PageTranslationService(
      settings: settings,
      models: models,
      store: store,
      readText: (_, __) async =>
          // First 4 OCR calls are for bad comic (serial or parallel — check via
          // 1st comic running alone? Instead keep separate services? No, queue
          // shares 1 service). Let's have bad comic fail 4 pages on ep 1 via
          // HTTP 400 when badMode is true!
          [block(++badRuns <= 4 ? 'BAD' : 'GOOD')],
      wait: (_) async {},
    );
    // Keep parallel=2, serialize OCR order deterministically via openSource gate.
    final goodGate = Completer<void>();
    final queue = ComicTranslationQueue(
      file: () => queueFile,
      tasks: () => tasks,
      service: () => s2,
      openSource: (desc) async {
        final id = desc['id'] as String;
        if (id == 'good') {
          await goodGate.future;
          return _FakeComicSource(
            comicKey: 'picacg@good',
            title: 'Good',
            chapterPages: const {1: 1},
            imageBytes: goodBytes,
          );
        }
        return _FakeComicSource(
          comicKey: 'picacg@bad',
          title: 'Bad',
          chapterPages: const {1: 4, 2: 2},
          imageBytes: badBytes,
        );
      },
    );
    addTearDown(queue.dispose);
    // Avoid unused warning on ocrService.
    expect(ocrService.problem, isNull);

    queue.enqueue([reqOf('bad'), reqOf('good')]);
    await until(() => queue.jobs[0].status == ComicTranslationStatus.failed);
    goodGate.complete();
    await until(() => !queue.hasActive);

    expect(queue.jobs[0].status, ComicTranslationStatus.failed);
    expect(queue.jobs[0].error, contains('400'));
    // Chapter 2 of bad comic never ran after ep 1 hit stopReason.
    expect(queue.jobs[0].completedChapters, 0);
    expect(queue.jobs[1].status, ComicTranslationStatus.done);
  });

  test('401 invalid API key pauses the entire queue', () async {
    settings.setParallelComics(2);
    final holdSecond = Completer<void>();
    String? rejectedReason;

    http.on(
      'llm.example/v1/chat/completions',
      (_) => FakeResponse('{"error":{"message":"Invalid key"}}', status: 401),
    );

    final queue = ComicTranslationQueue(
      file: () => queueFile,
      tasks: () => tasks,
      service: () => service,
      onKeyRejected: (r) => rejectedReason = r,
      openSource: (desc) async {
        final id = desc['id'] as String;
        if (id == 'c2') {
          await holdSecond.future;
        }
        return _FakeComicSource(
          comicKey: 'picacg@$id',
          title: 'Comic $id',
          chapterPages: const {1: 1},
          imageBytes: samplePage,
        );
      },
    );
    addTearDown(queue.dispose);

    queue.enqueue([reqOf('c1'), reqOf('c2'), reqOf('c3')]);
    await until(() => queue.isPaused);
    holdSecond.complete();
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(queue.isPaused, isTrue);
    expect(rejectedReason, contains('401'));
    expect(queue.pauseReason, contains('401'));
    expect(
      queue.jobs.every((j) => j.status == ComicTranslationStatus.paused),
      isTrue,
    );
  });

  test('pauseAll, cancel stop unsent requests, and restart loads paused until resumed',
      () async {
    final ocrGate = Completer<void>();
    var firstBatch = true;
    final gatedService = PageTranslationService(
      settings: settings,
      models: models,
      store: store,
      readText: (_, __) async {
        if (firstBatch) await ocrGate.future;
        return [block('Hello')];
      },
      wait: (_) async {},
    );

    final beforeHttp = http.requests.length;
    final queue = ComicTranslationQueue(
      file: () => queueFile,
      tasks: () => tasks,
      service: () => gatedService,
      openSource: (desc) async {
        final id = desc['id'] as String;
        return _FakeComicSource(
          comicKey: 'picacg@$id',
          title: 'Comic $id',
          chapterPages: const {1: 2},
          imageBytes: samplePage,
        );
      },
    );
    addTearDown(queue.dispose);

    queue.enqueue([reqOf('p1'), reqOf('p2')]);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    queue.pauseAll();
    ocrGate.complete();
    await Future<void>.delayed(const Duration(milliseconds: 20));

    // Paused before requests left: zero API calls!
    expect(http.requests.length, beforeHttp);
    expect(queue.isPaused, isTrue);
    expect(queueFile.existsSync(), isTrue);

    // Simulate app restart with a fresh queue instance reading the same file.
    firstBatch = false;
    final restored = ComicTranslationQueue(
      file: () => queueFile,
      tasks: () => tasks,
      service: () => gatedService,
      openSource: (desc) async {
        final id = desc['id'] as String;
        return _FakeComicSource(
          comicKey: 'picacg@$id',
          title: 'Comic $id',
          chapterPages: const {1: 1},
          imageBytes: samplePage,
        );
      },
    );
    addTearDown(restored.dispose);
    restored.load();

    expect(restored.isPaused, isTrue);
    expect(restored.restoredPaused, isTrue);
    expect(restored.jobs, hasLength(2));
    expect(
      restored.jobs.every((j) => j.status == ComicTranslationStatus.paused),
      isTrue,
    );
    // Nothing ran on startup!
    expect(http.requests.length, beforeHttp);

    // Cancel p2, then resume p1.
    restored.cancel(restored.jobs[1]);
    expect(restored.jobs, hasLength(1));
    expect(restored.resumeAll(), isTrue);
    expect(restored.restoredPaused, isFalse);
    await until(() => !restored.hasActive);
    expect(restored.jobs.single.status, ComicTranslationStatus.done);
  });

  test('damaged queue file is treated as empty, and missing source fails only that job',
      () async {
    queueFile.writeAsStringSync('{not valid json!!!');
    final queue = ComicTranslationQueue(
      file: () => queueFile,
      tasks: () => tasks,
      service: () => service,
      openSource: (desc) async {
        if (desc['id'] == 'gone') throw Exception('下载记录已删除');
        return _FakeComicSource(
          comicKey: 'picacg@${desc['id']}',
          title: 'OK',
          chapterPages: const {1: 1},
          imageBytes: samplePage,
        );
      },
    );
    addTearDown(queue.dispose);

    queue.load();
    expect(queue.jobs, isEmpty);
    expect(queue.isPaused, isFalse);

    queue.enqueue([reqOf('gone'), reqOf('ok')]);
    await until(() => !queue.hasActive);
    expect(queue.jobs[0].status, ComicTranslationStatus.failed);
    expect(queue.jobs[0].error, '下载记录已删除');
    expect(queue.jobs[1].status, ComicTranslationStatus.done);
  });

  test('deduplicates active comicKey and re-queues finished/failed comicKey',
      () async {
    final gate = Completer<void>();
    final queue = ComicTranslationQueue(
      file: () => queueFile,
      tasks: () => tasks,
      service: () => service,
      openSource: (desc) async {
        await gate.future;
        return _FakeComicSource(
          comicKey: 'picacg@${desc['id']}',
          title: 'Comic',
          chapterPages: const {1: 1},
          imageBytes: samplePage,
        );
      },
    );
    addTearDown(queue.dispose);

    expect(queue.enqueue([reqOf('dup')]), 1);
    // Active duplicate is ignored.
    expect(queue.enqueue([reqOf('dup')]), 0);
    expect(queue.jobs, hasLength(1));

    gate.complete();
    await until(() => !queue.hasActive);
    expect(queue.jobs.single.status, ComicTranslationStatus.done);

    // Finished comic can be re-queued.
    expect(queue.enqueue([reqOf('dup')]), 1);
    await until(() => !queue.hasActive);
    expect(queue.jobs, hasLength(1));
    expect(queue.jobs.single.status, ComicTranslationStatus.done);
  });

  test('shares running chapter with reader, follows reader restart, and ignores reader cancelComic',
      () async {
    final gate1 = Completer<void>();
    final gate2 = Completer<void>();
    var enteredFirst = Completer<void>();

    final ocrService = PageTranslationService(
      settings: settings,
      models: models,
      store: store,
      readText: (_, __) async {
        if (!enteredFirst.isCompleted) {
          enteredFirst.complete();
          await gate1.future;
        }
        return [block('Hello')];
      },
      wait: (_) async {},
    );

    final queue = ComicTranslationQueue(
      file: () => queueFile,
      tasks: () => tasks,
      service: () => ocrService,
      openSource: (_) async => _FakeComicSource(
        comicKey: 'picacg@shared',
        title: 'Shared Comic',
        chapterPages: const {1: 1, 2: 1},
        imageBytes: samplePage,
      ),
    );
    addTearDown(queue.dispose);

    queue.enqueue([reqOf('shared')]);
    await enteredFirst.future;
    final queuedTask = tasks.find('picacg@shared', 1)!;
    expect(queuedTask.queued, isTrue);
    // Standalone list hides queued tasks.
    expect(tasks.standaloneTasks, isEmpty);

    // Reader opens the same chapter -> receives the same task, sets inReader.
    final readerTask = tasks.start(
      comicKey: 'picacg@shared',
      ep: 1,
      title: 'Shared Comic',
      pages: const [0],
      translatePage: (_) async => null,
    );
    expect(readerTask, same(queuedTask));
    readerTask.inReader = true;

    // Reader toggles translation OFF -> cancelComic skips queued task & clears inReader!
    tasks.cancelComic('picacg@shared');
    expect(queuedTask.inReader, isFalse);
    expect(queuedTask.batch.isCancelled, isFalse);

    // Reader restarts the same chapter -> queue follows the replacement task!
    final restarted = tasks.start(
      comicKey: 'picacg@shared',
      ep: 1,
      title: 'Shared Comic',
      pages: const [0],
      restart: true,
      translatePage: (p) async {
        await gate2.future;
        store.put(
            ocrService.keyFor('picacg@shared@1@$p'), StoredPage(10, 10, const []));
        return null;
      },
    );
    expect(restarted, isNot(same(queuedTask)));
    expect(restarted.queued, isTrue);
    expect(queuedTask.replacedBy, same(restarted));

    gate1.complete();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(queue.jobs.single.status, ComicTranslationStatus.running);
    expect(queue.jobs.single.currentTask, same(restarted));

    gate2.complete();
    await until(() => !queue.hasActive);
    expect(queue.jobs.single.status, ComicTranslationStatus.done);
    expect(queue.jobs.single.completedChapters, 2);
  });

  test('pausing right after the reader restarted a chapter stops that too',
      () async {
    final gate = Completer<void>();
    final entered = Completer<void>();
    final slow = PageTranslationService(
      settings: settings,
      models: models,
      store: store,
      readText: (_, __) async {
        if (!entered.isCompleted) entered.complete();
        await gate.future;
        return [block('Hello')];
      },
      wait: (_) async {},
    );
    final queue = ComicTranslationQueue(
      file: () => queueFile,
      tasks: () => tasks,
      service: () => slow,
      openSource: (_) async => _FakeComicSource(
        comicKey: 'picacg@ghost',
        title: 'Ghost',
        chapterPages: const {1: 1},
        imageBytes: samplePage,
      ),
    );
    addTearDown(queue.dispose);
    queue.enqueue([reqOf('ghost')]);
    await entered.future;

    // The old task is still finishing its page when the queue is paused.
    final restarted = tasks.start(
      comicKey: 'picacg@ghost',
      ep: 1,
      title: 'Ghost',
      pages: const [0, 1, 2],
      restart: true,
      translatePage: (_) async {
        await gate.future;
        return null;
      },
    );
    queue.pauseAll();
    expect(restarted.batch.isCancelled, isTrue);
    expect(tasks.tasks, isEmpty);
    gate.complete();
  });
}
