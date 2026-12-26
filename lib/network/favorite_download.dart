import 'dart:async';
import 'dart:typed_data';
import 'package:pica_comic/tools/translations.dart';

import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/foundation/log.dart';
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
import 'package:pica_comic/network/rule34video/rule34video_network.dart';

class FavoriteDownloading extends DownloadingItem{
  FavoriteDownloading(this.comic, super.whenFinish, super.onError,
      super.updateInfo, super.id, {super.type = DownloadType.favorite});

  FavoriteItem comic;

  late DownloadingItem downloadLogic;

  /// Counts up on every start and pause, so a stopped run ends quietly.
  int _run = 0;

  @override
  void pause() {
    _run++;
    super.pause();
  }

  @override
  void stop() {
    _run++;
    super.stop();
  }

  @override
  void start() async{
    // onStart puts the real task in its place and starts it; after an
    // error there is no task to start.
    await onStart();
  }

  @override
  Future<void> onStart() async{
    final run = ++_run;
    try {
      switch(comic.type.key){
        case 0: {
          var comicItem = await PicacgNetwork().getComicInfo(comic.target);
          downloadLogic = PicDownloadingItem(
              comicItem.data, List.generate(comicItem.data.eps.length,
                  (index) => index), onFinish, onError, updateInfo, id);
        }
        case 1: {
          var gallery = await EhNetwork().getGalleryInfo(comic.target);
          downloadLogic = EhDownloadingItem(gallery.data,
              onFinish, onError, updateInfo, id, 0);
        }
        case 2: {
          var jmComic = await JmNetwork().getComicInfo(comic.target);
          var downloadedEp = List.generate(jmComic.data.epNames.length, (index) => index);
          if(downloadedEp.isEmpty) {
            downloadedEp.add(0);
          }
          downloadLogic = JmDownloadingItem(jmComic.data, downloadedEp,
              onFinish, onError, updateInfo, id);
        }
        case 3: {
          var hitomiComic = await HiNetwork().getComicInfo(comic.target);
          downloadLogic = HitomiDownloadingItem(hitomiComic.data,
              comic.coverPath, comic.target, onFinish, onError, updateInfo, id);
        }
        case 4: {
          var htComic = await HtmangaNetwork().getComicInfo(comic.target);
          if (htComic.error) throw Exception(htComic.errorMessage);
          if (htComic.data.isCollection && !htComic.data.hasChapters) {
            throw Exception("暂无章节".tl);
          }
          List<int>? downloadEps;
          if (htComic.data.hasChapters) {
            // Chapters already downloaded and still in place are left out:
            // cancelling would delete their folders, and pages of another
            // format would sit beside the old ones.
            var kept = <int>[];
            var existing = await DownloadManager().getComicOrNull(id);
            if (existing is DownloadedHtComic) {
              kept = stillDownloadedChapters(existing, htComic.data.chapters!);
            }
            downloadEps = [
              for (var i = 0; i < htComic.data.chapters!.length; i++)
                if (!kept.contains(i)) i,
            ];
          }
          downloadLogic = DownloadingHtComic(
              htComic.data, onFinish, onError, updateInfo, id,
              downloadEps: downloadEps);
        }
        case 6: {
          var nhComic = await NhentaiNetwork().getComicInfo(comic.target);
          downloadLogic = NhentaiDownloadingItem(nhComic.data, onFinish, onError, updateInfo, id);
        }
        default: {
          if (comic.type.key == rule34videoKey.hashCode) {
            var video = await Rule34VideoNetwork().getVideo(comic.target);
            if (video.error) throw Exception(video.errorMessage);
            downloadLogic = R34VideoDownloadingItem(video.data,
                defaultR34Quality(video.data.sources), onFinish, onError,
                updateInfo);
            break;
          }
          var comicSource = comic.type.comicSource;
          var comicInfoData = await comicSource.loadComicInfo!(comic.target);
          var downloadedEp = List.generate(comicInfoData.data.chapters?.length ?? 0, (index) => index);
          downloadLogic = CustomDownloadingItem(comicInfoData.data, downloadedEp,
              onFinish, onError, updateInfo, id);
        }
      }
    }
    catch(e, s) {
      if (run != _run) return;
      Log.error("Download", "$e$s");
      onError?.call();
      return;
    }
    // Paused, cancelled or moved back in the queue while the information was
    // loading: the task at the front is another one now.
    if (run != _run ||
        !identical(DownloadManager().downloading.firstOrNull, this)) {
      return;
    }
    pause();
    DownloadManager().downloading.removeFirst();
    DownloadManager().downloading.addFirst(downloadLogic);
    downloadLogic.start();
  }

  @override
  String get cover => comic.coverPath;

  @override
  Future<Map<int, List<String>>> getLinks() => downloadLogic.getLinks();

  @override
  String get title => comic.name;

  @override
  Map<String, dynamic> toMap() {
    return {
      "comic": comic.toJson(),
      ...toBaseMap()
    };
  }

  FavoriteDownloading.fromMap(Map<String, dynamic> json,
      DownloadProgressCallback whenFinish,
      DownloadProgressCallback whenError,
      DownloadProgressCallbackAsync updateInfo,
      String id)
      : comic = FavoriteItem.fromJson(json["comic"]),
        super.fromMap(json, whenFinish, whenError, updateInfo);

  @override
  FutureOr<DownloadedItem> toDownloadedItem() =>
      downloadLogic.toDownloadedItem();

  @override
  Stream<DownloadProgress> downloadImage(String link) {
    return downloadLogic.downloadImage(link);
  }
}