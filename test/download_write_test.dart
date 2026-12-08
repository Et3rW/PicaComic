import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/htmanga_network/models.dart';
import 'package:pica_comic/tools/translations.dart';

import 'support/fake_http.dart';

final _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
);

// A download writes each page under its index and leaves nothing else.
void main() {
  final http = useFakeHttp();
  late Directory root;

  setUp(() async {
    AppTranslation.translations = {};
    root = Directory.systemTemp.createTempSync('pica_download_write_test');
    App.dataPath = root.path;
    App.cachePath = '${root.path}/cache';
    DownloadManager.defaultPathOverride = () async => '${root.path}/download';
    appdata = Appdata();
    await DownloadManager().init();
  });

  tearDown(() {
    DownloadManager().dispose();
    DownloadManager.defaultPathOverride = null;
    root.deleteSync(recursive: true);
  });

  test('pages are written whole under their index', () async {
    http.file('photos-gallery-aid-404929', 'htmanga/gallery.js');
    http.on('qy0.ru', (_) => FakeResponse(_png,
        headers: const {'content-type': 'image/png'}));

    const comic = HtComicInfo('404929', 'https://t4.qy0.ru/cover.jpg', 'Sample',
        '', 3, {}, '', '', '', 0, []);
    final dm = DownloadManager();
    dm.addHtDownload(comic);
    dm.start();
    for (var i = 0; i < 200 && !dm.isExists('Ht404929'); i++) {
      await Future.delayed(const Duration(milliseconds: 50));
    }
    expect(dm.isExists('Ht404929'), isTrue);

    final dir = Directory('${dm.path}/${dm.getDirectory('Ht404929')}');
    final names = dir.listSync().map((e) => e.uri.pathSegments.last).toSet();
    expect(names, containsAll(['0.png', '1.png', '2.png', 'cover.jpg']));
    expect(names.where((n) => n.endsWith('.part')), isEmpty);
    expect(await dm.getComicLength('Ht404929'), 3);
  });
}
