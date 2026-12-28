library pica_reader;

import 'dart:async';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:photo_view/photo_view.dart';
import 'package:photo_view/photo_view_gallery.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/components/custom_slider.dart';
import 'package:pica_comic/components/scrollable_list/src/item_positions_listener.dart';
import 'package:pica_comic/components/scrollable_list/src/scrollable_positioned_list.dart';
import 'package:pica_comic/components/window_frame.dart';
import 'package:pica_comic/foundation/image_loader/base_image_provider.dart';
import 'package:pica_comic/foundation/image_loader/file_image_loader.dart';
import 'package:pica_comic/foundation/image_loader/stream_image_provider.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/foundation/page_translation/batch_translation.dart';
import 'package:pica_comic/foundation/page_translation/page_translation_service.dart';
import 'package:pica_comic/foundation/page_translation/translation_settings.dart';
import 'package:pica_comic/foundation/page_translation/translation_tasks.dart';
import 'package:pica_comic/pages/settings/translation_names_page.dart';
import 'package:pica_comic/pages/settings/translation_settings_page.dart';
import 'package:pica_comic/pages/settings/translation_tasks_page.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/eh_network/eh_models.dart';
import 'package:pica_comic/network/eh_network/get_gallery_id.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/network/htmanga_network/htmanga_main_network.dart';
import 'package:pica_comic/network/jm_network/jm_models.dart';
import 'package:pica_comic/network/nhentai_network/nhentai_main_network.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/comic_page.dart';
import 'package:pica_comic/tools/keep_screen_on.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/network/htmanga_network/ht_download_model.dart';
import 'package:pica_comic/tools/save_image.dart';
import 'package:pica_comic/tools/time.dart';
import 'package:pica_comic/network/jm_network/jm_network.dart';
import '../../foundation/app.dart';
import '../../foundation/ui_mode.dart';
import '../../network/hitomi_network/hitomi_models.dart';
import '../../tools/key_down_event.dart';
import 'package:pica_comic/network/picacg_network/methods.dart';
import 'package:pica_comic/tools/translations.dart';

import '../jm/jm_comments_page.dart';

part 'eps_view.dart';

part 'image_view.dart';

part 'image.dart';

part 'touch_control.dart';

part 'reading_logic.dart';

part 'tool_bar.dart';

part 'reading_type.dart';

part 'reading_settings.dart';

part 'reading_data.dart';

///阅读器
class ComicReadingPage extends StatelessWidget {
  final GlobalKey<ScaffoldState> _scaffoldKey = GlobalKey<ScaffoldState>();

  final ReadingData readingData;

  late final History? history = HistoryManager().findSync(readingData.id);

  final int initialPage;

  final int initialEp;

  ReadingType get type => readingData.type;

  ComicReadingPage(this.readingData, this.initialPage, this.initialEp,
      {super.key}) {
    StateController.put(ComicReadingPageLogic(
        initialEp,
        readingData,
        initialPage,
        () => _updateHistory(
            StateController.find<ComicReadingPageLogic>(), false)));
  }

  ComicReadingPage.picacg(
      String target, this.initialEp, List<String> eps, String title,
      {super.key, this.initialPage = 1})
      : readingData = PicacgReadingData(title, target, eps) {
    StateController.put(ComicReadingPageLogic(
        initialEp,
        readingData,
        initialPage,
        () => _updateHistory(
            StateController.find<ComicReadingPageLogic>(), false)));
  }

  ComicReadingPage.ehentai(Gallery gallery, {super.key, this.initialPage = 1})
      : initialEp = 1,
        readingData = EhReadingData(gallery) {
    StateController.put(ComicReadingPageLogic(
        1,
        readingData,
        initialPage,
        () => _updateHistory(
            StateController.find<ComicReadingPageLogic>(), false)));
  }

  ComicReadingPage.jmComic(JmComicInfo comic, this.initialEp,
      {super.key, this.initialPage = 1})
      : readingData = JmReadingData(
          comic.name,
          comic.id,
          comic.series.values.toList(),
          comic.epNames,
        ) {
    StateController.put(ComicReadingPageLogic(
        initialEp,
        readingData,
        initialPage,
        () => _updateHistory(
            StateController.find<ComicReadingPageLogic>(), false)));
  }

  ComicReadingPage.hitomi(HitomiComic comic, String link,
      {super.key, this.initialPage = 1})
      : initialEp = 1,
        readingData = HitomiReadingData(
          comic.title,
          comic.target,
          comic.files,
          link,
        ) {
    StateController.put(ComicReadingPageLogic(
        initialEp,
        readingData,
        initialPage,
        () => _updateHistory(
            StateController.find<ComicReadingPageLogic>(), false)));
  }

  ComicReadingPage.htmanga(String target, String title,
      {super.key,
      this.initialPage = 1,
      int initialEp = 1,
      Map<String, String>? eps})
      // The site may have removed chapters since the history was written.
      : initialEp = eps == null || eps.isEmpty
            ? initialEp
            : initialEp.clamp(1, eps.length),
        readingData = HtReadingData(title, target, eps: eps) {
    StateController.put(ComicReadingPageLogic(
        this.initialEp,
        readingData,
        initialPage,
        () => _updateHistory(
            StateController.find<ComicReadingPageLogic>(), false)));
  }

  ComicReadingPage.nhentai(String target, String title,
      {super.key, this.initialPage = 1})
      : initialEp = 1,
        readingData = NhentaiReadingData(title, target) {
    StateController.put(ComicReadingPageLogic(
        initialEp,
        readingData,
        initialPage,
        () => _updateHistory(
            StateController.find<ComicReadingPageLogic>(), false)));
  }

  _updateHistory(ComicReadingPageLogic? logic, bool updateMePage) {
    if (readingData.hasEp) {
      if (logic!.order == 1 && logic.index == 1) {
        history?.ep = 0;
        history?.page = 0;
      } else {
        if (logic.order == readingData.eps?.length &&
            logic.index == logic.length) {
          history?.ep = 0;
          history?.page = 0;
        } else {
          history?.ep = logic.order;
          history?.page = logic.index;
        }
      }
    } else {
      if (logic!.index == 1) {
        history?.ep = 0;
        history?.page = 0;
      } else {
        history?.ep = 1;
        history?.page = logic.index;
      }
    }
    history!.maxPage = logic.length;
    HistoryManager().saveReadHistory(history!, updateMePage);
  }

  bool get useDarkBackground => appdata.appSettings.useDarkBackground;

  @override
  Widget build(BuildContext context) {
    return StateBuilder<ComicReadingPageLogic>(initState: (logic) {
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersive);
      if (appdata.settings[14] == "1") {
        setKeepScreenOn();
      }
      if (appdata.settings[76] == "1") {
        SystemChrome.setPreferredOrientations([
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight
        ]);
      } else if (appdata.settings[76] == "2") {
        SystemChrome.setPreferredOrientations([
          DeviceOrientation.portraitUp,
          DeviceOrientation.portraitDown
        ]);
      }
      //进入阅读器时清除内存中的缓存, 并且增大限制
      BaseImageProvider.clearCache();
      BaseImageProvider.setCacheSizeLimit(100 * 1024 * 1024);
      logic.openEpsView = openEpsDrawer;
      logic.restartTranslation = () => translateChapter(logic, restart: true);
      // A chapter of this comic still being translated in the background:
      // the comic opens translated.
      if (TranslationTasks.instance
          .isTranslating(readingData.translationComicKey)) {
        logic.translateAll = true;
      }
      if (useDarkBackground) {
        Future.microtask(() =>
            StateController.findOrNull<WindowFrameController>()
                ?.setDarkTheme());
      }
    }, dispose: (logic) {
      logic.closed = true;
      // The chapter goes on being translated without the reader.
      if (logic.translationTask case var task?) {
        task.inReader = false;
        if (task.isRunning) {
          showToast(message: "本章会在后台继续翻译".tl);
        }
      }
      //清除缓存并减小最大缓存
      BaseImageProvider.clearCache();
      BaseImageProvider.setCacheSizeLimit(50 * 1024 * 1024);
      logic.clearPhotoViewControllers();
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
      SystemChrome.setPreferredOrientations(DeviceOrientation.values);
      if (logic.listenVolume != null) {
        logic.listenVolume!.stop();
      }
      if (appdata.settings[14] == "1") {
        cancelKeepScreenOn();
      }
      logic.runningAutoPageTurning = false;
      ComicImage.clear();
      StateController.remove<ComicReadingPageLogic>();
      // 更新本地收藏
      LocalFavoritesManager().onReadEnd(readingData.favoriteId, readingData.favoriteType);
      // 保存历史记录
      if (history != null) {
        _updateHistory(logic, true);
      }
      // 退出全屏
      if (logic.isFullScreen) {
        logic.fullscreen();
      }
      if (!DownloadManager().isDownloading) {
        ImageManager.clearTasks();
      }
      // 更新漫画详情页面
      Future.microtask(() {
        if (BaseComicPage.tagsStack.isNotEmpty) {
          BaseComicPage.tagsStack.last.updateHistory(history);
        }
      });
      if (appdata.settings[76] != "0") {
        SystemChrome.setPreferredOrientations(DeviceOrientation.values);
      }
      if (useDarkBackground) {
        Future.microtask(() =>
            StateController.findOrNull<WindowFrameController>()?.resetTheme());
      }
    }, builder: (logic) {
      return DefaultTextStyle.merge(
        style: TextStyle(
          color: useDarkBackground ? Colors.white : null,
          fontSize: 16,
        ),
        child: Scaffold(
          backgroundColor: useDarkBackground ? Colors.black : null,
          endDrawerEnableOpenDragGesture: false,
          key: _scaffoldKey,
          endDrawer: Drawer(
            child: buildEpsView(),
          ),
          floatingActionButton: buildEpChangeButton(logic),
          body: StateBuilder<ComicReadingPageLogic>(builder: (logic) {
            if (logic.isLoading) {
              history?.readEpisode.add(logic.order);
              loadInfo(logic);
              return const Center(
                child: CircularProgressIndicator(),
              );
            } else if (logic.urls.isNotEmpty) {
              if (logic.readingMethod ==
                      ReadingMethod.topToBottomContinuously &&
                  !logic.haveUsedInitialPage &&
                  initialPage != 0) {
                Future.microtask(() {
                  logic.jumpToPage(initialPage);
                  logic.haveUsedInitialPage = true;
                });
              }
              //监听音量键
              if (appdata.settings[7] == "1") {
                if (logic.listenVolume == null) {
                  logic.listenVolume = ListenVolumeController(
                      () => logic.jumpToLastPage(),
                      () => logic.jumpToNextPage());
                  logic.listenVolume!.listenVolumeChange();
                }
              } else if (logic.listenVolume != null) {
                logic.listenVolume!.stop();
                logic.listenVolume = null;
              }

              if (appdata.settings[9] == "4") {
                logic.scrollManager ??= ScrollManager(logic);
              }

              var body = Listener(
                onPointerMove: TapController.onPointerMove,
                onPointerUp: TapController.onTapUp,
                onPointerDown: TapController.onTapDown,
                behavior: HitTestBehavior.translucent,
                onPointerCancel: TapController.onTapCancel,
                child: Stack(
                  children: [
                    buildComicView(
                      logic,
                      context,
                      readingData.id,
                    ),
                    if (MediaQuery.of(context).platformBrightness ==
                            Brightness.dark &&
                        appdata.appSettings.reduceBrightnessInDarkMode)
                      Positioned(
                        top: 0,
                        bottom: 0,
                        left: 0,
                        right: 0,
                        child: IgnorePointer(
                          child: ColoredBox(
                            color: Colors.black.withOpacity(0.2),
                          ),
                        ),
                      ),

                    if (appdata.appSettings.showPageInfoInReader)
                      buildPageInfoText(logic, context),

                    //底部工具栏
                    buildBottomToolBar(logic, context, readingData.hasEp),

                    ...buildButtons(logic, context),

                    //顶部工具栏
                    buildTopToolBar(logic, context),
                  ],
                ),
              );

              return KeyboardListener(
                focusNode: logic.focusNode,
                autofocus: true,
                onKeyEvent: logic.handleKeyboard,
                child: body,
              );
            } else {
              return buildErrorView(logic, context);
            }
          }),
        ),
      );
    });
  }

  Widget buildErrorView(ComicReadingPageLogic logic, BuildContext context) {
    return SafeArea(
        child: Stack(
      children: [
        Positioned(
          left: 8,
          top: 12,
          child: IconButton(
            icon: const Icon(
              Icons.arrow_back,
            ),
            onPressed: () => App.globalBack(),
          ),
        ),
        Positioned(
          top: MediaQuery.of(App.globalContext!).size.height / 2 - 80,
          left: 0,
          right: 0,
          child: const Align(
            alignment: Alignment.topCenter,
            child: Icon(
              Icons.error_outline,
              size: 60,
            ),
          ),
        ),
        Positioned(
          left: 0,
          right: 0,
          top: MediaQuery.of(App.globalContext!).size.height / 2 - 10,
          child: Align(
            alignment: Alignment.topCenter,
            child: Text(
              logic.errorMessage ?? "未知错误".tl,
            ),
          ),
        ),
        Positioned(
          left: 0,
          right: 0,
          top: MediaQuery.of(App.globalContext!).size.height / 2 + 30,
          child: Align(
            alignment: Alignment.topCenter,
            child: SizedBox(
              width: 250,
              height: 40,
              child: Row(
                children: [
                  Expanded(
                    child: FilledButton(
                      onPressed: () {
                        logic.change();
                      },
                      child: Text("重试".tl),
                    ),
                  ),
                  const SizedBox(
                    width: 8,
                  ),
                  Expanded(
                      child: FilledButton(
                    onPressed: () {
                      if (!readingData.hasEp) {
                        showToast(message: "没有其它章节".tl);
                        return;
                      }
                      if (MediaQuery.of(context).size.width > 600) {
                        showSideBar(
                          context,
                          buildEpsView(),
                          title: null,
                          useSurfaceTintColor: true,
                          addTopPadding: true,
                          width: 400,
                        );
                      } else {
                        showModalBottomSheet(
                          context: context,
                          useSafeArea: false,
                          builder: (context) {
                            return buildEpsView();
                          },
                        );
                      }
                    },
                    child: Text("切换章节".tl),
                  )),
                ],
              ),
            ),
          ),
        ),
      ],
    ));
  }

  void loadInfo(ComicReadingPageLogic logic) async {
    logic.urls = [];
    var res = await readingData.loadEp(logic.order);
    if (res.error) {
      logic.errorMessage = res.errorMessage;
    } else {
      logic.urls = res.data;
    }
    logic.isLoading = false;
    // A new chapter is translated as a whole too while translation is on.
    translateChapter(logic);
    logic.update();
  }

  Widget buildEpsView() {
    return EpsView(readingData);
  }

  void openEpsDrawer() {
    var context = App.globalContext!;
    if (MediaQuery.of(context).size.width > 600) {
      showSideBar(
        context,
        buildEpsView(),
        title: null,
        useSurfaceTintColor: true,
        width: 400,
        addTopPadding: true,
      );
    } else {
      showModalBottomSheet(
        context: context,
        useSafeArea: false,
        builder: (context) {
          return buildEpsView();
        },
      );
    }
  }

  /// Used when [ComicReadingPageLogic.readingMethod] is [ReadingMethod.topToBottomContinuously].
  ///
  /// Select a image form screen, to share or download
  Future<int?> selectImage() async {
    var logic = StateController.find<ComicReadingPageLogic>();
    var items = logic.itemScrollListener.itemPositions.value.toList();
    if (items.length == 1) {
      return items[0].index;
    }
    int? res;
    await showDialog(
        context: App.globalContext!,
        builder: (context) {
          return SimpleDialog(
            title: Text("选择屏幕上的图片".tl),
            children: [
              ConstrainedBox(
                constraints: const BoxConstraints(
                  maxWidth: 400,
                ),
                child: Column(
                  children: [
                    for (var item in items)
                      ListTile(
                        title: Text((item.index + 1).toString()),
                        onTap: () {
                          res = item.index;
                          App.globalBack();
                        },
                        trailing: const Icon(Icons.arrow_right),
                      )
                  ],
                ),
              )
            ],
          );
        });
    return res;
  }

  String getImageKey(int index) {
    var logic = StateController.find<ComicReadingPageLogic>();
    if (type == ComicType.ehentai) {
      return "${readingData.id}${index + 1}";
    }
    return type == ReadingType.hitomi
        ? (readingData as HitomiReadingData).images[index].hash
        : logic.urls[index];
  }

  Future<File> _getFileFromStream(Stream<DownloadProgress> stream) async {
    await for (var event in stream) {
      if (event.finished) {
        return event.getFile();
      }
    }
    throw "failed";
  }

  /// Turns translation on for the whole comic, or off again. When on, every
  /// page of the current chapter is translated in the background, starting
  /// from the page being read, and so is each chapter opened after it.
  void toggleTranslation(ComicReadingPageLogic logic) {
    if (logic.translateAll) {
      logic.translateAll = false;
      logic.translationTask?.inReader = false;
      TranslationTasks.instance.cancelComic(readingData.translationComicKey);
      PageTranslationService.instance
          .stopRedo("${readingData.translationComicKey}@");
      logic.translationTask = null;
      logic.update();
      showToast(message: "已关闭翻译".tl);
      return;
    }
    if (!_checkTranslationReady()) return;
    logic.translateAll = true;
    translateChapter(logic);
    logic.update();
    if (logic.urls.isNotEmpty) {
      showToast(
          message: "${"正在翻译本章".tl}: ${logic.urls.length} ${"页".tl}");
    }
  }

  /// Whether pages can be translated. Says what is missing when they cannot.
  bool _checkTranslationReady() {
    var problem = PageTranslationService.instance.problem;
    if (problem == null) return true;
    showToast(message: translationProblemMessage(problem));
    if (problem != TranslationProblem.unsupported) {
      App.globalTo(() => const TranslationSettingsPage());
    }
    return false;
  }

  /// Drops the pages held in memory so that they load again.
  void _reloadPages(ComicReadingPageLogic logic) {
    BaseImageProvider.clearCache();
    PaintingBinding.instance.imageCache.clear();
    PaintingBinding.instance.imageCache.clearLiveImages();
    logic.update();
  }

  /// Asks, then translates every page of the current chapter again.
  void _retranslateChapter(ComicReadingPageLogic logic) {
    if (!_checkTranslationReady()) return;
    var service = PageTranslationService.instance;
    var ep = logic.order;
    var count = logic.urls.length;
    var content = "会重新识别并翻译本章的 @n 页, 再次请求翻译服务, 可能产生费用。翻译成功的页才会替换旧译文。"
        .tlParams({"n": "$count"});
    if (service.models.canUpgrade) {
      content += "\n\n${"还没有更新气泡检测模型, 建议先到翻译设置里更新, 找字会更准。".tl}";
    }
    showConfirmDialog(App.globalContext!, "重新翻译整章".tl, content, () async {
      await service.redo([
        for (var i = 0; i < count; i++) readingData.translationKey(ep, i),
      ]);
      // The reader was closed or moved on: pages are done when shown next.
      if (logic.closed || logic.order != ep) return;
      logic.translateAll = true;
      translateChapter(logic, restart: true);
      _reloadPages(logic);
      showToast(message: "${"正在翻译本章".tl}: $count ${"页".tl}");
    });
  }

  /// Starts translating every page of the current chapter in the background,
  /// or follows the task already translating it. Chapters read before go on.
  /// With [restart], the chapter begins again (the settings changed).
  void translateChapter(ComicReadingPageLogic logic, {bool restart = false}) {
    logic.translationTask?.inReader = false;
    logic.translationTask = null;
    if (logic.closed || !logic.translateAll || logic.urls.isEmpty) return;
    var ep = logic.order;
    var urls = List.of(logic.urls);
    var data = readingData;
    var service = PageTranslationService.instance;
    var usesModel = service.settings.activeProvider?.kind.usesModel ?? false;
    var chapterPrefix = "${data.translationComicKey}@$ep@";
    TranslationTask? task;
    task = TranslationTasks.instance.start(
      comicKey: data.translationComicKey,
      ep: ep,
      title: data.title,
      chapter: data.chapterName(ep),
      pages: BatchTranslation.orderFrom(urls.length, logic.index - 1),
      parallel: usesModel ? 24 : 2,
      onStop: () => service.stopTask(chapterPrefix),
      translatePage: (page) => service.translateInBackground(
        data.loadImage(ep, page, urls[page]),
        data.translationKey(ep, page),
        preferred: () => task?.inReader ?? false,
      ),
      restart: restart,
      onFinished: _tellTranslationResult,
    );
    task.inReader = true;
    logic.translationTask = task;
  }

  static void _tellTranslationResult(TranslationTask task) {
    var batch = task.batch;
    // Nobody is looking at the chapter: say which one it was.
    var name = task.inReader
        ? ""
        : "${task.title}${task.chapter == null ? "" : " ${task.chapter}"}: ";
    if (batch.stopReason != null) {
      showToast(
          message: "$name${PageTranslationService.isKeyRejected(batch.stopReason) ? "API key无效或为空, 请到翻译设置里检查".tl : "翻译连续失败, 已停止".tl}: ${PageTranslationService.shownReason(batch.stopReason)}");
    } else if (batch.failed > 0) {
      showToast(
          message:
              "$name${"本章翻译完成".tl}, ${"失败".tl}: ${batch.failed} ${"页".tl}");
    } else {
      showToast(message: "$name${"本章翻译完成".tl}");
    }
  }

  /// Long press on the translate button: translate the page or the chapter
  /// again, or see how it went.
  void showTranslationMenu(ComicReadingPageLogic logic) {
    var service = PageTranslationService.instance;
    var index = logic.index - 1;
    var pageKey = index >= 0 && index < logic.urls.length
        ? readingData.translationKey(logic.order, index)
        : null;
    var status = pageKey == null ? null : service.statusOf(pageKey);
    showDialog<void>(
      context: App.globalContext!,
      builder: (context) => SimpleDialog(
        title: Text("翻译".tl),
        children: [
          if (status?.state == PageTranslationState.failed)
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
              child: Text(
                PageTranslationService.isKeyRejected(status!.message)
                    ? "${"API key无效或为空, 请到翻译设置里检查".tl}: ${PageTranslationService.shownReason(status.message)}"
                    : "${"这一页翻译失败".tl}: ${PageTranslationService.shownReason(status.message) ?? ""}",
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
          if (status?.state == PageTranslationState.noText)
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
              child: Text("这一页没有需要翻译的文字".tl),
            ),
          if (logic.translationBatch case var batch?)
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
              child: Text(
                "${"本章已翻译".tl}: ${batch.finished} / ${batch.total}"
                "${batch.failed > 0 ? ", ${"失败".tl}: ${batch.failed}" : ""}",
              ),
            ),
          if (logic.translationTask case var task? when !task.usage.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
              child: Text(tokenUsageText(task.usage)),
            ),
          if (logic.translateAll && pageKey != null)
            SimpleDialogOption(
              onPressed: () async {
                Navigator.of(context).pop();
                await service.redo([pageKey]);
                _reloadPages(logic);
              },
              child: Text("重新翻译这一页".tl),
            ),
          if (logic.urls.isNotEmpty)
            SimpleDialogOption(
              onPressed: () {
                Navigator.of(context).pop();
                _retranslateChapter(logic);
              },
              child: Text("重新翻译整章".tl),
            ),
          if (service.settings.canUseNames)
            SimpleDialogOption(
              onPressed: () {
                Navigator.of(context).pop();
                App.globalTo(() => TranslationNamesPage(
                      comicKey: readingData.translationComicKey,
                      title: readingData.title,
                    ));
              },
              child: Text("人名对照表".tl),
            ),
          SimpleDialogOption(
            onPressed: () {
              Navigator.of(context).pop();
              App.globalTo(() => const TranslationTasksPage());
            },
            child: Text("翻译任务".tl),
          ),
          SimpleDialogOption(
            onPressed: () async {
              Navigator.of(context).pop();
              await App.globalTo(() => const TranslationSettingsPage());
              if (logic.translateAll) logic.restartTranslation();
              logic.update();
            },
            child: Text("翻译设置".tl),
          ),
        ],
      ),
    );
  }

  void share() async {
    var logic = StateController.find<ComicReadingPageLogic>();
    int? index = logic.index - 1;
    if (logic.readingMethod == ReadingMethod.topToBottomContinuously) {
      index = await selectImage();
    }
    if (index == null) {
      return;
    }

    var file = await _getFileFromStream(
        readingData.loadImage(logic.order, index, logic.urls[index]));

    shareImage(file);
  }

  Future<String?> _persistentCurrentImage() async {
    var logic = StateController.find<ComicReadingPageLogic>();
    int? index = logic.index - 1;
    if (logic.readingMethod == ReadingMethod.topToBottomContinuously) {
      index = await selectImage();
    }
    if (index == null) {
      return null;
    }

    var file = await _getFileFromStream(
        readingData.loadImage(logic.order, index, logic.urls[index]));

    return persistentCurrentImage(file);
  }

  void saveCurrentImage() async {
    var logic = StateController.find<ComicReadingPageLogic>();
    int? index = logic.index - 1;
    if (logic.readingMethod == ReadingMethod.topToBottomContinuously) {
      index = await selectImage();
    }
    if (index == null) {
      return;
    }

    var file = await _getFileFromStream(
        readingData.loadImage(logic.order, index, logic.urls[index]));

    saveImage(file);
  }

  Widget? buildEpChangeButton(ComicReadingPageLogic logic) {
    if (!readingData.hasEp) return null;
    switch (logic.showFloatingButtonValue) {
      case -1:
        return FloatingActionButton(
          onPressed: () => logic.jumpToLastChapter(),
          child: const Icon(Icons.arrow_back_ios_outlined),
        );
      case 0:
        return null;
      case 1:
        return Hero(
            tag: "FAB",
            child: StateBuilder<ComicReadingPageLogic>(
              id: "FAB",
              builder: (logic) {
                return Container(
                  width: 58,
                  height: 58,
                  clipBehavior: Clip.antiAlias,
                  decoration: BoxDecoration(
                      color: Theme.of(App.globalContext!)
                          .colorScheme
                          .primaryContainer,
                      borderRadius: BorderRadius.circular(16)),
                  child: Stack(
                    children: [
                      Positioned.fill(
                          child: Material(
                        color: Colors.transparent,
                        child: InkWell(
                          onTap: () => logic.jumpToNextChapter(),
                          borderRadius: BorderRadius.circular(16),
                          child: Center(
                              child: Icon(
                            Icons.arrow_forward_ios,
                            size: 24,
                            color: Theme.of(App.globalContext!)
                                .colorScheme
                                .onPrimaryContainer,
                          )),
                        ),
                      )),
                      Positioned(
                        bottom: 0,
                        left: 0,
                        right: 0,
                        height: logic.fABValue,
                        child: ColoredBox(
                          color: Theme.of(App.globalContext!)
                              .colorScheme
                              .surfaceTint
                              .withOpacity(0.2),
                          child: const SizedBox.expand(),
                        ),
                      )
                    ],
                  ),
                );
              },
            ));
    }
    return null;
  }
}
