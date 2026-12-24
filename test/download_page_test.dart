import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/pages/download_page.dart';
import 'package:pica_comic/tools/translations.dart';
import 'package:sqlite3/sqlite3.dart';

// A finished download or a deletion must not throw the reader back to the top
// of the download page, nor drop the selection or the search (#14).
void main() {
  late Directory root;
  late Database db;

  void add(int i, {int? time}) {
    db.execute('insert or replace into download values (?,?,?,?,?,?,?)', [
      'nhentai$i',
      'Comic $i.',
      '',
      time ?? i * 1000,
      'dir$i',
      1,
      jsonEncode({
        'comicID': 'nhentai$i',
        'title': 'Comic $i.',
        'size': 1.0,
        'cover': '',
        'tags': [],
      }),
    ]);
    Directory('${DownloadManager().path}/dir$i').createSync();
  }

  setUpAll(() {
    AppTranslation.translations = {};
    root = Directory.systemTemp.createTempSync('pica_download_page_test');
    App.dataPath = root.path;
    App.cachePath = '${root.path}/cache';
  });

  tearDownAll(() => root.deleteSync(recursive: true));

  setUp(() async {
    final folder = root.createTempSync('download').path;
    DownloadManager.defaultPathOverride = () async => folder;
    appdata = Appdata();
    appdata.settings[26] = '00';
    appdata.settings[44] = '0,1.0';
    await DownloadManager().init();
    db = sqlite3.open('${DownloadManager().path}/download.db');
    for (var i = 1; i <= 80; i++) {
      add(i);
    }
  });

  tearDown(() {
    db.dispose();
    DownloadManager().dispose();
    DownloadManager.defaultPathOverride = null;
  });

  Future<DownloadPageLogic> open(WidgetTester tester, {double width = 400}) async {
    tester.view.physicalSize = Size(width, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
        navigatorKey: App.navigatorKey, home: const DownloadPage()));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    return StateController.find<DownloadPageLogic>();
  }

  double topOf(WidgetTester tester, int i) =>
      tester.getTopLeft(find.byKey(ValueKey('nhentai$i'))).dy;

  Future<void> scroll(WidgetTester tester, DownloadPageLogic logic, double to) async {
    logic.scrollController.jumpTo(to);
    await tester.pump();
  }

  testWidgets('new downloads leave the comics on screen where they are',
      (tester) async {
    final logic = await open(tester);
    await scroll(tester, logic, 3000);
    final top = topOf(tester, 60);
    add(81);
    logic.reload();
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(topOf(tester, 60), top);
    expect(logic.comics.first.id, 'nhentai81');
  });

  testWidgets('with several columns, downloads add up without drifting',
      (tester) async {
    final logic = await open(tester, width: 1200);
    await scroll(tester, logic, 3000);
    final anchor = logic.comics[(3000 / 164).floor() * 2].id;
    double top() => tester.getTopLeft(find.byKey(ValueKey(anchor))).dy;
    final before = top();
    for (var i = 81; i <= 90; i++) {
      add(i);
      logic.reload();
      // Several may finish before the page is laid out again.
      if (i.isEven) await tester.pump();
    }
    expect(top(), before);
  });

  testWidgets('at the top, a new download comes into view', (tester) async {
    final logic = await open(tester);
    add(81);
    logic.reload();
    await tester.pump();
    expect(logic.scrollController.offset, 0);
    expect(find.byKey(const ValueKey('nhentai81')), findsOneWidget);
  });

  testWidgets('a comic on screen downloaded again does not take the list along',
      (tester) async {
    final logic = await open(tester);
    await scroll(tester, logic, 3000);
    // The first one under the app bar moves to the top of the list.
    final first = 80 - (3000 / 164).floor();
    final top = topOf(tester, first - 2);
    add(first, time: 999000);
    logic.reload();
    await tester.pump();
    expect(logic.comics.first.id, 'nhentai$first');
    expect(topOf(tester, first - 2), top);
  });

  testWidgets('the selection and the search survive a finished download',
      (tester) async {
    final logic = await open(tester);
    await tester.tap(find.byIcon(Icons.search));
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'comic 7');
    await tester.pump();
    expect(logic.comics, hasLength(11));
    await tester.longPress(find.byKey(const ValueKey('nhentai78')));
    await tester.pump();
    expect(logic.selectedNum, 1);

    add(700);
    add(81);
    logic.reload();
    await tester.pump();
    expect(logic.selecting, isTrue);
    expect(logic.comics, hasLength(12));
    expect(logic.selectedNum, 1);
    expect([
      for (var i = 0; i < logic.comics.length; i++)
        if (logic.selected[i]) logic.comics[i].id
    ], ['nhentai78']);

    await tester.tap(find.byIcon(Icons.close));
    await tester.pump();
    expect(find.widgetWithText(TextField, 'comic 7'), findsOneWidget);
  });

  testWidgets('deleting the selected comics keeps the place', (tester) async {
    final logic = await open(tester);
    await scroll(tester, logic, 3000);
    final top = topOf(tester, 60);
    await tester.longPress(find.byKey(const ValueKey('nhentai61')));
    await tester.pump();
    // One above, off screen.
    logic.selected[logic.comics.indexWhere((e) => e.id == 'nhentai75')] = true;
    logic.selectedNum++;
    await tester.tap(find.byType(FloatingActionButton));
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(DownloadManager().total, 78);
    expect(logic.comics, hasLength(78));
    expect(logic.selecting, isFalse);
    expect(topOf(tester, 60), closeTo(top, 164));
    expect(logic.scrollController.offset, greaterThan(2500));
  });

  test('deleting more comics than were ever shown removes them all', () async {
    final ids = [for (var i = 1; i <= 80; i++) 'nhentai$i'];
    final path = DownloadManager().path;
    await DownloadManager().delete(ids);
    await Future.delayed(const Duration(milliseconds: 300));
    expect(DownloadManager().total, 0);
    expect(Directory(path!).listSync().whereType<Directory>(), isEmpty);
  });

  testWidgets('another order starts over', (tester) async {
    final logic = await open(tester);
    await scroll(tester, logic, 3000);
    logic.refresh();
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    expect(logic.scrollController.offset, 0);
    expect(logic.comics, hasLength(80));
  });
}
