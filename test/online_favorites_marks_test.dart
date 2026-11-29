import 'dart:convert';
import 'dart:io';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/built_in/ehentai.dart';
import 'package:pica_comic/comic_source/built_in/nhentai.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/cache_manager.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/eh_network/eh_main_network.dart';
import 'package:pica_comic/network/eh_network/eh_models.dart';
import 'package:pica_comic/network/nhentai_network/models.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/favorites/local_favorites.dart';
import 'package:pica_comic/pages/favorites/local_favorites_marks.dart';
import 'package:pica_comic/pages/favorites/network_favorite_page.dart';
import 'package:pica_comic/pages/favorites/network_search_page.dart';
import 'package:pica_comic/tools/translations.dart';

import 'support/fake_http.dart';

final _dummyPngBytes = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
);

const _testCoverUrl = 'https://img.example/cover.png';

NhentaiComicBrief _nhentaiComic({
  String id = '123456',
  String title = 'Test Nhentai Comic',
  String lang = '中文',
  List<String> tags = const ['full color', 'glasses'],
}) =>
    NhentaiComicBrief(
      title,
      _testCoverUrl,
      id,
      lang,
      tags,
    );

EhGalleryBrief _ehGallery({
  String link = 'https://e-hentai.org/g/12345/abcdef1234/',
  String title = 'A Fairly Long E-Hentai Gallery Title That Wraps Two Lines',
  double stars = 4.5,
  List<String> tags = const ['language:chinese', 'female:glasses', 'parody:test'],
}) =>
    EhGalleryBrief(
      title,
      'Doujinshi',
      '2026-01-01 12:34',
      'UploaderName',
      _testCoverUrl,
      stars,
      link,
      tags,
      pages: 42,
    );

void main() {
  final http = useFakeHttp();

  late Directory tempDir;
  late File dummyCover;
  late List<String> savedSettings;
  late List<String> savedImplicitData;
  late List<ComicSource> savedSources;

  setUpAll(() async {
    AppTranslation.translations = {};
    savedSettings = List.of(appdata.settings);
    savedImplicitData = List.of(appdata.implicitData);
    savedSources = List.of(ComicSource.sources);

    tempDir = Directory.systemTemp.createTempSync('pica_online_fav_marks_');
    App.dataPath = tempDir.path;
    appdata.settings[22] = '${tempDir.path}/download';
    appdata.settings[25] = '0';
    appdata.settings[44] = '0,1.0';
    appdata.settings[45] = '';
    appdata.settings[50] = 'cn';
    appdata.settings[72] = '0';
    appdata.settings[73] = '0';
    appdata.implicitData[0] = '1;;';

    dummyCover = File('${tempDir.path}/cover.png')
      ..writeAsBytesSync(_dummyPngBytes);

    http.on(
      'https://img.example/',
      (_) => FakeResponse(
        _dummyPngBytes,
        headers: const {'content-type': 'image/png'},
      ),
    );

    await CacheManager().writeCache(_testCoverUrl, _dummyPngBytes);
    await LocalFavoritesManager().init();
    await DownloadManager().init();
  });

  setUp(() async {
    appdata.settings[25] = '0';
    appdata.settings[44] = '0,1.0';
    appdata.settings[50] = 'cn';
    appdata.settings[72] = '0';
    appdata.settings[73] = '0';
    await LocalFavoritesManager().clearAll();
  });

  tearDown(() {
    LocalFavoriteTile.cache.clear();
    ImageManager.loadingItems.clear();
    ComicSource.sources
      ..clear()
      ..addAll(savedSources);
  });

  tearDownAll(() {
    EhNetwork.cache = null;
    LocalFavoritesManager().close();
    appdata.settings = savedSettings;
    appdata.implicitData = savedImplicitData;
    ComicSource.sources
      ..clear()
      ..addAll(savedSources);
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  group('ComicMarksScope on source tiles', () {
    testWidgets(
      'source tile shows reading state and label chips under ComicMarksScope and not without it',
      (tester) async {
        final manager = LocalFavoritesManager();
        final comic = _nhentaiComic(id: '42001', title: 'Scoped Comic');
        final favItem = FavoriteItem.fromNhentai(comic);
        final label = manager.createMarkLabel('精品');
        manager.setReadingState(
          favItem.target,
          favItem.type,
          ReadingState.reading,
        );
        manager.addLabelToComic(favItem.target, favItem.type, label.id);

        Widget buildTile(BuildContext context) =>
            nhentai.comicTileBuilderOverride!(context, comic, null);

        // Under ComicMarksScope: shows both state and label chips.
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: App.navigatorKey,
            home: Scaffold(
              body: ComicMarksScope(
                child: SizedBox(
                  width: 360,
                  height: 164,
                  child: Builder(builder: buildTile),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('在看'), findsOneWidget);
        expect(find.text('精品'), findsOneWidget);
        expect(tester.takeException(), isNull);

        // Without ComicMarksScope: no mark chips shown.
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: App.navigatorKey,
            home: Scaffold(
              body: SizedBox(
                width: 360,
                height: 164,
                child: Builder(builder: buildTile),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('在看'), findsNothing);
        expect(find.text('精品'), findsNothing);
        expect(tester.takeException(), isNull);
        await tester.pump(const Duration(milliseconds: 350));
      },
    );

    testWidgets(
      'e-hentai tile under ComicMarksScope renders stars and marks without overflow in detailed and brief layouts at 360 px',
      (tester) async {
        final manager = LocalFavoritesManager();
        final gallery = _ehGallery();
        final favItem = FavoriteItem.fromEhentai(gallery);
        manager.setReadingState(
          favItem.target,
          favItem.type,
          ReadingState.reading,
        );
        final firstLabel = manager.createMarkLabel('精品');
        manager.addLabelToComic(favItem.target, favItem.type, firstLabel.id);

        Widget buildEhTile(BuildContext context) =>
            ehentai.comicTileBuilderOverride!(context, gallery, null);

        // Detailed layout at narrow 360 px width (fixed 164 px height) with
        // stars + state + one label fits both chips next to stars.
        appdata.settings[44] = '0,1.0';
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: App.navigatorKey,
            home: Scaffold(
              body: ComicMarksScope(
                child: SizedBox(
                  width: 360,
                  height: 164,
                  child: Builder(builder: buildEhTile),
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 350));

        expect(tester.takeException(), isNull);
        expect(find.byIcon(Icons.star), findsNWidgets(4));
        expect(find.byIcon(Icons.star_half), findsOneWidget);
        expect(find.text('在看'), findsOneWidget);
        expect(find.text('精品'), findsOneWidget);

        // Adding several more labels still renders without overflow.
        for (final name in ['待看', '长篇', '非常长的自定义标签名称']) {
          final l = manager.createMarkLabel(name);
          manager.addLabelToComic(favItem.target, favItem.type, l.id);
        }
        await tester.pump();
        expect(tester.takeException(), isNull);
        expect(find.text('在看'), findsOneWidget);
        expect(find.text('+4'), findsOneWidget);

        // Brief layout inside a 360 px grid (2 columns -> 180x250 per tile).
        appdata.settings[44] = '1,1.0';
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: App.navigatorKey,
            home: Scaffold(
              body: ComicMarksScope(
                child: SizedBox(
                  width: 360,
                  height: 400,
                  child: GridView.builder(
                    gridDelegate: SliverGridDelegateWithComics(),
                    itemCount: 2,
                    itemBuilder: (context, index) => buildEhTile(context),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump(const Duration(milliseconds: 350));

        expect(tester.takeException(), isNull);
        expect(find.text('在看'), findsNWidgets(2));
        expect(find.text('精品'), findsNWidgets(2));
      },
    );

    testWidgets(
      'long-press and desktop menus include 标记 entry under ComicMarksScope and omit it outside',
      (tester) async {
        final comic = _nhentaiComic(id: '55001', title: 'Menu Comic');
        Widget buildTile(BuildContext context) =>
            nhentai.comicTileBuilderOverride!(context, comic, null);

        // Under scope: long-press menu has 标记 and opens ComicMarksDialog.
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: App.navigatorKey,
            home: Scaffold(
              body: ComicMarksScope(
                child: SizedBox(
                  width: 360,
                  height: 164,
                  child: Builder(builder: buildTile),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.longPress(find.text('Menu Comic'));
        await tester.pumpAndSettle();
        expect(find.text('标记'), findsOneWidget);

        await tester.tap(find.text('标记'));
        await tester.pumpAndSettle();
        expect(find.byType(ComicMarksDialog), findsOneWidget);

        await tester.tap(find.widgetWithText(ChoiceChip, '看完'));
        await tester.pump();
        await tester.tap(find.text('关闭'));
        await tester.pumpAndSettle();
        expect(find.text('看完'), findsOneWidget);

        // Desktop right-click menu under scope also has 标记.
        final center = tester.getCenter(find.text('Menu Comic'));
        final gesture = await tester.startGesture(
          center,
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await gesture.up();
        await tester.pumpAndSettle();
        expect(find.text('标记'), findsOneWidget);

        // Dismiss desktop menu by tapping 标记 and closing dialog.
        await tester.tap(find.text('标记'));
        await tester.pumpAndSettle();
        expect(find.byType(ComicMarksDialog), findsOneWidget);
        await tester.tap(find.text('关闭'));
        await tester.pumpAndSettle();

        // Without scope: neither long-press menu nor desktop menu has 标记.
        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: App.navigatorKey,
            home: Scaffold(
              body: SizedBox(
                width: 360,
                height: 164,
                child: Builder(builder: buildTile),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.longPress(find.text('Menu Comic'));
        await tester.pumpAndSettle();
        expect(find.text('查看详情'), findsOneWidget);
        expect(find.text('标记'), findsNothing);
        Navigator.of(App.globalContext!).pop();
        await tester.pumpAndSettle();

        final centerOutside = tester.getCenter(find.text('Menu Comic'));
        final gestureOutside = await tester.startGesture(
          centerOutside,
          kind: PointerDeviceKind.mouse,
          buttons: kSecondaryMouseButton,
        );
        await gestureOutside.up();
        await tester.pumpAndSettle();
        expect(find.text('查看'), findsOneWidget);
        expect(find.text('标记'), findsNothing);
      },
    );

    testWidgets(
      'changing a mark updates the strip on already built normal and e-hentai tiles',
      (tester) async {
        final manager = LocalFavoritesManager();
        final nhComic = _nhentaiComic(id: '77001', title: 'Live Update NH');
        final nhFav = FavoriteItem.fromNhentai(nhComic);
        final ehGallery = _ehGallery(
          link: 'https://e-hentai.org/g/77002/feedbeef00/',
          title: 'Live Update EH',
        );
        final ehFav = FavoriteItem.fromEhentai(ehGallery);

        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: App.navigatorKey,
            home: Scaffold(
              body: ComicMarksScope(
                child: Column(
                  children: [
                    SizedBox(
                      width: 360,
                      height: 164,
                      child: Builder(
                        builder: (c) => nhentai.comicTileBuilderOverride!(
                          c,
                          nhComic,
                          null,
                        ),
                      ),
                    ),
                    SizedBox(
                      width: 360,
                      height: 164,
                      child: Builder(
                        builder: (c) => ehentai.comicTileBuilderOverride!(
                          c,
                          ehGallery,
                          null,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('在看'), findsNothing);
        expect(find.text('看完'), findsNothing);

        // Update both comics without rebuilding the parent widget tree.
        manager.setReadingState(
          nhFav.target,
          nhFav.type,
          ReadingState.reading,
        );
        manager.setReadingState(
          ehFav.target,
          ehFav.type,
          ReadingState.finished,
        );
        await tester.pump();

        expect(find.text('在看'), findsOneWidget);
        expect(find.text('看完'), findsOneWidget);
        expect(tester.takeException(), isNull);

        // Change state again and verify update.
        manager.setReadingState(
          nhFav.target,
          nhFav.type,
          ReadingState.finished,
        );
        await tester.pump();

        expect(find.text('在看'), findsNothing);
        expect(find.text('看完'), findsNWidgets(2));
        expect(tester.takeException(), isNull);
        await tester.pump(const Duration(milliseconds: 350));
      },
    );

    testWidgets(
      'LocalFavoriteTile does not duplicate ComicMarksStrip even inside ComicMarksScope',
      (tester) async {
        final manager = LocalFavoritesManager();
        manager.createFolder('LocalFav');
        final item = FavoriteItem(
          target: 'loc_1',
          name: 'Local Comic',
          coverPath: 'https://img.example/loc_1.png',
          author: 'Author',
          type: FavoriteType.nhentai,
          tags: const [],
        );
        manager.addComic('LocalFav', item, 0);
        manager.setReadingState(item.target, item.type, ReadingState.reading);
        LocalFavoriteTile.cache['loc_1'] = dummyCover;

        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: App.navigatorKey,
            home: Scaffold(
              body: ComicMarksScope(
                child: SizedBox(
                  width: 360,
                  height: 164,
                  child: LocalFavoriteTile(item, 'LocalFav', () {}, true),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(ComicMarksStrip), findsOneWidget);
        expect(find.text('在看'), findsOneWidget);
        await tester.pump(const Duration(milliseconds: 350));
      },
    );
  });

  group('Online favorites pages wire ComicMarksScope', () {
    testWidgets(
      'NetworkFavoritePage single-list and multi-folder folder view show marks',
      (tester) async {
        final manager = LocalFavoritesManager();
        final comic1 = _nhentaiComic(id: '90001', title: 'Single Fav Comic');
        final fav1 = FavoriteItem.fromNhentai(comic1);
        manager.setReadingState(fav1.target, fav1.type, ReadingState.reading);

        final singleFavData = FavoriteData(
          key: 'test_single_nh',
          title: 'TestSingleNH',
          multiFolder: false,
          loadComic: (page, [folder]) async => Res([comic1], subData: 1),
        );
        ComicSource.sources.add(
          ComicSource.named(
            name: 'TestSingleNH',
            key: 'test_single_nh',
            filePath: 'test',
            favoriteData: singleFavData,
            comicTileBuilderOverride: nhentai.comicTileBuilderOverride,
          ),
        );

        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: App.navigatorKey,
            home: NetworkFavoritePage(singleFavData),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Single Fav Comic'), findsOneWidget);
        expect(find.text('在看'), findsOneWidget);

        // Multi-folder source: folder list -> open folder -> shows marks on comics.
        final ehComic = _ehGallery(
          link: 'https://e-hentai.org/g/90002/0123456789/',
          title: 'Folder EH Comic',
        );
        final ehFav = FavoriteItem.fromEhentai(ehComic);
        manager.setReadingState(
          ehFav.target,
          ehFav.type,
          ReadingState.finished,
        );

        final multiFavData = FavoriteData(
          key: 'test_multi_eh',
          title: 'TestMultiEH',
          multiFolder: true,
          loadFolders: ([cid]) async => const Res({'0': 'Favorites 0'}),
          loadComic: (page, [folder]) async => Res([ehComic], subData: 1),
        );
        ComicSource.sources.add(
          ComicSource.named(
            name: 'TestMultiEH',
            key: 'test_multi_eh',
            filePath: 'test',
            favoriteData: multiFavData,
            comicTileBuilderOverride: ehentai.comicTileBuilderOverride,
          ),
        );

        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: App.navigatorKey,
            home: NetworkFavoritePage(multiFavData),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Favorites 0'), findsOneWidget);
        await tester.tap(find.text('Favorites 0'));
        await tester.pumpAndSettle();

        expect(find.text('[42P]Folder EH Comic'), findsOneWidget);
        expect(find.text('看完'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'NetworkFavoriteSearchPage shows marks in both local-match and site-search modes',
      (tester) async {
        final manager = LocalFavoritesManager();
        final comicLocal = _nhentaiComic(id: '91001', title: 'Alpha Local');
        final favLocal = FavoriteItem.fromNhentai(comicLocal);
        manager.setReadingState(
          favLocal.target,
          favLocal.type,
          ReadingState.reading,
        );

        final localSearchData = FavoriteData(
          key: 'test_local_search_nh',
          title: 'LocalSearchNH',
          multiFolder: false,
          loadComic: (page, [folder]) async => Res([comicLocal], subData: 1),
        );
        ComicSource.sources.add(
          ComicSource.named(
            name: 'LocalSearchNH',
            key: 'test_local_search_nh',
            filePath: 'test',
            favoriteData: localSearchData,
            comicTileBuilderOverride: nhentai.comicTileBuilderOverride,
          ),
        );

        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: App.navigatorKey,
            home: NetworkFavoriteSearchPage(
              data: localSearchData,
              folderName: 'LocalSearchNH',
              pageDelay: Duration.zero,
            ),
          ),
        );
        await tester.enterText(find.byType(TextField), 'Alpha');
        await tester.pumpAndSettle();

        expect(find.text('Alpha Local'), findsOneWidget);
        expect(find.text('在看'), findsOneWidget);

        // Site-search mode (searchFavorites != null).
        final comicSite = _nhentaiComic(id: '91002', title: 'Beta Site');
        final favSite = FavoriteItem.fromNhentai(comicSite);
        manager.setReadingState(
          favSite.target,
          favSite.type,
          ReadingState.finished,
        );

        final siteSearchData = FavoriteData(
          key: 'test_site_search_nh',
          title: 'SiteSearchNH',
          multiFolder: false,
          loadComic: (page, [folder]) async => const Res([], subData: 1),
          searchFavorites: (keyword, page, [folder]) async =>
              Res([comicSite], subData: 1),
        );
        ComicSource.sources.add(
          ComicSource.named(
            name: 'SiteSearchNH',
            key: 'test_site_search_nh',
            filePath: 'test',
            favoriteData: siteSearchData,
            comicTileBuilderOverride: nhentai.comicTileBuilderOverride,
          ),
        );

        await tester.pumpWidget(
          MaterialApp(
            navigatorKey: App.navigatorKey,
            home: NetworkFavoriteSearchPage(
              data: siteSearchData,
              folderName: 'SiteSearchNH',
              pageDelay: Duration.zero,
            ),
          ),
        );
        await tester.enterText(find.byType(TextField), 'Beta');
        await tester.testTextInput.receiveAction(TextInputAction.search);
        await tester.pumpAndSettle();

        expect(find.text('Beta Site'), findsOneWidget);
        expect(find.text('看完'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pump(const Duration(milliseconds: 350));
      },
    );
  });
}
