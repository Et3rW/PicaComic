import 'dart:async';

import 'package:pica_comic/network/base_comic.dart';
import 'package:pica_comic/network/res.dart';

typedef NetworkFavoritesPageLoader = Future<Res<List<BaseComic>>> Function(
    int page);

/// Loads pages of online favorites one by one and filters them in memory.
class NetworkFavoritesSearcher {
  static const int defaultMaxPages = 300;
  static const Duration defaultPageDelay = Duration(milliseconds: 300);

  NetworkFavoritesSearcher({
    required this.loadPage,
    this.pageDelay = defaultPageDelay,
    this.maxPages = defaultMaxPages,
    this.onChange,
  });

  final NetworkFavoritesPageLoader loadPage;
  final Duration pageDelay;
  final int maxPages;
  final void Function()? onChange;

  final List<BaseComic> _comics = [];
  final Set<String> _seenIds = {};

  int _loadedPages = 0;
  int _nextPage = 1;
  int? _totalPages;
  String? _errorMessage;

  bool _started = false;
  bool _stopped = false;
  bool _finished = false;
  bool _reachedLimit = false;
  bool _disposed = false;
  bool _inFlight = false;

  Future<void>? _runFuture;
  Timer? _delayTimer;
  Completer<void>? _delayCompleter;

  List<BaseComic> get comics => List.unmodifiable(_comics);

  int get loadedPages => _loadedPages;

  int? get totalPages => _totalPages;

  String? get errorMessage => _errorMessage;

  bool get isIdle => !_started && !_finished && !_disposed;

  bool get isLoading =>
      _started && !_stopped && !_finished && !_disposed && _errorMessage == null;

  bool get isStopped =>
      _started && _stopped && !_finished && !_disposed && _errorMessage == null;

  bool get isDone => _finished;

  bool get reachedPageLimit => _reachedLimit;

  bool get hasError => _errorMessage != null;

  bool get isDisposed => _disposed;

  /// Splits [keyword] on whitespace, dropping empty tokens and lowercasing.
  static List<String> parseWords(String keyword) {
    return keyword
        .trim()
        .split(RegExp(r'\s+'))
        .where((w) => w.isNotEmpty)
        .map((w) => w.toLowerCase())
        .toList();
  }

  /// Returns whether [comic] contains every lowercased word in [lowerWords].
  static bool matchesComic(BaseComic comic, List<String> lowerWords) {
    if (lowerWords.isEmpty) return false;
    final title = comic.title.toLowerCase();
    final subTitle = comic.subTitle.toLowerCase();
    final description = comic.description.toLowerCase();
    final tags = comic.tags.map((t) => t.toLowerCase()).toList();
    return lowerWords.every((w) =>
        title.contains(w) ||
        subTitle.contains(w) ||
        description.contains(w) ||
        tags.any((t) => t.contains(w)));
  }

  /// Returns whether [comic] matches [keyword]. Empty keywords never match.
  static bool matches(BaseComic comic, String keyword) {
    return matchesComic(comic, parseWords(keyword));
  }

  /// Filters already-loaded comics by [keyword], preserving site order.
  List<BaseComic> filter(String keyword) {
    final words = parseWords(keyword);
    if (words.isEmpty) return const [];
    return [
      for (final comic in _comics)
        if (matchesComic(comic, words)) comic,
    ];
  }

  /// Starts loading from page 1 on the first search. Does nothing if already
  /// started, finished, or disposed.
  void start() {
    if (_disposed || _finished || _started) return;
    _started = true;
    _stopped = false;
    _errorMessage = null;
    _ensureLoop();
    _notify();
  }

  /// Pauses loading after any in-flight page finishes.
  void stop() {
    if (_disposed || _finished || !_started || _stopped) return;
    _stopped = true;
    _cancelDelay();
    _notify();
  }

  /// Resumes loading from the next unloaded page.
  void resume() {
    if (_disposed || _finished) return;
    _started = true;
    _stopped = false;
    _errorMessage = null;
    _ensureLoop();
    _notify();
  }

  /// Retries the failed page while keeping previously loaded comics.
  void retry() {
    if (_disposed || _finished) return;
    _started = true;
    _stopped = false;
    _errorMessage = null;
    _ensureLoop();
    _notify();
  }

  /// Stops loading permanently and suppresses all further callbacks.
  void dispose() {
    _disposed = true;
    _stopped = true;
    _cancelDelay();
  }

  /// Resolves once the current loading loop settles (useful for tests).
  Future<void> waitForIdle() => _runFuture ?? Future.value();

  void _notify() {
    if (!_disposed) {
      onChange?.call();
    }
  }

  void _ensureLoop() {
    if (_inFlight || _disposed || _stopped || _finished || _errorMessage != null) {
      return;
    }
    _inFlight = true;
    _runFuture = _runLoop();
  }

  Future<void> _runLoop() async {
    try {
      while (!_disposed && !_stopped && !_finished && _errorMessage == null) {
        final page = _nextPage;
        Res<List<BaseComic>> res;
        try {
          res = await loadPage(page);
        } catch (e) {
          res = Res.error(e.toString());
        }
        if (_disposed) {
          break;
        }
        if (res.error) {
          if (!_stopped) {
            _errorMessage = res.errorMessage ?? 'Error';
            _notify();
          }
          break;
        }

        _loadedPages++;
        _nextPage++;

        if (res.subData is int && (res.subData as int) > 0) {
          _totalPages = res.subData as int;
        }

        var added = 0;
        for (final comic in res.data) {
          if (_seenIds.add(comic.id)) {
            _comics.add(comic);
            added++;
          }
        }

        final reachedTotal = _totalPages != null && _loadedPages >= _totalPages!;
        if (reachedTotal || res.data.isEmpty || added == 0) {
          _finished = true;
          _notify();
          break;
        }
        if (_loadedPages >= maxPages) {
          _finished = true;
          _reachedLimit = true;
          _notify();
          break;
        }

        _notify();

        if (_disposed || _stopped) {
          break;
        }
        await _waitDelay();
      }
    } finally {
      _inFlight = false;
      _runFuture = null;
    }
  }

  Future<void> _waitDelay() {
    if (pageDelay <= Duration.zero) {
      return Future.value();
    }
    final completer = Completer<void>();
    _delayCompleter = completer;
    _delayTimer = Timer(pageDelay, () {
      _delayTimer = null;
      _delayCompleter = null;
      if (!completer.isCompleted) {
        completer.complete();
      }
    });
    return completer.future;
  }

  void _cancelDelay() {
    _delayTimer?.cancel();
    _delayTimer = null;
    final completer = _delayCompleter;
    _delayCompleter = null;
    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }
  }
}
