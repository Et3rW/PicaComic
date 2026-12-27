import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/cache_manager.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/foundation/log.dart';

import 'model_store.dart';
import 'ocr_engine.dart';
import 'ocr_types.dart';
import 'ort.dart';
import 'page_renderer.dart';
import 'translation_requests.dart';
import 'translation_settings.dart';
import 'translation_store.dart';
import 'translation_tasks.dart';
import 'translator.dart';

/// Parsed components of a reader `pageKey` (`<sourceKey>@<downloadId>@<ep>@<page>`).
class PageRef {
  const PageRef({
    required this.comic,
    required this.ep,
    required this.page,
  });

  /// `<sourceKey>@<downloadId>`, matching `ReadingData.translationComicKey`.
  final String comic;
  final int ep;
  final int page;

  String pageKeyFor(int otherPage) => '$comic@$ep@$otherPage';

  /// Parses `<sourceKey>@<downloadId>@<ep>@<page>` from the right so `@`
  /// inside `downloadId` is preserved. Returns null for keys that do not match
  /// this shape (such as standalone test keys).
  static PageRef? tryParse(String pageKey) {
    var lastAt = pageKey.lastIndexOf('@');
    if (lastAt <= 0 || lastAt == pageKey.length - 1) return null;
    var page = int.tryParse(pageKey.substring(lastAt + 1));
    if (page == null || page < 0) return null;

    var secondLastAt = pageKey.lastIndexOf('@', lastAt - 1);
    if (secondLastAt <= 0) return null;
    var ep = int.tryParse(pageKey.substring(secondLastAt + 1, lastAt));
    if (ep == null || ep < 0) return null;

    var comic = pageKey.substring(0, secondLastAt);
    var firstAt = comic.indexOf('@');
    if (firstAt <= 0 || firstAt == comic.length - 1) return null;

    return PageRef(comic: comic, ep: ep, page: page);
  }
}

/// What happened to a page that was asked to be translated.
enum PageTranslationState {
  working,

  /// The translated page is shown.
  done,

  /// Nothing to translate: no text, or it is already in the target language.
  noText,

  /// The original is shown; [PageTranslationStatus.message] says why.
  failed,
}

class PageTranslationStatus {
  const PageTranslationStatus(this.state, [this.message]);

  final PageTranslationState state;
  final String? message;
}

/// Why page translation cannot run at all right now.
enum TranslationProblem {
  /// No model runtime on this platform.
  unsupported,
  modelsMissing,
  noProvider,
}

/// Text read by OCR is in this script. Used to skip text that is already in
/// the target language.
enum TextScript { chinese, japanese, korean, latin, other }

/// The script [text] is written in: kana makes it Japanese even among kanji,
/// Hangul makes it Korean, Han characters alone are Chinese.
TextScript scriptOf(String text) {
  var han = 0, kana = 0, hangul = 0, latin = 0;
  for (var rune in text.runes) {
    if ((rune >= 0x3040 && rune <= 0x30FF) || (rune >= 0x31F0 && rune <= 0x31FF)) {
      kana++;
    } else if ((rune >= 0xAC00 && rune <= 0xD7AF) ||
        (rune >= 0x3130 && rune <= 0x318F)) {
      hangul++;
    } else if ((rune >= 0x4E00 && rune <= 0x9FFF) ||
        (rune >= 0x3400 && rune <= 0x4DBF)) {
      han++;
    } else if ((rune >= 0x41 && rune <= 0x5A) || (rune >= 0x61 && rune <= 0x7A)) {
      latin++;
    }
  }
  if (kana > 0) return TextScript.japanese;
  if (hangul > 0) return TextScript.korean;
  if (han > 0) return TextScript.chinese;
  if (latin > 0) return TextScript.latin;
  return TextScript.other;
}

/// Whether [text] is already in [target] as far as its script tells. Latin
/// text counts as English only; other Latin-script languages are translated.
bool alreadyIn(String text, TargetLanguage target) {
  var script = scriptOf(text);
  return switch (target.code) {
    'zh' || 'zh-TW' => script == TextScript.chinese,
    'ja' => script == TextScript.japanese,
    'ko' => script == TextScript.korean,
    _ => false,
  };
}

/// Translates reader pages: OCR on the device, the text through the chosen
/// service, the result drawn over the page. Results are kept, so a page is
/// recognized and translated once per target language.
class PageTranslationService extends ChangeNotifier {
  PageTranslationService({
    required this.settings,
    required this.models,
    required this.store,
    this.readText = _readWithWorker,
    Future<void> Function(Duration)? wait,
    DateTime Function()? now,
  }) {
    _requests = TranslationRequests(
      send: _sendBatch,
      canBatch: () => settings.activeProvider?.kind.usesModel ?? false,
      prepareContext: _prepareContext,
      onNames: _onNames,
      wait: wait ?? _defaultWait,
      now: now ?? DateTime.now,
    );
  }

  static Future<void> _defaultWait(Duration delay) =>
      Future<void>.delayed(delay);

  static PageTranslationService? _instance;

  static PageTranslationService get instance =>
      _instance ??= PageTranslationService(
        settings: TranslationSettings.instance,
        models: ModelStore.instance,
        store: TranslationStore('${App.dataPath}/page_translation.db'),
      );

  @visibleForTesting
  static set instance(PageTranslationService value) => _instance = value;

  final TranslationSettings settings;
  final ModelStore models;
  final TranslationStore store;

  /// Reads the text blocks of a decoded page. Replaced in tests, where no
  /// model runtime is available.
  final Future<List<OcrBlock>> Function(DecodedPage page, OcrModelPaths paths)
      readText;

  /// Told what translating a page cost, by page key.
  void Function(String pageKey, TokenUsage usage)? onUsage =
      (pageKey, usage) => TranslationTasks.instance.addUsage(pageKey, usage);

  static Future<List<OcrBlock>> _readWithWorker(
          DecodedPage page, OcrModelPaths paths) =>
      OcrWorker.instance.read(page.rgba, paths);

  /// Rendered pages are a cache of what [store] holds.
  static const _renderedLifetime = 30 * 24 * 60 * 60 * 1000;

  final _statuses = <String, PageTranslationStatus>{};
  final _running = <String, Future<Uint8List>>{};
  final _translating = <String, Future<StoredPage>>{};
  final _hurried = <String>{};

  late final TranslationRequests _requests;

  /// Monotonic counter bumped on each [stopTask], paired with stopped prefixes
  /// so an old task's cancellation never touches a restarted task.
  var _stopEpoch = 0;
  final _stoppedAt = <String, int>{};

  static bool? _supported;

  /// Whether a model runtime can be loaded on this device.
  static bool get isSupported => _supported ??= OrtRuntime.isAvailable;

  /// Tests have no runtime and supply the recognized text themselves.
  @visibleForTesting
  static set isSupported(bool value) => _supported = value;

  /// What has to be set up before pages can be translated, if anything.
  TranslationProblem? get problem {
    if (!isSupported) return TranslationProblem.unsupported;
    if (!models.isInstalled) return TranslationProblem.modelsMissing;
    var provider = settings.activeProvider;
    if (provider == null || !provider.isUsable) {
      return TranslationProblem.noProvider;
    }
    return null;
  }

  /// Version of the rendered-image format. Bumping this invalidates cached
  /// rendered PNGs so pages are redrawn with the new lettering without running
  /// OCR or translation requests again.
  static const renderVersion = 2;

  /// Key of a page's saved translation in [store]. Never change: it indexes
  /// persisted OCR and translation results per target language.
  String keyFor(String pageKey) => _keyFor(pageKey, settings.target.code);

  /// Whether [pageKey] already has a stored translation for the current target
  /// language and is not awaiting [redo].
  bool hasStored(String pageKey) {
    var key = keyFor(pageKey);
    return !_redo.contains(key) &&
        !_redoFailed.contains(key) &&
        store.get(key) != null;
  }

  static String _keyFor(String pageKey, String targetCode) =>
      'pageTranslation@1@$targetCode@$pageKey';

  /// Key of the rendered PNG in [CacheManager] and the reader's image cache.
  /// Includes [renderVersion] and rendering settings so old or differently
  /// configured renders are rebuilt from [store] without OCR or API calls.
  String renderKeyFor(String pageKey) => _renderKey(
        pageKey,
        mode: settings.letteringMode,
        orientation: settings.orientation,
      );

  String _renderKey(
    String pageKey, {
    required TranslationLetteringMode mode,
    required TranslationOrientation orientation,
    String? targetCode,
  }) =>
      'pageTranslationRender@$renderVersion@${mode.token}@${orientation.token}@${targetCode ?? settings.target.code}@$pageKey';

  PageTranslationStatus? statusOf(String pageKey) => _statuses[keyFor(pageKey)];

  /// Pages of the current reading session that failed, by page key.
  bool get hasFailures => _statuses.values
      .any((status) => status.state == PageTranslationState.failed);

  void _setStatus(String key, PageTranslationStatus status) {
    _statuses[key] = status;
    notifyListeners();
  }

  /// Forgets the statuses of a finished reading session.
  void clearStatuses() {
    _statuses.clear();
  }

  /// Passes [source] through and replaces its final image with the translated
  /// page. A page that cannot be translated is shown as it is.
  Stream<DownloadProgress> wrap(
      Stream<DownloadProgress> source, String pageKey) async* {
    DownloadProgress? last;
    await for (var progress in source) {
      if (progress.finished) {
        last = progress;
      } else {
        yield progress;
      }
    }
    if (last == null) return;
    var original = last.data ?? await last.getFile().readAsBytes();
    // The image is here; what remains is the translation.
    yield DownloadProgress(
        original.length, original.length + 1, last.url, last.savePath);
    Uint8List shown;
    try {
      shown = await translate(original, pageKey);
    } catch (e, s) {
      Log.error('Page Translation', '$e\n$s');
      _setStatus(keyFor(pageKey),
          PageTranslationStatus(PageTranslationState.failed, _messageOf(e)));
      shown = original;
    }
    yield DownloadProgress(
        shown.length, shown.length, last.url, last.savePath, shown, last.ext);
  }

  /// Starts the failure message of a page whose service turned down the API
  /// key (401/403). Every other page would fail the same way, so background
  /// translation stops at once.
  static const keyRejected = 'Key rejected: ';

  /// Starts the failure message of a page whose content was refused by the
  /// service. Background batches tolerate more consecutive refusals than other
  /// errors.
  static const contentRefused = 'Refused: ';

  static String _messageOf(Object e) => e is TranslationException
      ? switch (e.failure) {
          TranslationFailure.unauthorized => '$keyRejected${e.message}',
          TranslationFailure.refused => '$contentRefused${e.message}',
          _ => e.message,
        }
      : '$e';

  static bool isKeyRejected(String? message) =>
      message?.startsWith(keyRejected) ?? false;

  static bool isRefused(String? message) =>
      message?.startsWith(contentRefused) ?? false;

  /// [message] as shown to the user, without any internal marker prefix.
  static String? shownReason(String? message) {
    if (message == null) return null;
    if (message.startsWith(keyRejected)) {
      return message.substring(keyRejected.length);
    }
    if (message.startsWith(contentRefused)) {
      return message.substring(contentRefused.length);
    }
    return message;
  }

  /// Drops unsent background translation requests for pages whose keys start
  /// with [prefix]. Pages already on the wire or awaited by the reader finish
  /// normally.
  void stopTask(String prefix) {
    _stopEpoch++;
    _stoppedAt[prefix] = _stopEpoch;
    _requests.cancel((storeKey) => _matchesPrefix(storeKey, prefix));
  }

  bool _isStopped(String pageKey, int startedAt) {
    for (var entry in _stoppedAt.entries) {
      if (entry.value > startedAt && pageKey.startsWith(entry.key)) {
        return true;
      }
    }
    return false;
  }

  static Future<Uint8List> _loadOriginal(Stream<DownloadProgress> source) async =>
      _bytesOf(await _loadImage(source));

  static Future<Uint8List> _bytesOf(DownloadProgress image) async =>
      image.data ?? await image.getFile().readAsBytes();

  static Future<DownloadProgress> _loadImage(
      Stream<DownloadProgress> source) async {
    DownloadProgress? last;
    await for (var progress in source) {
      if (progress.finished) last = progress;
    }
    if (last == null) {
      throw StateError('The image did not finish loading');
    }
    return last;
  }

  /// Loads a page from [source] and translates it without showing it, so it
  /// is ready when the reader gets there. With [draw] false, only text is
  /// stored and already-stored pages skip image loading altogether. Pages
  /// whose [preferred] returns true take priority for the loading/OCR slots.
  /// Returns null when the page is done or has nothing to translate, otherwise
  /// why it failed. Throws [TranslationCancelled] if cancelled before sending.
  Future<String?> translateInBackground(
    Stream<DownloadProgress> source,
    String pageKey, {
    bool draw = true,
    bool Function()? preferred,
  }) async {
    var startedAt = _stopEpoch;
    var mode = settings.letteringMode;
    var orientation = settings.orientation;
    var target = settings.target;
    var storeKey = _keyFor(pageKey, target.code);
    var renderKey = _renderKey(
      pageKey,
      mode: mode,
      orientation: orientation,
      targetCode: target.code,
    );

    // Started or retried on purpose: pages that failed to be redone get
    // another try.
    if (_redoFailed.remove(storeKey)) _redo.add(storeKey);
    var redo = _redo.contains(storeKey);
    var round = _rounds[storeKey];

    if (!redo) {
      if (!draw) {
        if (store.get(storeKey) != null) return null;
      } else {
        if (await CacheManager().findCache(renderKey) != null) return null;
        var existing = store.get(storeKey);
        if (existing != null) {
          if (existing.blocks.isEmpty) {
            _setStatus(storeKey,
                const PageTranslationStatus(PageTranslationState.noText));
            return null;
          }
          Uint8List original;
          try {
            original = await _loadOriginal(source);
          } catch (e) {
            return '$e';
          }
          if (_isStopped(pageKey, startedAt)) {
            throw const TranslationCancelled();
          }
          await _drawing.run(() async {
            var page = await decodePage(original);
            try {
              await _draw(original, page, existing, storeKey, renderKey,
                  round: round,
                  mode: mode,
                  orientation: orientation,
                  targetCode: target.code);
            } finally {
              page.dispose();
            }
          });
          return null;
        }
      }
    }

    if (_isStopped(pageKey, startedAt)) throw const TranslationCancelled();

    // Many pages wait for their translation at once, so the image is kept only
    // for drawing, and as a file when there is one.
    DownloadProgress? image;
    var storedBefore = store.get(storeKey);
    late StoredPage result;
    String? failure;

    while (true) {
      var existingWork = _translating[storeKey];
      if (existingWork != null) {
        try {
          result = await existingWork;
          break;
        } on TranslationCancelled {
          if (_isStopped(pageKey, startedAt)) rethrow;
          // The older task was cancelled (e.g. restart); start fresh.
          continue;
        } catch (e, s) {
          Log.error('Page Translation', '$e\n$s');
          var msg = _messageOf(e);
          if (storedBefore == null) {
            _setStatus(storeKey,
                PageTranslationStatus(PageTranslationState.failed, msg));
            return msg;
          }
          failure = msg;
          result = storedBefore;
          break;
        }
      }

      _setStatus(
          storeKey, const PageTranslationStatus(PageTranslationState.working));
      var ref = PageRef.tryParse(pageKey);
      var group =
          ref == null ? storeKey : '${ref.comic}@${ref.ep}@${target.code}';

      late final Future<StoredPage> started;
      started = () async {
        Future<List<String>>? submitted;
        List<OcrBlock>? blocks;
        var width = 0, height = 0;

        _requests.begin(group);
        try {
          // A page the reader has got to does not wait behind the others.
          await _reading.run(
              preferred: () =>
                  _hurried.contains(storeKey) || (preferred?.call() ?? false),
              () async {
            if (_isStopped(pageKey, startedAt) && !_hurried.contains(storeKey)) {
              throw const TranslationCancelled();
            }
            var problem = this.problem;
            if (problem != null) {
              throw TranslationException(
                TranslationFailure.other,
                problem.name,
                retryable: false,
              );
            }
            var loaded = await _loadImage(source);
            if (draw) image = loaded;
            if (_isStopped(pageKey, startedAt) && !_hurried.contains(storeKey)) {
              throw const TranslationCancelled();
            }
            var page = await decodePage(await _bytesOf(loaded));
            try {
              width = page.image.width;
              height = page.image.height;
              blocks = [
                for (var block in await readText(page, models.paths))
                  if (!alreadyIn(block.text, target)) block,
              ];
            } finally {
              // Release decoded pixels immediately before waiting on the API.
              page.dispose();
            }
          });

          if (blocks!.isEmpty) {
            var empty = StoredPage(width, height, const []);
            store.put(storeKey, empty);
            _redo.remove(storeKey);
            return empty;
          }

          if (_isStopped(pageKey, startedAt) && !_hurried.contains(storeKey)) {
            throw const TranslationCancelled();
          }

          var capturedBlocks = blocks!;
          var capturedWidth = width;
          var capturedHeight = height;
          submitted = _requests.submit(
            PageLines(
              storeKey: storeKey,
              pageKey: pageKey,
              group: group,
              page: ref?.page ?? 0,
              lines: [for (var b in capturedBlocks) b.text],
              urgent: _hurried.contains(storeKey),
              target: target,
              comic: ref?.comic,
            ),
            onResult: (translations) {
              var built = _buildStoredPage(
                capturedWidth,
                capturedHeight,
                capturedBlocks,
                translations,
              );
              store.put(storeKey, built);
              _redo.remove(storeKey);
            },
          );
        } finally {
          // End OCR tracking right after submit() so the last page joins the
          // flushed batch and any error path still releases the batch.
          _requests.end(group);
        }

        var translations = await submitted;
        return store.get(storeKey) ??
            _buildStoredPage(width, height, blocks!, translations);
      }().catchError((Object e, StackTrace s) {
        if (e is TranslationCancelled) {
          if (_statuses[storeKey]?.state == PageTranslationState.working) {
            _statuses.remove(storeKey);
            notifyListeners();
          }
          Error.throwWithStackTrace(e, s);
        }
        if (_rounds[storeKey] == round && _redo.remove(storeKey)) {
          _redoFailed.add(storeKey);
        }
        Error.throwWithStackTrace(e, s);
      }).whenComplete(() {
        if (identical(_translating[storeKey], started)) {
          _translating.remove(storeKey);
        }
        _hurried.remove(storeKey);
      });

      _translating[storeKey] = started;
      try {
        result = await started;
        break;
      } on TranslationCancelled {
        rethrow;
      } catch (e, s) {
        Log.error('Page Translation', '$e\n$s');
        var msg = _messageOf(e);
        if (storedBefore == null) {
          _setStatus(
              storeKey, PageTranslationStatus(PageTranslationState.failed, msg));
          return msg;
        }
        failure = msg;
        result = storedBefore;
        break;
      }
    }

    if (!draw) {
      if (failure != null) {
        _setStatus(storeKey,
            PageTranslationStatus(PageTranslationState.failed, failure));
        return failure;
      }
      _setStatus(
        storeKey,
        result.blocks.isEmpty
            ? const PageTranslationStatus(PageTranslationState.noText)
            : const PageTranslationStatus(PageTranslationState.done),
      );
      return null;
    }

    if (result.blocks.isEmpty) {
      _setStatus(
        storeKey,
        failure != null
            ? PageTranslationStatus(PageTranslationState.failed, failure)
            : const PageTranslationStatus(PageTranslationState.noText),
      );
      return failure;
    }

    if (failure == null && _isStopped(pageKey, startedAt)) {
      _setStatus(
          storeKey, const PageTranslationStatus(PageTranslationState.done));
      return null;
    }

    if (failure == null) {
      // The reader may be drawing the same page, or have drawn it already.
      var shown = _running[renderKey];
      if (shown != null) {
        try {
          await shown;
          return null;
        } catch (_) {
          // Drawn below instead.
        }
      }
      if (_rounds[storeKey] == round &&
          await CacheManager().findCache(renderKey) != null) {
        return null;
      }
    }

    await _drawing.run(() async {
      Uint8List original;
      try {
        original = await _bytesOf(image ?? await _loadImage(source));
      } catch (e) {
        // Cleared from the cache meanwhile, say. The text is kept, and the
        // page is drawn when it is shown.
        Log.warning('Page Translation', 'Not drawn ahead: $e');
        _setStatus(
            storeKey,
            failure == null
                ? const PageTranslationStatus(PageTranslationState.done)
                : PageTranslationStatus(PageTranslationState.failed, failure));
        return;
      }
      var page = await decodePage(original);
      try {
        await _draw(original, page, result, storeKey, renderKey,
            round: round,
            mode: mode,
            orientation: orientation,
            targetCode: target.code,
            failure: failure);
      } finally {
        page.dispose();
      }
    });
    return failure;
  }

  /// The translated version of the page image [original], or [original]
  /// itself when there is nothing to translate.
  Future<Uint8List> translate(Uint8List original, String pageKey) {
    var mode = settings.letteringMode;
    var orientation = settings.orientation;
    var target = settings.target;
    var storeKey = _keyFor(pageKey, target.code);
    var renderKey = _renderKey(
      pageKey,
      mode: mode,
      orientation: orientation,
      targetCode: target.code,
    );
    var running = _running[renderKey];
    if (running != null) return running;
    late final Future<Uint8List> started;
    started = _translate(
      original,
      pageKey,
      storeKey,
      renderKey,
      mode: mode,
      orientation: orientation,
      target: target,
    ).whenComplete(() {
      // [redo] may have made room for a newer one.
      if (identical(_running[renderKey], started)) _running.remove(renderKey);
    });
    return _running[renderKey] = started;
  }

  Future<Uint8List> _translate(
    Uint8List original,
    String pageKey,
    String storeKey,
    String renderKey, {
    required TranslationLetteringMode mode,
    required TranslationOrientation orientation,
    required TargetLanguage target,
  }) async {
    var redo = _redo.contains(storeKey);
    var round = _rounds[storeKey];
    var rendered = redo ? null : await CacheManager().findCache(renderKey);
    if (rendered != null) {
      _setStatus(
          storeKey, const PageTranslationStatus(PageTranslationState.done));
      return File(rendered).readAsBytes();
    }
    _setStatus(
        storeKey, const PageTranslationStatus(PageTranslationState.working));

    var stored = store.get(storeKey);
    // Pages that only need drawing wait for neither OCR nor the service. A
    // whole page is held in memory several times over meanwhile, so only a
    // few are drawn at once.
    if (stored != null && !redo) {
      return _drawing.run(() async {
        var page = await decodePage(original);
        try {
          return await _draw(original, page, stored!, storeKey, renderKey,
              round: round,
              mode: mode,
              orientation: orientation,
              targetCode: target.code);
        } finally {
          page.dispose();
        }
      });
    }

    String? failure;
    if (stored == null || redo) {
      while (true) {
        var existingWork = _translating[storeKey];
        if (existingWork != null) {
          // Shared with background or another render variant: hurry it so the
          // reader does not wait for batching, and never pay twice.
          _hurried.add(storeKey);
          _requests.hurry(storeKey);
          try {
            stored = await existingWork;
            break;
          } on TranslationCancelled {
            // Cancelled before hurry reached it; run urgently on our own.
            continue;
          } catch (e, s) {
            if (stored == null) rethrow;
            Log.error('Page Translation', '$e\n$s');
            failure = _messageOf(e);
            break;
          }
        }

        late final Future<StoredPage> started;
        started = () async {
          var page = await decodePage(original);
          int width, height;
          List<OcrBlock> blocks;
          try {
            var problem = this.problem;
            if (problem != null) {
              throw TranslationException(
                TranslationFailure.other,
                problem.name,
                retryable: false,
              );
            }
            width = page.image.width;
            height = page.image.height;
            blocks = [
              for (var block in await readText(page, models.paths))
                if (!alreadyIn(block.text, target)) block,
            ];
          } finally {
            page.dispose();
          }

          if (blocks.isEmpty) {
            var empty = StoredPage(width, height, const []);
            store.put(storeKey, empty);
            _redo.remove(storeKey);
            return empty;
          }

          var ref = PageRef.tryParse(pageKey);
          var group =
              ref == null ? storeKey : '${ref.comic}@${ref.ep}@${target.code}';
          var translations = await _requests.submit(
            PageLines(
              storeKey: storeKey,
              pageKey: pageKey,
              group: group,
              page: ref?.page ?? 0,
              lines: [for (var b in blocks) b.text],
              urgent: true,
              target: target,
              comic: ref?.comic,
            ),
            onResult: (result) {
              var built = _buildStoredPage(width, height, blocks, result);
              store.put(storeKey, built);
              _redo.remove(storeKey);
            },
          );
          return store.get(storeKey) ??
              _buildStoredPage(width, height, blocks, translations);
        }().catchError((Object e, StackTrace s) {
          if (_rounds[storeKey] == round && _redo.remove(storeKey)) {
            _redoFailed.add(storeKey);
          }
          Error.throwWithStackTrace(e, s);
        }).whenComplete(() {
          if (identical(_translating[storeKey], started)) {
            _translating.remove(storeKey);
          }
          _hurried.remove(storeKey);
        });

        _translating[storeKey] = started;
        try {
          stored = await started;
          break;
        } catch (e, s) {
          if (stored == null) rethrow;
          // The translation it already had is better than none.
          Log.error('Page Translation', '$e\n$s');
          failure = _messageOf(e);
          break;
        }
      }
    }

    var result = stored;
    return await _drawing.run(() async {
      var page = await decodePage(original);
      try {
        return await _draw(original, page, result, storeKey, renderKey,
            round: round,
            mode: mode,
            orientation: orientation,
            targetCode: target.code,
            failure: failure);
      } finally {
        page.dispose();
      }
    });
  }

  /// Draws [stored] onto [page]. With a [failure] to redo the page, the
  /// drawing is shown but not kept.
  Future<Uint8List> _draw(
    Uint8List original,
    DecodedPage page,
    StoredPage stored,
    String storeKey,
    String renderKey, {
    required int? round,
    required TranslationLetteringMode mode,
    required TranslationOrientation orientation,
    required String targetCode,
    String? failure,
  }) async {
    var failed = failure == null
        ? null
        : PageTranslationStatus(PageTranslationState.failed, failure);
    if (stored.blocks.isEmpty) {
      _setStatus(storeKey,
          failed ?? const PageTranslationStatus(PageTranslationState.noText));
      return original;
    }
    var bytes = await renderTranslatedPage(
      page.image,
      _scaled(stored, page.image.width, page.image.height),
      rgba: page.rgba,
      mode: mode,
      orientation: orientation,
      targetLanguageCode: targetCode,
    );
    if (failed != null) {
      _setStatus(storeKey, failed);
      return bytes;
    }
    // Asked to be done again meanwhile: this drawing is out of date.
    if (_rounds[storeKey] != round) return bytes;
    await CacheManager().writeCache(renderKey, bytes, _renderedLifetime);
    _setStatus(
        storeKey, const PageTranslationStatus(PageTranslationState.done));
    return bytes;
  }

  static StoredPage _buildStoredPage(
    int width,
    int height,
    List<OcrBlock> blocks,
    List<String> translations,
  ) =>
      StoredPage(width, height, [
        for (var i = 0; i < blocks.length; i++)
          // A model may hand a line back unchanged; that needs no plate.
          if (translations[i].isNotEmpty && translations[i] != blocks[i].text)
            TranslatedBlock(
              rect: blocks[i].rect,
              lineRects: blocks[i].lineRects,
              original: blocks[i].text,
              translation: translations[i],
              vertical: blocks[i].vertical,
              background: blocks[i].background,
              foreground: blocks[i].foreground,
              bubble: blocks[i].bubble,
            ),
      ]);

  Future<PagesAnswer> _sendBatch(
    List<PageLines> batch,
    Map<String, String> names,
    List<(String, String)> previous,
  ) {
    var provider = settings.activeProvider;
    if (provider == null || !provider.isUsable) {
      throw TranslationException(
        TranslationFailure.other,
        TranslationProblem.noProvider.name,
        retryable: false,
      );
    }
    var usagePageKey = batch.first.pageKey;
    return Translator(
      provider,
      systemPrompt: settings.prompt,
      onUsage: (usage) => onUsage?.call(usagePageKey, usage),
    ).translatePages(
      [for (var job in batch) job.lines],
      batch.first.target,
      names: names,
      previous: previous,
    );
  }

  (Map<String, String>, List<(String, String)>) _prepareContext(
      List<PageLines> batch) {
    var first = batch.first;
    if (first.comic == null) return (const {}, const []);
    var provider = settings.activeProvider;
    if (provider == null ||
        !provider.kind.usesModel ||
        !settings.promptSupportsPages) {
      return (const {}, const []);
    }
    var allLines = [
      for (var job in batch) ...job.lines,
    ];
    var names = TranslationStore.selectNames(
      store.namesOf(first.comic!, first.target.code),
      allLines,
    );
    var ref = PageRef.tryParse(first.pageKey);
    var previous = const <(String, String)>[];
    if (ref != null && ref.page > 0) {
      var prevKey = _keyFor(ref.pageKeyFor(ref.page - 1), first.target.code);
      previous = TranslationStore.previousFrom(store.get(prevKey));
    }
    return (names, previous);
  }

  void _onNames(List<PageLines> batch, Map<String, String> names) {
    if (names.isEmpty) return;
    var first = batch.first;
    if (first.comic == null) return;
    var allLines = [
      for (var job in batch) ...job.lines,
    ];
    store.learnNames(
      first.comic!,
      first.target.code,
      names,
      sourceLines: allLines,
    );
  }

  /// [stored]'s blocks in the coordinates of a [width] x [height] page, in
  /// case the page was decoded at another size than when it was recognized.
  @visibleForTesting
  static List<TranslatedBlock> scaled(
          StoredPage stored, int width, int height) =>
      _scaled(stored, width, height);

  static List<TranslatedBlock> _scaled(StoredPage stored, int width, int height) {
    if (stored.width == width && stored.height == height) return stored.blocks;
    var sx = width / stored.width, sy = height / stored.height;
    PixelRect scale(PixelRect rect) => rect.scaled(sx, sy);
    return [
      for (var block in stored.blocks)
        TranslatedBlock(
          rect: scale(block.rect),
          lineRects: [for (var line in block.lineRects) scale(line)],
          original: block.original,
          translation: block.translation,
          vertical: block.vertical,
          background: block.background,
          foreground: block.foreground,
          bubble: block.bubble != null ? scale(block.bubble!) : null,
        ),
    ];
  }

  /// Background pages loading, decoding, and running OCR at the same time.
  final _reading = _Slots(2);

  /// Pages drawn at the same time.
  final _drawing = _Slots(2);

  /// Pages to recognize and translate again although [store] has them, by
  /// their keys there. Not kept across restarts: whatever was not done again
  /// by then goes on showing the translation it has.
  final _redo = <String>{};

  /// Pages whose [redo] failed. They show the translation they have until the
  /// chapter is started or retried, or the page is asked for again.
  final _redoFailed = <String>{};

  /// How often each page was asked to be done again.
  final _rounds = <String, int>{};

  /// Has pages recognized and translated again the next time they are shown
  /// or translated in the background. The translation a page has is replaced
  /// only once the new one is there, so a failure loses nothing.
  Future<void> redo(Iterable<String> pageKeys) async {
    var drawn = <String>[];
    for (var pageKey in pageKeys) {
      var storeKey = keyFor(pageKey);
      _redo.add(storeKey);
      _redoFailed.remove(storeKey);
      _rounds[storeKey] = (_rounds[storeKey] ?? 0) + 1;
      _statuses.remove(storeKey);
      drawn.add(storeKey);
      for (var mode in TranslationLetteringMode.values) {
        for (var orientation in TranslationOrientation.values) {
          var key = _renderKey(pageKey, mode: mode, orientation: orientation);
          _running.remove(key);
          drawn.add(key);
        }
      }
    }
    for (var key in drawn) {
      await CacheManager().delete(key);
    }
    notifyListeners();
  }

  static bool _matchesPrefix(String storeKey, String prefix) =>
      storeKey.split('@').skip(3).join('@').startsWith(prefix);

  /// Gives up [redo] for the pages whose keys start with [prefix] that were
  /// not done yet: they keep the translation they have.
  void stopRedo(String prefix) {
    // Whatever the target language was when they were asked for.
    bool matches(String key) => _matchesPrefix(key, prefix);
    _redo.removeWhere(matches);
    _redoFailed.removeWhere(matches);
  }

  /// Drops every stored translation. Rendered pages still in the image cache
  /// expire on their own.
  void clearAll() {
    store.clear();
    _redo.clear();
    _redoFailed.clear();
    _statuses.clear();
    notifyListeners();
  }
}

/// Lets at most [count] jobs run at a time, prioritizing waiters whose
/// [preferred] callback returns true.
class _Slots {
  _Slots(this.count);

  final int count;
  var _active = 0;
  final _waiting = <(Completer<void>, bool Function()?)>[];

  Future<T> run<T>(
    Future<T> Function() job, {
    bool Function()? preferred,
  }) async {
    if (_active >= count) {
      var turn = Completer<void>();
      _waiting.add((turn, preferred));
      await turn.future;
    } else {
      _active++;
    }
    try {
      return await job();
    } finally {
      _release();
    }
  }

  void _release() {
    if (_waiting.isEmpty) {
      _active--;
      return;
    }
    var index = _waiting.indexWhere((entry) => entry.$2?.call() == true);
    var next = _waiting.removeAt(index >= 0 ? index : 0);
    next.$1.complete();
  }
}
