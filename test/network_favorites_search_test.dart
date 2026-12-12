import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/built_in/nhentai.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/base_comic.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/nhentai_network/nhentai_main_network.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/favorites/main_favorites_page.dart';
import 'package:pica_comic/pages/favorites/network_favorite_page.dart';
import 'package:pica_comic/pages/favorites/network_favorites_searcher.dart';
import 'package:pica_comic/pages/favorites/network_search_page.dart';
import 'package:pica_comic/pages/favorites/random_favorite.dart';
import 'package:pica_comic/tools/translations.dart';
import 'package:shared_preferences/shared_preferences.dart';

CustomComic _comic(
  String id,
  String title, {
  String subTitle = '',
  List<String> tags = const [],
  String description = '',
  String sourceKey = 'fake_source',
}) =>
    CustomComic(
      title,
      subTitle,
      'https://example.com/$id.png',
      id,
      tags,
      description,
      sourceKey,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late List<String> savedSettings;
  late List<String> savedImplicitData;
  late List<String> savedBlockingKeyword;
  late List<ComicSource> savedSources;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    AppTranslation.translations = {};
    savedSettings = List.of(appdata.settings);
    savedImplicitData = List.of(appdata.implicitData);
    savedBlockingKeyword = List.of(appdata.blockingKeyword);
    savedSources = List.of(ComicSource.sources);

    tempDir = Directory.systemTemp.createTempSync('pica_net_fav_search_');
    App.dataPath = tempDir.path;
    appdata.settings[22] = '${tempDir.path}/download';
    Directory('${tempDir.path}/download').createSync();
    appdata.settings[25] = '0';
    appdata.settings[44] = '0,1.0';
    appdata.settings[50] = 'cn';
    appdata.settings[72] = '0';
    appdata.settings[73] = '0';
    appdata.implicitData[0] = '1;;';

    await LocalFavoritesManager().init();
    await DownloadManager().init();
  });

  tearDown(() {
    appdata.blockingKeyword
      ..clear()
      ..addAll(savedBlockingKeyword);
    appdata.settings[25] = '0';
    appdata.appSettings.fullyHideBlockedWorks = false;
    ComicSource.sources
      ..clear()
      ..addAll(savedSources);
    StateController.remove<FavoritesPageController>();
  });

  tearDownAll(() {
    appdata.settings = savedSettings;
    appdata.implicitData = savedImplicitData;
    appdata.blockingKeyword = savedBlockingKeyword;
    ComicSource.sources
      ..clear()
      ..addAll(savedSources);
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  group('NetworkFavoritesSearcher matching', () {
    test('matches across title, subTitle, tags, and description', () {
      final comic = _comic(
        '1',
        'Starlight Odyssey',
        subTitle: 'Author Alice',
        tags: const ['Fantasy', 'Adventure'],
        description: 'A journey through ancient ruins',
      );

      expect(NetworkFavoritesSearcher.matches(comic, 'starlight'), isTrue);
      expect(NetworkFavoritesSearcher.matches(comic, 'alice'), isTrue);
      expect(NetworkFavoritesSearcher.matches(comic, 'fantasy'), isTrue);
      expect(NetworkFavoritesSearcher.matches(comic, 'ancient'), isTrue);

      // Multiple words spanning different fields must all match.
      expect(
        NetworkFavoritesSearcher.matches(
            comic, '  odyssey   ALICE  adventure  ruins '),
        isTrue,
      );
      expect(
        NetworkFavoritesSearcher.matches(comic, 'odyssey missing'),
        isFalse,
      );

      // A single word must match inside one tag, not across separate tags.
      expect(
        NetworkFavoritesSearcher.matches(comic, 'fantasy,adventure'),
        isFalse,
      );
    });

    test('is case-insensitive including non-ASCII characters', () {
      final comic = _comic(
        '2',
        'ÉCOLE de Magie',
        subTitle: 'Ωmega Studio',
        tags: const ['Über'],
        description: 'Café stories',
      );

      expect(NetworkFavoritesSearcher.matches(comic, 'école'), isTrue);
      expect(NetworkFavoritesSearcher.matches(comic, 'ωMEGA'), isTrue);
      expect(NetworkFavoritesSearcher.matches(comic, 'über'), isTrue);
      expect(NetworkFavoritesSearcher.matches(comic, 'CAFÉ'), isTrue);
    });

    test('empty or whitespace-only keyword matches nothing', () async {
      final searcher = NetworkFavoritesSearcher(
        loadPage: (_) async => Res([_comic('1', 'Anything')], subData: 1),
        pageDelay: Duration.zero,
      );
      searcher.start();
      await searcher.waitForIdle();

      expect(NetworkFavoritesSearcher.matches(_comic('1', 'Anything'), ''),
          isFalse);
      expect(NetworkFavoritesSearcher.matches(_comic('1', 'Anything'), ' \t\n '),
          isFalse);
      expect(searcher.filter(''), isEmpty);
      expect(searcher.filter('   \t\n '), isEmpty);
    });
  });

  group('NetworkFavoritesSearcher loading', () {
    test('stops at subData total page count', () async {
      final requested = <int>[];
      final searcher = NetworkFavoritesSearcher(
        pageDelay: Duration.zero,
        loadPage: (page) async {
          requested.add(page);
          return Res([_comic('p$page', 'Comic $page')], subData: 3);
        },
      );

      searcher.start();
      await searcher.waitForIdle();

      expect(requested, [1, 2, 3]);
      expect(searcher.isDone, isTrue);
      expect(searcher.reachedPageLimit, isFalse);
      expect(searcher.loadedPages, 3);
      expect(searcher.totalPages, 3);
      expect(searcher.comics.map((c) => c.id), ['p1', 'p2', 'p3']);
    });

    test('stops on an empty page', () async {
      final requested = <int>[];
      final searcher = NetworkFavoritesSearcher(
        pageDelay: Duration.zero,
        loadPage: (page) async {
          requested.add(page);
          if (page == 1) return Res([_comic('a', 'A')]);
          if (page == 2) return Res([_comic('b', 'B')]);
          return const Res([]);
        },
      );

      searcher.start();
      await searcher.waitForIdle();

      expect(requested, [1, 2, 3]);
      expect(searcher.isDone, isTrue);
      expect(searcher.reachedPageLimit, isFalse);
      expect(searcher.comics.map((c) => c.id), ['a', 'b']);
    });

    test('stops when a page repeats previous ids and drops duplicates',
        () async {
      final requested = <int>[];
      final searcher = NetworkFavoritesSearcher(
        pageDelay: Duration.zero,
        loadPage: (page) async {
          requested.add(page);
          if (page == 1) {
            return Res([
              _comic('1', 'One'),
              _comic('1', 'One dup'),
              _comic('2', 'Two'),
            ]);
          }
          if (page == 2) {
            // Overlap with page 1 plus one new comic.
            return Res([_comic('2', 'Two'), _comic('3', 'Three')]);
          }
          // Repeats only existing ids: should stop here.
          return Res([_comic('2', 'Two'), _comic('3', 'Three')]);
        },
      );

      searcher.start();
      await searcher.waitForIdle();

      expect(requested, [1, 2, 3]);
      expect(searcher.isDone, isTrue);
      expect(searcher.comics.map((c) => c.id), ['1', '2', '3']);
      expect(searcher.comics.first.title, 'One');
    });

    test('requests pages strictly one at a time in order with no overlap',
        () async {
      var inFlight = 0;
      var maxInFlight = 0;
      final requested = <int>[];
      final completers = <int, Completer<Res<List<BaseComic>>>>{
        1: Completer(),
        2: Completer(),
        3: Completer(),
      };

      final searcher = NetworkFavoritesSearcher(
        pageDelay: Duration.zero,
        loadPage: (page) async {
          inFlight++;
          if (inFlight > maxInFlight) maxInFlight = inFlight;
          requested.add(page);
          final res = await completers[page]!.future;
          inFlight--;
          return res;
        },
      );

      searcher.start();
      // Calling start/resume again while page 1 is in-flight must not overlap.
      searcher.start();
      searcher.resume();
      expect(requested, [1]);
      expect(inFlight, 1);

      completers[1]!.complete(Res([_comic('1', 'One')], subData: 3));
      await Future<void>.delayed(Duration.zero);
      expect(requested, [1, 2]);
      expect(inFlight, 1);

      completers[2]!.complete(Res([_comic('2', 'Two')], subData: 3));
      await Future<void>.delayed(Duration.zero);
      expect(requested, [1, 2, 3]);
      expect(inFlight, 1);

      completers[3]!.complete(Res([_comic('3', 'Three')], subData: 3));
      await searcher.waitForIdle();

      expect(maxInFlight, 1);
      expect(requested, [1, 2, 3]);
      expect(searcher.isDone, isTrue);
    });

    test('stops at the 300-page safety cap', () async {
      final requested = <int>[];
      final searcher = NetworkFavoritesSearcher(
        pageDelay: Duration.zero,
        loadPage: (page) async {
          requested.add(page);
          return Res([_comic('c$page', 'Comic $page')]);
        },
      );

      searcher.start();
      await searcher.waitForIdle();

      expect(requested.length, 300);
      expect(requested.first, 1);
      expect(requested.last, 300);
      expect(searcher.loadedPages, 300);
      expect(searcher.isDone, isTrue);
      expect(searcher.reachedPageLimit, isTrue);
      expect(searcher.comics.length, 300);
    });

    test('error stops without auto-retry, and retry resumes from failed page',
        () async {
      final requested = <int>[];
      var failPage2Once = true;

      final searcher = NetworkFavoritesSearcher(
        pageDelay: Duration.zero,
        loadPage: (page) async {
          requested.add(page);
          if (page == 2 && failPage2Once) {
            failPage2Once = false;
            return const Res.error('Network timeout');
          }
          return Res([_comic('c$page', 'Comic $page')], subData: 3);
        },
      );

      searcher.start();
      await searcher.waitForIdle();

      expect(requested, [1, 2]);
      expect(searcher.hasError, isTrue);
      expect(searcher.errorMessage, 'Network timeout');
      expect(searcher.isLoading, isFalse);
      expect(searcher.isDone, isFalse);
      expect(searcher.loadedPages, 1);
      expect(searcher.comics.map((c) => c.id), ['c1']);

      // Retry continues from page 2 and keeps page 1 comics.
      searcher.retry();
      await searcher.waitForIdle();

      expect(requested, [1, 2, 2, 3]);
      expect(searcher.hasError, isFalse);
      expect(searcher.isDone, isTrue);
      expect(searcher.loadedPages, 3);
      expect(searcher.comics.map((c) => c.id), ['c1', 'c2', 'c3']);
    });

    test('stop pauses after current page and resume continues from next page',
        () async {
      final requested = <int>[];
      final page1Completer = Completer<Res<List<BaseComic>>>();

      final searcher = NetworkFavoritesSearcher(
        pageDelay: Duration.zero,
        loadPage: (page) async {
          requested.add(page);
          if (page == 1) return page1Completer.future;
          return Res([_comic('c$page', 'Comic $page')], subData: 3);
        },
      );

      searcher.start();
      expect(requested, [1]);
      expect(searcher.isLoading, isTrue);

      searcher.stop();
      expect(searcher.isStopped, isTrue);
      expect(searcher.isLoading, isFalse);

      page1Completer.complete(Res([_comic('c1', 'Comic 1')], subData: 3));
      await searcher.waitForIdle();

      // Page 2 must not be requested while stopped.
      expect(requested, [1]);
      expect(searcher.loadedPages, 1);
      expect(searcher.isStopped, isTrue);
      expect(searcher.comics.map((c) => c.id), ['c1']);

      searcher.resume();
      await searcher.waitForIdle();

      expect(requested, [1, 2, 3]);
      expect(searcher.isDone, isTrue);
      expect(searcher.comics.map((c) => c.id), ['c1', 'c2', 'c3']);
    });

    test('dispose stops further requests and callbacks', () async {
      final requested = <int>[];
      final page1Completer = Completer<Res<List<BaseComic>>>();
      var notifications = 0;

      final searcher = NetworkFavoritesSearcher(
        pageDelay: const Duration(milliseconds: 50),
        onChange: () => notifications++,
        loadPage: (page) async {
          requested.add(page);
          if (page == 1) return page1Completer.future;
          return Res([_comic('c$page', 'Comic $page')], subData: 3);
        },
      );

      searcher.start();
      final countBeforeDispose = notifications;

      searcher.dispose();
      page1Completer.complete(Res([_comic('c1', 'Comic 1')], subData: 3));
      await searcher.waitForIdle();

      expect(requested, [1]);
      expect(notifications, countBeforeDispose);
      expect(searcher.isDisposed, isTrue);

      // Calling resume/retry after dispose does nothing.
      searcher.resume();
      searcher.retry();
      await searcher.waitForIdle();
      expect(requested, [1]);
    });
  });

  group('NetworkFavoriteSearchPage widget', () {
    ComicSource registerFakeSource(FavoriteData favData, {String key = 'fake'}) {
      final source = ComicSource.named(
        name: 'FakeSource',
        key: key,
        filePath: 'test',
        favoriteData: favData,
        comicTileBuilderOverride: (context, comic, menuOptions) => Card(
          key: ValueKey('tile_${comic.id}'),
          child: Center(child: Text(comic.title)),
        ),
      );
      ComicSource.sources.add(source);
      return source;
    }

    testWidgets('searches across pages, reuses loaded pages, handles empty',
        (tester) async {
      final requested = <(int, String?)>[];
      final favData = FavoriteData(
        key: 'fake_data_key',
        title: 'FakeFav',
        multiFolder: false,
        loadComic: (page, [folder]) async {
          requested.add((page, folder));
          if (page == 1) {
            return Res([
              _comic('1', 'Alpha Hero', subTitle: 'Kim', tags: const ['Action']),
              _comic('2', 'Beta Story', subTitle: 'Lee'),
            ], subData: 2);
          }
          return Res([
            _comic('3', 'Alpha Villain', description: 'Dark mage'),
          ], subData: 2);
        },
      );
      registerFakeSource(favData, key: 'resolved_source_key');

      await tester.pumpWidget(
        MaterialApp(
          home: NetworkFavoriteSearchPage(
            data: favData,
            folderId: null,
            folderName: 'FakeFav',
            pageDelay: Duration.zero,
          ),
        ),
      );
      await tester.pump();

      // Before typing: hint shown, no requests made yet.
      final field = tester.widget<TextField>(find.byType(TextField));
      expect(field.decoration?.hintText, '在 FakeFav 中搜索');
      expect(find.text('输入关键词开始搜索'), findsOneWidget);
      expect(requested, isEmpty);

      // Type a keyword: loads pages 1 and 2, shows matching tiles and count.
      await tester.enterText(find.byType(TextField), 'alpha');
      await tester.pumpAndSettle();

      expect(requested, [(1, null), (2, null)]);
      expect(find.text('2 个结果'), findsOneWidget);
      expect(find.text('已加载全部 3 本'), findsOneWidget);
      expect(find.text('Alpha Hero'), findsOneWidget);
      expect(find.text('Alpha Villain'), findsOneWidget);
      expect(find.text('Beta Story'), findsNothing);

      // Searching another word reuses loaded comics without reloading.
      await tester.enterText(find.byType(TextField), 'beta');
      await tester.pump();
      expect(requested, [(1, null), (2, null)]);
      expect(find.text('1 个结果'), findsOneWidget);
      expect(find.text('Beta Story'), findsOneWidget);
      expect(find.text('Alpha Hero'), findsNothing);

      // No matching results shows '没有找到'.
      await tester.enterText(find.byType(TextField), 'nonexistent');
      await tester.pump();
      expect(find.text('0 个结果'), findsOneWidget);
      expect(find.text('没有找到'), findsOneWidget);
    });

    testWidgets('shows progress, stop/continue, and error/retry controls',
        (tester) async {
      final page1 = Completer<Res<List<BaseComic>>>();
      var failPage2Once = true;

      final favData = FavoriteData(
        key: 'fake_ctrl',
        title: 'CtrlFav',
        multiFolder: true,
        loadComic: (page, [folder]) async {
          if (page == 1) return page1.future;
          if (page == 2 && failPage2Once) {
            failPage2Once = false;
            return const Res.error('Server busy');
          }
          return Res([_comic('c$page', 'Hero $page')], subData: 2);
        },
      );
      registerFakeSource(favData, key: 'fake_ctrl');

      await tester.pumpWidget(
        MaterialApp(
          home: NetworkFavoriteSearchPage(
            data: favData,
            folderId: 'folder_7',
            folderName: 'Folder 7',
            pageDelay: Duration.zero,
          ),
        ),
      );

      await tester.enterText(find.byType(TextField), 'Hero');
      await tester.pump();

      // Loading state shows progress and Stop button.
      expect(find.text('停止'), findsOneWidget);
      expect(find.text('已加载 0 页'), findsOneWidget);

      // Tap Stop while page 1 is still loading.
      await tester.tap(find.text('停止'));
      await tester.pump();
      expect(find.text('继续'), findsOneWidget);

      // Complete page 1: result updates, stays paused.
      page1.complete(Res([_comic('c1', 'Hero 1')], subData: 2));
      await tester.pumpAndSettle();
      expect(find.text('已加载 1 页，共 2 页'), findsOneWidget);
      expect(find.text('继续'), findsOneWidget);
      expect(find.text('Hero 1'), findsOneWidget);
      expect(find.text('1 个结果'), findsOneWidget);

      // Tap Continue: page 2 fails, shows error and Retry button.
      await tester.tap(find.text('继续'));
      await tester.pumpAndSettle();
      expect(find.text('Server busy'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);
      expect(find.text('Hero 1'), findsOneWidget);

      // Tap Retry: page 2 succeeds, shows all results.
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(find.text('已加载全部 2 本'), findsOneWidget);
      expect(find.text('2 个结果'), findsOneWidget);
      expect(find.text('Hero 1'), findsOneWidget);
      expect(find.text('Hero 2'), findsOneWidget);
    });

    testWidgets('hides blocked comics when fullyHideBlockedWorks is enabled',
        (tester) async {
      appdata.blockingKeyword = ['Secret'];
      appdata.appSettings.fullyHideBlockedWorks = true;

      final favData = FavoriteData(
        key: 'fake_block',
        title: 'BlockFav',
        multiFolder: false,
        loadComic: (page, [folder]) async => Res([
          _comic('1', 'Alpha Public'),
          _comic('2', 'Alpha Secret'),
        ], subData: 1),
      );
      registerFakeSource(favData, key: 'fake_block');

      await tester.pumpWidget(
        MaterialApp(
          home: NetworkFavoriteSearchPage(
            data: favData,
            folderName: 'BlockFav',
            pageDelay: Duration.zero,
          ),
        ),
      );

      await tester.enterText(find.byType(TextField), 'Alpha');
      await tester.pumpAndSettle();

      expect(find.text('1 个结果'), findsOneWidget);
      expect(find.text('Alpha Public'), findsOneWidget);
      expect(find.text('Alpha Secret'), findsNothing);
    });

    testWidgets(
        'FavoritesPage top bar shows search for single-folder network source only',
        (tester) async {
      final singleFav = FavoriteData(
        key: 'net_single',
        title: 'SingleNet',
        multiFolder: false,
        loadComic: (page, [folder]) async => const Res([], subData: 1),
      );
      final multiFav = FavoriteData(
        key: 'net_multi',
        title: 'MultiNet',
        multiFolder: true,
        loadComic: (page, [folder]) async => const Res([], subData: 1),
        loadFolders: ([cid]) async => const Res({'f1': 'Folder One'}),
      );
      registerFakeSource(singleFav, key: 'net_single');
      registerFakeSource(multiFav, key: 'net_multi');

      final controller = StateController.put(FavoritesPageController());
      await tester.pumpWidget(
        MaterialApp(home: Scaffold(body: FavoritesPage())),
      );
      await tester.pump();

      // Multi-folder source open on folder list: no top bar search button.
      controller.current = 'MultiNet';
      controller.isNetwork = true;
      controller.networkData = multiFav;
      controller.selectingFolder = false;
      controller.update();
      await tester.pumpAndSettle();
      expect(find.byTooltip('搜索'), findsNothing);

      // Single-folder source open: search button appears and opens search page.
      controller.current = 'SingleNet';
      controller.isNetwork = true;
      controller.networkData = singleFav;
      controller.selectingFolder = false;
      controller.update();
      await tester.pumpAndSettle();
      expect(find.byTooltip('搜索'), findsOneWidget);

      await tester.tap(find.byTooltip('搜索'));
      await tester.pumpAndSettle();
      expect(find.byType(NetworkFavoriteSearchPage), findsOneWidget);
      final page = tester.widget<NetworkFavoriteSearchPage>(
        find.byType(NetworkFavoriteSearchPage),
      );
      expect(page.folderId, isNull);
      expect(page.folderName, 'SingleNet');
    });

    testWidgets(
        'multi-folder network favorite folder app bar has search before random',
        (tester) async {
      final loadedFolders = <(int, String?)>[];
      final multiFav = FavoriteData(
        key: 'net_multi_folder',
        title: 'MultiNet',
        multiFolder: true,
        loadFolders: ([cid]) async => const Res({'42': 'My Folder'}),
        loadComic: (page, [folder]) async {
          loadedFolders.add((page, folder));
          return Res([_comic('1', 'Folder Comic')], subData: 1);
        },
      );
      registerFakeSource(multiFav, key: 'net_multi_folder');

      await tester.pumpWidget(
        MaterialApp(home: NetworkFavoritePage(multiFav)),
      );
      await tester.pumpAndSettle();

      // Folder list itself has no search button.
      expect(find.byTooltip('搜索'), findsNothing);

      // Open the folder.
      await tester.tap(find.text('My Folder'));
      await tester.pumpAndSettle();

      // App bar renders both Search and Random buttons, with Search before Random.
      final searchFinder = find.byTooltip('搜索');
      final randomFinder = find.byType(RandomFavoriteButton);
      expect(searchFinder, findsOneWidget);
      expect(randomFinder, findsOneWidget);
      expect(
        tester.getTopLeft(searchFinder).dx,
        lessThan(tester.getTopLeft(randomFinder).dx),
      );

      // Tapping Search opens NetworkFavoriteSearchPage with the folder id and name.
      await tester.tap(searchFinder);
      await tester.pumpAndSettle();
      expect(find.byType(NetworkFavoriteSearchPage), findsOneWidget);
      final searchPage = tester.widget<NetworkFavoriteSearchPage>(
        find.byType(NetworkFavoriteSearchPage),
      );
      expect(searchPage.folderId, '42');
      expect(searchPage.folderName, 'My Folder');
    });

    testWidgets('shows safety cap status when maxPages is reached',
        (tester) async {
      final requested = <int>[];
      final favData = FavoriteData(
        key: 'fake_cap',
        title: 'CapFav',
        multiFolder: false,
        loadComic: (page, [folder]) async {
          requested.add(page);
          return Res([_comic('c$page', 'Cap Comic $page')]);
        },
      );
      registerFakeSource(favData, key: 'fake_cap');

      await tester.pumpWidget(
        MaterialApp(
          home: NetworkFavoriteSearchPage(
            data: favData,
            folderName: 'CapFav',
            pageDelay: Duration.zero,
            maxPages: 2,
          ),
        ),
      );
      await tester.enterText(find.byType(TextField), 'Cap');
      await tester.pumpAndSettle();

      expect(requested, [1, 2]);
      expect(find.text('已达 2 页上限，共加载 2 本'), findsOneWidget);
      expect(find.text('2 个结果'), findsOneWidget);
    });

    testWidgets('cancels pending delay cleanly on dispose with no extra loads',
        (tester) async {
      final requested = <int>[];
      final slowFavData = FavoriteData(
        key: 'fake_slow',
        title: 'SlowFav',
        multiFolder: false,
        loadComic: (page, [folder]) async {
          requested.add(page);
          return Res([_comic('s$page', 'Slow $page')], subData: 5);
        },
      );
      registerFakeSource(slowFavData, key: 'fake_slow');

      await tester.pumpWidget(
        MaterialApp(
          home: NetworkFavoriteSearchPage(
            data: slowFavData,
            folderName: 'SlowFav',
            pageDelay: const Duration(milliseconds: 300),
          ),
        ),
      );
      await tester.enterText(find.byType(TextField), 'Slow');
      await tester.pump();
      expect(requested, [1]);

      // Unmount while waiting the 300ms delay before page 2.
      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
      await tester.pump(const Duration(seconds: 1));
      expect(requested, [1]);
    });
  });

  group('NhentaiNetwork.getFavorites query parameter', () {
    final network = NhentaiNetwork();
    late SingleInstanceCookieJar cookies;
    late List<Uri> requests;
    late bool savedLogged;

    setUp(() {
      cookies = SingleInstanceCookieJar(':memory:');
      network.cookieJar = cookies;
      savedLogged = network.logged;
      network.logged = true;
      cookies.saveFromResponse(Uri.parse(network.baseUrl), [
        Cookie('access_token', 'test-token')
          ..domain = '.nhentai.net'
          ..path = '/',
      ]);
      requests = [];
      network.dio = Dio()
        ..interceptors.add(InterceptorsWrapper(onRequest: (options, handler) {
          if (options.uri.path == '/api/v2/cdn') {
            handler.resolve(Response<String>(
              requestOptions: options,
              statusCode: 200,
              data: jsonEncode({
                'image_servers': ['https://i9.example'],
                'thumb_servers': ['https://t9.example'],
              }),
            ));
            return;
          }
          requests.add(options.uri);
          handler.resolve(Response<String>(
            requestOptions: options,
            statusCode: 200,
            data: jsonEncode({
              'result': [
                {
                  'id': 501,
                  'media_id': '501',
                  'english_title': 'Favorite Result',
                  'thumbnail': 'galleries/501/thumb.webp',
                  'tag_ids': [20905],
                  'blacklisted': false,
                },
              ],
              'num_pages': 3,
            }),
          ));
        }));
    });

    tearDown(() {
      network.dio.close();
      network.cookieJar = null;
      network.logged = savedLogged;
      cookies.dispose();
      SingleInstanceCookieJar.instance = null;
    });

    test('sends q when query is non-empty and omits q when null or blank',
        () async {
      final withQuery = await network.getFavorites(2, query: '  abc  ');
      expect(withQuery.error, isFalse);
      expect(withQuery.subData, 3);
      expect(requests.last.path, '/api/v2/favorites');
      expect(requests.last.queryParameters, {'page': '2', 'q': 'abc'});

      final noQuery = await network.getFavorites(1);
      expect(noQuery.error, isFalse);
      expect(requests.last.path, '/api/v2/favorites');
      expect(requests.last.queryParameters, {'page': '1'});
      expect(requests.last.queryParameters.containsKey('q'), isFalse);

      final blankQuery = await network.getFavorites(3, query: '   \t ');
      expect(blankQuery.error, isFalse);
      expect(requests.last.queryParameters, {'page': '3'});
      expect(requests.last.queryParameters.containsKey('q'), isFalse);

      // nhentai FavoriteData wires searchFavorites to getFavorites(page, query: keyword).
      final viaSource =
          await nhentai.favoriteData!.searchFavorites!('touhou', 2);
      expect(viaSource.error, isFalse);
      expect(requests.last.path, '/api/v2/favorites');
      expect(requests.last.queryParameters, {'page': '2', 'q': 'touhou'});
    });
  });

  group('NetworkFavoriteSearchPage site search mode', () {
    ComicSource registerFakeSource(FavoriteData favData,
        {String key = 'fake_site'}) {
      final source = ComicSource.named(
        name: 'FakeSite',
        key: key,
        filePath: 'test',
        favoriteData: favData,
        comicTileBuilderOverride: (context, comic, menuOptions) => Card(
          key: ValueKey('tile_${comic.id}'),
          child: Center(child: Text(comic.title)),
        ),
      );
      ComicSource.sources.add(source);
      return source;
    }

    testWidgets(
        'searches only on submit, keeps site results unfiltered, deduplicates same submit, and resets on new keyword',
        (tester) async {
      var loadComicCalls = 0;
      final searchCalls = <(String, int, String?)>[];

      final favData = FavoriteData(
        key: 'site_basic',
        title: 'SiteFav',
        multiFolder: false,
        loadComic: (page, [folder]) async {
          loadComicCalls++;
          return const Res([]);
        },
        searchFavorites: (keyword, page, [folder]) async {
          searchCalls.add((keyword, page, folder));
          if (keyword == 'abc') {
            return Res([
              // Does not contain "abc", proving no local filtering is applied.
              _comic('1', 'Unrelated Title'),
              _comic('2', 'Another Match'),
            ], subData: 2);
          }
          return Res([_comic('3', 'Different Query Result')], subData: 1);
        },
      );
      registerFakeSource(favData, key: 'site_basic');

      await tester.pumpWidget(
        MaterialApp(
          home: NetworkFavoriteSearchPage(
            data: favData,
            folderName: 'SiteFav',
          ),
        ),
      );
      await tester.pump();

      // Empty state shows enter-to-search hint and no local status line.
      expect(find.text('输入关键词后按回车搜索'), findsOneWidget);
      expect(find.text('停止'), findsNothing);
      expect(find.text('继续'), findsNothing);

      // Typing does not trigger searchFavorites or loadComic.
      await tester.enterText(find.byType(TextField), '  abc  ');
      await tester.pump();
      expect(searchCalls, isEmpty);
      expect(loadComicCalls, 0);

      // Submitting sends page 1 with the trimmed keyword.
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();

      expect(searchCalls, [('abc', 1, null)]);
      expect(loadComicCalls, 0);
      expect(find.text('Unrelated Title'), findsOneWidget);
      expect(find.text('Another Match'), findsOneWidget);
      // Local status line is not shown in site search mode.
      expect(find.textContaining('已加载'), findsNothing);
      expect(find.text('停止'), findsNothing);

      // Submitting the same trimmed keyword again does not send a new request.
      await tester.enterText(find.byType(TextField), 'abc');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      expect(searchCalls, [('abc', 1, null)]);

      // Submitting a different keyword starts fresh at page 1.
      await tester.enterText(find.byType(TextField), 'xyz');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      expect(searchCalls, [('abc', 1, null), ('xyz', 1, null)]);
      expect(find.text('Different Query Result'), findsOneWidget);
      expect(find.text('Unrelated Title'), findsNothing);

      // Submitting empty text shows hint and sends nothing.
      await tester.enterText(find.byType(TextField), '   ');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      expect(searchCalls, [('abc', 1, null), ('xyz', 1, null)]);
      expect(find.text('输入关键词后按回车搜索'), findsOneWidget);
      expect(loadComicCalls, 0);
    });

    testWidgets('scrolling to the end loads page 2 and stops at subData',
        (tester) async {
      final searchCalls = <(String, int)>[];

      final favData = FavoriteData(
        key: 'site_paging',
        title: 'PagingFav',
        multiFolder: false,
        loadComic: (page, [folder]) async => const Res([]),
        searchFavorites: (keyword, page, [folder]) async {
          searchCalls.add((keyword, page));
          if (page == 1) {
            return Res(
              [
                for (var i = 1; i <= 20; i++) _comic('p1_$i', 'Page1 Comic $i'),
              ],
              subData: 2,
            );
          }
          return Res(
            [
              _comic('p2_1', 'Page2 Comic 1'),
              _comic('p2_2', 'Page2 Comic 2'),
            ],
            subData: 2,
          );
        },
      );
      registerFakeSource(favData, key: 'site_paging');

      await tester.pumpWidget(
        MaterialApp(
          home: NetworkFavoriteSearchPage(
            data: favData,
            folderName: 'PagingFav',
          ),
        ),
      );

      await tester.enterText(find.byType(TextField), 'cat');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();

      // Only page 1 loaded initially.
      expect(searchCalls, [('cat', 1)]);
      expect(find.text('Page1 Comic 1'), findsOneWidget);

      // Scroll to the bottom to trigger page 2.
      final scrollable = find.byType(CustomScrollView);
      await tester.drag(scrollable, const Offset(0, -3000));
      await tester.pumpAndSettle();

      expect(searchCalls, [('cat', 1), ('cat', 2)]);

      // Dragging further past page 2 (subData == 2) must not request page 3.
      await tester.drag(scrollable, const Offset(0, -3000));
      await tester.pumpAndSettle();
      expect(searchCalls, [('cat', 1), ('cat', 2)]);
      expect(find.text('Page2 Comic 2'), findsOneWidget);
    });

    testWidgets('shows retry on page 1 and page 2 errors, keeping earlier items',
        (tester) async {
      final searchCalls = <(String, int)>[];
      var failPage1Once = true;
      var failPage2Once = true;

      final favData = FavoriteData(
        key: 'site_err',
        title: 'ErrFav',
        multiFolder: false,
        loadComic: (page, [folder]) async => const Res([]),
        searchFavorites: (keyword, page, [folder]) async {
          searchCalls.add((keyword, page));
          if (page == 1 && failPage1Once) {
            failPage1Once = false;
            return const Res.error('请求太频繁, 请稍后再试');
          }
          if (page == 1) {
            return Res(
              [for (var i = 1; i <= 15; i++) _comic('e1_$i', 'First $i')],
              subData: 2,
            );
          }
          if (page == 2 && failPage2Once) {
            failPage2Once = false;
            return const Res.error('Page 2 failed');
          }
          return Res([_comic('e2_1', 'Second Page Item')], subData: 2);
        },
      );
      registerFakeSource(favData, key: 'site_err');

      await tester.pumpWidget(
        MaterialApp(
          home: NetworkFavoriteSearchPage(
            data: favData,
            folderName: 'ErrFav',
          ),
        ),
      );

      // Page 1 fails -> shows error and Retry button.
      await tester.enterText(find.byType(TextField), 'dog');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();

      expect(searchCalls, [('dog', 1)]);
      expect(find.text('请求太频繁, 请稍后再试'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);

      // Re-submitting the same keyword after an error retries page 1.
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      expect(searchCalls, [('dog', 1), ('dog', 1)]);
      expect(find.text('First 1'), findsOneWidget);

      // Scroll to bottom -> page 2 fails while keeping page 1 items visible.
      final scrollable = find.byType(CustomScrollView);
      await tester.drag(scrollable, const Offset(0, -3000));
      await tester.pumpAndSettle();
      expect(searchCalls, [('dog', 1), ('dog', 1), ('dog', 2)]);
      expect(find.text('Page 2 failed'), findsOneWidget);
      expect(find.text('重试'), findsOneWidget);

      // Scroll footer into view and tap Retry -> retries page 2 only and appends results.
      await tester.ensureVisible(find.text('重试'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('重试'));
      await tester.pumpAndSettle();
      expect(searchCalls, [('dog', 1), ('dog', 1), ('dog', 2), ('dog', 2)]);
      await tester.drag(scrollable, const Offset(0, -1000));
      await tester.pumpAndSettle();
      expect(find.text('Second Page Item'), findsOneWidget);
    });
  });
}
