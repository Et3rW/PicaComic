import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderSliverGrid;
import 'package:flutter/services.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/foundation/page_translation/page_translation_service.dart';
import 'package:pica_comic/network/app_dio.dart';
import 'package:pica_comic/network/base_comic.dart';
import 'package:pica_comic/network/custom_download_model.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/hitomi_network/hitomi_download_model.dart';
import 'package:pica_comic/network/download_model.dart';
import 'package:pica_comic/network/htmanga_network/ht_download_model.dart';
import 'package:pica_comic/network/nhentai_network/download.dart';
import 'package:pica_comic/network/nhentai_network/nhentai_main_network.dart';
import 'package:pica_comic/pages/comic_page.dart';
import 'package:pica_comic/pages/picacg/comic_page.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:pica_comic/pages/reader/reading_data_source.dart';
import 'package:pica_comic/pages/settings/settings_page.dart';
import 'package:pica_comic/tools/extensions.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:pica_comic/foundation/ui_mode.dart';
import 'package:pica_comic/tools/pdf.dart';
import 'package:pica_comic/network/download_recovery.dart' show downloadedItemHasChapters;
import 'package:pica_comic/tools/tags_translation.dart';
import 'package:pica_comic/pages/download_recovery_page.dart';
import 'package:pica_comic/pages/downloading_page.dart';
import 'package:pica_comic/pages/ehentai/eh_gallery_page.dart';
import 'package:pica_comic/pages/hitomi/hitomi_comic_page.dart';
import 'package:pica_comic/pages/jm/jm_comic_page.dart';
import 'package:pica_comic/pages/nhentai/comic_page.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/eh_network/eh_download_model.dart';
import 'package:pica_comic/network/jm_network/jm_download.dart';
import 'package:pica_comic/network/picacg_network/picacg_download_model.dart';
import 'dart:io';
import 'package:pica_comic/tools/translations.dart';
import 'package:pica_comic/components/components.dart';

import 'htmanga/ht_comic_page.dart';
import 'rule34video/r34_video_page.dart';
import 'rule34video/video_player_page.dart';
import 'package:pica_comic/network/rule34video/download.dart';

extension ReadComic on DownloadedItem {
  void read({int? ep}) async {
    final comic = this;
    if (comic is R34DownloadedVideo) {
      var history = await History.createIfNull(
          await HistoryManager().find(comic.video.id), comic.video);
      App.globalTo(() => VideoPlayerPage(
            title: comic.name,
            videos: [
              PlayableVideo.file(
                  comic.quality, comic.filePath(DownloadManager().path!)),
            ],
            startAt: Duration(seconds: history.page),
            onProgress: (position, duration) =>
                saveR34Progress(history, position, duration),
          ));
      return;
    }
    if (comic.type == DownloadType.picacg) {
      var history =
          await History.findOrCreate((comic as DownloadedComic).comicItem);
      App.globalTo(
        () => ComicReadingPage.picacg(
          comic.id,
          ep ?? history.ep,
          comic.eps,
          comic.name,
          initialPage: ep == null ? history.page : 0,
        ),
      );
    } else if (comic.type == DownloadType.ehentai) {
      var history =
          await History.findOrCreate((comic as DownloadedGallery).gallery);
      App.globalTo(
        () => ComicReadingPage.ehentai(
          (comic).gallery,
          initialPage: ep == null ? history.page : 0,
        ),
      );
    } else if (comic.type == DownloadType.jm) {
      var history =
          await History.findOrCreate((comic as DownloadedJmComic).comic);
      App.globalTo(
        () => ComicReadingPage.jmComic(
          comic.comic,
          ep ?? history.ep,
          initialPage: ep == null ? history.page : 0,
        ),
      );
    } else if (comic.type == DownloadType.hitomi) {
      var history =
          await History.findOrCreate((comic as DownloadedHitomiComic).comic);
      App.globalTo(
        () => ComicReadingPage.hitomi(
          comic.comic,
          comic.link,
          initialPage: ep == null ? history.page : 0,
        ),
      );
    } else if (comic.type == DownloadType.htmanga) {
      var htComic = (comic as DownloadedHtComic).comic;
      var history = await History.findOrCreate(htComic);
      App.globalTo(
        () => ComicReadingPage.htmanga(
          htComic.id,
          htComic.title,
          eps: htComic.chapters,
          initialEp: htComic.hasChapters ? (ep ?? history.ep) : 1,
          initialPage: ep == null ? history.page : 0,
        ),
      );
    } else if (comic.type == DownloadType.nhentai) {
      var nc = NhentaiComic(
          comic.id.replaceFirst("nhentai", ""),
          comic.name,
          comic.subTitle,
          (comic as NhentaiDownloadedComic).cover,
          {},
          false,
          [],
          [],
          "");
      var history = await History.findOrCreate(nc);
      App.globalTo(
        () => ComicReadingPage.nhentai(
          comic.id.replaceFirst("nhentai", ""),
          comic.title,
          initialPage: ep == null ? history.page : 0,
        ),
      );
    } else if (comic.type == DownloadType.other) {
      comic as CustomDownloadedItem;
      var data = ComicInfoData(
        name,
        subTitle,
        comic.cover,
        null,
        {},
        null,
        null,
        null,
        0,
        null,
        comic.sourceKey,
        comic.id.replaceFirst("${comic.sourceKey}-", ""),
      );
      var history = await History.findOrCreate(data);
      App.globalTo(
        () => ComicReadingPage(
          CustomReadingData(
            data.target,
            data.title,
            ComicSource.find(comic.sourceKey),
            comic.chapters,
          ),
          ep == null ? history.page : 0,
          ep ?? history.ep,
        ),
      );
    }
  }
}

class DownloadPageLogic extends StateController {
  ///是否正在加载
  bool loading = true;

  ///是否处于选择状态
  bool selecting = false;

  ///已选择的数量
  int selectedNum = 0;

  ///已选择的漫画
  var selected = <bool>[];

  ///已下载的漫画
  var comics = <DownloadedItem>[];

  var baseComics = <DownloadedItem>[];

  bool searchMode = false;

  bool searchInit = false;

  String keyword = "";
  String keyword_ = "";

  final searchController = TextEditingController();

  final scrollController = ScrollController();

  final gridKey = GlobalKey();

  /// The comic the list was last held at, and the scroll offset then. While
  /// the offset stays the same, the list keeps being held at that comic.
  String? _anchorId;
  double? _anchorPixels;

  static List<DownloadedItem> _readRecords() {
    final order = switch (appdata.settings[26][0]) {
      "0" => 'time',
      "1" => 'title',
      "2" => 'subtitle',
      "3" => 'size',
      _ => throw UnimplementedError(),
    };
    final direction = appdata.settings[26][1] == "1" ? 'asc' : 'desc';
    return DownloadManager().getAll(order, direction);
  }

  /// Reads the records for a page that is showing its loading indicator.
  void load() {
    if (!loading) return;
    baseComics = _readRecords();
    comics = baseComics.toList();
    resetSelected(comics.length);
    loading = false;
    update();
  }

  /// Reads the records again after some were added or deleted, without
  /// losing the scroll position, the selection or the search.
  void reload({bool exitSelecting = false}) {
    // The records are read at the end of loading, so nothing is missed.
    if (loading) return;
    final List<DownloadedItem> items;
    try {
      items = _readRecords();
    } catch (e, s) {
      // The caller may be the download queue, which must go on.
      LogManager.addLog(
          LogLevel.error, "Download", "Failed to read the records:\n$e\n$s");
      return;
    }
    final selectedIds = {
      if (!exitSelecting)
        for (int i = 0; i < selected.length; i++)
          if (selected[i]) comics[i].id
    };
    final shown = items.where(_matchesKeyword).toList();
    _holdPosition(comics, shown);
    baseComics = items;
    comics = shown;
    selected = [for (var comic in shown) selectedIds.contains(comic.id)];
    selectedNum = selected.where((e) => e).length;
    if (exitSelecting) selecting = false;
    update();
  }

  /// Moves the scroll offset by as much as the comic at the top of the
  /// screen moves between [before] and [after].
  void _holdPosition(List<DownloadedItem> before, List<DownloadedItem> after) {
    final grid = gridKey.currentContext?.findRenderObject();
    if (grid is! RenderSliverGrid ||
        !grid.attached ||
        grid.geometry == null ||
        !scrollController.hasClients ||
        before.isEmpty) {
      return;
    }
    final position = scrollController.position;
    final constraints = grid.constraints;
    // Not constraints.scrollOffset: the page is not laid out while another
    // one covers it.
    final offset = position.pixels - constraints.precedingScrollExtent;
    // At the top, new comics should come into view.
    if (offset <= 0) return;

    final layout = grid.gridDelegate.getLayout(constraints);
    final newIndex = {for (int i = 0; i < after.length; i++) after[i].id: i};
    // A record written again (a new chapter) moves by itself, so the list
    // can't be held at it.
    int? stays(int i) {
      final index = newIndex[before[i].id];
      return index != null && after[index].time == before[i].time
          ? index
          : null;
    }

    int? anchor;
    if (_anchorPixels == position.pixels) {
      final i = before.indexWhere((e) => e.id == _anchorId);
      if (i >= 0 && stays(i) != null) anchor = i;
    }
    if (anchor == null) {
      final first = layout
          .getMinChildIndexForScrollOffset(offset + constraints.overlap)
          .clamp(0, before.length - 1);
      for (int i = first; i < before.length && anchor == null; i++) {
        if (stays(i) != null) anchor = i;
      }
      for (int i = first - 1; i >= 0 && anchor == null; i--) {
        if (stays(i) != null) anchor = i;
      }
    }
    if (anchor == null) return;
    double top(int i) => layout.getGeometryForChildIndex(i).scrollOffset;
    final target = position.pixels + top(stays(anchor)!) - top(anchor);
    position.correctBy((target < 0 ? 0.0 : target) - position.pixels);
    _anchorId = before[anchor].id;
    _anchorPixels = position.pixels;
  }

  bool _matchesKeyword(DownloadedItem item) =>
      keyword_ == "" ||
      item.name.toLowerCase().contains(keyword_) ||
      item.subTitle.toLowerCase().contains(keyword_);

  void find() {
    if (keyword == keyword_) {
      return;
    }
    keyword_ = keyword;
    _anchorId = null;
    comics = baseComics.where(_matchesKeyword).toList();
    resetSelected(comics.length);
  }

  /// Starts over with the loading indicator, for when the whole list changes:
  /// another order or another folder. See [reload] for anything smaller.
  @override
  void refresh() {
    searchMode = false;
    keyword = "";
    keyword_ = "";
    _anchorId = null;
    searchController.clear();
    selecting = false;
    selectedNum = 0;
    selected.clear();
    comics.clear();
    loading = true;
    update();
  }

  void disposeControllers() {
    searchController.dispose();
    scrollController.dispose();
  }

  void resetSelected(int length) {
    selected = List.generate(length, (index) => false);
    selectedNum = 0;
  }
}

class DownloadPage extends StatelessWidget {
  const DownloadPage({Key? key}) : super(key: key);

  @override
  Widget build(BuildContext context) {
    return StateBuilder<DownloadPageLogic>(
        init: DownloadPageLogic(),
        dispose: (logic) => logic.disposeControllers(),
        builder: (logic) {
          if (logic.loading) {
            Future.delayed(const Duration(milliseconds: 300), logic.load);
            return const Scaffold(
              body: Center(
                child: CircularProgressIndicator(),
              ),
            );
          } else {
            return Scaffold(
              floatingActionButton: buildFAB(context, logic),
              body: SmoothCustomScrollView(
                controller: logic.scrollController,
                slivers: [
                  buildAppbar(context, logic),
                  if (DownloadManager().unavailablePath != null)
                    SliverToBoxAdapter(
                      child: buildUnavailablePath(
                          context, DownloadManager().unavailablePath!),
                    ),
                  buildComics(context, logic)
                ],
              ),
            );
          }
        });
  }

  /// Says that the chosen download directory could not be found, so the
  /// downloads in it are not listed; the setting itself is left alone.
  Widget buildUnavailablePath(BuildContext context, String path) {
    return Card(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      color: Theme.of(context).colorScheme.errorContainer,
      child: ListTile(
        leading: const Icon(Icons.folder_off_outlined),
        title: Text("无法访问下载目录".tl),
        subtitle: Text("${"暂时使用App数据目录, 原来的下载没有丢失. 这期间的新下载会存在App数据目录, 不会自动并入原来的目录. 请检查存储权限或存储卡后重启应用, 或点此重新选择下载目录".tl}\n$path"),
        onTap: setDownloadFolder,
      ),
    );
  }

  Widget buildComics(BuildContext context, DownloadPageLogic logic) {
    logic.find();
    final comics = logic.comics;
    final indexes = {for (int i = 0; i < comics.length; i++) comics[i].id: i};
    return SliverGrid(
      key: logic.gridKey,
      delegate: SliverChildBuilderDelegate(childCount: comics.length,
          (context, index) {
        return buildItem(context, logic, index);
      }, findChildIndexCallback: (key) => indexes[(key as ValueKey).value]),
      gridDelegate: SliverGridDelegateWithComics(),
    );
  }

  Future<void> export(DownloadPageLogic logic) async {
    var comics = <DownloadedItem>[];
    for (int i = 0; i < logic.selected.length; i++) {
      if (logic.selected[i]) {
        comics.add(logic.comics[i]);
      }
    }
    if (comics.isEmpty) {
      return;
    }
    bool res;
    if (comics.length > 1) {
      res = await exportComics(comics);
    } else {
      res = await exportComic(
          comics.first.id, comics.first.name, comics.first.eps);
    }
    App.globalBack();
    if (!res) {
      showToast(message: "导出失败".tl);
    }
  }

  void downloadFont() async {
    bool canceled = false;
    var cancelToken = CancelToken();
    var controller = showLoadingDialog(
      App.globalContext!,
      onCancel: () {
        canceled = true;
        cancelToken.cancel();
      },
      barrierDismissible: false,
      allowCancel: true,
      message: "Downloading",
    );
    var dio = logDio();
    try {
      await dio.download(
        "https://raw.githubusercontent.com/Et3rW/PicaComic/master/fonts/NotoSansSC-Regular.ttf",
        "${App.dataPath}/font.ttf",
        cancelToken: cancelToken,
      );
    } catch (e) {
      showToast(message: "下载失败".tl);
      controller.close();
      return;
    }
    if (!canceled) {
      controller.close();
      showToast(message: "下载完成".tl);
    }
  }

  void exportAsPdf(DownloadedItem? comic, DownloadPageLogic logic) async {
    if (comic == null) {
      for (int i = 0; i < logic.selected.length; i++) {
        if (logic.selected[i]) {
          comic = logic.comics[i];
        }
      }
    }
    if (comic == null) {
      showToast(message: "请选择一个漫画".tl);
      return;
    }
    if (comic is R34DownloadedVideo) {
      showToast(message: "视频不能导出为 PDF".tl);
      return;
    }
    var file = File("${App.dataPath}/font.ttf");
    if (!App.isWindows && !await file.exists()) {
      showConfirmDialog(App.globalContext!, "缺少字体".tl,
          "需要下载字体文件(10.1MB), 是否继续?".tl, downloadFont);
    } else {
      // A record whose chapters were all cleared has nothing to export.
      if (comic.downloadedEps.isEmpty) {
        showToast(message: "没有已下载的章节".tl);
        return;
      }
      bool canceled = false;
      var controller = showLoadingDialog(
        App.globalContext!,
        onCancel: () => canceled = true,
        allowCancel: false,
      );
      var fileName = "${comic.name}.pdf";
      fileName = fileName.replaceAll(RegExp(r'[\\/:*?"<>|]'), '');
      try {
        await createPdfFromComicWithIsolate(
            title: comic.name,
            comicPath: "${downloadManager.path}/${downloadManager.getDirectory(comic.id)}",
            savePath: "${App.cachePath}/$fileName",
            chapters: comic.eps,
            chapterIndexes: comic.downloadedEps,
            byChapter: downloadedItemHasChapters(comic));
      } catch (e) {
        if (!canceled) controller.close();
        showToast(message: "${"导出失败".tl}: $e");
        return;
      }
      if (!canceled) {
        controller.close();
        await exportPdf("${App.cachePath}/$fileName");
      }
    }
  }

  Widget buildItem(BuildContext context, DownloadPageLogic logic, int index) {
    // The list may change while a menu or a dialog of this item is open, so
    // those use the comic and not its index.
    final comic = logic.comics[index];
    bool selected = logic.selected[index];
    var type = comic.type.name;
    if (comic.type == DownloadType.other) {
      type = (comic as CustomDownloadedItem).sourceName;
    }
    return Padding(
      key: ValueKey(comic.id),
      padding: const EdgeInsets.all(2),
      child: Container(
        decoration: BoxDecoration(
            color: selected
                ? Theme.of(context).colorScheme.surfaceContainerHighest
                : Colors.transparent,
            borderRadius: const BorderRadius.all(Radius.circular(16))),
        child: DownloadedComicTile(
          name: comic.name,
          author: comic.subTitle,
          imagePath: downloadManager.getCover(comic.id),
          type: type,
          tag: comic.tags,
          onTap: () async {
            if (logic.selecting) {
              logic.selected[index] = !logic.selected[index];
              logic.selected[index] ? logic.selectedNum++ : logic.selectedNum--;
              if (logic.selectedNum == 0) {
                logic.selecting = false;
              }
              logic.update();
            } else {
              showInfo(comic, logic, context);
            }
          },
          size: () {
            if (comic.comicSize != null) {
              return comic.comicSize!.toStringAsFixed(2);
            } else {
              return "未知大小".tl;
            }
          }.call(),
          onLongTap: () {
            if (logic.selecting) return;
            logic.selected[index] = true;
            logic.selectedNum++;
            logic.selecting = true;
            logic.update();
          },
          onSecondaryTap: (details) {
            showDesktopMenu(App.globalContext!,
                Offset(details.globalPosition.dx, details.globalPosition.dy), [
              DesktopMenuEntry(
                text: "阅读".tl,
                onClick: () {
                  comic.read();
                },
              ),
              if (PageTranslationService.isSupported &&
                  comic is! R34DownloadedVideo)
                DesktopMenuEntry(
                  text: "后台翻译".tl,
                  onClick: () {
                    Future.delayed(const Duration(milliseconds: 200), () {
                      confirmAndEnqueueDownloads(
                          App.globalContext ?? context, [comic]);
                    });
                  },
                ),
              DesktopMenuEntry(
                text: "删除".tl,
                onClick: () {
                  showConfirmDialog(context, "确认删除".tl, "此操作无法撤销, 是否继续?".tl,
                      () => deleteComics(logic, [comic.id]));
                },
              ),
              DesktopMenuEntry(
                text: "导出".tl,
                onClick: () =>
                    Future.delayed(const Duration(milliseconds: 200), () {
                  Future<void>.delayed(
                    const Duration(milliseconds: 200),
                    () => showDialog(
                      context: App.globalContext!,
                      barrierDismissible: false,
                      barrierColor: Colors.black26,
                      builder: (context) => SimpleDialog(
                        children: [
                          SizedBox(
                            width: 200,
                            height: 200,
                            child: Center(
                              child: SizedBox(
                                width: 50,
                                height: 80,
                                child: Column(
                                  children: [
                                    const SizedBox(
                                      height: 10,
                                    ),
                                    const CircularProgressIndicator(),
                                    const SizedBox(
                                      height: 9,
                                    ),
                                    Text("打包中".tl)
                                  ],
                                ),
                              ),
                            ),
                          )
                        ],
                      ),
                    ),
                  );
                  Future<void>.delayed(const Duration(milliseconds: 500),
                      () async {
                    var res = await exportComic(comic.id,
                        comic.name, comic.eps);
                    App.globalBack();
                    if (res) {
                      //忽视
                    } else {
                      showToast(message: "导出失败".tl);
                    }
                  });
                }),
              ),
              DesktopMenuEntry(
                text: "导出为pdf".tl,
                onClick: () {
                  exportAsPdf(comic, logic);
                },
              ),
              DesktopMenuEntry(
                text: "查看漫画详情".tl,
                onClick: () {
                  Future.delayed(const Duration(milliseconds: 300), () {
                    toComicInfoPage(comic);
                  });
                },
              ),
              DesktopMenuEntry(
                text: "复制路径".tl,
                onClick: () {
                  Future.delayed(const Duration(milliseconds: 300), () {
                    var path =
                        "${downloadManager.path}/${downloadManager.getDirectory(comic.id)}";
                    Clipboard.setData(ClipboardData(text: path));
                  });
                },
              ),
            ]);
          },
        ),
      ),
    );
  }

  void toComicInfoPage(DownloadedItem comic) => _toComicInfoPage(comic);

  Future<void> deleteComics(DownloadPageLogic logic, List<String> ids,
      {bool exitSelecting = false}) async {
    try {
      await downloadManager.delete(ids);
    } finally {
      logic.reload(exitSelecting: exitSelecting);
    }
  }

  void showInfo(DownloadedItem comic, DownloadPageLogic logic, BuildContext context) {
    if (UiMode.m1(context)) {
      showModalBottomSheet(
          context: context,
          builder: (context) {
            return DownloadedComicInfoView(comic, logic);
          });
    } else {
      showSideBar(App.globalContext!,
          DownloadedComicInfoView(comic, logic),
          useSurfaceTintColor: true);
    }
  }

  Widget buildFAB(BuildContext context, DownloadPageLogic logic) =>
      FloatingActionButton(
        enableFeedback: true,
        onPressed: () {
          if (!logic.selecting) {
            logic.selecting = true;
            logic.update();
          } else {
            if (logic.selectedNum == 0) return;
            showDialog(
                context: context,
                builder: (dialogContext) {
                  return AlertDialog(
                    title: Text("删除".tl),
                    content: Text("要删除已选择的项目吗? 此操作无法撤销".tl),
                    actions: [
                      TextButton(
                          onPressed: () => App.globalBack(),
                          child: Text("取消".tl)),
                      TextButton(
                          onPressed: () async {
                            App.globalBack();
                            var comics = <String>[];
                            for (int i = 0; i < logic.selected.length; i++) {
                              if (logic.selected[i]) {
                                comics.add(logic.comics[i].id);
                              }
                            }
                            await deleteComics(logic, comics,
                                exitSelecting: true);
                          },
                          child: Text("确认".tl)),
                    ],
                  );
                });
          }
        },
        child: logic.selecting
            ? const Icon(Icons.delete_forever_outlined)
            : const Icon(Icons.checklist_outlined),
      );

  Widget buildTitle(BuildContext context, DownloadPageLogic logic) {
    if (logic.searchMode && !logic.selecting) {
      final FocusNode focusNode = FocusNode();
      focusNode.requestFocus();
      bool focus = logic.searchInit;
      logic.searchInit = false;
      return TextField(
        controller: logic.searchController,
        focusNode: focus ? focusNode : null,
        decoration:
        InputDecoration(border: InputBorder.none, hintText: "搜索".tl),
        onChanged: (s) {
          logic.keyword = s.toLowerCase();
          logic.update();
        },
      );
    } else {
      return logic.selecting
          ? Text("已选择 @num 个项目".tlParams({"num": logic.selectedNum.toString()}))
          : Text("已下载".tl);
    }
  }

  Widget buildAppbar(BuildContext context, DownloadPageLogic logic) {
    return SliverAppbar(
      radius: UiMode.m1(context) ? 0 : 16,
      color: logic.selecting
        ? Theme.of(context).colorScheme.primaryContainer
        : null,
      leading: logic.selecting
          ? IconButton(
          onPressed: () {
            logic.selecting = false;
            logic.selectedNum = 0;
            for (int i = 0; i < logic.selected.length; i++) {
              logic.selected[i] = false;
            }
            logic.update();
          },
          icon: const Icon(Icons.close))
          : IconButton(
          onPressed: () => Navigator.pop(context),
          icon: const Icon(Icons.arrow_back)),
      title: buildTitle(context, logic),
      actions: buildActions(context, logic),
    );
  }

  List<Widget> buildActions(BuildContext context, DownloadPageLogic logic) {
    return [
      if (!logic.selecting && !logic.searchMode)
        Tooltip(
          message: "排序".tl,
          child: IconButton(
            icon: const Icon(Icons.sort),
            onPressed: () async {
              bool changed = false;
              await showDialog(
                  context: context,
                  builder: (context) => SimpleDialog(
                    title: Text("漫画排序模式".tl),
                    children: [
                      SizedBox(
                        width: 400,
                        child: Column(
                          children: [
                            ListTile(
                              title: Text("漫画排序模式".tl),
                              trailing: Select(
                                initialValue:
                                int.parse(appdata.settings[26][0]),
                                onChange: (i) {
                                  appdata.settings[26] = appdata
                                      .settings[26]
                                      .setValueAt(i.toString(), 0);
                                  appdata.updateSettings();
                                  changed = true;
                                },
                                values: ["时间", "漫画名", "作者名", "大小"].tl,
                              ),
                            ),
                            ListTile(
                              title: Text("倒序".tl),
                              trailing: StatefulSwitch(
                                initialValue:
                                appdata.settings[26][1] == "1",
                                onChanged: (b) {
                                  if (b) {
                                    appdata.settings[26] = appdata
                                        .settings[26]
                                        .setValueAt("1", 1);
                                  } else {
                                    appdata.settings[26] = appdata
                                        .settings[26]
                                        .setValueAt("0", 1);
                                  }
                                  appdata.updateSettings();
                                  changed = true;
                                },
                              ),
                            ),
                          ],
                        ),
                      )
                    ],
                  ));
              if (changed) {
                logic.refresh();
              }
            },
          ),
        ),
      if (!logic.selecting && !logic.searchMode)
        Tooltip(
          message: "下载管理器".tl,
          child: IconButton(
            icon: const Icon(Icons.download_for_offline),
            onPressed: () {
              showPopUpWidget(
                App.globalContext!,
                const DownloadingPage(),
              );
            },
          ),
        )
      else if (logic.selecting)
        Tooltip(
          message: "更多".tl,
          child: IconButton(
            icon: const Icon(Icons.more_horiz),
            onPressed: () {
              showMenu(
                  context: context,
                  position: RelativeRect.fromLTRB(
                      MediaQuery.of(context).size.width - 60,
                      50,
                      MediaQuery.of(context).size.width - 60,
                      50),
                  items: [
                    PopupMenuItem(
                      child: Text("全选".tl),
                      onTap: () {
                        for (int i = 0; i < logic.selected.length; i++) {
                          logic.selected[i] = true;
                        }
                        logic.selectedNum = logic.comics.length;
                        logic.update();
                      },
                    ),
                    PopupMenuItem(
                      child: Text("导出".tl),
                      onTap: () => exportSelectedComic(context, logic),
                    ),
                    PopupMenuItem(
                      child: Text("导出为pdf".tl),
                      onTap: () => exportAsPdf(null, logic),
                    ),
                    PopupMenuItem(
                      child: Text("查看漫画详情".tl),
                      onTap: () => Future.delayed(
                          const Duration(milliseconds: 200), () {
                        if (logic.selectedNum != 1) {
                          showToast(message: "请选择一个漫画".tl);
                        } else {
                          for (int i = 0; i < logic.selected.length; i++) {
                            if (logic.selected[i]) {
                              toComicInfoPage(logic.comics[i]);
                            }
                          }
                        }
                      }),
                    ),
                    PopupMenuItem(
                      child: Text("添加至本地收藏".tl),
                      onTap: () => Future.delayed(
                        const Duration(milliseconds: 200),
                            () => addToLocalFavoriteFolder(
                            App.globalContext!, logic),
                      ),
                    ),
                    if (PageTranslationService.isSupported)
                      PopupMenuItem(
                        child: Text("后台翻译".tl),
                        onTap: () => Future.delayed(
                          const Duration(milliseconds: 200),
                          () async {
                            var items = [
                              for (int i = 0; i < logic.selected.length; i++)
                                if (logic.selected[i]) logic.comics[i],
                            ];
                            if (items.isEmpty) {
                              showToast(message: "请选择漫画".tl);
                              return;
                            }
                            var ok = await confirmAndEnqueueDownloads(
                                App.globalContext ?? context, items);
                            if (ok) {
                              logic.selecting = false;
                              logic.resetSelected(logic.comics.length);
                              logic.update();
                            }
                          },
                        ),
                      ),
                  ]);
            },
          ),
        ),
      if (!logic.selecting)
        Tooltip(
          message: "搜索".tl,
          child: IconButton(
            icon: const Icon(Icons.search),
            onPressed: () {
              logic.searchMode = !logic.searchMode;
              logic.searchInit = true;
              if (!logic.searchMode) {
                logic.keyword = "";
                logic.searchController.clear();
              }
              logic.update();
            },
          ),
        ),
      if (!logic.selecting && !logic.searchMode)
        PopupMenuButton<String>(
          tooltip: "更多".tl,
          icon: const Icon(Icons.more_vert),
          onSelected: (value) async {
            if (value == 'recover') {
              // It would scan the app folder in use for now, not the
              // folder whose records are missing.
              if (DownloadManager().unavailablePath != null) {
                showToast(message: "请先处理无法访问的下载目录".tl);
                return;
              }
              final recovered = await Navigator.of(context).push<bool>(
                MaterialPageRoute(
                  builder: (_) => const DownloadRecoveryPage(),
                ),
              );
              if (recovered == true) {
                logic.refresh();
              }
            }
          },
          itemBuilder: (context) => [
            PopupMenuItem<String>(
              value: 'recover',
              child: Text("恢复下载记录".tl),
            ),
          ],
        ),
    ];
  }

  void exportSelectedComic(BuildContext context, DownloadPageLogic logic) {
    if (logic.selectedNum == 0) {
      showToast(message: "请选择漫画".tl);
    } else {
      Future<void>.delayed(
        const Duration(milliseconds: 200),
        () => showDialog(
          context: App.globalContext!,
          barrierColor: Colors.black26,
          barrierDismissible: false,
          builder: (context) => const SimpleDialog(
            children: [
              SizedBox(
                width: 200,
                height: 200,
                child: Center(
                  child: SizedBox(
                    width: 50,
                    height: 75,
                    child: Column(
                      children: [
                        SizedBox(
                          height: 10,
                        ),
                        CircularProgressIndicator(),
                        SizedBox(
                          height: 9,
                        ),
                        Text("打包中")
                      ],
                    ),
                  ),
                ),
              )
            ],
          ),
        ),
      );
      Future<void>.delayed(
          const Duration(milliseconds: 500), () => export(logic));
    }
  }

  void addToLocalFavoriteFolder(BuildContext context, DownloadPageLogic logic) {
    String? folder;
    showDialog(
        context: App.globalContext!,
        builder: (context) => SimpleDialog(
              title: const Text("复制到..."),
              children: [
                SizedBox(
                  width: 400,
                  height: 132,
                  child: Column(
                    children: [
                      ListTile(
                        title: Text("收藏夹".tl),
                        trailing: Select(
                          width: 156,
                          values: LocalFavoritesManager().folderNames,
                          initialValue: null,
                          onChange: (i) =>
                              folder = LocalFavoritesManager().folderNames[i],
                        ),
                      ),
                      const Spacer(),
                      Center(
                        child: FilledButton(
                          child: Text("确认".tl),
                          onPressed: () {
                            if (folder == null) {
                              return;
                            }
                            for (int i = 0; i < logic.selected.length; i++) {
                              if (logic.selected[i]) {
                                var comic = logic.comics[i];
                                LocalFavoritesManager().addComic(
                                    folder!,
                                    switch (comic.type) {
                                      DownloadType.picacg =>
                                        FavoriteItem.fromPicacg(
                                            (comic as DownloadedComic)
                                                .comicItem
                                                .toBrief()),
                                      DownloadType.ehentai =>
                                        FavoriteItem.fromEhentai(
                                            (comic as DownloadedGallery)
                                                .gallery
                                                .toBrief()),
                                      DownloadType.jm =>
                                        FavoriteItem.fromJmComic(
                                            (comic as DownloadedJmComic)
                                                .comic
                                                .toBrief()),
                                      DownloadType.nhentai => FavoriteItem
                                          .fromNhentai(NhentaiComicBrief(
                                              comic.name,
                                              (comic as NhentaiDownloadedComic)
                                                  .cover,
                                              comic.id,
                                              "",
                                              const [])),
                                      DownloadType.hitomi =>
                                        FavoriteItem.fromHitomi((comic
                                                as DownloadedHitomiComic)
                                            .comic
                                            .toBrief(comic.link, comic.cover)),
                                      DownloadType.htmanga =>
                                        FavoriteItem.fromHtcomic(
                                            (comic as DownloadedHtComic)
                                                .comic
                                                .toBrief()),
                                      DownloadType.other => () {
                                          var c =
                                              (comic as CustomDownloadedItem);
                                          return FavoriteItem.custom(
                                              CustomComic(
                                                  c.name,
                                                  c.subTitle,
                                                  c.cover,
                                                  c.comicId,
                                                  c.tags,
                                                  "",
                                                  c.sourceKey));
                                        }(),
                                      DownloadType.favorite =>
                                        throw UnimplementedError(),
                                      DownloadType.rule34video =>
                                        FavoriteItem.custom(
                                            (comic as R34DownloadedVideo)
                                                .video
                                                .toBrief()),
                                    });
                              }
                            }
                            App.globalBack();
                          },
                        ),
                      ),
                      const SizedBox(
                        height: 16,
                      ),
                    ],
                  ),
                )
              ],
            ));
  }
}

class DownloadedComicInfoView extends StatefulWidget {
  const DownloadedComicInfoView(this.item, this.logic, {Key? key})
      : super(key: key);
  final DownloadedItem item;
  final DownloadPageLogic logic;

  @override
  State<DownloadedComicInfoView> createState() =>
      _DownloadedComicInfoViewState();
}

class _DownloadedComicInfoViewState extends State<DownloadedComicInfoView> {
  String name = "";
  List<String> eps = [];
  List<int> downloadedEps = [];
  late final comic = widget.item;

  deleteEpisode(int i) {
    showConfirmDialog(context, "确认删除".tl, "要删除这个章节吗".tl, () async {
      var message = await DownloadManager().deleteEpisode(comic, i);
      if (message == null) {
        setState(() {});
      } else {
        showToast(message: message);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    getInfo();
    // Three buttons side by side have to fit a narrow phone.
    final buttonStyle = FilledButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 8));
    return Padding(
      padding: const EdgeInsets.only(left: 16, right: 16),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(0, 16, 0, 16),
            child: Text(
              name,
              style: const TextStyle(fontSize: 22),
            ),
          ),
          Expanded(
            child: GridView.builder(
              gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: 300,
                childAspectRatio: 4,
              ),
              itemBuilder: (BuildContext context, int i) {
                return Padding(
                  padding: const EdgeInsets.all(4),
                  child: InkWell(
                    borderRadius: const BorderRadius.all(Radius.circular(16)),
                    child: Container(
                      decoration: BoxDecoration(
                        borderRadius:
                            const BorderRadius.all(Radius.circular(16)),
                        color: downloadedEps.contains(i)
                            ? Theme.of(context).colorScheme.primaryContainer
                            : Theme.of(context)
                                .colorScheme
                                .surfaceContainerHighest,
                      ),
                      child: Row(
                        children: [
                          const SizedBox(
                            width: 16,
                          ),
                          Expanded(
                            child: Text(
                              eps[i],
                            ),
                          ),
                          const SizedBox(
                            width: 4,
                          ),
                          if (downloadedEps.contains(i))
                            const Icon(Icons.download_done),
                          const SizedBox(
                            width: 16,
                          ),
                        ],
                      ),
                    ),
                    onTap: () => readSpecifiedEps(i),
                    onLongPress: () {
                      deleteEpisode(i);
                    },
                    onSecondaryTapDown: (details) {
                      deleteEpisode(i);
                    },
                  ),
                );
              },
              itemCount: eps.length,
            ),
          ),
          SizedBox(
              height: 50,
              child: Row(
                children: [
                  Expanded(
                    child: FilledButton(
                        style: buttonStyle,
                        onPressed: () {
                          App.globalBack();
                          _toComicInfoPage(widget.item);
                        },
                        child: Text("查看详情".tl)),
                  ),
                  if (PageTranslationService.isSupported &&
                      widget.item is! R34DownloadedVideo) ...[
                    const SizedBox(
                      width: 8,
                    ),
                    Expanded(
                      child: FilledButton.tonal(
                          style: buttonStyle,
                          onPressed: () {
                            Navigator.of(context).pop();
                            confirmAndEnqueueDownloads(
                                App.globalContext ?? context, [widget.item]);
                          },
                          child: Text("后台翻译".tl)),
                    ),
                  ],
                  const SizedBox(
                    width: 8,
                  ),
                  Expanded(
                    child: FilledButton(
                        style: buttonStyle,
                        onPressed: () => read(),
                        child: Text(widget.item is R34DownloadedVideo
                            ? "播放".tl
                            : "阅读".tl)),
                  ),
                ],
              )),
          SizedBox(
            height: MediaQuery.of(context).padding.bottom,
          )
        ],
      ),
    );
  }

  void getInfo() {
    name = comic.name;
    eps = comic.eps;
    downloadedEps = comic.downloadedEps;
  }

  void read() {
    comic.read();
  }

  void readSpecifiedEps(int i) {
    comic.read(ep: i + 1);
  }
}

class DownloadedComicTile extends ComicTile {
  final String size;
  final File imagePath;
  final String author;
  final String name;
  final String type;
  final List<String> tag;
  final void Function() onTap;
  final void Function() onLongTap;
  final void Function(TapDownDetails details) onSecondaryTap;

  @override
  List<String>? get tags => tag.map((e) =>
    App.locale.languageCode == "zh"
        ? e.translateTagsToCN
        : e
  ).toList();

  @override
  String get description => "${size}MB";

  @override
  Widget get image => Image.file(
        imagePath,
        fit: BoxFit.cover,
        height: double.infinity,
      );

  @override
  void onTap_() => onTap();

  @override
  String get subTitle => author;

  @override
  String get title => name;

  @override
  void onLongTap_() => onLongTap();

  @override
  void onSecondaryTap_(details) => onSecondaryTap(details);

  @override
  String? get badge => type;

  const DownloadedComicTile(
      {required this.size,
      required this.imagePath,
      required this.author,
      required this.name,
      required this.onTap,
      required this.onLongTap,
      required this.onSecondaryTap,
      required this.type,
      required this.tag,
      super.key});
}

void _toComicInfoPage(DownloadedItem comic) {
  var context = App.mainNavigatorKey!.currentContext!;
  if (comic is DownloadedComic) {
    context.to(() => PicacgComicPage((comic).comicItem.id, null));
  } else if (comic is DownloadedGallery) {
    context.to(() => EhGalleryPage((comic).gallery.toBrief()));
  } else if (comic is DownloadedJmComic) {
    context.to(() => JmComicPage((comic).comic.id));
  } else if (comic is DownloadedHitomiComic) {
    context.to(() => HitomiComicPage(comic.toBrief()));
  } else if (comic is DownloadedHtComic) {
    context.to(() => HtComicPage(comic.id.replaceFirst('Ht', '')));
  } else if (comic is NhentaiDownloadedComic) {
    context.to(() => NhentaiComicPage(comic.id.replaceFirst("nhentai", "")));
  } else if (comic is CustomDownloadedItem) {
    context.to(() => ComicPage(sourceKey: comic.sourceKey, id: comic.comicId));
  } else if (comic is R34DownloadedVideo) {
    context.to(() => R34VideoPage(comic.video.id, cover: comic.video.poster));
  }
}
