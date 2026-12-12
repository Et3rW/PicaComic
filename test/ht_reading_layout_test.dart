import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/htmanga_network/ht_download_model.dart';
import 'package:pica_comic/network/htmanga_network/models.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:pica_comic/tools/translations.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';

import 'support/fake_http.dart';

// A wnacg gallery read as a collection while its download has no chapter
// folders (or the other way round) is read online instead of failing.
void main() {
  final http = useFakeHttp();
  late Directory root;

  setUpAll(() {
    SharedPreferences.setMockInitialValues({});
    AppTranslation.translations = {};
    App.dataPath = Directory.systemTemp.createTempSync('pica_ht_layout').path;
  });

  tearDownAll(() => Directory(App.dataPath).deleteSync(recursive: true));

  setUp(() async {
    root = Directory.systemTemp.createTempSync('pica_ht_layout_test');
    final dir = '${root.path}/download';
    Directory('$dir/flat').createSync(recursive: true);
    File('$dir/flat/0.jpg').createSync();
    Directory('$dir/chaptered/1').createSync(recursive: true);
    File('$dir/chaptered/1/0.jpg').createSync();
    // Only the second chapter was downloaded.
    Directory('$dir/second/2').createSync(recursive: true);
    File('$dir/second/2/0.jpg').createSync();
    final db = sqlite3.open('$dir/download.db');
    db.execute('create table download (id text primary key, title text, '
        'subtitle text, time int, directory text, size int, json text)');
    db.execute("insert into download values ('Ht1', 'a', '', 0, 'flat', 0, '{}')");
    db.execute(
        "insert into download values ('Ht2', 'b', '', 0, 'chaptered', 0, '{}')");
    db.execute(
        "insert into download values ('Ht3', 'c', '', 0, 'second', 0, '{}')");
    db.dispose();
    DownloadManager.defaultPathOverride = () async => dir;
    appdata = Appdata();
    await DownloadManager().init();
  });

  tearDown(() {
    DownloadManager().dispose();
    DownloadManager.defaultPathOverride = null;
    root.deleteSync(recursive: true);
  });

  test('a flat download is not read as chapters', () {
    final asCollection = HtReadingData('a', '1', eps: {'11': 'ep 1'})
      ..downloadedEps = [0];
    expect(asCollection.checkEpDownloaded(1), isFalse);
    final asGallery = HtReadingData('a', '1');
    expect(asGallery.checkEpDownloaded(1), isTrue);
  });

  test('a chaptered download is not read as one gallery', () {
    final asCollection = HtReadingData('b', '2', eps: {'21': 'ep 1'})
      ..downloadedEps = [0];
    expect(asCollection.checkEpDownloaded(1), isTrue);
    final asGallery = HtReadingData('b', '2');
    expect(asGallery.checkEpDownloaded(1), isFalse);
  });

  test('a collection without its first chapter reads the others', () {
    final data = HtReadingData('c', '3', eps: {'31': 'ep 1', '32': 'ep 2'})
      ..downloadedEps = [1];
    expect(data.checkEpDownloaded(2), isTrue);
    expect(data.checkEpDownloaded(1), isFalse);
  });

  test('chapters downloaded after a flat download do not claim chapter 1',
      () async {
    const flat = HtComicInfo('9', '', 'd', '', 3, {}, '', '', '', 0, []);
    final dm = DownloadManager();
    expect(dm.addRecoveredDownload(DownloadedHtComic(flat, 1.0), 'd'), isTrue);
    Directory('${dm.path}/d').createSync();

    const collection = HtComicInfo('9', '', 'd', '', 3, {}, '', '', '', 0, [],
        chapters: {'91': 'ep 1', '92': 'ep 2'});
    final task = DownloadingHtComic(
        collection, () {}, () {}, () async {}, 'Ht9',
        downloadEps: [1])
      ..directory = 'd';
    final item = await task.toDownloadedItem();
    expect(item.downloadedEps, [1]);
  });

  test('chapters that moved since the download are not read from disk',
      () async {
    const before = HtComicInfo('7', '', 'e', '', 3, {}, '', '', '', 0, [],
        chapters: {'71': 'A', '72': 'B', '73': 'C'});
    final record = DownloadedHtComic(before, 1.0, [0, 1, 2]);
    // The site removed B: C is now second, where B's folder is.
    expect(stillDownloadedChapters(record, {'71': 'A', '73': 'C'}), [0]);
    // A chapter added at the end keeps the others in place.
    expect(stillDownloadedChapters(record, {...before.chapters!, '74': 'D'}),
        [0, 1, 2]);

    final dm = DownloadManager();
    expect(dm.addRecoveredDownload(record, 'e'), isTrue);
    for (final ep in [1, 2, 3]) {
      Directory('${dm.path}/e/$ep').createSync(recursive: true);
    }
    final data = HtReadingData('e', '7', eps: {'71': 'A', '73': 'C'});
    expect(await data.loadDownloadedEps(), [0]);

    const after = HtComicInfo('7', '', 'e', '', 2, {}, '', '', '', 0, [],
        chapters: {'71': 'A', '73': 'C'});
    final task = DownloadingHtComic(after, () {}, () {}, () async {}, 'Ht7',
        downloadEps: [1])
      ..directory = 'e';
    expect((await task.toDownloadedItem()).downloadedEps, [0, 1]);
    // The third folder held C, which moved: the new record drops it.
    expect(Directory('${dm.path}/e/3').existsSync(), isFalse);
    expect(Directory('${dm.path}/e/1').existsSync(), isTrue);
  });

  test('a chapter downloaded again where another one was starts clean',
      () async {
    const before = HtComicInfo('8', '', 'f', '', 2, {}, '', '', '', 0, [],
        chapters: {'81': 'A', '82': 'B'});
    final dm = DownloadManager();
    expect(dm.addRecoveredDownload(DownloadedHtComic(before, 1.0, [0, 1]), 'f'),
        isTrue);
    for (final p in ['1/0.jpg', '1/1.jpg', '2/0.jpg']) {
      File('${dm.path}/f/$p').createSync(recursive: true);
    }

    // A new chapter was put first: B stays second, A's place now holds N.
    const after = HtComicInfo('8', '', 'f', '', 3, {}, '', '', '', 0, [],
        chapters: {'80': 'N', '82': 'B', '83': 'C'});
    http.file('photos-gallery-aid-80', 'htmanga/gallery.js');
    http.file('photos-gallery-aid-82', 'htmanga/gallery.js');
    final task = DownloadingHtComic(after, () {}, () {}, () async {}, 'Ht8',
        downloadEps: [0, 1])
      ..directory = 'f';
    // Fetching the links alone deletes nothing: the task may still be
    // paused or cancelled.
    final links = await task.getLinks();
    expect(Directory('${dm.path}/f/1').existsSync(), isTrue);
    // As start() does once the task is still running.
    await task.onLinksReady(links);
    expect(Directory('${dm.path}/f/1').existsSync(), isFalse);
    expect(File('${dm.path}/f/2/0.jpg').existsSync(), isTrue);
    // The record no longer lists the folder that was cleared.
    expect((await dm.getComicOrNull('Ht8'))!.downloadedEps, [1]);
  });
}
