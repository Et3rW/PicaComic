import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/foundation/page_translation/comic_translation_queue.dart';
import 'package:pica_comic/foundation/page_translation/model_store.dart';
import 'package:pica_comic/foundation/page_translation/page_translation_service.dart';
import 'package:pica_comic/foundation/page_translation/translation_settings.dart';
import 'package:pica_comic/foundation/page_translation/translation_store.dart';
import 'package:pica_comic/foundation/page_translation/translation_tasks.dart';
import 'package:pica_comic/foundation/page_translation/translator.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/pages/download_page.dart';
import 'package:pica_comic/pages/favorites/local_favorites.dart';
import 'package:pica_comic/pages/favorites/main_favorites_page.dart';
import 'package:pica_comic/tools/translations.dart';
import 'package:sqlite3/sqlite3.dart';

class _InstalledModels extends ModelStore {
  _InstalledModels(super.directory);

  @override
  bool get isInstalled => true;
}

void main() {
  late Directory root;
  late Database db;
  late TranslationStore store;
  late ComicTranslationQueue queue;
  late ComicTranslationQueue savedQueue;

  void addDownload(int i) {
    db.execute('insert or replace into download values (?,?,?,?,?,?,?)', [
      'nhentai$i',
      'Comic $i',
      '',
      i * 1000,
      'dir$i',
      1,
      jsonEncode({
        'comicID': 'nhentai$i',
        'title': 'Comic $i',
        'size': 1.0,
        'cover': '',
        'tags': [],
      }),
    ]);
    Directory('${DownloadManager().path}/dir$i').createSync(recursive: true);
  }

  setUpAll(() {
    AppTranslation.translations = {};
    root = Directory.systemTemp.createTempSync('pica_queue_entries_test');
    App.dataPath = root.path;
    App.cachePath = '${root.path}/cache';
  });

  tearDownAll(() => root.deleteSync(recursive: true));

  setUp(() async {
    final folder = root.createTempSync('dl').path;
    DownloadManager.defaultPathOverride = () async => folder;
    appdata = Appdata();
    appdata.settings[26] = '00';
    appdata.settings[44] = '0,1.0';
    appdata.implicitData[0] = '0;0;Default';
    await DownloadManager().init();
    db = sqlite3.open('${DownloadManager().path}/download.db');
    addDownload(1);
    addDownload(2);

    await LocalFavoritesManager().init();
    if (LocalFavoritesManager().folderNames.contains('Default')) {
      LocalFavoritesManager().deleteFolder('Default');
    }
    LocalFavoritesManager().createFolder('Default');

    final settings = TranslationSettings(File('${root.path}/t_settings.json'))
      ..saveProvider(const TranslatorProvider(
        id: 'p1',
        name: 'test',
        kind: TranslatorKind.openai,
        url: 'https://llm.example/v1',
        key: 'k',
        model: 'm',
      ));
    TranslationSettings.instance = settings;
    store = TranslationStore('${root.path}/t_store.db');
    PageTranslationService.isSupported = true;
    PageTranslationService.instance = PageTranslationService(
      settings: settings,
      models: _InstalledModels('${root.path}/models'),
      store: store,
      wait: (_) async {},
    );
    savedQueue = ComicTranslationQueue.instance;
    queue = ComicTranslationQueue(
      file: () => File('${root.path}/q.json'),
      tasks: () => TranslationTasks(),
      service: () => PageTranslationService.instance,
      openSource: (_) async => throw Exception('not expected to run'),
    );
    queue.pauseAll();
    ComicTranslationQueue.instance = queue;
  });

  tearDown(() {
    ComicTranslationQueue.instance = savedQueue;
    queue.dispose();
    store.close();
    db.dispose();
    DownloadManager().dispose();
    DownloadManager.defaultPathOverride = null;
  });

  testWidgets('download page multi-select and detail sheet expose background translate and confirm dialog',
      (tester) async {
    tester.view.physicalSize = const Size(420, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(MaterialApp(
      navigatorKey: App.navigatorKey,
      home: const DownloadPage(),
    ));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    // Detail sheet shows "后台翻译" button when supported.
    await tester.tap(find.byKey(const ValueKey('nhentai1')));
    await tester.pumpAndSettle();
    expect(find.text('后台翻译'), findsOneWidget);
    await tester.tap(find.text('后台翻译'));
    await tester.pumpAndSettle();
    expect(
      find.text('把选中的 1 本加入后台翻译。会请求翻译服务, 可能产生费用。'),
      findsOneWidget,
    );
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(queue.jobs.map((j) => j.comicKey), ['nhentai@nhentai1']);

    // Multi-select "更多" menu also shows "后台翻译".
    await tester.longPress(find.byKey(const ValueKey('nhentai2')));
    await tester.pump();
    await tester.tap(find.byTooltip('更多'));
    await tester.pumpAndSettle();
    expect(find.text('后台翻译'), findsOneWidget);
    await tester.tap(find.text('后台翻译'));
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(queue.jobs.map((j) => j.comicKey),
        ['nhentai@nhentai1', 'nhentai@nhentai2']);
    // Advance fake clock so showToast's auto-dismiss timer finishes.
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });

  testWidgets('download page hides background translate when platform is unsupported',
      (tester) async {
    PageTranslationService.isSupported = false;
    tester.view.physicalSize = const Size(420, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(MaterialApp(
      navigatorKey: App.navigatorKey,
      home: const DownloadPage(),
    ));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('nhentai1')));
    await tester.pumpAndSettle();
    expect(find.text('后台翻译'), findsNothing);
  });

  testWidgets('local favorites single menu and multi-select warn about non-downloaded comics',
      (tester) async {
    final downloadedFav = FavoriteItem(
      target: '1',
      name: 'Fav Downloaded',
      coverPath: '',
      author: 'A',
      type: FavoriteType.nhentai,
      tags: const [],
    );
    final onlineFav = FavoriteItem(
      target: '999',
      name: 'Fav Online',
      coverPath: '',
      author: 'B',
      type: FavoriteType.nhentai,
      tags: const [],
    );
    LocalFavoritesManager().addComic('Default', downloadedFav);
    LocalFavoritesManager().addComic('Default', onlineFav);

    StateController.remove<FavoritesPageController>();
    final page = FavoritesPage();
    await tester.pumpWidget(MaterialApp(
      navigatorKey: App.navigatorKey,
      home: Scaffold(body: page),
    ));
    await tester.pumpAndSettle();

    // Multi-select both items (1 downloaded, 1 online) and open menu.
    page.controller.selectedComics = [downloadedFav, onlineFav];
    page.controller.update();
    await tester.pump();
    await tester.tap(find.byTooltip('菜单'));
    await tester.pumpAndSettle();
    expect(find.text('后台翻译'), findsOneWidget);
    await tester.tap(find.text('后台翻译'));
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pumpAndSettle();

    expect(
      find.text(
        '把选中的 2 本加入后台翻译。会请求翻译服务, 可能产生费用。\n其中 1 本没有下载, 会联网加载图片。',
      ),
      findsOneWidget,
    );
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(queue.jobs.map((j) => j.comicKey),
        ['nhentai@nhentai1', 'nhentai@nhentai999']);

    // Single tile menu shows "后台翻译" when supported and hides when unsupported.
    final tile = LocalFavoriteTile(onlineFav, 'Default', () {}, true);
    tile.showMenu();
    await tester.pumpAndSettle();
    expect(find.text('后台翻译'), findsOneWidget);
    Navigator.of(App.globalContext!).pop();
    await tester.pumpAndSettle();

    PageTranslationService.isSupported = false;
    tile.showMenu();
    await tester.pumpAndSettle();
    expect(find.text('后台翻译'), findsNothing);
    Navigator.of(App.globalContext!).pop();
    await tester.pumpAndSettle();
    // Advance fake clock so showToast's auto-dismiss timer finishes.
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });
}
