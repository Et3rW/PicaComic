import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/favorites/local_favorites.dart';
import 'package:pica_comic/pages/favorites/local_search_page.dart';
import 'package:pica_comic/pages/favorites/main_favorites_page.dart';
import 'package:pica_comic/tools/translations.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Minimal 1x1 transparent PNG so LocalFavoriteTile can render cached covers
// without making network requests.
final _dummyPngBytes = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
);

FavoriteItem _comic(
  String target,
  String name, {
  String author = '',
  List<String> tags = const [],
  FavoriteType? type,
}) =>
    FavoriteItem(
      target: target,
      name: name,
      coverPath: 'https://example.com/$target.png',
      author: author,
      type: type ?? FavoriteType.nhentai,
      tags: tags,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory tempDir;
  late File dummyCover;
  late List<String> savedSettings;
  late List<String> savedImplicitData;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    AppTranslation.translations = {};
    savedSettings = List.of(appdata.settings);
    savedImplicitData = List.of(appdata.implicitData);

    tempDir = Directory.systemTemp.createTempSync('pica_local_fav_search_');
    App.dataPath = tempDir.path;
    appdata.settings[22] = '${tempDir.path}/download';
    Directory('${tempDir.path}/download').createSync();
    appdata.settings[44] = '0,1.0';
    appdata.settings[50] = 'cn';
    appdata.settings[72] = '0';
    appdata.settings[73] = '0';
    appdata.implicitData[0] = '1;;';

    dummyCover = File('${tempDir.path}/cover.png')
      ..writeAsBytesSync(_dummyPngBytes);

    await LocalFavoritesManager().init();
    await DownloadManager().init();
  });

  tearDown(() {
    for (var folder in LocalFavoritesManager().folderNames) {
      LocalFavoritesManager().deleteFolder(folder);
    }
    LocalFavoriteTile.cache.clear();
    StateController.remove<FavoritesPageController>();
  });

  tearDownAll(() {
    appdata.settings = savedSettings;
    appdata.implicitData = savedImplicitData;
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  group('LocalFavoritesManager.search', () {
    test('searches one folder vs all folders', () {
      var manager = LocalFavoritesManager();
      manager.createFolder('FolderA');
      manager.createFolder('FolderB');
      manager.addComic('FolderA', _comic('a1', 'Blue Moon'), 0);
      manager.addComic('FolderA', _comic('a2', 'Red Sun'), 1);
      manager.addComic('FolderB', _comic('b1', 'Blue Sky'), 0);

      var inA = manager.search('Blue', folder: 'FolderA');
      expect(inA.map((e) => (e.folder, e.comic.target)), [('FolderA', 'a1')]);

      var inAll = manager.search('Blue');
      expect(
        inAll.map((e) => (e.folder, e.comic.target)),
        [('FolderA', 'a1'), ('FolderB', 'b1')],
      );

      expect(manager.search('Blue', folder: 'DoesNotExist'), isEmpty);
    });

    test('matches multiple words across name, author, and tags', () {
      var manager = LocalFavoritesManager();
      manager.createFolder('Mixed');
      manager.addComic(
        'Mixed',
        _comic(
          'c1',
          'Dragon Story',
          author: 'Alice',
          tags: const ['Fantasy', 'Magic'],
        ),
        0,
      );
      manager.addComic(
        'Mixed',
        _comic(
          'c2',
          'Dragon Story',
          author: 'Bob',
          tags: const ['SciFi'],
        ),
        1,
      );

      var res = manager.search('dragon alice magic', folder: 'Mixed');
      expect(res.map((e) => e.comic.target), ['c1']);

      // A single word must match within one tag, not across the comma joining tags.
      expect(manager.search('fantasy,magic', folder: 'Mixed'), isEmpty);
    });

    test('is case-insensitive for every word', () {
      var manager = LocalFavoritesManager();
      manager.createFolder('Case');
      manager.addComic(
        'Case',
        _comic('c1', 'Foo Bar', author: 'Baz', tags: const ['Qux']),
        0,
      );

      var first = manager.search('Foo bar', folder: 'Case');
      var second = manager.search('foo Bar', folder: 'Case');
      var allFields = manager.search('FOO baz QUX', folder: 'Case');

      expect(first.map((e) => e.comic.target), ['c1']);
      expect(second.map((e) => e.comic.target), ['c1']);
      expect(allFields.map((e) => e.comic.target), ['c1']);
    });

    test('ignores the case of letters outside ASCII too', () {
      var manager = LocalFavoritesManager();
      manager.createFolder('Accents');
      manager.addComic('Accents', _comic('c1', 'ÉCOLE Ωmega'), 0);

      expect(
          manager.search('école', folder: 'Accents').map((e) => e.comic.target),
          ['c1']);
      expect(
          manager.search('ωMEGA', folder: 'Accents').map((e) => e.comic.target),
          ['c1']);
    });

    test('handles extra spaces and empty keywords', () {
      var manager = LocalFavoritesManager();
      manager.createFolder('Spaces');
      manager.addComic('Spaces', _comic('c1', 'Star Light', author: 'Nova'), 0);

      expect(manager.search(''), isEmpty);
      expect(manager.search('   \t\n  '), isEmpty);
      expect(manager.search('   ', folder: 'Spaces'), isEmpty);

      var res = manager.search('   star   nova  ', folder: 'Spaces');
      expect(res.map((e) => e.comic.target), ['c1']);
    });

    test('handles SQL quotes and escapes % and _ literally', () {
      var manager = LocalFavoritesManager();
      manager.createFolder('Special');
      manager.addComic(
        'Special',
        _comic(
          'literal',
          "O'Brien 50% off",
          author: 'a_b',
          tags: const [r'c\d'],
        ),
        0,
      );
      manager.addComic(
        'Special',
        _comic(
          'other',
          "O'Brien 500 off",
          author: 'axb',
          tags: const ['cxd'],
        ),
        1,
      );

      expect(
        manager.search("o'brien", folder: 'Special').map((e) => e.comic.target),
        ['literal', 'other'],
      );
      expect(
        manager.search('50%', folder: 'Special').map((e) => e.comic.target),
        ['literal'],
      );
      expect(
        manager.search('a_b', folder: 'Special').map((e) => e.comic.target),
        ['literal'],
      );
      expect(
        manager.search(r'c\d', folder: 'Special').map((e) => e.comic.target),
        ['literal'],
      );
    });

    test('preserves folder comic display_order and folderNames order', () {
      var manager = LocalFavoritesManager();
      manager.createFolder('Second');
      manager.createFolder('First');
      manager.updateOrder({'First': 0, 'Second': 1});

      manager.addComic('First', _comic('f20', 'Match 20'), 20);
      manager.addComic('First', _comic('f5', 'Match 5'), 5);
      manager.addComic('First', _comic('f10', 'Match 10'), 10);

      manager.addComic('Second', _comic('s2', 'Match s2'), 2);
      manager.addComic('Second', _comic('s1', 'Match s1'), 1);

      var inFirst = manager.search('match', folder: 'First');
      var expectedFirst =
          manager.getAllComics('First').map((e) => e.target).toList();
      expect(inFirst.map((e) => e.comic.target).toList(), expectedFirst);
      expect(expectedFirst, ['f5', 'f10', 'f20']);

      var inAll = manager.search('match');
      expect(
        inAll.map((e) => (e.folder, e.comic.target)).toList(),
        [
          ('First', 'f5'),
          ('First', 'f10'),
          ('First', 'f20'),
          ('Second', 's1'),
          ('Second', 's2'),
        ],
      );
    });

    test('returns all matches in one folder and caps all-folder search at 200',
        () {
      var manager = LocalFavoritesManager();
      manager.createFolder('Big');
      manager.createFolder('Extra');
      for (var i = 0; i < 210; i++) {
        manager.addComic('Big', _comic('big_$i', 'Item $i'), i);
      }
      for (var i = 0; i < 5; i++) {
        manager.addComic('Extra', _comic('extra_$i', 'Item extra $i'), i);
      }

      var inBig = manager.search('item', folder: 'Big');
      expect(inBig.length, 210);
      expect(inBig.first.comic.target, 'big_0');
      expect(inBig.last.comic.target, 'big_209');

      var inAll = manager.search('item');
      expect(inAll.length, 200);
    });
  });

  group('LocalSearchPage widget', () {
    void seedFolders() {
      var manager = LocalFavoritesManager();
      manager.createFolder('Action');
      manager.createFolder('Comedy');
      manager.addComic('Action', _comic('a1', 'Alpha Hero', author: 'Kim'), 0);
      manager.addComic('Action', _comic('a2', 'Beta Hero', author: 'Lee'), 1);
      manager.addComic('Comedy', _comic('c1', 'Alpha Joke', author: 'Park'), 0);
      for (var id in ['a1', 'a2', 'c1']) {
        LocalFavoriteTile.cache[id] = dummyCover;
      }
    }

    testWidgets(
        'filters in current folder, toggles to all folders, shows count',
        (tester) async {
      seedFolders();
      await tester.pumpWidget(
        const MaterialApp(home: LocalSearchPage(folder: 'Action')),
      );

      // Hint and toggle start on current folder.
      var field = tester.widget<TextField>(find.byType(TextField));
      expect(field.decoration?.hintText, '在 Action 中搜索');
      expect(
        tester
            .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '当前收藏夹'))
            .selected,
        isTrue,
      );
      expect(
        tester
            .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, '全部收藏夹'))
            .selected,
        isFalse,
      );
      expect(find.text('没有找到'), findsNothing);

      // Typing filters inside the current folder only.
      await tester.enterText(find.byType(TextField), 'Alpha');
      await tester.pump();

      expect(find.text('1 个结果'), findsOneWidget);
      expect(find.text('Alpha Hero'), findsOneWidget);
      expect(find.text('Alpha Joke'), findsNothing);
      expect(find.text('Beta Hero'), findsNothing);
      expect(
        tester
            .widget<LocalFavoriteTile>(find.byType(LocalFavoriteTile))
            .showFolderInfo,
        isFalse,
      );

      // Switching toggle searches all folders and enables showFolderInfo.
      await tester.tap(find.widgetWithText(ChoiceChip, '全部收藏夹'));
      await tester.pump();

      field = tester.widget<TextField>(find.byType(TextField));
      expect(field.decoration?.hintText, '搜索');
      expect(find.text('2 个结果'), findsOneWidget);
      expect(find.text('Alpha Hero'), findsOneWidget);
      expect(find.text('Alpha Joke'), findsOneWidget);
      for (var tile in tester
          .widgetList<LocalFavoriteTile>(find.byType(LocalFavoriteTile))) {
        expect(tile.showFolderInfo, isTrue);
      }

      // No matches shows 0 results and empty message.
      await tester.enterText(find.byType(TextField), 'Nonexistent');
      await tester.pump();
      expect(find.text('0 个结果'), findsOneWidget);
      expect(find.text('没有找到'), findsOneWidget);

      // Switching back restores folder hint.
      await tester.tap(find.widgetWithText(ChoiceChip, '当前收藏夹'));
      await tester.pump();
      field = tester.widget<TextField>(find.byType(TextField));
      expect(field.decoration?.hintText, '在 Action 中搜索');
    });

    testWidgets('without folder searches all folders with no toggle',
        (tester) async {
      seedFolders();
      await tester.pumpWidget(const MaterialApp(home: LocalSearchPage()));

      expect(find.byType(ChoiceChip), findsNothing);
      var field = tester.widget<TextField>(find.byType(TextField));
      expect(field.decoration?.hintText, '搜索');

      await tester.enterText(find.byType(TextField), 'Alpha');
      await tester.pump();

      expect(find.text('2 个结果'), findsOneWidget);
      expect(find.text('Alpha Hero'), findsOneWidget);
      expect(find.text('Alpha Joke'), findsOneWidget);
      for (var tile in tester
          .widgetList<LocalFavoriteTile>(find.byType(LocalFavoriteTile))) {
        expect(tile.showFolderInfo, isTrue);
      }
    });
  });

  testWidgets(
      'FavoritesPage top bar shows search button for local and single-folder network favorites',
      (tester) async {
    var manager = LocalFavoritesManager();
    manager.createFolder('MyLocal');
    var controller = StateController.put(FavoritesPageController());

    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: FavoritesPage())),
    );
    await tester.pump();

    // Folder picker is open: no top bar search button.
    expect(controller.selectingFolder, isTrue);
    expect(find.byTooltip('搜索'), findsNothing);

    // Local folder is open: top bar search button appears.
    controller.current = 'MyLocal';
    controller.isNetwork = false;
    controller.selectingFolder = false;
    controller.update();
    await tester.pumpAndSettle();
    expect(find.byTooltip('搜索'), findsOneWidget);

    // Multi-selecting comics hides the search button.
    controller.selectedComics = [_comic('x', 'Comic X')];
    controller.update();
    await tester.pump();
    expect(find.byTooltip('搜索'), findsNothing);
    controller.selectedComics = [];
    controller.update();
    await tester.pump();
    expect(find.byTooltip('搜索'), findsOneWidget);

    // Multi-folder network source open (folder list): no top bar search button.
    controller.current = 'NetMultiFav';
    controller.isNetwork = true;
    controller.networkData = FavoriteData(
      key: 'net_multi',
      title: 'NetMultiFav',
      multiFolder: true,
      loadComic: (page, [folder]) async => const Res([]),
      loadFolders: ([cid]) async => const Res({}),
    );
    controller.update();
    await tester.pumpAndSettle();
    expect(find.byTooltip('搜索'), findsNothing);

    // Single-folder network source open: top bar search button appears.
    controller.current = 'NetFav';
    controller.isNetwork = true;
    controller.networkData = FavoriteData(
      key: 'net',
      title: 'NetFav',
      multiFolder: false,
      loadComic: (page, [folder]) async => const Res([]),
    );
    controller.update();
    await tester.pumpAndSettle();
    expect(find.byTooltip('搜索'), findsOneWidget);

    // Back to local folder: tapping search opens LocalSearchPage without
    // toggling selectingFolder on the top bar.
    controller.current = 'MyLocal';
    controller.isNetwork = false;
    controller.networkData = null;
    controller.selectingFolder = false;
    controller.update();
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('搜索'));
    await tester.pumpAndSettle();
    expect(controller.selectingFolder, isFalse);
    expect(find.byType(LocalSearchPage), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField)).decoration?.hintText,
      '在 MyLocal 中搜索',
    );
  });
}
