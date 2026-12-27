import 'package:flutter/material.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/page_translation/comic_translation_queue.dart';
import 'package:pica_comic/foundation/page_translation/page_translation_service.dart';
import 'package:pica_comic/foundation/page_translation/translation_tasks.dart';
import 'package:pica_comic/foundation/page_translation/translator.dart';
import 'package:pica_comic/pages/settings/translation_names_page.dart';
import 'package:pica_comic/pages/settings/translation_settings_page.dart';
import 'package:pica_comic/tools/translations.dart';

/// Which tasks the page shows.
enum _Filter {
  all('全部', '没有翻译任务。在阅读器里点翻译按钮后, 本章会在后台翻译, 退出漫画也会继续。'),
  active('进行中', '没有进行中的任务'),
  succeeded('成功', '没有成功的任务'),
  failed('失败', '没有失败的任务');

  const _Filter(this.label, this.empty);

  final String label;

  /// Shown when no task is in the filter.
  final String empty;

  bool matches(TranslationTask task) => switch (this) {
        all => true,
        active => task.isActive,
        succeeded => task.isSucceeded,
        failed => task.isFailed,
      };
}

/// The chapters being translated in the background, and how the last ones
/// went.
class TranslationTasksPage extends StatefulWidget {
  const TranslationTasksPage({super.key});

  @override
  State<TranslationTasksPage> createState() => _TranslationTasksPageState();
}

class _TranslationTasksPageState extends State<TranslationTasksPage> {
  var filter = _Filter.all;

  @override
  Widget build(BuildContext context) {
    var tasks = TranslationTasks.instance;
    var queue = ComicTranslationQueue.instance;
    return ListenableBuilder(
      listenable: Listenable.merge([tasks, queue]),
      builder: (context, _) {
        var list = tasks.standaloneTasks;
        var shown = list.where(filter.matches).toList();
        var jobs = queue.jobs;
        var hasFinished = list.any((task) => !task.isActive) ||
            jobs.any((job) => job.isFinished);
        return Scaffold(
          appBar: Appbar(
            title: Text('翻译任务'.tl),
            actions: [
              if (list.any((task) => task.isFailed))
                Tooltip(
                  message: '重试所有失败'.tl,
                  child: IconButton(
                    icon: const Icon(Icons.replay),
                    onPressed: tasks.retryAllFailed,
                  ),
                ),
              if (hasFinished)
                Tooltip(
                  message: '清除已完成'.tl,
                  child: IconButton(
                    icon: const Icon(Icons.clear_all),
                    onPressed: () {
                      list.where((task) => !task.isActive).forEach(_stopRedo);
                      tasks.clearFinished();
                      queue.clearFinished();
                    },
                  ),
                ),
            ],
          ),
          body: jobs.isEmpty
              ? Column(
                  children: [
                    _buildFilterRow(list),
                    Expanded(
                      child: shown.isEmpty
                          ? Center(
                              child: Padding(
                                padding: const EdgeInsets.all(24),
                                child: Text(
                                  filter.empty.tl,
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                      color: context.colorScheme.outline),
                                ),
                              ),
                            )
                          : ListView(
                              children: [
                                for (var task in shown) _TaskTile(task),
                              ],
                            ),
                    ),
                  ],
                )
              : ListView(
                  children: [
                    _buildQueueHeader(context, queue),
                    for (var job in jobs) _ComicJobTile(job, queue),
                    const Divider(),
                    _buildFilterRow(list),
                    if (shown.isEmpty)
                      Padding(
                        padding: const EdgeInsets.all(24),
                        child: Text(
                          filter.empty.tl,
                          textAlign: TextAlign.center,
                          style: TextStyle(color: context.colorScheme.outline),
                        ),
                      )
                    else
                      for (var task in shown) _TaskTile(task),
                  ],
                ),
        );
      },
    );
  }

  Widget _buildFilterRow(List<TranslationTask> list) {
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
      child: Row(
        children: [
          for (var f in _Filter.values)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: ChoiceChip(
                label: Text('${f.label.tl} (${list.where(f.matches).length})'),
                selected: filter == f,
                onSelected: (_) => setState(() => filter = f),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildQueueHeader(
      BuildContext context, ComicTranslationQueue queue) {
    String? note;
    if (queue.restoredPaused) {
      note = '已暂停, 点继续接着翻'.tl;
    } else if (queue.pauseReason != null) {
      note = '${'API key无效或为空, 请到翻译设置里检查'.tl}: ${queue.pauseReason}';
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 8, 12, 4),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '整本翻译'.tl,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                if (note != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(
                      note,
                      style: TextStyle(
                        fontSize: 12,
                        color: queue.pauseReason != null
                            ? context.colorScheme.error
                            : context.colorScheme.outline,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          if (queue.hasUnfinished)
            TextButton.icon(
              icon: Icon(queue.isPaused ? Icons.play_arrow : Icons.pause),
              label: Text(queue.isPaused ? '全部继续'.tl : '全部暂停'.tl),
              onPressed: () {
                if (queue.isPaused) {
                  if (!queue.resumeAll()) _tellNotReady();
                } else {
                  queue.pauseAll();
                }
              },
            ),
        ],
      ),
    );
  }
}

void _tellNotReady() {
  var problem = PageTranslationService.instance.problem;
  if (problem == null) return;
  showToast(message: translationProblemMessage(problem));
  if (problem != TranslationProblem.unsupported) {
    App.globalTo(() => const TranslationSettingsPage());
  }
}

class _ComicJobTile extends StatelessWidget {
  const _ComicJobTile(this.job, this.queue);

  final ComicTranslationJob job;
  final ComicTranslationQueue queue;

  @override
  Widget build(BuildContext context) {
    var statusText = switch (job.status) {
      ComicTranslationStatus.waiting => '等待中'.tl,
      ComicTranslationStatus.running => '正在翻译'.tl,
      ComicTranslationStatus.paused => '已暂停'.tl,
      ComicTranslationStatus.done => '已完成'.tl,
      ComicTranslationStatus.failed => '失败'.tl,
    };
    var parts = <String>[statusText];
    if (job.totalChapters > 0) {
      var shownEp = job.status == ComicTranslationStatus.running &&
              job.currentChapterIndex > 0
          ? job.currentChapterIndex
          : job.completedChapters;
      parts.add('第 @x/@y 章'
          .tlParams({'x': '$shownEp', 'y': '${job.totalChapters}'}));
    }
    var current = job.currentTask;
    if (current != null) {
      parts.add('${current.batch.finished}/${current.batch.total} ${'页'.tl}');
    }
    if (job.failedPages > 0) {
      parts.add('${'失败'.tl}: ${job.failedPages}');
    }
    double? progress;
    if (current != null && current.batch.total > 0) {
      progress = current.batch.finished / current.batch.total;
    } else if (job.totalChapters > 0) {
      progress = job.completedChapters / job.totalChapters;
    }
    return ListTile(
      onTap: () => context.to(() => TranslationNamesPage(
            comicKey: job.comicKey,
            title: job.title,
          )),
      title: Text(
        job.title,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (progress != null) ...[
            const SizedBox(height: 6),
            LinearProgressIndicator(value: progress.clamp(0.0, 1.0)),
          ],
          const SizedBox(height: 4),
          Text(
            parts.join(' · '),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
          if (job.error != null && job.error!.isNotEmpty)
            Text(
              job.error!.tl,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: context.colorScheme.error),
            ),
        ],
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (job.status == ComicTranslationStatus.failed)
            Tooltip(
              message: '重试'.tl,
              child: IconButton(
                icon: const Icon(Icons.refresh),
                onPressed: () {
                  if (!queue.retry(job)) _tellNotReady();
                },
              ),
            ),
          Tooltip(
            message: job.isUnfinished ? '取消'.tl : '移除'.tl,
            child: IconButton(
              icon: Icon(job.isUnfinished ? Icons.close : Icons.delete_outline),
              onPressed: () => queue.cancel(job),
            ),
          ),
        ],
      ),
    );
  }
}

/// What a translation cost, in tokens, for the user to read.
String tokenUsageText(TokenUsage usage) {
  String short(int n) => n < 1000 ? '$n' : '${(n / 1000).toStringAsFixed(1)}k';
  return '输入 @i, 输出 @o token, 其中思考 @t'.tlParams({
    'i': short(usage.input),
    'o': short(usage.output),
    't': short(usage.thinking),
  });
}

class _TaskTile extends StatelessWidget {
  const _TaskTile(this.task);

  final TranslationTask task;

  @override
  Widget build(BuildContext context) {
    var batch = task.batch;
    var progress = '${'成功'.tl} ${batch.succeeded}/${batch.total}';
    if (batch.failed > 0) progress += ', ${'失败'.tl}: ${batch.failed}';
    String state;
    if (task.isWaiting) {
      state = '等待中'.tl;
    } else if (task.isRunning) {
      state = '正在翻译'.tl;
    } else if (batch.stopReason != null) {
      var reason = PageTranslationService.isKeyRejected(batch.stopReason)
          ? 'API key无效或为空, 请到翻译设置里检查'.tl
          : '翻译连续失败, 已停止'.tl;
      state = '$reason: ${PageTranslationService.shownReason(batch.stopReason)}';
    } else {
      state = '已完成'.tl;
    }
    return ListTile(
      onTap: () => context.to(() => TranslationNamesPage(
            comicKey: task.comicKey,
            title: task.title,
          )),
      title: Text(
        task.chapter == null ? task.title : '${task.title} · ${task.chapter}',
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(height: 6),
          LinearProgressIndicator(
            value: batch.total == 0 ? 1 : batch.finished / batch.total,
          ),
          const SizedBox(height: 4),
          Text('$state  $progress',
              maxLines: 3, overflow: TextOverflow.ellipsis),
          if (!task.usage.isEmpty) Text(tokenUsageText(task.usage)),
        ],
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (task.isFailed)
            Tooltip(
              message: '重试'.tl,
              child: IconButton(
                icon: const Icon(Icons.refresh),
                onPressed: () => TranslationTasks.instance.retry(task),
              ),
            ),
          Tooltip(
            message: task.isActive ? '取消'.tl : '移除'.tl,
            child: IconButton(
              icon: Icon(task.isActive ? Icons.close : Icons.delete_outline),
              onPressed: () {
                _stopRedo(task);
                TranslationTasks.instance.cancel(task);
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// Pages of [task] not translated again yet keep what they have.
void _stopRedo(TranslationTask task) => PageTranslationService.instance
    .stopRedo('${task.comicKey}@${task.ep}@');
