import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/foundation/log.dart';

import 'page_translation_service.dart';
import 'translation_tasks.dart';

/// A comic whose chapters and images can be loaded by [ComicTranslationQueue].
/// Implemented on the reader side so foundation never imports UI pages.
abstract class ComicTranslationSource {
  String get comicKey;
  String get title;

  /// 1-based chapter indices to translate, in order.
  List<int> get chapters;

  String? chapterName(int ep);

  /// Loads page URLs (or empty placeholders for downloaded chapters) of [ep].
  Future<List<String>> loadChapter(int ep);

  /// Lazy stream of page [page] (0-based) in chapter [ep]. Must not start
  /// loading until listened to.
  Stream<DownloadProgress> loadImage(int ep, int page, String url);
}

/// Input describing one comic to add to [ComicTranslationQueue].
class ComicTranslationRequest {
  const ComicTranslationRequest({
    required this.comicKey,
    required this.title,
    required this.descriptor,
  });

  final String comicKey;
  final String title;

  /// Serializable description (e.g. download id or favorite JSON) passed back
  /// to the queue's `openSource` callback, including after app restarts.
  final Map<String, dynamic> descriptor;
}

enum ComicTranslationStatus {
  waiting('waiting'),
  running('running'),
  paused('paused'),
  done('done'),
  failed('failed');

  const ComicTranslationStatus(this.token);

  final String token;

  bool get isUnfinished =>
      this == waiting || this == running || this == paused;

  static ComicTranslationStatus fromToken(Object? token) =>
      values.firstWhere((v) => v.token == token, orElse: () => paused);
}

/// Summary reported once when a run of queued comics finishes.
class ComicQueueSummary {
  const ComicQueueSummary({
    required this.succeeded,
    required this.failed,
  });

  final int succeeded;
  final int failed;
}

/// One comic in [ComicTranslationQueue].
class ComicTranslationJob {
  ComicTranslationJob({
    required this.comicKey,
    required this.title,
    required this.descriptor,
    this.totalChapters = 0,
    this.completedChapters = 0,
    this.failedPages = 0,
    this.status = ComicTranslationStatus.waiting,
    this.error,
  });

  final String comicKey;
  String title;
  final Map<String, dynamic> descriptor;

  int totalChapters;
  int completedChapters;
  int failedPages;
  ComicTranslationStatus status;
  String? error;

  /// 1-based position within [totalChapters] of the chapter currently running.
  int currentChapterIndex = 0;

  /// The chapter task currently translating this comic, if any.
  TranslationTask? get currentTask => _currentTask;
  TranslationTask? _currentTask;

  /// Incremented on pause/cancel/retry so stale async continuations exit.
  int _runId = 0;

  bool get isActive =>
      status == ComicTranslationStatus.waiting ||
      status == ComicTranslationStatus.running;

  bool get isUnfinished =>
      status == ComicTranslationStatus.waiting ||
      status == ComicTranslationStatus.running ||
      status == ComicTranslationStatus.paused;

  bool get isFinished =>
      status == ComicTranslationStatus.done ||
      status == ComicTranslationStatus.failed;

  Map<String, dynamic> toJson() => {
        'comicKey': comicKey,
        'title': title,
        'descriptor': descriptor,
        'totalChapters': totalChapters,
        'completedChapters': completedChapters,
        'failedPages': failedPages,
        'status': status.token,
        if (error != null) 'error': error,
      };

  static ComicTranslationJob? fromJson(Object? json) {
    if (json is! Map) return null;
    var comicKey = json['comicKey'];
    var title = json['title'];
    var descriptor = json['descriptor'];
    if (comicKey is! String || title is! String || descriptor is! Map) {
      return null;
    }
    var savedStatus = ComicTranslationStatus.fromToken(json['status']);
    // Unfinished jobs always come back paused after a restart so the app never
    // spends tokens silently on launch.
    var restoredStatus = savedStatus.isUnfinished
        ? ComicTranslationStatus.paused
        : savedStatus;
    return ComicTranslationJob(
      comicKey: comicKey,
      title: title,
      descriptor: Map<String, dynamic>.from(descriptor),
      totalChapters: json['totalChapters'] is int
          ? json['totalChapters'] as int
          : 0,
      completedChapters: json['completedChapters'] is int
          ? json['completedChapters'] as int
          : 0,
      failedPages:
          json['failedPages'] is int ? json['failedPages'] as int : 0,
      status: restoredStatus,
      error: json['error'] is String ? json['error'] as String : null,
    );
  }
}

typedef OpenComicSourceFn = Future<ComicTranslationSource> Function(
    Map<String, dynamic> descriptor);

/// Translates multiple whole comics in the background, in the order they were
/// added, up to `settings.parallelComics` (1–3) at a time.
class ComicTranslationQueue extends ChangeNotifier {
  ComicTranslationQueue({
    File Function()? file,
    OpenComicSourceFn? openSource,
    TranslationTasks Function()? tasks,
    PageTranslationService Function()? service,
    this.onQueueFinished,
    this.onKeyRejected,
  })  : _fileProvider =
            file ?? (() => File('${App.dataPath}/translation_queue.json')),
        _openSource = openSource,
        _tasksProvider = tasks ?? (() => TranslationTasks.instance),
        _serviceProvider = service ?? (() => PageTranslationService.instance);

  static ComicTranslationQueue _instance = ComicTranslationQueue();

  static ComicTranslationQueue get instance => _instance;

  @visibleForTesting
  static set instance(ComicTranslationQueue value) => _instance = value;

  final File Function() _fileProvider;
  OpenComicSourceFn? _openSource;
  final TranslationTasks Function() _tasksProvider;
  final PageTranslationService Function() _serviceProvider;

  /// Called once when all queued comics in a run have finished.
  void Function(ComicQueueSummary summary)? onQueueFinished;

  /// Called when an invalid API key pauses the whole queue.
  void Function(String reason)? onKeyRejected;

  final _jobs = <ComicTranslationJob>[];
  var _paused = false;
  var _restoredPaused = false;
  String? _pauseReason;

  var _ranSinceIdle = false;
  var _runSucceeded = 0;
  var _runFailed = 0;
  var _settingsListened = false;

  /// Installs the page-layer source loader and finish notifier at app startup.
  void configure({
    required OpenComicSourceFn openSource,
    void Function(ComicQueueSummary summary)? onQueueFinished,
    void Function(String reason)? onKeyRejected,
  }) {
    _openSource = openSource;
    if (onQueueFinished != null) this.onQueueFinished = onQueueFinished;
    if (onKeyRejected != null) this.onKeyRejected = onKeyRejected;
  }

  /// Jobs in enqueue order.
  List<ComicTranslationJob> get jobs => List.unmodifiable(_jobs);

  bool get isPaused => _paused;

  /// True when the queue was restored from disk on startup and has not been
  /// resumed yet.
  bool get restoredPaused => _restoredPaused;

  /// Why the whole queue paused automatically (e.g. rejected API key).
  String? get pauseReason => _pauseReason;

  bool get hasUnfinished => _jobs.any((j) => j.isUnfinished);

  bool get hasActive => _jobs.any((j) => j.isActive);

  int get runningCount =>
      _jobs.where((j) => j.status == ComicTranslationStatus.running).length;

  TranslationTasks get _tasks => _tasksProvider();
  PageTranslationService get _service => _serviceProvider();

  void _listenSettings() {
    if (_settingsListened) return;
    _settingsListened = true;
    _service.settings.addListener(_onSettingsChanged);
  }

  void _onSettingsChanged() {
    if (!_paused) _schedule();
  }

  @override
  void dispose() {
    if (_settingsListened) {
      _service.settings.removeListener(_onSettingsChanged);
      _settingsListened = false;
    }
    super.dispose();
  }

  /// Restores persisted jobs from disk. Any unfinished job is kept paused
  /// until the user explicitly calls [resumeAll]. Damaged files are ignored.
  void load() {
    _jobs.clear();
    _paused = false;
    _restoredPaused = false;
    _pauseReason = null;
    try {
      var file = _fileProvider();
      if (!file.existsSync()) return;
      var decoded = jsonDecode(file.readAsStringSync());
      if (decoded is! Map || decoded['jobs'] is! List) return;
      for (var item in decoded['jobs'] as List) {
        var job = ComicTranslationJob.fromJson(item);
        if (job != null) _jobs.add(job);
      }
      if (_jobs.any((j) => j.status == ComicTranslationStatus.paused)) {
        _paused = true;
        _restoredPaused = true;
      }
    } catch (e, s) {
      Log.error('Page Translation', 'Failed to load translation queue: $e\n$s');
      _jobs.clear();
      _paused = false;
      _restoredPaused = false;
    }
    notifyListeners();
  }

  /// Adds [requests] in order. Comics already waiting/running/paused are
  /// skipped; finished or failed ones are re-queued at the end. Returns how
  /// many were added.
  int enqueue(Iterable<ComicTranslationRequest> requests) {
    if (_service.problem != null) return 0;
    _listenSettings();
    if (!_jobs.any((j) => j.status == ComicTranslationStatus.paused)) {
      _paused = false;
      _restoredPaused = false;
      _pauseReason = null;
    }
    var added = 0;
    for (var req in requests) {
      var existingIndex =
          _jobs.indexWhere((j) => j.comicKey == req.comicKey);
      if (existingIndex >= 0) {
        if (_jobs[existingIndex].isUnfinished) continue;
        _jobs.removeAt(existingIndex);
      }
      _jobs.add(ComicTranslationJob(
        comicKey: req.comicKey,
        title: req.title,
        descriptor: Map<String, dynamic>.from(req.descriptor),
        status: _paused
            ? ComicTranslationStatus.paused
            : ComicTranslationStatus.waiting,
      ));
      added++;
    }
    if (added > 0) {
      _save();
      notifyListeners();
      _schedule();
    }
    return added;
  }

  /// Pauses every waiting and running comic and cancels their active queued
  /// chapter tasks so unsent batches are dropped without spending tokens.
  void pauseAll({String? reason}) {
    _paused = true;
    _restoredPaused = false;
    _pauseReason = reason;
    for (var job in _jobs) {
      if (job.isActive) {
        job._runId++;
        job.status = ComicTranslationStatus.paused;
        _cancelJobTask(job);
      }
    }
    _ranSinceIdle = false;
    _runSucceeded = 0;
    _runFailed = 0;
    _save();
    notifyListeners();
  }

  /// Resumes all paused comics. Returns false if translation is not ready
  /// (`service.problem != null`).
  bool resumeAll() {
    if (_service.problem != null) return false;
    _listenSettings();
    _paused = false;
    _restoredPaused = false;
    _pauseReason = null;
    for (var job in _jobs) {
      if (job.status == ComicTranslationStatus.paused) {
        job.status = ComicTranslationStatus.waiting;
        job.error = null;
      }
    }
    _save();
    notifyListeners();
    _schedule();
    return true;
  }

  /// Retries a failed comic from chapter 1, skipping pages that already have a
  /// stored translation. Returns false if translation is not ready.
  bool retry(ComicTranslationJob job) {
    if (_service.problem != null) return false;
    if (!_jobs.contains(job) || job.status != ComicTranslationStatus.failed) {
      return false;
    }
    _listenSettings();
    job._runId++;
    job.error = null;
    job.failedPages = 0;
    job.completedChapters = 0;
    job.currentChapterIndex = 0;
    if (_paused && !_jobs.any((j) => j.status == ComicTranslationStatus.paused)) {
      _paused = false;
      _restoredPaused = false;
      _pauseReason = null;
    }
    job.status = _paused
        ? ComicTranslationStatus.paused
        : ComicTranslationStatus.waiting;
    _save();
    notifyListeners();
    _schedule();
    return true;
  }

  /// Cancels and removes [job]. If it is running a queued chapter task, that
  /// task is cancelled so unsent batches are dropped.
  void cancel(ComicTranslationJob job) {
    if (!_jobs.contains(job)) return;
    job._runId++;
    _cancelJobTask(job);
    _jobs.remove(job);
    if (!_jobs.any((j) => j.status == ComicTranslationStatus.paused)) {
      _paused = false;
      _restoredPaused = false;
      _pauseReason = null;
    }
    if (!hasActive) {
      _ranSinceIdle = false;
      _runSucceeded = 0;
      _runFailed = 0;
    }
    _save();
    notifyListeners();
    _schedule();
  }

  /// Removes completed and failed jobs from the list.
  void clearFinished() {
    var before = _jobs.length;
    _jobs.removeWhere((j) => j.isFinished);
    if (_jobs.length == before) return;
    _save();
    notifyListeners();
  }

  void _cancelJobTask(ComicTranslationJob job) {
    var task = job._currentTask;
    job._currentTask = null;
    // The reader may have started the chapter again just now; nothing else
    // would stop that task, as it counts as the queue's.
    while (task != null) {
      if (task.queued) _tasks.cancel(task);
      task = task.replacedBy;
    }
  }

  // ------------------------------------------------------------- scheduling

  void _schedule() {
    if (_paused || _service.problem != null) return;
    var limit = _service.settings.parallelComics;
    var running = runningCount;
    while (running < limit) {
      var next = _jobs
          .where((j) => j.status == ComicTranslationStatus.waiting)
          .firstOrNull;
      if (next == null) break;
      next.status = ComicTranslationStatus.running;
      next.error = null;
      _ranSinceIdle = true;
      running++;
      _save();
      notifyListeners();
      unawaited(_runJob(next));
    }
  }

  Future<void> _runJob(ComicTranslationJob job) async {
    var runId = ++job._runId;
    var open = _openSource;
    if (open == null) {
      if (job._runId != runId) return;
      job.status = ComicTranslationStatus.failed;
      job.error = '未初始化翻译来源';
      _finishJob(job);
      return;
    }

    ComicTranslationSource source;
    try {
      source = await open(job.descriptor);
    } catch (e) {
      if (job._runId != runId) return;
      job.status = ComicTranslationStatus.failed;
      job.error = _errorText(e);
      _finishJob(job);
      return;
    }
    if (job._runId != runId) return;

    if (source.title.isNotEmpty) job.title = source.title;
    var chapters = source.chapters;
    if (chapters.isEmpty) {
      job.status = ComicTranslationStatus.failed;
      job.error = '没有可翻译的章节';
      _finishJob(job);
      return;
    }
    job.totalChapters = chapters.length;
    job.completedChapters = 0;
    job.failedPages = 0;
    var chapterErrors = <String>[];
    _save();
    notifyListeners();

    for (var idx = 0; idx < chapters.length; idx++) {
      if (job._runId != runId) return;
      var ep = chapters[idx];
      job.currentChapterIndex = idx + 1;
      notifyListeners();

      List<String> urls;
      try {
        urls = await source.loadChapter(ep);
      } catch (e) {
        if (job._runId != runId) return;
        chapterErrors.add(_errorText(e));
        job.completedChapters = idx + 1;
        _save();
        notifyListeners();
        continue;
      }
      if (job._runId != runId) return;

      var pageCount = urls.length;
      if (pageCount == 0) {
        job.completedChapters = idx + 1;
        _save();
        notifyListeners();
        continue;
      }

      var existingTask = _tasks.find(source.comicKey, ep);
      if (existingTask == null &&
          _allPagesStored(source.comicKey, ep, pageCount)) {
        job.completedChapters = idx + 1;
        _save();
        notifyListeners();
        continue;
      }

      var usesModel =
          _service.settings.activeProvider?.kind.usesModel ?? false;
      var chapterPrefix = '${source.comicKey}@$ep@';
      TranslationTask? started;
      started = _tasks.start(
        comicKey: source.comicKey,
        ep: ep,
        title: source.title,
        chapter: source.chapterName(ep),
        pages: [for (var i = 0; i < pageCount; i++) i],
        parallel: usesModel ? 24 : 2,
        queued: true,
        onStop: () => _service.stopTask(chapterPrefix),
        translatePage: (page) {
          var pageKey = '${source.comicKey}@$ep@$page';
          if (_service.hasStored(pageKey)) return Future.value(null);
          return _service.translateInBackground(
            source.loadImage(ep, page, urls[page]),
            pageKey,
            draw: false,
            preferred: () => started?.inReader ?? false,
          );
        },
      );

      var current = started;
      job._currentTask = current;
      notifyListeners();

      while (true) {
        await current.whenDone;
        if (job._runId != runId) return;
        if (current.replacedBy case var next?) {
          // Reader restarted this chapter (e.g. settings changed or redo);
          // follow the replacement task instead of treating it as cancelled.
          current = next;
          job._currentTask = current;
          notifyListeners();
          continue;
        }
        break;
      }
      job._currentTask = null;
      if (job._runId != runId) return;

      if (current.batch.isCancelled) {
        // A reader-started non-queued task we attached to was cancelled in the
        // reader; start our own queued task for the remaining pages of [ep].
        if (!current.queued) {
          idx--;
          continue;
        }
        return;
      }

      var stopReason = current.batch.stopReason;
      if (stopReason != null) {
        if (PageTranslationService.isKeyRejected(stopReason)) {
          var reason = PageTranslationService.shownReason(stopReason) ?? '';
          job.error = reason;
          pauseAll(reason: reason);
          onKeyRejected?.call(reason);
          return;
        }
        job.failedPages += current.batch.failed;
        job.status = ComicTranslationStatus.failed;
        job.error = PageTranslationService.shownReason(stopReason);
        _finishJob(job);
        return;
      }

      job.failedPages += current.batch.failed;
      job.completedChapters = idx + 1;
      _save();
      notifyListeners();
    }

    if (job._runId != runId) return;
    if (chapterErrors.isNotEmpty || job.failedPages > 0) {
      job.status = ComicTranslationStatus.failed;
      job.error = chapterErrors.isNotEmpty ? chapterErrors.first : null;
    } else {
      job.status = ComicTranslationStatus.done;
      job.error = null;
    }
    _finishJob(job);
  }

  bool _allPagesStored(String comicKey, int ep, int pageCount) {
    for (var i = 0; i < pageCount; i++) {
      if (!_service.hasStored('$comicKey@$ep@$i')) return false;
    }
    return true;
  }

  void _finishJob(ComicTranslationJob job) {
    job._currentTask = null;
    if (job.status == ComicTranslationStatus.done) {
      _runSucceeded++;
    } else if (job.status == ComicTranslationStatus.failed) {
      _runFailed++;
    }
    _save();
    notifyListeners();
    _schedule();
    if (!_paused && !hasActive && _ranSinceIdle) {
      var summary = ComicQueueSummary(
        succeeded: _runSucceeded,
        failed: _runFailed,
      );
      _ranSinceIdle = false;
      _runSucceeded = 0;
      _runFailed = 0;
      onQueueFinished?.call(summary);
    }
  }

  void _save() {
    try {
      var file = _fileProvider();
      file.parent.createSync(recursive: true);
      var tmp = File('${file.path}.tmp');
      tmp.writeAsStringSync(jsonEncode({
        'paused': _paused,
        'jobs': [for (var job in _jobs) job.toJson()],
      }));
      tmp.renameSync(file.path);
    } catch (e, s) {
      Log.error('Page Translation', 'Failed to save translation queue: $e\n$s');
    }
  }

  static String _errorText(Object error) {
    var text = '$error';
    if (text.startsWith('Exception: ')) {
      return text.substring('Exception: '.length);
    }
    return text;
  }
}
