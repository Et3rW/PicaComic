import 'dart:async';

import 'package:pica_comic/foundation/log.dart';

import 'translator.dart';

/// Thrown to background pages whose request was cancelled before it was sent.
class TranslationCancelled implements Exception {
  const TranslationCancelled();

  @override
  String toString() => 'TranslationCancelled';
}

/// Recognized lines of one page waiting to be translated.
class PageLines {
  const PageLines({
    required this.storeKey,
    required this.pageKey,
    required this.group,
    required this.page,
    required this.lines,
    required this.urgent,
    required this.target,
    this.comic,
  });

  final String storeKey;
  final String pageKey;

  /// Identifies pages that may be batched together (same comic, chapter, and
  /// target language).
  final String group;

  /// Page index within the chapter; used to sort pages inside a batch.
  final int page;

  final List<String> lines;
  final bool urgent;
  final TargetLanguage target;

  /// Comic identifier (`<sourceKey>@<downloadId>`), or null when [pageKey]
  /// does not identify a comic (never batched, no per-comic lock).
  final String? comic;
}

typedef SendBatchCallback = Future<PagesAnswer> Function(
  List<PageLines> batch,
  Map<String, String> names,
  List<(String, String)> previous,
);

typedef PrepareContextCallback = (
  Map<String, String> names,
  List<(String, String)> previous,
) Function(List<PageLines> batch);

/// Queues, batches, rate-limits, retries, and cancels page translation
/// requests.
class TranslationRequests {
  TranslationRequests({
    required this.send,
    this.canBatch,
    this.prepareContext,
    this.onNames,
    this.wait = _defaultWait,
    this.now = DateTime.now,
  });

  /// Maximum concurrent in-flight HTTP requests (urgent + background).
  static const maxTotal = 3;

  /// Maximum concurrent in-flight background requests, reserving 1 slot for
  /// urgent reader pages.
  static const maxBackground = 2;

  static const maxBatchLines = 100;
  static const maxBatchChars = 2500;

  static const _retryDelays = [Duration(seconds: 2), Duration(seconds: 6)];
  static const _rateLimitBackoff = [
    Duration(seconds: 5),
    Duration(seconds: 10),
    Duration(seconds: 20),
    Duration(seconds: 40),
    Duration(seconds: 60),
  ];
  static const _maxRetryAfter = Duration(seconds: 120);
  static const _maxRateLimitWaits = 5;
  static const _refusedStopCount = 3;

  final SendBatchCallback send;

  /// Whether the active translation service supports multi-page batching.
  final bool Function()? canBatch;

  /// Assembles glossary names and previous-page lines right before a batch is
  /// sent, so they reflect the latest completed batch.
  final PrepareContextCallback? prepareContext;

  /// Called synchronously when a batch returns newly learned names, before the
  /// next batch of the same comic is dispatched.
  final void Function(List<PageLines> batch, Map<String, String> names)?
      onNames;

  final Future<void> Function(Duration delay) wait;
  final DateTime Function() now;

  static Future<void> _defaultWait(Duration delay) => Future<void>.delayed(delay);

  final _ocrActive = <String, int>{};
  final _batchesSent = <String, int>{};

  /// Unsent background pages accumulating by group (insertion-ordered).
  final _pending = <String, List<_PageEntry>>{};

  /// Formed requests waiting for a slot, comic lock, or global cooldown.
  final _readyQueue = <_RequestBatch>[];

  /// Batches currently waiting on a 2s/6s retry timer (can still be cancelled).
  final _retrySleeping = <_RequestBatch>[];

  /// Batches currently on the wire.
  final _inFlight = <_RequestBatch>[];

  /// Comics that currently own a background turn (in-flight or retry-sleeping).
  final _lockedComics = <String>{};

  /// Sequential single-page fallbacks after a multi-page refusal.
  final _activeRefusedSequences = <_RefusedSequence>[];

  var _activeTotal = 0;
  var _activeBackground = 0;

  DateTime? _pausedUntil;
  var _consecutiveRateLimits = 0;
  var _cooldownTimerRunning = false;

  /// Marks that one page of [group] started loading/OCR. Must be paired with
  /// [end] on every exit path, or partial batches will wait indefinitely.
  void begin(String group) {
    // Nothing of this group is under way: a chapter starting (again), whose
    // first batch is small so that the first pages are ready soon.
    if (!_ocrActive.containsKey(group) &&
        !_pending.containsKey(group) &&
        !_readyQueue.any((batch) => batch.group == group) &&
        !_retrySleeping.any((batch) => batch.group == group) &&
        !_inFlight.any((batch) => batch.group == group)) {
      _batchesSent.remove(group);
    }
    _ocrActive[group] = (_ocrActive[group] ?? 0) + 1;
  }

  /// Marks that one page of [group] finished loading/OCR (or exited early).
  void end(String group) {
    var left = (_ocrActive[group] ?? 0) - 1;
    if (left <= 0) {
      _ocrActive.remove(group);
    } else {
      _ocrActive[group] = left;
    }
    _schedule();
  }

  /// Submits [job] for translation. Optional [onResult] runs synchronously
  /// before the comic lock is released so the next batch sees the stored page.
  Future<List<String>> submit(
    PageLines job, {
    void Function(List<String> translations)? onResult,
  }) {
    var entry = _PageEntry(job, onResult: onResult);
    var batchable =
        !job.urgent && job.comic != null && (canBatch?.call() ?? true);
    if (!batchable) {
      _readyQueue.add(_RequestBatch(
        entries: [entry],
        group: job.group,
        comic: null,
        target: job.target,
      ));
    } else {
      _pending.putIfAbsent(job.group, () => []).add(entry);
    }
    _schedule();
    return entry.completer.future;
  }

  /// Promotes any queued page matching [storeKey] so its batch is sent right
  /// away and protected from background cancellation.
  void hurry(String storeKey) {
    var found = false;
    void mark(Iterable<_PageEntry> entries) {
      for (var entry in entries) {
        if (entry.job.storeKey == storeKey) {
          entry.urgent = true;
          entry.cancelled = false;
          found = true;
        }
      }
    }

    for (var list in _pending.values) {
      mark(list);
    }
    for (var batch in _readyQueue) {
      mark(batch.entries);
    }
    for (var batch in _retrySleeping) {
      mark(batch.entries);
    }
    for (var batch in _inFlight) {
      mark(batch.entries);
    }
    for (var seq in _activeRefusedSequences) {
      mark(seq.remaining);
    }
    if (found) _schedule();
  }

  /// Drops unsent background pages matching [test] (including those waiting for
  /// retry or cooldown) with [TranslationCancelled]. A request on the wire is
  /// left to finish, as it is paid for already, but is not sent again if it
  /// fails. Pages awaited by the foreground (urgent or hurried) are left alone.
  void cancel(bool Function(String storeKey) test) {
    bool shouldDrop(_PageEntry entry) =>
        !entry.urgent && test(entry.job.storeKey);

    var emptyGroups = <String>[];
    for (var entry in _pending.entries) {
      _dropMatching(entry.value, shouldDrop);
      if (entry.value.isEmpty) emptyGroups.add(entry.key);
    }
    for (var group in emptyGroups) {
      _pending.remove(group);
    }

    for (var batch in _inFlight) {
      for (var entry in batch.entries) {
        if (shouldDrop(entry)) entry.cancelled = true;
      }
    }

    for (var seq in _activeRefusedSequences) {
      _dropMatching(seq.remaining, shouldDrop);
    }

    // The page that was to go on with its sequence once done.
    var cutOff = <_RefusedSequence>{};
    void dropped(_RequestBatch batch) {
      if (batch.refusedSequence case var seq?) cutOff.add(seq);
    }

    _readyQueue.removeWhere((batch) {
      _dropMatching(batch.entries, shouldDrop);
      if (batch.entries.isEmpty) {
        dropped(batch);
        return true;
      }
      return false;
    });

    _retrySleeping.removeWhere((batch) {
      _dropMatching(batch.entries, shouldDrop);
      if (batch.entries.isEmpty) {
        _releaseComicLock(batch);
        dropped(batch);
        return true;
      }
      return false;
    });

    // Pages the reader waits for are left in the sequence: go on with them.
    cutOff.forEach(_advanceRefusedSequence);

    _schedule();
  }

  static void _dropMatching(
    List<_PageEntry> list,
    bool Function(_PageEntry) test,
  ) {
    for (var i = list.length - 1; i >= 0; i--) {
      if (test(list[i])) {
        var removed = list.removeAt(i);
        removed.completeError(const TranslationCancelled());
      }
    }
  }

  // ------------------------------------------------------------- scheduling

  int _batchPageLimit(String group) {
    var sent = _batchesSent[group] ?? 0;
    if (sent == 0) return 3;
    if (sent == 1) return 6;
    return 10;
  }

  bool _isGroupReady(String group, List<_PageEntry> list) {
    if (list.isEmpty) return false;
    if (list.any((e) => e.urgent)) return true;
    if ((_ocrActive[group] ?? 0) == 0) return true;
    if (list.length >= _batchPageLimit(group)) return true;
    var lines = 0;
    var chars = 0;
    for (var entry in list) {
      lines += entry.job.lines.length;
      chars += entry.charCount;
      if (lines >= maxBatchLines || chars >= maxBatchChars) return true;
    }
    return false;
  }

  _RequestBatch _carveBatch(String group) {
    var list = _pending[group]!;
    var pageLimit = _batchPageLimit(group);
    var candidates = List<_PageEntry>.of(list);
    if (candidates.any((e) => e.urgent)) {
      // Keep hurried pages in the batch dispatched right now.
      candidates.sort((a, b) {
        if (a.urgent == b.urgent) return 0;
        return a.urgent ? -1 : 1;
      });
    }
    var picked = <_PageEntry>[];
    var lines = 0;
    var chars = 0;
    for (var entry in candidates) {
      if (picked.length >= pageLimit) break;
      var pLines = entry.job.lines.length;
      var pChars = entry.charCount;
      if (picked.isNotEmpty &&
          (lines + pLines > maxBatchLines || chars + pChars > maxBatchChars)) {
        break;
      }
      picked.add(entry);
      lines += pLines;
      chars += pChars;
      if (lines >= maxBatchLines || chars >= maxBatchChars) break;
    }
    var pickedSet = picked.toSet();
    list.removeWhere(pickedSet.contains);
    if (list.isEmpty) _pending.remove(group);
    picked.sort((a, b) => a.job.page.compareTo(b.job.page));
    _batchesSent[group] = (_batchesSent[group] ?? 0) + 1;
    var first = picked.first.job;
    return _RequestBatch(
      entries: picked,
      group: group,
      comic: first.comic,
      target: first.target,
    );
  }

  void _schedule() {
    if (_pausedUntil != null) return;
    while (_activeTotal < maxTotal) {
      // 1. Urgent requests in _readyQueue always go first.
      var urgentIndex = _readyQueue.indexWhere((b) => b.isUrgent);
      if (urgentIndex >= 0) {
        var batch = _readyQueue.removeAt(urgentIndex);
        _dispatch(batch, asUrgent: true);
        continue;
      }

      // 2. Hurried pending batches also use urgent priority.
      String? hurriedGroup;
      for (var entry in _pending.entries) {
        if (entry.value.any((e) => e.urgent)) {
          hurriedGroup = entry.key;
          break;
        }
      }
      if (hurriedGroup != null) {
        var batch = _carveBatch(hurriedGroup);
        _dispatch(batch, asUrgent: true);
        continue;
      }

      // 3. Background work uses at most [maxBackground] slots.
      if (_activeBackground >= maxBackground) break;

      // Prefer already-formed batches (splits, retries, single non-batchable).
      var readyIndex = _readyQueue.indexWhere(
        (b) => b.comic == null || !_lockedComics.contains(b.comic),
      );
      if (readyIndex >= 0) {
        var batch = _readyQueue.removeAt(readyIndex);
        _dispatch(batch, asUrgent: false);
        continue;
      }

      // 4. Carve a ready batch from _pending.
      String? readyGroup;
      for (var entry in _pending.entries) {
        var list = entry.value;
        if (list.isEmpty) continue;
        var comic = list.first.job.comic;
        if (comic != null && _lockedComics.contains(comic)) continue;
        if (_isGroupReady(entry.key, list)) {
          readyGroup = entry.key;
          break;
        }
      }
      if (readyGroup != null) {
        var batch = _carveBatch(readyGroup);
        _dispatch(batch, asUrgent: false);
        continue;
      }

      break;
    }
  }

  void _releaseComicLock(_RequestBatch batch) {
    if (batch.holdsComicLock && batch.comic != null) {
      _lockedComics.remove(batch.comic);
      batch.holdsComicLock = false;
    }
  }

  void _dispatch(_RequestBatch batch, {required bool asUrgent}) {
    _activeTotal++;
    if (!asUrgent) _activeBackground++;
    batch.countedAsBackground = !asUrgent;
    if (batch.comic != null && !_lockedComics.contains(batch.comic)) {
      _lockedComics.add(batch.comic!);
      batch.holdsComicLock = true;
    }
    _inFlight.add(batch);
    unawaited(_execute(batch));
  }

  Future<void> _execute(_RequestBatch batch) async {
    var jobs = [for (var e in batch.entries) e.job];
    PagesAnswer answer;
    try {
      var (names, previous) = prepareContext?.call(jobs) ??
          (const <String, String>{}, const <(String, String)>[]);
      answer = await send(jobs, names, previous);
    } on TranslationException catch (e, s) {
      _onFinishInFlight(batch);
      _handleException(batch, e, s);
      return;
    } catch (e, s) {
      _onFinishInFlight(batch);
      _releaseComicLock(batch);
      _failBatch(batch, e, s);
      _schedule();
      return;
    }

    _onFinishInFlight(batch);
    _consecutiveRateLimits = 0;

    if (answer.pages.length != batch.entries.length) {
      _handleBadAnswer(
        batch,
        TranslationException(
          TranslationFailure.badAnswer,
          'sent ${batch.entries.length} pages, got ${answer.pages.length} back',
        ),
        StackTrace.current,
      );
      return;
    }

    var succeeded = <(_PageEntry, List<String>)>[];
    var failed = <_PageEntry>[];
    for (var i = 0; i < batch.entries.length; i++) {
      var result = answer.pages[i];
      if (result != null) {
        succeeded.add((batch.entries[i], result));
      } else {
        failed.add(batch.entries[i]);
      }
    }

    // Persist succeeded pages and newly learned names synchronously before
    // releasing the comic lock so the next batch sees them immediately.
    if (succeeded.isNotEmpty) {
      for (var (entry, lines) in succeeded) {
        try {
          entry.onResult?.call(lines);
        } catch (e, s) {
          // Could not be saved (storage full, say). The page fails; the queue
          // must go on.
          entry.completeError(e, s);
        }
      }
      if (answer.names.isNotEmpty) {
        try {
          onNames?.call(jobs, answer.names);
        } catch (e, s) {
          Log.error('Page Translation', 'Failed to save names: $e\n$s');
        }
      }
      for (var (entry, lines) in succeeded) {
        entry.complete(lines);
      }
    }

    if (failed.isEmpty) {
      _releaseComicLock(batch);
      if (batch.refusedSequence case var seq?) {
        seq.consecutiveRefusals = 0;
        _advanceRefusedSequence(seq);
      }
      _schedule();
      return;
    }

    if (failed.length < batch.entries.length) {
      // Partial mismatch: resend only the mismatched pages as one batch.
      _releaseComicLock(batch);
      _dropMatching(failed, (entry) => entry.cancelled && !entry.urgent);
      if (failed.isEmpty) {
        _schedule();
        return;
      }
      _readyQueue.insert(
        0,
        _RequestBatch(
          entries: failed,
          group: batch.group,
          comic: batch.comic,
          target: batch.target,
          refusedSequence: batch.refusedSequence,
        ),
      );
      _schedule();
      return;
    }

    // Every page in the batch mismatched.
    _handleBadAnswer(
      batch,
      TranslationException(
        TranslationFailure.badAnswer,
        'sent ${batch.entries.length} pages, none matched line counts',
      ),
      StackTrace.current,
    );
  }

  void _onFinishInFlight(_RequestBatch batch) {
    _inFlight.remove(batch);
    _activeTotal--;
    if (batch.countedAsBackground) _activeBackground--;
  }

  // ------------------------------------------------------- error handling

  /// Drops the pages of a failed [batch] that were cancelled while it was on
  /// the wire. Returns whether none is left to send again.
  bool _dropCancelled(_RequestBatch batch) {
    _dropMatching(batch.entries, (entry) => entry.cancelled && !entry.urgent);
    if (batch.entries.isNotEmpty) return false;
    _releaseComicLock(batch);
    if (batch.refusedSequence case var seq?) _advanceRefusedSequence(seq);
    _schedule();
    return true;
  }

  void _handleException(
    _RequestBatch batch,
    TranslationException e,
    StackTrace s,
  ) {
    if (_dropCancelled(batch)) return;
    switch (e.failure) {
      case TranslationFailure.badAnswer:
        _handleBadAnswer(batch, e, s);
      case TranslationFailure.refused:
        _handleRefused(batch, e, s);
      case TranslationFailure.unauthorized:
        _releaseComicLock(batch);
        _failBatch(batch, e, s, advanceRefused: false);
        _failGroup(batch.group, e, s);
        _schedule();
      case TranslationFailure.notFound:
        _releaseComicLock(batch);
        _failBatch(batch, e, s);
        _schedule();
      case TranslationFailure.rateLimited:
        _handleRateLimited(batch, e, s);
      case TranslationFailure.other:
        if (e.isRetryable) {
          _handleRetryable(batch, e, s);
        } else {
          _releaseComicLock(batch);
          _failBatch(batch, e, s);
          _schedule();
        }
    }
  }

  void _handleBadAnswer(
    _RequestBatch batch,
    TranslationException e,
    StackTrace s,
  ) {
    if (_dropCancelled(batch)) return;
    _releaseComicLock(batch);
    var n = batch.entries.length;
    if (n > 1) {
      var mid = (n + 1) ~/ 2;
      var left = _RequestBatch(
        entries: batch.entries.sublist(0, mid),
        group: batch.group,
        comic: batch.comic,
        target: batch.target,
      );
      var right = _RequestBatch(
        entries: batch.entries.sublist(mid),
        group: batch.group,
        comic: batch.comic,
        target: batch.target,
      );
      _readyQueue.insert(0, right);
      _readyQueue.insert(0, left);
      _schedule();
      return;
    }
    if (batch.singlePageRetries < 1) {
      _readyQueue.insert(
        0,
        _RequestBatch(
          entries: batch.entries,
          group: batch.group,
          comic: batch.comic,
          target: batch.target,
          singlePageRetries: batch.singlePageRetries + 1,
          refusedSequence: batch.refusedSequence,
        ),
      );
      _schedule();
      return;
    }
    _failBatch(batch, e, s);
    _schedule();
  }

  void _handleRefused(
    _RequestBatch batch,
    TranslationException e,
    StackTrace s,
  ) {
    _releaseComicLock(batch);
    if (batch.entries.length > 1) {
      var seq = _RefusedSequence(
        remaining: List<_PageEntry>.of(batch.entries),
        group: batch.group,
        comic: batch.comic,
        target: batch.target,
      );
      _activeRefusedSequences.add(seq);
      _advanceRefusedSequence(seq);
      _schedule();
      return;
    }
    var seq = batch.refusedSequence;
    _failBatch(batch, e, s, advanceRefused: false);
    if (seq != null) {
      seq.consecutiveRefusals++;
      if (seq.consecutiveRefusals >= _refusedStopCount) {
        for (var entry in seq.remaining) {
          entry.completeError(e, s);
        }
        seq.remaining.clear();
        _activeRefusedSequences.remove(seq);
      } else {
        _advanceRefusedSequence(seq);
      }
    }
    _schedule();
  }

  void _advanceRefusedSequence(_RefusedSequence seq) {
    while (seq.remaining.isNotEmpty && seq.remaining.first.done) {
      seq.remaining.removeAt(0);
    }
    if (seq.remaining.isEmpty) {
      _activeRefusedSequences.remove(seq);
      return;
    }
    var next = seq.remaining.removeAt(0);
    _readyQueue.insert(
      0,
      _RequestBatch(
        entries: [next],
        group: seq.group,
        comic: seq.comic,
        target: seq.target,
        refusedSequence: seq,
      ),
    );
  }

  void _handleRetryable(
    _RequestBatch batch,
    TranslationException e,
    StackTrace s,
  ) {
    if (batch.retryAttempt >= _retryDelays.length) {
      _releaseComicLock(batch);
      _failBatch(batch, e, s);
      _schedule();
      return;
    }
    var delay = e.retryAfter != null
        ? _capDuration(e.retryAfter!, _maxRetryAfter)
        : _retryDelays[batch.retryAttempt];
    batch.retryAttempt++;
    _retrySleeping.add(batch);
    // Keep the comic lock while sleeping so later batches of the same comic
    // wait for this batch, while freeing the HTTP slot for other work.
    _schedule();
    unawaited(wait(delay).then((_) {
      if (!_retrySleeping.remove(batch)) return;
      _releaseComicLock(batch);
      if (batch.entries.isEmpty) {
        _schedule();
        return;
      }
      _readyQueue.insert(0, batch);
      _schedule();
    }));
  }

  void _handleRateLimited(
    _RequestBatch batch,
    TranslationException e,
    StackTrace s,
  ) {
    _releaseComicLock(batch);
    if (batch.rateLimitWaits >= _maxRateLimitWaits) {
      _failBatch(batch, e, s);
      _schedule();
      return;
    }
    batch.rateLimitWaits++;
    var currentNow = now();
    var alreadyPaused = _cooldownTimerRunning && _pausedUntil != null;
    Duration delay;
    if (e.retryAfter != null) {
      delay = _capDuration(e.retryAfter!, _maxRetryAfter);
      if (!alreadyPaused) _consecutiveRateLimits++;
    } else if (alreadyPaused) {
      delay = _pausedUntil!.difference(currentNow);
    } else {
      var index =
          _consecutiveRateLimits.clamp(0, _rateLimitBackoff.length - 1);
      delay = _rateLimitBackoff[index];
      _consecutiveRateLimits++;
    }
    var targetUntil = currentNow.add(delay);
    if (_pausedUntil == null || targetUntil.isAfter(_pausedUntil!)) {
      _pausedUntil = targetUntil;
    }
    _readyQueue.insert(0, batch);
    _startCooldownTimer(delay, targetUntil);
  }

  void _startCooldownTimer(Duration delay, DateTime waitingFor) {
    if (_cooldownTimerRunning) return;
    _cooldownTimerRunning = true;
    unawaited(wait(delay).then((_) {
      _cooldownTimerRunning = false;
      var until = _pausedUntil;
      if (until != null && until.isAfter(waitingFor)) {
        // Extended while waiting; wait only for the extra delta so tests whose
        // fake wait does not advance [now] still terminate cleanly.
        var byWait = until.difference(waitingFor);
        var byClock = until.difference(now());
        var extra = byClock < byWait ? byClock : byWait;
        if (extra > Duration.zero) {
          _startCooldownTimer(extra, until);
          return;
        }
      }
      _pausedUntil = null;
      _schedule();
    }));
  }

  void _failBatch(
    _RequestBatch batch,
    Object error,
    StackTrace stack, {
    bool advanceRefused = true,
  }) {
    for (var entry in batch.entries) {
      entry.completeError(error, stack);
    }
    if (advanceRefused && batch.refusedSequence != null) {
      var seq = batch.refusedSequence!;
      seq.consecutiveRefusals = 0;
      _advanceRefusedSequence(seq);
    }
  }

  /// Fails every unsent entry belonging to [group] (used after 401/403).
  void _failGroup(String group, Object error, StackTrace stack) {
    var pending = _pending.remove(group);
    if (pending != null) {
      for (var entry in pending) {
        entry.completeError(error, stack);
      }
    }
    _readyQueue.removeWhere((batch) {
      for (var i = batch.entries.length - 1; i >= 0; i--) {
        if (batch.entries[i].job.group == group) {
          batch.entries.removeAt(i).completeError(error, stack);
        }
      }
      return batch.entries.isEmpty;
    });
    _retrySleeping.removeWhere((batch) {
      for (var i = batch.entries.length - 1; i >= 0; i--) {
        if (batch.entries[i].job.group == group) {
          batch.entries.removeAt(i).completeError(error, stack);
        }
      }
      if (batch.entries.isEmpty) {
        _releaseComicLock(batch);
        return true;
      }
      return false;
    });
    for (var seq in List.of(_activeRefusedSequences)) {
      if (seq.group != group) continue;
      for (var entry in seq.remaining) {
        entry.completeError(error, stack);
      }
      seq.remaining.clear();
      _activeRefusedSequences.remove(seq);
    }
  }

  static Duration _capDuration(Duration value, Duration max) =>
      value > max ? max : value;
}

class _PageEntry {
  _PageEntry(this.job, {this.onResult})
      : charCount = job.lines.fold(0, (sum, line) => sum + line.length),
        urgent = job.urgent;

  final PageLines job;
  final void Function(List<String> translations)? onResult;
  final int charCount;
  bool urgent;

  /// Cancelled while its request was on the wire: not to be sent again.
  bool cancelled = false;
  final completer = Completer<List<String>>();
  bool done = false;

  void complete(List<String> lines) {
    if (done) return;
    done = true;
    completer.complete(lines);
  }

  void completeError(Object error, [StackTrace? stack]) {
    if (done) return;
    done = true;
    completer.completeError(error, stack);
  }
}

class _RequestBatch {
  _RequestBatch({
    required this.entries,
    required this.group,
    required this.comic,
    required this.target,
    this.singlePageRetries = 0,
    this.refusedSequence,
  });

  final List<_PageEntry> entries;
  final String group;
  final String? comic;
  final TargetLanguage target;
  int retryAttempt = 0;
  int rateLimitWaits = 0;
  int singlePageRetries;
  final _RefusedSequence? refusedSequence;

  bool countedAsBackground = false;
  bool holdsComicLock = false;

  bool get isUrgent => entries.any((e) => e.urgent);
}

class _RefusedSequence {
  _RefusedSequence({
    required this.remaining,
    required this.group,
    required this.comic,
    required this.target,
  });

  final List<_PageEntry> remaining;
  final String group;
  final String? comic;
  final TargetLanguage target;
  int consecutiveRefusals = 0;
}
