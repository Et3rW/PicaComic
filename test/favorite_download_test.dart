import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/favorite_download.dart';
import 'package:pica_comic/tools/translations.dart';

import 'support/fake_http.dart';

// A favorite in the queue first loads its comic, then puts the real task in
// its place. When it is paused or moved meanwhile, it must leave alone
// whatever stands at the front of the queue by then.
void main() {
  final http = useFakeHttp();
  late Directory root;
  late Completer<void> answer;

  setUpAll(() {
    AppTranslation.translations = {};
    root = Directory.systemTemp.createTempSync('pica_favorite_download_test');
    App.dataPath = root.path;
    App.cachePath = '${root.path}/cache';
  });

  tearDownAll(() => root.deleteSync(recursive: true));

  setUp(() async {
    final folder = root.createTempSync('download').path;
    DownloadManager.defaultPathOverride = () async => folder;
    appdata = Appdata();
    answer = Completer();
    // Only the first comic answers; the others keep loading.
    http.on('photos-index-page-1-aid', (request) async {
      if (!request.uri.path.endsWith('-1.html')) await Completer().future;
      await answer.future;
      return FakeResponse(fixture('htmanga/info.html'));
    });
    await DownloadManager().init();
  });

  tearDown(() {
    DownloadManager().dispose();
    DownloadManager.defaultPathOverride = null;
  });

  FavoriteItem favorite(String id) => FavoriteItem(
      target: id,
      name: 'Comic $id',
      coverPath: '',
      author: '',
      type: FavoriteType.htManga,
      tags: const []);

  Future<void> settle() => Future.delayed(const Duration(milliseconds: 100));

  test('the real task takes the place of the favorite', () async {
    final dm = DownloadManager();
    dm.addFavoriteDownload(favorite('1'));
    dm.addFavoriteDownload(favorite('2'));
    answer.complete();
    await settle();
    expect(dm.downloading.first, isNot(isA<FavoriteDownloading>()));
    expect([for (final task in dm.downloading) task.id], ['Ht1', 'Ht2']);
  });

  test('paused while loading, it stays paused', () async {
    final dm = DownloadManager();
    dm.addFavoriteDownload(favorite('1'));
    await settle();
    dm.pause();
    answer.complete();
    await settle();
    expect(dm.isDownloading, isFalse);
    expect(dm.downloading.single, isA<FavoriteDownloading>());
  });

  test('another task moved to the front is not lost', () async {
    final dm = DownloadManager();
    dm.addFavoriteDownload(favorite('1'));
    dm.addFavoriteDownload(favorite('2'));
    dm.addFavoriteDownload(favorite('3'));
    await settle();
    dm.moveToFirst(dm.downloading.last);
    answer.complete();
    await settle();
    expect([for (final task in dm.downloading) task.id], ['Ht3', 'Ht1', 'Ht2']);
    expect(dm.downloading, everyElement(isA<FavoriteDownloading>()));
  });

  test('cancelled while loading, it does not take the next one along',
      () async {
    final dm = DownloadManager();
    dm.addFavoriteDownload(favorite('1'));
    dm.addFavoriteDownload(favorite('2'));
    await settle();
    dm.cancel('Ht1');
    answer.complete();
    await settle();
    expect([for (final task in dm.downloading) task.id], ['Ht2']);
    expect(dm.downloading.single, isA<FavoriteDownloading>());
  });
}
