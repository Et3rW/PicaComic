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
import 'translation_settings.dart';
import 'translation_store.dart';
import 'translation_tasks.dart';
import 'translator.dart';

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
  });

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
  String keyFor(String pageKey) =>
      'pageTranslation@1@${settings.target.code}@$pageKey';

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
  }) =>
      'pageTranslationRender@$renderVersion@${mode.token}@${orientation.token}@${settings.target.code}@$pageKey';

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

  static String _messageOf(Object e) => e is TranslationException
      ? e.failure == TranslationFailure.unauthorized
          ? '$keyRejected${e.message}'
          : e.message
      : '$e';

  static bool isKeyRejected(String? message) =>
      message?.startsWith(keyRejected) ?? false;

  /// [message] as shown to the user, without the marker above.
  static String? shownReason(String? message) =>
      isKeyRejected(message) ? message!.substring(keyRejected.length) : message;

  /// Loads a page from [source] and translates it without showing it, so it
  /// is ready when the reader gets there. Returns null when the page is done
  /// or has nothing to translate, otherwise why it failed.
  Future<String?> translateInBackground(
      Stream<DownloadProgress> source, String pageKey) async {
    // Started or retried on purpose: pages that failed to be redone get
    // another try.
    if (_redoFailed.remove(keyFor(pageKey))) _redo.add(keyFor(pageKey));
    // Already drawn for the current render settings: nothing to load or pay for.
    if (!_redo.contains(keyFor(pageKey)) &&
        await CacheManager().findCache(renderKeyFor(pageKey)) != null) {
      return null;
    }
    try {
      await for (var _ in wrap(source, pageKey)) {}
    } catch (e) {
      // The image itself could not be loaded.
      return '$e';
    }
    var status = statusOf(pageKey);
    return switch (status?.state) {
      PageTranslationState.done || PageTranslationState.noText => null,
      PageTranslationState.failed => status!.message ?? '',
      _ => 'The image did not finish loading',
    };
  }

  /// The translated version of the page image [original], or [original]
  /// itself when there is nothing to translate.
  Future<Uint8List> translate(Uint8List original, String pageKey) {
    var mode = settings.letteringMode;
    var orientation = settings.orientation;
    var targetCode = settings.target.code;
    var storeKey = keyFor(pageKey);
    var renderKey = _renderKey(pageKey, mode: mode, orientation: orientation);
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
      targetCode: targetCode,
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
    required String targetCode,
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
              targetCode: targetCode);
        } finally {
          page.dispose();
        }
      });
    }

    var page = await decodePage(original);
    try {
      String? failure;
      if (stored == null || redo) {
        try {
          // Shared by renders with different settings: one page is paid for
          // once.
          stored = await (_translating[storeKey] ??= () async {
            try {
              var result = await _recognizeAndTranslate(page, pageKey);
              store.put(storeKey, result);
              _redo.remove(storeKey);
              return result;
            } catch (_) {
              // Do not pay again every time the page is shown, unless it was
              // asked for once more meanwhile.
              if (_rounds[storeKey] == round && _redo.remove(storeKey)) {
                _redoFailed.add(storeKey);
              }
              rethrow;
            } finally {
              _translating.remove(storeKey);
            }
          }());
        } catch (e, s) {
          if (stored == null) rethrow;
          // The translation it already had is better than none.
          Log.error('Page Translation', '$e\n$s');
          failure = _messageOf(e);
        }
      }
      var result = stored;
      return await _drawing.run(() => _draw(
          original, page, result, storeKey, renderKey,
          round: round,
          mode: mode,
          orientation: orientation,
          targetCode: targetCode,
          failure: failure));
    } finally {
      page.dispose();
    }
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

  Future<StoredPage> _recognizeAndTranslate(
      DecodedPage page, String pageKey) async {
    var problem = this.problem;
    if (problem != null) {
      throw TranslationException(TranslationFailure.other, problem.name);
    }
    var width = page.image.width, height = page.image.height;
    var target = settings.target;
    var blocks = [
      for (var block in await readText(page, models.paths))
        if (!alreadyIn(block.text, target)) block,
    ];
    if (blocks.isEmpty) return StoredPage(width, height, const []);

    var translations = await _requests.run(() =>
        Translator(settings.activeProvider!,
                systemPrompt: settings.prompt,
                onUsage: (usage) => onUsage?.call(pageKey, usage))
            .translate([for (var block in blocks) block.text], target));
    return StoredPage(width, height, [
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

  // At most two translation requests at a time, so flipping quickly through
  // a chapter does not trip a service's rate limit.
  final _requests = _Slots(2);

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

  /// Gives up [redo] for the pages whose keys start with [prefix] that were
  /// not done yet: they keep the translation they have.
  void stopRedo(String prefix) {
    // Whatever the target language was when they were asked for.
    bool matches(String key) =>
        key.split('@').skip(3).join('@').startsWith(prefix);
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

/// Lets at most [count] jobs run at a time, first come first served.
class _Slots {
  _Slots(this.count);

  final int count;
  var _active = 0;
  final _waiting = <Completer<void>>[];

  Future<T> run<T>(Future<T> Function() job) async {
    while (_active >= count) {
      var turn = Completer<void>();
      _waiting.add(turn);
      await turn.future;
    }
    _active++;
    try {
      return await job();
    } finally {
      _active--;
      if (_waiting.isNotEmpty) _waiting.removeAt(0).complete();
    }
  }
}
