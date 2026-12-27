import 'package:flutter/foundation.dart';

import 'translation_requests.dart';

/// Translates every page of a chapter in the background, a few at a time,
/// starting from the page being read.
///
/// [translatePage] translates one page and returns null when it is done
/// (or has nothing to translate), or why it failed.
class BatchTranslation extends ChangeNotifier {
  BatchTranslation({
    required this.pages,
    required this.translatePage,
    this.parallel = 2,
    this.stopAfterFailures = 3,
    this.stopAfterRefused = 10,
    this.stopsAt,
    this.isRefused,
    this.onStop,
  });

  /// Pages in the order they are translated.
  final List<int> pages;

  final Future<String?> Function(int page) translatePage;

  /// Pages worked on at the same time.
  final int parallel;

  /// Consecutive non-refused failures after which the rest is given up.
  final int stopAfterFailures;

  /// Consecutive content-refused failures after which the rest is given up.
  final int stopAfterRefused;

  /// Whether a page's error gives up the rest at once, such as a key the
  /// service turned down.
  final bool Function(String error)? stopsAt;

  /// Whether a page's error is a content refusal, counted separately from
  /// other errors so one refused batch does not stop the whole chapter.
  final bool Function(String error)? isRefused;

  /// Called once per run when the batch stops early or is cancelled, so queued
  /// requests for this chapter can be dropped without spending tokens.
  final void Function()? onStop;

  final _succeeded = <int>{};
  final _failedPages = <int>{};
  var _failuresInARow = 0;
  var _refusedInARow = 0;
  var _cancelled = false;
  var _running = false;
  var _stoppedNotified = false;
  String? _stopReason;

  /// Pages done or failed so far.
  int get finished => _succeeded.length + _failedPages.length;

  int get failed => _failedPages.length;

  int get succeeded => _succeeded.length;

  int get total => pages.length;

  /// Pages translated, in any run.
  Set<int> get succeededPages => Set.unmodifiable(_succeeded);

  /// Pages that failed in the last run.
  Set<int> get failedPages => Set.unmodifiable(_failedPages);

  /// Pages not tried in the last run: it stopped early or is still going.
  List<int> get untriedPages => [
        for (var page in pages)
          if (!_succeeded.contains(page) && !_failedPages.contains(page)) page,
      ];

  /// Whether some pages are left untranslated after the last run: one
  /// failed, or the batch gave up before trying them.
  bool get hasFailures => _failedPages.isNotEmpty || _stopReason != null;

  bool get isRunning => _running;

  bool get isCancelled => _cancelled;

  /// Why the batch gave up early, if it did.
  String? get stopReason => _stopReason;

  /// [count] pages in reading order from [start], then the ones before it.
  static List<int> orderFrom(int count, int start) {
    if (count <= 0) return const [];
    start = start.clamp(0, count - 1);
    return [
      for (var i = start; i < count; i++) i,
      for (var i = 0; i < start; i++) i,
    ];
  }

  /// Runs until every page is done, the batch is cancelled or it gives up.
  /// Pages translated by an earlier run are not translated again, so running
  /// a finished batch again retries only the failed and untried pages.
  Future<void> run() async {
    if (_running) return;
    _running = true;
    _failedPages.clear();
    _failuresInARow = 0;
    _refusedInARow = 0;
    _stoppedNotified = false;
    _stopReason = null;
    notifyListeners();
    var todo = [
      for (var page in pages)
        if (!_succeeded.contains(page)) page,
    ];
    var next = 0;
    Future<void> worker() async {
      while (!_cancelled && _stopReason == null && next < todo.length) {
        var page = todo[next++];
        String? error;
        try {
          error = await translatePage(page);
        } on TranslationCancelled {
          // Dropped because the batch stopped or was cancelled: leave untried.
          return;
        } catch (e) {
          error = '$e';
        }
        if (_cancelled) return;
        if (error == null) {
          _succeeded.add(page);
          _failuresInARow = 0;
          _refusedInARow = 0;
        } else {
          _failedPages.add(page);
          var fatal = stopsAt?.call(error) ?? false;
          var refused = !fatal && (isRefused?.call(error) ?? false);
          var shouldStop = fatal;
          if (refused) {
            _failuresInARow = 0;
            shouldStop = ++_refusedInARow >= stopAfterRefused;
          } else if (!fatal) {
            _refusedInARow = 0;
            shouldStop = ++_failuresInARow >= stopAfterFailures;
          }
          if (shouldStop) {
            // A rejected key, say, is the reason to give even when another
            // page failed for something else right after.
            if (_stopReason == null || fatal) _stopReason = error;
            _notifyStop();
          }
        }
        notifyListeners();
      }
    }

    await Future.wait([
      for (var i = 0; i < parallel; i++) worker(),
    ]);
    _running = false;
    notifyListeners();
  }

  void _notifyStop() {
    if (_stoppedNotified) return;
    _stoppedNotified = true;
    onStop?.call();
  }

  /// Stops starting new pages. Pages already being translated still finish
  /// and are kept.
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    if (_running) _notifyStop();
  }
}
