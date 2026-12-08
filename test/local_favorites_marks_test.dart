import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/pages/favorites/local_favorites.dart';
import 'package:pica_comic/pages/favorites/local_favorites_marks.dart';
import 'package:pica_comic/pages/favorites/local_search_page.dart';
import 'package:pica_comic/pages/favorites/main_favorites_page.dart';
import 'package:pica_comic/tools/translations.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';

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

    tempDir = Directory.systemTemp.createTempSync('pica_local_fav_marks_');
    App.dataPath = tempDir.path;
    appdata.settings[22] = '${tempDir.path}/download';
    Directory('${tempDir.path}/download').createSync();
    appdata.settings[44] = '0,1.0';
    appdata.settings[45] = '';
    appdata.settings[50] = 'cn';
    appdata.settings[72] = '0';
    appdata.settings[73] = '0';
    appdata.implicitData[0] = '1;;';

    dummyCover = File('${tempDir.path}/cover.png')
      ..writeAsBytesSync(_dummyPngBytes);

    await LocalFavoritesManager().init();
    await DownloadManager().init();
  });

  setUp(() async {
    appdata.settings[44] = '0,1.0';
    appdata.settings[72] = '0';
    appdata.settings[73] = '0';
    await LocalFavoritesManager().clearAll();
  });

  tearDown(() {
    LocalFavoriteTile.cache.clear();
    StateController.remove<FavoritesPageController>();
  });

  tearDownAll(() {
    LocalFavoritesManager().close();
    appdata.settings = savedSettings;
    appdata.implicitData = savedImplicitData;
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  group('LocalFavoritesManager marks storage & API', () {
    test('creates mark tables on an old database and excludes them from folders',
        () async {
      final manager = LocalFavoritesManager();
      manager.close();

      final dbPath = '${App.dataPath}/local_favorite.db';
      final dbFile = File(dbPath);
      if (dbFile.existsSync()) {
        dbFile.deleteSync();
      }

      // Build an old-format database with only folder_sync, folder_order and one folder.
      final oldDb = sqlite3.open(dbPath);
      oldDb.execute("""
        CREATE TABLE folder_sync (
          folder_name text primary key,
          time TEXT,
          key TEXT,
          sync_data TEXT
        );
      """);
      oldDb.execute("""
        CREATE TABLE folder_order (
          folder_name text primary key,
          order_value int
        );
      """);
      oldDb.execute("""
        CREATE TABLE "LegacyFolder" (
          target text,
          name TEXT,
          author TEXT,
          type int,
          tags TEXT,
          cover_path TEXT,
          time TEXT,
          display_order int,
          primary key (target, type)
        );
      """);
      oldDb.execute("""
        INSERT INTO "LegacyFolder"
        VALUES ('c1', 'Old Comic', 'Auth', 6, 'tag1', 'https://example.com/c1.png', '2026-01-01 00:00:00', 0);
      """);
      oldDb.dispose();

      await manager.init();

      expect(manager.folderNames, ['LegacyFolder']);
      expect(manager.folderNames, isNot(contains('comic_marks')));
      expect(manager.folderNames, isNot(contains('mark_labels')));
      expect(manager.folderNames, isNot(contains('comic_mark_labels')));

      final comics = manager.getAllComics('LegacyFolder');
      expect(comics.length, 1);
      expect(comics.first.target, 'c1');
      expect(manager.getReadingState('c1', FavoriteType.nhentai),
          ReadingState.unread);
      expect(manager.getMarkLabels(), isEmpty);

      // Verify the three tables actually exist in SQLite.
      final raw = sqlite3.open(dbPath);
      try {
        final tables = raw
            .select("SELECT name FROM sqlite_master WHERE type='table';")
            .map((r) => r['name'] as String)
            .toSet();
        expect(tables, containsAll(['comic_marks', 'mark_labels', 'comic_mark_labels']));
      } finally {
        raw.dispose();
      }
    });

    test('reading state set, get, and reset to unread deletes stored row', () {
      final manager = LocalFavoritesManager();
      final c1 = _comic('c1', 'Comic 1');

      expect(manager.getReadingState(c1.target, c1.type), ReadingState.unread);

      manager.setReadingState(c1.target, c1.type, ReadingState.reading);
      expect(manager.getReadingState(c1.target, c1.type), ReadingState.reading);

      manager.setReadingState(c1.target, c1.type, ReadingState.finished);
      expect(
          manager.getReadingState(c1.target, c1.type), ReadingState.finished);

      manager.setReadingState(c1.target, c1.type, ReadingState.unread);
      expect(manager.getReadingState(c1.target, c1.type), ReadingState.unread);

      // Verify nothing is stored in comic_marks for unread.
      final raw = sqlite3.open('${App.dataPath}/local_favorite.db');
      try {
        final rows = raw.select("SELECT * FROM comic_marks;");
        expect(rows, isEmpty);
      } finally {
        raw.dispose();
      }
    });

    test('labels create, rename, reorder, and delete removes from comics', () {
      final manager = LocalFavoritesManager();
      final c1 = _comic('c1', 'Comic 1');
      final c2 = _comic('c2', 'Comic 2');

      final l1 = manager.createMarkLabel('待看');
      final l2 = manager.createMarkLabel('精品');
      expect(manager.getMarkLabels().map((e) => e.name), ['待看', '精品']);

      // Empty and duplicate validation.
      expect(() => manager.createMarkLabel('   '), throwsFormatException);
      expect(() => manager.createMarkLabel('待看'), throwsStateError);

      manager.addLabelToComic(c1.target, c1.type, l1.id);
      manager.addLabelToComic(c1.target, c1.type, l2.id);
      manager.addLabelToComic(c2.target, c2.type, l2.id);
      expect(manager.countComicsWithLabel(l1.id), 1);
      expect(manager.countComicsWithLabel(l2.id), 2);
      expect(manager.getComicLabels(c1.target, c1.type).map((e) => e.name),
          ['待看', '精品']);

      // Rename updates comic labels too.
      manager.renameMarkLabel(l1.id, '稍后再看');
      expect(manager.getComicLabels(c1.target, c1.type).map((e) => e.name),
          ['稍后再看', '精品']);
      expect(() => manager.renameMarkLabel(l1.id, '精品'), throwsStateError);

      // Reorder updates global and per-comic label ordering.
      manager.reorderMarkLabels([l2.id, l1.id]);
      expect(manager.getMarkLabels().map((e) => e.name), ['精品', '稍后再看']);
      expect(manager.getComicLabels(c1.target, c1.type).map((e) => e.name),
          ['精品', '稍后再看']);

      // Deleting a label removes it from all comics.
      manager.deleteMarkLabel(l2.id);
      expect(manager.getMarkLabels().map((e) => e.name), ['稍后再看']);
      expect(manager.getComicLabels(c1.target, c1.type).map((e) => e.name),
          ['稍后再看']);
      expect(manager.getComicLabels(c2.target, c2.type), isEmpty);
      expect(manager.countComicsWithLabel(l2.id), 0);
    });

    test(
        'marks belong to (target, type), shared across folders, kept after copy and delete',
        () {
      final manager = LocalFavoritesManager();
      manager.createFolder('FolderA');
      manager.createFolder('FolderB');

      final comicInA = _comic('same_id', 'Comic', type: FavoriteType.nhentai);
      final sameTargetDiffType =
          _comic('same_id', 'Other Source', type: FavoriteType.picacg);

      manager.addComic('FolderA', comicInA, 0);
      manager.addComic('FolderA', sameTargetDiffType, 1);

      final fav = manager.createMarkLabel('精品');
      manager.setReadingState(comicInA.target, comicInA.type, ReadingState.finished);
      manager.addLabelToComic(comicInA.target, comicInA.type, fav.id);

      // Different source type with the same target is separate.
      expect(
        manager.getMarks(sameTargetDiffType).isEmpty,
        isTrue,
      );

      // Copy to FolderB keeps the same marks.
      final copied = manager.getComic('FolderA', comicInA.target, comicInA.type);
      manager.addComic('FolderB', copied, 0);
      final fromB = manager.getComic('FolderB', comicInA.target, comicInA.type);
      expect(manager.getMarks(fromB).state, ReadingState.finished);
      expect(manager.getMarks(fromB).labels.map((e) => e.name), ['精品']);

      // Updating marks updates both folders because they share the key.
      manager.setReadingState(fromB.target, fromB.type, ReadingState.reading);
      expect(manager.getMarks(comicInA).state, ReadingState.reading);

      // Removing from FolderA keeps marks in FolderB and even after removing from FolderB.
      manager.deleteComicWithTarget('FolderA', comicInA.target, comicInA.type);
      expect(manager.getMarks(fromB).state, ReadingState.reading);
      expect(manager.getMarks(fromB).labels.map((e) => e.name), ['精品']);

      manager.deleteComicWithTarget('FolderB', comicInA.target, comicInA.type);
      expect(manager.getReadingState(comicInA.target, comicInA.type),
          ReadingState.reading);
      expect(
          manager
              .getComicLabels(comicInA.target, comicInA.type)
              .map((e) => e.name),
          ['精品']);
    });

    test('batch set reading state and labels', () {
      final manager = LocalFavoritesManager();
      final c1 = _comic('b1', 'One');
      final c2 = _comic('b2', 'Two');
      final c3 = _comic('b3', 'Three');
      final label = manager.createMarkLabel('合集');

      manager.setReadingStateForComics([c1, c2], ReadingState.reading);
      expect(manager.getMarks(c1).state, ReadingState.reading);
      expect(manager.getMarks(c2).state, ReadingState.reading);
      expect(manager.getMarks(c3).state, ReadingState.unread);

      manager.addLabelToComics([c1, c2, c3], label.id);
      expect(manager.countComicsWithLabel(label.id), 3);

      manager.removeLabelFromComics([c1, c3], label.id);
      expect(manager.getMarks(c1).hasLabel(label.id), isFalse);
      expect(manager.getMarks(c2).hasLabel(label.id), isTrue);
      expect(manager.getMarks(c3).hasLabel(label.id), isFalse);

      manager.setReadingStateForComics([c1, c2], ReadingState.unread);
      expect(manager.getMarks(c1).state, ReadingState.unread);
      expect(manager.getMarks(c2).state, ReadingState.unread);
    });

    test('filter by state and labels (AND logic) and search combined with filter',
        () {
      final manager = LocalFavoritesManager();
      manager.createFolder('F1');
      manager.createFolder('F2');

      final a1 = _comic('a1', 'Star One', author: 'Alice');
      final a2 = _comic('a2', 'Star Two', author: 'Alice');
      final a3 = _comic('a3', 'Moon Three', author: 'Bob');
      final b1 = _comic('b1', 'Star Four', author: 'Alice');

      manager.addComic('F1', a1, 0);
      manager.addComic('F1', a2, 1);
      manager.addComic('F1', a3, 2);
      manager.addComic('F2', b1, 0);

      final lGood = manager.createMarkLabel('精品');
      final lLong = manager.createMarkLabel('长篇');

      manager.setReadingState(a1.target, a1.type, ReadingState.reading);
      manager.setReadingState(a2.target, a2.type, ReadingState.finished);
      // a3 and b1 remain unread.

      manager.addLabelToComic(a1.target, a1.type, lGood.id);
      manager.addLabelToComic(a1.target, a1.type, lLong.id);
      manager.addLabelToComic(a2.target, a2.type, lGood.id);
      manager.addLabelToComic(b1.target, b1.type, lGood.id);

      final f1Comics = manager.getAllComics('F1');

      expect(
        manager
            .filterComicsByMarks(f1Comics, state: ReadingState.unread)
            .map((e) => e.target),
        ['a3'],
      );
      expect(
        manager
            .filterComicsByMarks(f1Comics, labelIds: {lGood.id})
            .map((e) => e.target),
        ['a1', 'a2'],
      );
      // Must have ALL chosen labels.
      expect(
        manager
            .filterComicsByMarks(f1Comics, labelIds: {lGood.id, lLong.id})
            .map((e) => e.target),
        ['a1'],
      );
      expect(
        manager
            .filterComicsByMarks(
              f1Comics,
              state: ReadingState.finished,
              labelIds: {lGood.id},
            )
            .map((e) => e.target),
        ['a2'],
      );

      // Search combined with state and labels.
      expect(
        manager
            .search('Alice', state: ReadingState.unread)
            .map((e) => (e.folder, e.comic.target)),
        [('F2', 'b1')],
      );
      expect(
        manager
            .search('Alice', folder: 'F1', state: ReadingState.reading)
            .map((e) => e.comic.target),
        ['a1'],
      );
      expect(
        manager
            .search('Star', labelIds: {lGood.id})
            .map((e) => (e.folder, e.comic.target)),
        [('F1', 'a1'), ('F1', 'a2'), ('F2', 'b1')],
      );
      expect(
        manager
            .search('Star', state: ReadingState.unread, labelIds: {lGood.id})
            .map((e) => (e.folder, e.comic.target)),
        [('F2', 'b1')],
      );
      // Filter-only search with empty keyword.
      expect(
        manager
            .search('', folder: 'F1', state: ReadingState.finished)
            .map((e) => e.comic.target),
        ['a2'],
      );
      // Unfiltered empty search still returns empty.
      expect(manager.search(''), isEmpty);
    });

    test("handles single quotes and special characters in targets and label names",
        () {
      final manager = LocalFavoritesManager();
      manager.createFolder("Bob's Folder");

      final quotedComic = _comic(
        "id'with'quotes",
        "O'Brien's Story",
        author: "D'Arcy",
      );
      manager.addComic("Bob's Folder", quotedComic, 0);

      final label = manager.createMarkLabel("User's Pick 100%");
      manager.setReadingState(
          quotedComic.target, quotedComic.type, ReadingState.finished);
      manager.addLabelToComic(quotedComic.target, quotedComic.type, label.id);

      expect(manager.getMarks(quotedComic).state, ReadingState.finished);
      expect(manager.getMarks(quotedComic).labels.map((e) => e.name),
          ["User's Pick 100%"]);

      manager.renameMarkLabel(label.id, "Editor's Choice");
      expect(manager.getMarks(quotedComic).labels.map((e) => e.name),
          ["Editor's Choice"]);

      expect(
        manager
            .search("o'brien",
                folder: "Bob's Folder",
                state: ReadingState.finished,
                labelIds: {label.id})
            .map((e) => e.comic.target),
        ["id'with'quotes"],
      );
    });

    test('readData merges marks from local_favorite_temp.db without duplicating labels',
        () async {
      final manager = LocalFavoritesManager();
      manager.createFolder('Local');
      final existingLabel = manager.createMarkLabel('精品');

      // Build a temp DB mimicking an imported backup with overlapping label id/name.
      final tempDbPath = '${App.dataPath}/local_favorite_temp.db';
      final src = sqlite3.open(tempDbPath);
      src.execute("""
        CREATE TABLE folder_order (
          folder_name text primary key,
          order_value int
        );
      """);
      src.execute("""
        CREATE TABLE "Imported" (
          target text,
          name TEXT,
          author TEXT,
          type int,
          tags TEXT,
          cover_path TEXT,
          time TEXT,
          display_order int,
          primary key (target, type)
        );
      """);
      src.execute("""
        INSERT INTO "Imported"
        VALUES ('imp1', 'Imported Comic', 'Auth', 6, '', 'https://example.com/imp1.png', '2026-01-01 00:00:00', 0);
      """);
      src.execute("""
        CREATE TABLE comic_marks (
          target TEXT NOT NULL,
          type INT NOT NULL,
          state INT NOT NULL,
          PRIMARY KEY (target, type)
        );
      """);
      src.execute("""
        CREATE TABLE mark_labels (
          id INTEGER PRIMARY KEY,
          name TEXT NOT NULL UNIQUE,
          display_order INT NOT NULL DEFAULT 0
        );
      """);
      src.execute("""
        CREATE TABLE comic_mark_labels (
          target TEXT NOT NULL,
          type INT NOT NULL,
          label_id INT NOT NULL,
          PRIMARY KEY (target, type, label_id)
        );
      """);
      // Intentionally use different IDs in the imported DB.
      src.execute("INSERT INTO mark_labels (id, name, display_order) VALUES (99, '精品', 0);");
      src.execute("INSERT INTO mark_labels (id, name, display_order) VALUES (100, '待看', 1);");
      src.execute("INSERT INTO comic_marks (target, type, state) VALUES ('imp1', 6, 2);");
      src.execute("INSERT INTO comic_mark_labels (target, type, label_id) VALUES ('imp1', 6, 99);");
      src.execute("INSERT INTO comic_mark_labels (target, type, label_id) VALUES ('imp1', 6, 100);");
      src.dispose();

      await manager.readData();

      expect(manager.folderNames, containsAll(['Local', 'Imported']));
      expect(manager.folderNames, isNot(contains('comic_marks')));
      expect(manager.getMarkLabels().map((e) => e.name), ['精品', '待看']);

      final impMarks = manager.getComicMarks('imp1', FavoriteType.nhentai);
      expect(impMarks.state, ReadingState.finished);
      expect(impMarks.hasLabel(existingLabel.id), isTrue);
      expect(impMarks.labels.map((e) => e.name), ['精品', '待看']);
    });

    test('readData with old local_favorite_temp.db without mark tables preserves existing marks',
        () async {
      final manager = LocalFavoritesManager();
      final label = manager.createMarkLabel('保留');
      final existing = _comic('keep1', 'Keep Me');
      manager.setReadingState(existing.target, existing.type, ReadingState.reading);
      manager.addLabelToComic(existing.target, existing.type, label.id);

      final tempDbPath = '${App.dataPath}/local_favorite_temp.db';
      final src = sqlite3.open(tempDbPath);
      src.execute("""
        CREATE TABLE "OldBackup" (
          target text,
          name TEXT,
          author TEXT,
          type int,
          tags TEXT,
          cover_path TEXT,
          time TEXT,
          display_order int,
          primary key (target, type)
        );
      """);
      src.execute("""
        INSERT INTO "OldBackup"
        VALUES ('old1', 'Old Backup Comic', 'Auth', 6, '', 'https://example.com/old1.png', '2026-01-01 00:00:00', 0);
      """);
      src.dispose();

      await manager.readData();

      expect(manager.folderNames, contains('OldBackup'));
      expect(manager.getMarks(existing).state, ReadingState.reading);
      expect(manager.getMarks(existing).labels.map((e) => e.name), ['保留']);
    });
  });

  group('Marks widget tests', () {
    testWidgets(
        'tile menu opens mark dialog, sets state and label, and tile updates (detailed & brief)',
        (tester) async {
      final manager = LocalFavoritesManager();
      manager.createFolder('Fav');
      final comic = _comic('t1', 'Hero Story', author: 'Author');
      manager.addComic('Fav', comic, 0);
      LocalFavoriteTile.cache['t1'] = dummyCover;

      final tile = LocalFavoriteTile(
        comic,
        'Fav',
        () {},
        true,
      );

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.navigatorKey,
          home: Scaffold(
            body: SizedBox(
              width: 360,
              height: 164,
              child: tile,
            ),
          ),
        ),
      );
      await tester.pump();

      // Unread comic shows no mark badges.
      expect(find.text('未看'), findsNothing);
      expect(find.text('在看'), findsNothing);
      expect(find.text('看完'), findsNothing);

      // Open tile menu via long press and tap 标记.
      await tester.longPress(find.byType(LocalFavoriteTile));
      await tester.pumpAndSettle();
      expect(find.text('标记'), findsOneWidget);

      await tester.tap(find.text('标记'));
      await tester.pumpAndSettle();
      expect(find.byType(ComicMarksDialog), findsOneWidget);

      // Select 在看 and create a new label right in the dialog.
      await tester.tap(find.widgetWithText(ChoiceChip, '在看'));
      await tester.pump();

      await tester.enterText(find.byType(TextField), '精品');
      await tester.tap(find.text('添加'));
      await tester.pump();

      // Close dialog.
      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();

      // Detailed tile now displays both 在看 and 精品.
      expect(find.text('在看'), findsOneWidget);
      expect(find.text('精品'), findsOneWidget);

      // Switch to brief tile mode on a narrow phone width and verify display without overflow.
      appdata.settings[44] = '1,1.0';
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.navigatorKey,
          home: Scaffold(
            body: SizedBox(
              width: 120,
              height: 180,
              child: LocalFavoriteTile(comic, 'Fav', () {}, true),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(find.text('在看'), findsOneWidget);
      expect(find.text('精品'), findsOneWidget);

      // Many labels on a narrow brief tile must not overflow.
      for (final name in ['标签二', '标签三', '标签四', '很长的自定义标签名称']) {
        final l = manager.createMarkLabel(name);
        manager.addLabelToComic(comic.target, comic.type, l.id);
      }
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets(
        'folder filter shows only matching comics with right count and select-all respects filter',
        (tester) async {
      final manager = LocalFavoritesManager();
      manager.createFolder('ReadingList');

      final c1 = _comic('c1', 'Comic Alpha');
      final c2 = _comic('c2', 'Comic Beta');
      final c3 = _comic('c3', 'Comic Gamma');
      manager.addComic('ReadingList', c1, 0);
      manager.addComic('ReadingList', c2, 1);
      manager.addComic('ReadingList', c3, 2);

      final labelGood = manager.createMarkLabel('精品');
      manager.setReadingState(c1.target, c1.type, ReadingState.reading);
      manager.setReadingState(c2.target, c2.type, ReadingState.finished);
      manager.addLabelToComic(c1.target, c1.type, labelGood.id);
      manager.addLabelToComic(c3.target, c3.type, labelGood.id);

      for (final id in ['c1', 'c2', 'c3']) {
        LocalFavoriteTile.cache[id] = dummyCover;
      }

      final controller = StateController.put(FavoritesPageController());
      controller.current = 'ReadingList';
      controller.isNetwork = false;
      controller.selectingFolder = false;

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.navigatorKey,
          home: Scaffold(body: FavoritesPage()),
        ),
      );
      await tester.pumpAndSettle();

      // Initially all 3 comics are shown.
      expect(find.text('3 个结果'), findsOneWidget);
      expect(find.text('Comic Alpha'), findsOneWidget);
      expect(find.text('Comic Beta'), findsOneWidget);
      expect(find.text('Comic Gamma'), findsOneWidget);

      // Filter by label 精品 -> shows c1 and c3 (2 results).
      await tester.tap(find.widgetWithText(FilterChip, '精品'));
      await tester.pumpAndSettle();

      expect(find.text('2 个结果'), findsOneWidget);
      expect(find.text('Comic Alpha'), findsOneWidget);
      expect(find.text('Comic Beta'), findsNothing);
      expect(find.text('Comic Gamma'), findsOneWidget);

      // Enter multi-select via long press on c1, then tap 全选.
      await tester.longPress(find.text('Comic Alpha'));
      await tester.pumpAndSettle();
      expect(controller.selectedComics.length, 1);

      await tester.tap(find.byTooltip('全选'));
      await tester.pumpAndSettle();

      // Select-all must select only the 2 visible filtered comics, not c2.
      expect(controller.selectedComics.map((e) => e.target),
          unorderedEquals(['c1', 'c3']));

      // Further filter by state 在看 -> shows only c1 (1 result) and prunes c3 from selection.
      await tester.tap(find.widgetWithText(FilterChip, '在看'));
      await tester.pumpAndSettle();
      expect(find.text('1 个结果'), findsOneWidget);
      expect(find.text('Comic Alpha'), findsOneWidget);
      expect(find.text('Comic Gamma'), findsNothing);
      expect(controller.selectedComics.map((e) => e.target), ['c1']);
    });

    testWidgets('LocalSearchPage combines keyword and mark filter',
        (tester) async {
      final manager = LocalFavoritesManager();
      manager.createFolder('Action');

      final a1 = _comic('a1', 'Sword One', author: 'Kim');
      final a2 = _comic('a2', 'Sword Two', author: 'Kim');
      manager.addComic('Action', a1, 0);
      manager.addComic('Action', a2, 1);
      manager.setReadingState(a1.target, a1.type, ReadingState.finished);

      LocalFavoriteTile.cache['a1'] = dummyCover;
      LocalFavoriteTile.cache['a2'] = dummyCover;

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.navigatorKey,
          home: const LocalSearchPage(folder: 'Action'),
        ),
      );

      await tester.enterText(find.byType(TextField), 'Kim');
      await tester.pump();
      expect(find.text('2 个结果'), findsOneWidget);

      await tester.tap(find.widgetWithText(FilterChip, '未看'));
      await tester.pump();
      expect(find.text('1 个结果'), findsOneWidget);
      expect(find.text('Sword Two'), findsOneWidget);
      expect(find.text('Sword One'), findsNothing);
    });

    testWidgets('MarkLabelsManagePage lists, creates, renames, and deletes with count confirmation',
        (tester) async {
      final manager = LocalFavoritesManager();
      final label = manager.createMarkLabel('待看');
      final c1 = _comic('m1', 'Manga 1');
      final c2 = _comic('m2', 'Manga 2');
      manager.addLabelToComic(c1.target, c1.type, label.id);
      manager.addLabelToComic(c2.target, c2.type, label.id);

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.navigatorKey,
          home: const MarkLabelsManagePage(),
        ),
      );
      await tester.pump();

      expect(find.text('待看'), findsOneWidget);
      expect(find.text('2 本漫画'), findsOneWidget);

      // Create a new label via UI.
      await tester.tap(find.byTooltip('新建标签'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '经典');
      await tester.tap(find.widgetWithText(FilledButton, '确认'));
      await tester.pumpAndSettle();
      expect(find.text('经典'), findsOneWidget);

      // Rename the newly created label.
      final renameButtons = find.byTooltip('重命名');
      await tester.tap(renameButtons.last);
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '神作');
      await tester.tap(find.widgetWithText(FilledButton, '确认'));
      await tester.pumpAndSettle();
      expect(find.text('神作'), findsOneWidget);
      expect(find.text('经典'), findsNothing);

      // Delete first label shows confirmation with comic count.
      await tester.tap(find.byTooltip('删除').first);
      await tester.pumpAndSettle();
      expect(
        find.text('删除标签“待看”？当前有 2 本漫画带有此标签，删除后将从这些漫画中移除。'),
        findsOneWidget,
      );

      await tester.tap(find.widgetWithText(FilledButton, '删除'));
      await tester.pumpAndSettle();

      expect(manager.getMarkLabels().map((e) => e.name), ['神作']);
      expect(manager.getComicLabels(c1.target, c1.type), isEmpty);
    });

    testWidgets('BatchComicMarksDialog shows partial label and applies changes',
        (tester) async {
      final manager = LocalFavoritesManager();
      final c1 = _comic('x1', 'One');
      final c2 = _comic('x2', 'Two');
      final label = manager.createMarkLabel('精选');
      manager.addLabelToComic(c1.target, c1.type, label.id);

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.navigatorKey,
          home: Scaffold(
            body: BatchComicMarksDialog(comics: [c1, c2]),
          ),
        ),
      );
      await tester.pump();

      // Label is on 1 of 2 comics -> indeterminate checkbox with 1/2 indicator.
      expect(find.text('1/2'), findsOneWidget);
      final checkbox = tester.widget<CheckboxListTile>(
          find.widgetWithText(CheckboxListTile, '精选'));
      expect(checkbox.value, isNull);

      // Tapping adds label to all selected comics.
      await tester.tap(find.widgetWithText(CheckboxListTile, '精选'));
      await tester.pump();
      expect(manager.getMarks(c1).hasLabel(label.id), isTrue);
      expect(manager.getMarks(c2).hasLabel(label.id), isTrue);

      // Tapping again removes label from all selected comics.
      await tester.tap(find.widgetWithText(CheckboxListTile, '精选'));
      await tester.pump();
      expect(manager.getMarks(c1).hasLabel(label.id), isFalse);
      expect(manager.getMarks(c2).hasLabel(label.id), isFalse);

      // Setting state updates all selected comics.
      await tester.tap(find.widgetWithText(ChoiceChip, '看完'));
      await tester.pump();
      expect(manager.getMarks(c1).state, ReadingState.finished);
      expect(manager.getMarks(c2).state, ReadingState.finished);
    });
  });
}
