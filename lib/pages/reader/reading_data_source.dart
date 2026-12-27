import 'package:flutter/material.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/foundation/page_translation/comic_translation_queue.dart';
import 'package:pica_comic/foundation/page_translation/page_translation_service.dart';
import 'package:pica_comic/network/custom_download_model.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/download_model.dart';
import 'package:pica_comic/network/eh_network/eh_download_model.dart';
import 'package:pica_comic/network/eh_network/eh_main_network.dart';
import 'package:pica_comic/network/hitomi_network/hitomi_download_model.dart';
import 'package:pica_comic/network/hitomi_network/hitomi_main_network.dart';
import 'package:pica_comic/network/htmanga_network/ht_download_model.dart';
import 'package:pica_comic/network/htmanga_network/htmanga_main_network.dart';
import 'package:pica_comic/network/jm_network/jm_download.dart';
import 'package:pica_comic/network/jm_network/jm_network.dart';
import 'package:pica_comic/network/nhentai_network/download.dart';
import 'package:pica_comic/network/nhentai_network/nhentai_main_network.dart';
import 'package:pica_comic/network/picacg_network/methods.dart';
import 'package:pica_comic/network/picacg_network/picacg_download_model.dart';
import 'package:pica_comic/network/rule34video/download.dart';
import 'package:pica_comic/network/rule34video/models.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:pica_comic/pages/settings/translation_settings_page.dart';
import 'package:pica_comic/tools/translations.dart';

/// Whether [item] is a video entry (unsupported by page translation).
bool isVideoFavorite(FavoriteItem item) =>
    item.type.key == rule34videoKey.hashCode;

/// Builds a [ReadingData] for a downloaded comic, matching `ReadComic.read` so
/// `translationComicKey` and `translationKey` match the reader identically.
/// Returns null for videos or uninstalled custom sources.
ReadingData? readingDataOfDownload(DownloadedItem item) {
  if (item is R34DownloadedVideo) return null;
  if (item is DownloadedComic) {
    return PicacgReadingData(item.name, item.id, item.eps);
  }
  if (item is DownloadedGallery) {
    return EhReadingData(item.gallery);
  }
  if (item is DownloadedJmComic) {
    return JmReadingData(
      item.comic.name,
      item.comic.id,
      item.comic.series.values.toList(),
      item.comic.epNames,
    );
  }
  if (item is DownloadedHitomiComic) {
    return HitomiReadingData(
      item.comic.title,
      item.comic.target,
      item.comic.files,
      item.link,
    );
  }
  if (item is DownloadedHtComic) {
    var comic = item.comic;
    return HtReadingData(comic.title, comic.id, eps: comic.chapters);
  }
  if (item is NhentaiDownloadedComic) {
    return NhentaiReadingData(
      item.title,
      item.id.replaceFirst('nhentai', ''),
    );
  }
  if (item is CustomDownloadedItem) {
    var source = ComicSource.find(item.sourceKey);
    if (source == null) return null;
    return CustomReadingData(
      item.id.replaceFirst('${item.sourceKey}-', ''),
      item.name,
      source,
      item.chapters,
    );
  }
  return null;
}

/// Builds a [ReadingData] for a local favorite item. Uses the local download
/// when already downloaded (no network call); otherwise fetches chapter info
/// from the source, matching how the detail page opens [ComicReadingPage].
Future<ReadingData> readingDataOfFavorite(FavoriteItem item) async {
  if (isVideoFavorite(item)) {
    throw Exception('视频不支持翻译'.tl);
  }
  var downloadId = item.toDownloadId();
  if (DownloadManager().isExists(downloadId)) {
    var downloaded = await DownloadManager().getComicOrNull(downloadId);
    if (downloaded != null) {
      var data = readingDataOfDownload(downloaded);
      if (data != null) return data;
    }
  }
  switch (item.type.comicType) {
    case ComicType.picacg:
      var res = await PicacgNetwork().getEps(item.target);
      if (res.error) {
        throw Exception(res.errorMessage ?? '获取漫画详情失败'.tl);
      }
      return PicacgReadingData(item.name, item.target, res.data);
    case ComicType.ehentai:
      var res = await EhNetwork().getGalleryInfo(item.target);
      if (res.error) {
        throw Exception(res.errorMessage ?? '获取漫画详情失败'.tl);
      }
      return EhReadingData(res.data);
    case ComicType.jm:
      var res = await JmNetwork().getComicInfo(item.target);
      if (res.error) {
        throw Exception(res.errorMessage ?? '获取漫画详情失败'.tl);
      }
      return JmReadingData(
        res.data.name,
        res.data.id,
        res.data.series.values.toList(),
        res.data.epNames,
      );
    case ComicType.hitomi:
      var res = await HiNetwork().getComicInfo(item.target);
      if (res.error) {
        throw Exception(res.errorMessage ?? '获取漫画详情失败'.tl);
      }
      return HitomiReadingData(
        res.data.title,
        res.data.target,
        res.data.files,
        item.target,
      );
    case ComicType.htManga:
      var res = await HtmangaNetwork().getComicInfo(item.target);
      if (res.error) {
        throw Exception(res.errorMessage ?? '获取漫画详情失败'.tl);
      }
      if (res.data.isCollection && !res.data.hasChapters) {
        throw Exception('暂无章节'.tl);
      }
      return HtReadingData(res.data.title, res.data.id, eps: res.data.chapters);
    case ComicType.nhentai:
      var res = await NhentaiNetwork().getComicInfo(item.target);
      if (res.error) {
        throw Exception(res.errorMessage ?? '获取漫画详情失败'.tl);
      }
      return NhentaiReadingData(res.data.title, res.data.id);
    default:
      var source = item.type.comicSourceOrNull;
      if (source == null || source.loadComicInfo == null) {
        throw Exception('未找到对应的漫画源'.tl);
      }
      var res = await source.loadComicInfo!(item.target);
      if (res.error) {
        throw Exception(res.errorMessage ?? '获取漫画详情失败'.tl);
      }
      return CustomReadingData(
        res.data.target,
        res.data.title,
        source,
        res.data.chapters,
      );
  }
}

/// Computes `ReadingData.translationComicKey` synchronously from [item] so the
/// queue can deduplicate entries and open the glossary before loading online.
String? comicKeyOfFavorite(FavoriteItem item) {
  if (isVideoFavorite(item)) return null;
  var downloadId = item.toDownloadId();
  if (downloadId == '**Invalid ID**') return null;
  switch (item.type.comicType) {
    case ComicType.picacg:
      return 'picacg@$downloadId';
    case ComicType.ehentai:
      return 'ehentai@$downloadId';
    case ComicType.jm:
      return 'jm@$downloadId';
    case ComicType.hitomi:
      return 'hitomi@$downloadId';
    case ComicType.htManga:
      return 'htManga@$downloadId';
    case ComicType.nhentai:
      var id = item.target.replaceFirst('nhentai', '');
      return 'nhentai@nhentai$id';
    default:
      var source = item.type.comicSourceOrNull;
      if (source == null) return null;
      return '${source.key}@$downloadId';
  }
}

/// Adapts [ReadingData] to [ComicTranslationSource]. Downloaded comics only
/// expose their downloaded chapters and never hit the network.
class ReadingDataTranslationSource implements ComicTranslationSource {
  ReadingDataTranslationSource._(this.data, this.chapters);

  final ReadingData data;

  @override
  final List<int> chapters;

  static Future<ReadingDataTranslationSource> fromReadingData(
      ReadingData data) async {
    List<int> chapters;
    if (data.downloaded) {
      var rawEps0 = await data.loadDownloadedEps();
      data.downloadedEps = rawEps0;
      if (data.hasEp) {
        var sorted = List<int>.of(rawEps0)..sort();
        chapters = [
          for (var i in sorted)
            if (data.checkEpDownloaded(i + 1)) i + 1,
        ];
      } else {
        chapters = rawEps0.isNotEmpty && data.checkEpDownloaded(1)
            ? const [1]
            : const [];
      }
      if (chapters.isEmpty) {
        throw Exception('没有已下载的章节'.tl);
      }
    } else if (!data.hasEp || data.eps == null || data.eps!.isEmpty) {
      chapters = const [1];
    } else {
      chapters = [for (var i = 1; i <= data.eps!.length; i++) i];
    }
    return ReadingDataTranslationSource._(data, chapters);
  }

  @override
  String get comicKey => data.translationComicKey;

  @override
  String get title => data.title;

  @override
  String? chapterName(int ep) => data.chapterName(ep);

  @override
  Future<List<String>> loadChapter(int ep) async {
    if (data.downloaded && !data.checkEpDownloaded(ep)) {
      throw Exception('没有已下载的章节'.tl);
    }
    var res = await data.loadEp(ep);
    if (res.error) {
      throw Exception(res.errorMessage ?? '获取章节失败'.tl);
    }
    return res.data;
  }

  @override
  Stream<DownloadProgress> loadImage(int ep, int page, String url) async* {
    // async* guarantees no work begins until the stream is actually listened.
    yield* data.loadImage(ep, page, url);
  }
}

/// Reconstructs a [ComicTranslationSource] from a persisted job descriptor.
Future<ComicTranslationSource> openComicTranslationSource(
    Map<String, dynamic> descriptor) async {
  var kind = descriptor['kind'];
  if (kind == 'download') {
    var id = descriptor['id'];
    if (id is! String || id.isEmpty) {
      throw Exception('下载记录不存在'.tl);
    }
    var downloaded = await DownloadManager().getComicOrNull(id);
    if (downloaded == null) {
      throw Exception('下载记录已删除'.tl);
    }
    var data = readingDataOfDownload(downloaded);
    if (data == null) {
      throw Exception('暂不支持翻译此项目'.tl);
    }
    return ReadingDataTranslationSource.fromReadingData(data);
  }
  if (kind == 'favorite') {
    var raw = descriptor['item'];
    if (raw is! Map) {
      throw Exception('收藏记录无效'.tl);
    }
    var item = FavoriteItem.fromJson(Map<String, dynamic>.from(raw));
    var data = await readingDataOfFavorite(item);
    return ReadingDataTranslationSource.fromReadingData(data);
  }
  throw Exception('未知的翻译来源'.tl);
}

/// Checks whether translation is ready; otherwise shows why and navigates to
/// translation settings (matching the reader's check).
bool checkTranslationReadyForQueue() {
  var problem = PageTranslationService.instance.problem;
  if (problem == null) return true;
  showToast(message: translationProblemMessage(problem));
  if (problem != TranslationProblem.unsupported) {
    App.globalTo(() => const TranslationSettingsPage());
  }
  return false;
}

/// Confirms with the user and enqueues downloaded [items] for background
/// translation. Skips videos with a toast. Returns true if confirmed.
Future<bool> confirmAndEnqueueDownloads(
  BuildContext context,
  List<DownloadedItem> items,
) async {
  if (!checkTranslationReadyForQueue()) return false;
  var skippedVideos = 0;
  var requests = <ComicTranslationRequest>[];
  for (var item in items) {
    if (item is R34DownloadedVideo) {
      skippedVideos++;
      continue;
    }
    var data = readingDataOfDownload(item);
    if (data == null) continue;
    requests.add(ComicTranslationRequest(
      comicKey: data.translationComicKey,
      title: item.name,
      descriptor: {'kind': 'download', 'id': item.id},
    ));
  }
  if (requests.isEmpty) {
    showToast(
        message: skippedVideos > 0 ? '视频不支持翻译'.tl : '没有可翻译的漫画'.tl);
    return false;
  }
  if (skippedVideos > 0) {
    showToast(message: '已跳过 @n 个视频'.tlParams({'n': '$skippedVideos'}));
  }
  var content = '把选中的 @n 本加入后台翻译。会请求翻译服务, 可能产生费用。'
      .tlParams({'n': '${requests.length}'});
  return _confirmAndEnqueue(context, content, requests);
}

/// Confirms with the user and enqueues local favorite [items] for background
/// translation. Mentions how many are not downloaded and skips videos.
Future<bool> confirmAndEnqueueFavorites(
  BuildContext context,
  List<FavoriteItem> items,
) async {
  if (!checkTranslationReadyForQueue()) return false;
  var skippedVideos = 0;
  var notDownloaded = 0;
  var requests = <ComicTranslationRequest>[];
  for (var item in items) {
    if (isVideoFavorite(item)) {
      skippedVideos++;
      continue;
    }
    var comicKey = comicKeyOfFavorite(item);
    if (comicKey == null) continue;
    var downloadId = item.toDownloadId();
    var isDownloaded = DownloadManager().isExists(downloadId);
    if (!isDownloaded) notDownloaded++;
    requests.add(ComicTranslationRequest(
      comicKey: comicKey,
      title: item.name,
      descriptor: isDownloaded
          ? {'kind': 'download', 'id': downloadId}
          : {'kind': 'favorite', 'item': item.toJson()},
    ));
  }
  if (requests.isEmpty) {
    showToast(
        message: skippedVideos > 0 ? '视频不支持翻译'.tl : '没有可翻译的漫画'.tl);
    return false;
  }
  if (skippedVideos > 0) {
    showToast(message: '已跳过 @n 个视频'.tlParams({'n': '$skippedVideos'}));
  }
  var content = '把选中的 @n 本加入后台翻译。会请求翻译服务, 可能产生费用。'
      .tlParams({'n': '${requests.length}'});
  if (notDownloaded > 0) {
    content += '\n${'其中 @m 本没有下载, 会联网加载图片。'.tlParams({'m': '$notDownloaded'})}';
  }
  return _confirmAndEnqueue(context, content, requests);
}

Future<bool> _confirmAndEnqueue(
  BuildContext context,
  String content,
  List<ComicTranslationRequest> requests,
) async {
  var confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text('后台翻译'.tl),
          content: Text(content),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text('取消'.tl),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text('确认'.tl),
            ),
          ],
        ),
      ) ??
      false;
  if (!confirmed) return false;
  var added = ComicTranslationQueue.instance.enqueue(requests);
  if (added > 0) {
    // Added to a paused queue, nothing starts until the user resumes it: the
    // comics already there would be paid for too.
    showToast(
        message: ComicTranslationQueue.instance.isPaused
            ? '已加入, 但队列暂停中, 到翻译任务里点继续'.tl
            : '已加入后台翻译队列'.tl);
  } else {
    showToast(message: '已在翻译队列中'.tl);
  }
  return true;
}

/// Wires the app-level source loader and summary toast, then loads any saved
/// queue (kept paused on startup).
void initComicTranslationQueue() {
  ComicTranslationQueue.instance
    ..configure(
      openSource: openComicTranslationSource,
      onQueueFinished: (summary) {
        if (summary.failed > 0) {
          showToast(
            message: '后台翻译完成: 成功 @s 本, 失败 @f 本'.tlParams({
              's': '${summary.succeeded}',
              'f': '${summary.failed}',
            }),
          );
        } else if (summary.succeeded > 0) {
          showToast(
            message: '后台翻译完成: 共 @s 本'.tlParams({'s': '${summary.succeeded}'}),
          );
        }
      },
      onKeyRejected: (reason) {
        showToast(
          message: '${'API key无效或为空, 请到翻译设置里检查'.tl}: $reason',
        );
      },
    )
    ..load();
}
