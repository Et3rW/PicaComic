import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/custom_download_model.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/eh_network/eh_download_model.dart';
import 'package:pica_comic/network/eh_network/eh_models.dart';
import 'package:pica_comic/network/hitomi_network/hitomi_download_model.dart';
import 'package:pica_comic/network/hitomi_network/hitomi_models.dart';
import 'package:pica_comic/network/htmanga_network/ht_download_model.dart';
import 'package:pica_comic/network/htmanga_network/models.dart';
import 'package:pica_comic/network/jm_network/jm_download.dart';
import 'package:pica_comic/network/jm_network/jm_models.dart';
import 'package:pica_comic/network/nhentai_network/download.dart';
import 'package:pica_comic/network/picacg_network/models.dart';
import 'package:pica_comic/network/picacg_network/picacg_download_model.dart';
import 'package:pica_comic/network/rule34video/download.dart';
import 'package:pica_comic/network/rule34video/models.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';
import 'package:pica_comic/pages/reader/reading_data_source.dart';
import 'package:pica_comic/tools/translations.dart';
import 'package:sqlite3/sqlite3.dart';

// Verifies that translationComicKey / translationKey produced by
// readingDataOfDownload and comicKeyOfFavorite match what ComicReadingPage
// constructs for every source, so queued translations are reused in the reader
// without paying twice.
void main() {
  late Directory root;
  late ComicSource fakeCustomSource;

  setUpAll(() {
    AppTranslation.translations = {};
    root = Directory.systemTemp.createTempSync('pica_reading_data_source_test');
    App.dataPath = root.path;
    App.cachePath = '${root.path}/cache';
    fakeCustomSource = ComicSource.named(
      name: 'DemoSource',
      key: 'demo_src',
      filePath: '${root.path}/demo_src.js',
    );
  });

  tearDownAll(() => root.deleteSync(recursive: true));

  setUp(() async {
    final folder = root.createTempSync('dl').path;
    DownloadManager.defaultPathOverride = () async => folder;
    appdata = Appdata();
    await DownloadManager().init();
    ComicSource.sources.removeWhere((s) => s.key == fakeCustomSource.key);
    ComicSource.sources.add(fakeCustomSource);
  });

  tearDown(() {
    ComicSource.sources.removeWhere((s) => s.key == fakeCustomSource.key);
    DownloadManager().dispose();
    DownloadManager.defaultPathOverride = null;
  });

  test('Picacg download and favorite match PicacgReadingData keys', () {
    final item = ComicItem(
      Profile('', '', '', 0, 0, '', '', false, '', ''),
      'Picacg Title',
      '',
      '',
      'Author',
      '',
      const [],
      const [],
      0,
      0,
      false,
      false,
      2,
      'pica123',
      10,
      '',
      const ['Ep 1', 'Ep 2'],
      const [],
    );
    final downloaded =
        DownloadedComic(item, const ['Ep 1', 'Ep 2'], 1.0, const [0]);
    final reader = PicacgReadingData(item.title, item.id, item.eps);
    final fromDownload = readingDataOfDownload(downloaded)!;
    final fav = FavoriteItem.fromPicacg(item.toBrief());

    expect(fromDownload.translationComicKey, reader.translationComicKey);
    expect(fromDownload.translationKey(1, 0), reader.translationKey(1, 0));
    expect(comicKeyOfFavorite(fav), reader.translationComicKey);
  });

  test('EHentai download and favorite match EhReadingData keys', () {
    final gallery = Gallery.fromJson({
      'title': 'EH Title',
      'subTitle': null,
      'type': 'Doujinshi',
      'time': '2026-01-01',
      'uploader': 'uploader',
      'stars': 4.5,
      'rating': null,
      'coverPath': '',
      'tags': <String, dynamic>{},
      'favorite': false,
      'link': 'https://e-hentai.org/g/234567/abcdef1234/',
      'maxPage': '10',
      'auth': null,
    });
    final downloaded = DownloadedGallery(gallery, 1.0);
    final reader = EhReadingData(gallery);
    final fromDownload = readingDataOfDownload(downloaded)!;
    final fav = FavoriteItem.fromEhentai(gallery.toBrief());

    expect(fromDownload.translationComicKey, reader.translationComicKey);
    expect(fromDownload.translationKey(1, 3), reader.translationKey(1, 3));
    expect(comicKeyOfFavorite(fav), reader.translationComicKey);
  });

  test('JM download and favorite match JmReadingData keys', () {
    final jmComic = JmComicInfo(
      'JM Title',
      '456789',
      const ['Author'],
      '',
      0,
      0,
      const {1: '456789', 2: '456790'},
      const [],
      const [],
      const [],
      const [],
      false,
      false,
      0,
      const ['Ch 1', 'Ch 2'],
    );
    final downloaded = DownloadedJmComic(jmComic, 1.0, const [0, 1]);
    final reader = JmReadingData(
      jmComic.name,
      jmComic.id,
      jmComic.series.values.toList(),
      jmComic.epNames,
    );
    final fromDownload = readingDataOfDownload(downloaded)!;
    final fav = FavoriteItem.fromJmComic(jmComic.toBrief());

    expect(fromDownload.translationComicKey, reader.translationComicKey);
    expect(fromDownload.translationKey(2, 5), reader.translationKey(2, 5));
    expect(comicKeyOfFavorite(fav), reader.translationComicKey);
  });

  test('Hitomi download and favorite match HitomiReadingData keys', () {
    final hitomi = HitomiComic(
      '987654',
      'Hitomi Title',
      const [],
      'doujinshi',
      const [],
      'japanese',
      const [],
      const [],
      const [],
      '',
      const [],
      ['N/A'],
      '',
    );
    const link = 'https://hitomi.la/doujinshi/title-987654.html';
    final downloaded = DownloadedHitomiComic(hitomi, 1.0, link, '');
    final reader =
        HitomiReadingData(hitomi.title, hitomi.target, hitomi.files, link);
    final fromDownload = readingDataOfDownload(downloaded)!;
    final fav = FavoriteItem.fromHitomi(hitomi.toBrief(link, ''));

    expect(fromDownload.translationComicKey, reader.translationComicKey);
    expect(fromDownload.translationKey(1, 0), reader.translationKey(1, 0));
    expect(comicKeyOfFavorite(fav), reader.translationComicKey);
  });

  test('HtManga download (single & collection) and favorite match HtReadingData keys',
      () {
    const ht = HtComicInfo(
      '77777',
      '',
      'HT Title',
      '',
      10,
      {},
      '',
      '',
      '',
      0,
      [],
      chapters: {'c1': 'Vol 1', 'c2': 'Vol 2'},
    );
    final downloaded = DownloadedHtComic(ht, 1.0, const [0]);
    final reader = HtReadingData(ht.title, ht.id, eps: ht.chapters);
    final fromDownload = readingDataOfDownload(downloaded)!;
    final fav = FavoriteItem.fromHtcomic(ht.toBrief());

    expect(fromDownload.translationComicKey, reader.translationComicKey);
    expect(fromDownload.translationKey(1, 2), reader.translationKey(1, 2));
    expect(comicKeyOfFavorite(fav), reader.translationComicKey);
  });

  test('Nhentai download and favorite match NhentaiReadingData keys', () {
    final downloaded = NhentaiDownloadedComic(
      'nhentai55555',
      'NH Title',
      1.0,
      '',
      const [],
    );
    final reader = NhentaiReadingData('NH Title', '55555');
    final fromDownload = readingDataOfDownload(downloaded)!;
    final fav = FavoriteItem(
      target: '55555',
      name: 'NH Title',
      coverPath: '',
      author: '',
      type: FavoriteType.nhentai,
      tags: const [],
    );

    expect(fromDownload.translationComicKey, reader.translationComicKey);
    expect(fromDownload.translationKey(1, 4), reader.translationKey(1, 4));
    expect(comicKeyOfFavorite(fav), reader.translationComicKey);
  });

  test('Custom source download and favorite match CustomReadingData keys', () {
    final downloaded = CustomDownloadedItem(
      1.0,
      const [0, 1],
      const {'e1': 'Ep 1', 'e2': 'Ep 2'},
      'demo_src-book42',
      'Custom Title',
      'Author',
      const [],
      'demo_src',
      'DemoSource',
      '',
      'book42',
    );
    final reader = CustomReadingData(
      'book42',
      'Custom Title',
      fakeCustomSource,
      const {'e1': 'Ep 1', 'e2': 'Ep 2'},
    );
    final fromDownload = readingDataOfDownload(downloaded)!;
    final fav = FavoriteItem(
      target: 'book42',
      name: 'Custom Title',
      coverPath: '',
      author: 'Author',
      type: FavoriteType(fakeCustomSource.intKey),
      tags: const [],
    );

    expect(fromDownload.translationComicKey, reader.translationComicKey);
    expect(fromDownload.translationKey(2, 1), reader.translationKey(2, 1));
    expect(comicKeyOfFavorite(fav), reader.translationComicKey);
  });

  test('Rule34Video is rejected for both download and favorite', () {
    final video = R34Video(
      id: 'v1',
      title: 'Video',
      poster: '',
      sources: const [],
    );
    final downloaded = R34DownloadedVideo(video, '720p', 1.0);
    expect(readingDataOfDownload(downloaded), isNull);

    final fav = FavoriteItem(
      target: 'v1',
      name: 'Video',
      coverPath: '',
      author: '',
      type: FavoriteType(rule34videoKey.hashCode),
      tags: const [],
    );
    expect(isVideoFavorite(fav), isTrue);
    expect(comicKeyOfFavorite(fav), isNull);
    expect(readingDataOfFavorite(fav), throwsException);
  });

  test('downloaded comic source only lists downloaded chapters and loads locally',
      () async {
    final db = sqlite3.open('${DownloadManager().path}/download.db');
    addTearDown(db.dispose);
    final jmComic = JmComicInfo(
      'Downloaded JM',
      '88888',
      const ['Author'],
      '',
      0,
      0,
      const {1: '88888', 2: '88889', 3: '88890'},
      const [],
      const [],
      const [],
      const [],
      false,
      false,
      0,
      const ['Ch 1', 'Ch 2', 'Ch 3'],
    );
    // Only chapters index 0 (ep 1) and 2 (ep 3) are downloaded.
    final downloaded = DownloadedJmComic(jmComic, 1.0, const [0, 2]);
    db.execute('insert or replace into download values (?,?,?,?,?,?,?)', [
      downloaded.id,
      downloaded.name,
      downloaded.subTitle,
      1000,
      'jm88888_dir',
      2,
      jsonEncode(downloaded.toJson()),
    ]);
    final dir1 = Directory('${DownloadManager().path}/jm88888_dir/1')
      ..createSync(recursive: true);
    File('${dir1.path}/0.jpg').writeAsBytesSync(const [1, 2, 3]);
    final dir3 = Directory('${DownloadManager().path}/jm88888_dir/3')
      ..createSync(recursive: true);
    File('${dir3.path}/0.jpg').writeAsBytesSync(const [4, 5, 6]);
    File('${dir3.path}/1.jpg').writeAsBytesSync(const [7, 8, 9]);

    final source = await openComicTranslationSource(
        {'kind': 'download', 'id': downloaded.id});
    expect(source.comicKey, 'jm@jm88888');
    // Only downloaded chapters 1 and 3 are queued; chapter 2 is skipped.
    expect(source.chapters, [1, 3]);
    expect((await source.loadChapter(1)), hasLength(1));
    expect((await source.loadChapter(3)), hasLength(2));
  });
}
