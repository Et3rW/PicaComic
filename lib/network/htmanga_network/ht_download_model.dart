import 'dart:async';
import 'dart:io';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/htmanga_network/htmanga_main_network.dart';
import 'package:pica_comic/network/htmanga_network/models.dart';
import 'package:pica_comic/network/download_model.dart';
import '../../foundation/image_manager.dart';
import '../../tools/io_tools.dart';

/// The chapters of [record] that are still downloaded for the collection
/// as it is now listed in [chapters]. Chapter folders are named by position,
/// so a position counts only while the same chapter (by its aid) is there in
/// both lists; the site may have removed or inserted chapters since.
List<int> stillDownloadedChapters(
    DownloadedHtComic record, Map<String, String> chapters) {
  // A download from before the gallery was a collection has no chapters.
  if (!record.comic.hasChapters) return [];
  var before = record.comic.chapters!.keys.toList();
  var now = chapters.keys.toList();
  return [
    for (var i in record.downloadedEps)
      if (i >= 0 && i < before.length && i < now.length && before[i] == now[i])
        i,
  ];
}

class DownloadedHtComic extends DownloadedItem {
  DownloadedHtComic(this.comic, this.size, [List<int>? downloadedChapters])
      : downloadedChapters = downloadedChapters ??
            (comic.hasChapters
                ? List.generate(comic.chapters!.length, (index) => index)
                : [0]);

  HtComicInfo comic;

  double? size;

  List<int> downloadedChapters;

  @override
  double? get comicSize => size;

  @override
  List<int> get downloadedEps => downloadedChapters;

  @override
  List<String> get eps =>
      comic.hasChapters ? comic.chapters!.values.toList() : ["EP 1"];

  @override
  String get id => "Ht${comic.id}";

  @override
  String get name => comic.name;

  @override
  String get subTitle => comic.uploader;

  @override
  DownloadType get type => DownloadType.htmanga;

  @override
  Map<String, dynamic> toJson() => {
        "comic": comic.toJson(),
        "size": size,
        if (comic.hasChapters) "downloadedChapters": downloadedChapters,
      };

  DownloadedHtComic.fromJson(Map<String, dynamic> json)
      : comic = HtComicInfo.fromJson(json["comic"]),
        size = json["size"],
        downloadedChapters = [] {
    if (json["downloadedChapters"] != null) {
      downloadedChapters = List<int>.from(json["downloadedChapters"]);
    } else if (comic.hasChapters) {
      downloadedChapters =
          List.generate(comic.chapters!.length, (index) => index);
    } else {
      downloadedChapters = [0];
    }
  }

  @override
  set comicSize(double? value) => size = value;

  @override
  List<String> get tags => comic.tags.keys.toList();
}

class DownloadingHtComic extends DownloadingItem {
  DownloadingHtComic(
      this.comic, super.whenFinish, super.whenError, super.updateInfo, super.id,
      {super.type = DownloadType.htmanga, List<int>? downloadEps})
      : _downloadEps = downloadEps;

  final HtComicInfo comic;

  /// 0-based chapter indices to download for a collection; null for ordinary
  /// comics or when downloading all chapters.
  final List<int>? _downloadEps;

  @override
  bool get haveEps => comic.hasChapters;

  String _getCover() {
    var uri = comic.coverPath;
    if (uri.contains("https:") && !uri.contains("https://")) {
      uri = uri.replaceFirst("https:", "https://");
    }
    return uri;
  }

  @override
  String get cover => _getCover();

  @override
  String get title => comic.name;

  Future<void> _getOneEp(int index, Map<int, List<String>> res) async {
    if (res[index + 1] != null) return;
    var chAid = comic.chapters!.keys.elementAt(index);
    int retry = 0;
    while (retry < 3) {
      var r = await HtmangaNetwork().getImages(chAid);
      if (!r.error) {
        res[index + 1] = r.data;
        return;
      }
      await Future.delayed(const Duration(seconds: 3));
      retry++;
    }
    throw Exception("Failed to get chapter $chAid");
  }

  /// Folders of [eps] still holding another chapter: the site removed or
  /// inserted chapters since they were downloaded, so their pages would mix
  /// with the new ones. Chapters still in place are kept. Called once the
  /// links are in hand and the task still runs, so a failed, paused or
  /// cancelled start deletes nothing; the record drops
  /// the cleared chapters at the same time, so it never lists a folder that
  /// is gone. A resumed task has its links already and clears nothing.
  Future<void> _clearStaleChapterFolders(Iterable<int> eps) async {
    // Set when the task starts; without it there is no folder yet.
    if (directory == null) return;
    var dm = DownloadManager();
    DownloadedHtComic? existing;
    var kept = <int>[];
    if (dm.isExists(id)) {
      var record = await dm.getComicOrNull(id);
      if (record is DownloadedHtComic) {
        existing = record;
        kept = stillDownloadedChapters(record, comic.chapters!);
      }
    }
    var cleared = <int>{};
    for (var i in eps) {
      if (kept.contains(i)) continue;
      var folder = Directory("$path/${i + 1}");
      if (await folder.exists()) {
        await folder.delete(recursive: true);
        cleared.add(i);
      }
    }
    if (existing != null && cleared.isNotEmpty) {
      existing.downloadedChapters = existing.downloadedChapters
          .where((i) => !cleared.contains(i))
          .toList();
      dm.rewriteRecord(existing);
    }
  }

  @override
  Future<Map<int, List<String>>> getLinks() async {
    if (!haveEps) {
      var res = await HtmangaNetwork().getImages(comic.id);
      return {0: res.data};
    }
    var eps = _downloadEps ??
        List.generate(comic.chapters!.length, (index) => index);
    var res = <int, List<String>>{};
    var futures = <Future>[];
    for (var i in eps) {
      if (i < 0 || i >= comic.chapters!.length) continue;
      futures.add(_getOneEp(i, res));
      await Future.delayed(const Duration(milliseconds: 200));
      if (futures.length % 5 == 0) {
        await Future.wait(futures);
        futures.clear();
      }
    }
    await Future.wait(futures);
    return res;
  }

  @override
  Future<void> onLinksReady(Map<int, List<String>> links) async {
    if (!haveEps) return;
    await _clearStaleChapterFolders(links.keys.map((ep) => ep - 1));
  }

  @override
  Stream<DownloadProgress> downloadImage(String link) {
    return ImageManager().getImage(link);
  }

  @override
  Map<String, dynamic> toMap() => {
        "comic": comic.toJson(),
        if (_downloadEps != null) "_downloadEps": _downloadEps,
        ...super.toBaseMap(),
      };

  DownloadingHtComic.fromMap(
      Map<String, dynamic> map,
      DownloadProgressCallback whenFinish,
      DownloadProgressCallback whenError,
      DownloadProgressCallbackAsync updateInfo,
      String id)
      : comic = HtComicInfo.fromJson(map["comic"]),
        _downloadEps = map["_downloadEps"] == null
            ? null
            : List<int>.from(map["_downloadEps"]),
        super.fromMap(map, whenFinish, whenError, updateInfo);

  @override
  FutureOr<DownloadedItem> toDownloadedItem() async {
    if (!haveEps) {
      return DownloadedHtComic(
        comic,
        await getFolderSize(Directory(path)),
      );
    }
    var previous = <int>[];
    DownloadedHtComic? existingRecord;
    if (DownloadManager().isExists(id)) {
      var existing = await DownloadManager().getComicOrNull(id);
      if (existing is DownloadedHtComic) {
        existingRecord = existing;
        previous = stillDownloadedChapters(existing, comic.chapters!);
      }
    }
    var eps = _downloadEps ??
        List.generate(comic.chapters!.length, (index) => index);
    var downloaded = (eps + previous).toSet().toList();
    downloaded.sort();
    // Folders of chapters the old record had but the new one drops (moved
    // on the site since): their pages can no longer be read through the
    // record, and an export would name them after other chapters.
    if (existingRecord != null) {
      for (var i in existingRecord.downloadedEps) {
        if (downloaded.contains(i)) continue;
        var folder = Directory("$path/${i + 1}");
        try {
          if (await folder.exists()) await folder.delete(recursive: true);
        } catch (_) {}
      }
    }
    return DownloadedHtComic(
      comic,
      await getFolderSize(Directory(path)),
      downloaded,
    );
  }
}
