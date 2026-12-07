import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/tools/translations.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';

/// A download database holding one comic, as an earlier download left it.
void writeDownloadDb(String dir, {bool withComic = true}) {
  final db = sqlite3.open('$dir/download.db');
  db.execute('create table download (id text primary key, title text, '
      'subtitle text, time int, directory text, size int, json text)');
  if (withComic) {
    db.execute("insert into download values ('jm1', 'a', '', 0, 'a', 0, '{}')");
  }
  db.dispose();
}

int comicCount(String dir) {
  final db = sqlite3.open('$dir/download.db');
  final n = db.select('select count(*) as n from download').first['n'] as int;
  db.dispose();
  return n;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late String appDir;

  setUpAll(() {
    SharedPreferences.setMockInitialValues({});
    AppTranslation.translations = {};
    App.dataPath = Directory.systemTemp.createTempSync('pica_download_data').path;
  });

  tearDownAll(() => Directory(App.dataPath).deleteSync(recursive: true));

  setUp(() async {
    root = Directory.systemTemp.createTempSync('pica_download_path_test');
    appDir = '${root.path}/app/download';
    DownloadManager.defaultPathOverride = () async => appDir;
    appdata = Appdata();
  });

  tearDown(() {
    DownloadManager().dispose();
    DownloadManager.defaultPathOverride = null;
    root.deleteSync(recursive: true);
  });

  test('a missing download directory is reported, not forgotten', () async {
    final chosen = '${root.path}/sdcard/PicaComic';
    appdata.settings[22] = chosen;
    await DownloadManager().init();

    expect(DownloadManager().unavailablePath, chosen);
    expect(DownloadManager().path, appDir);
    // The setting stays, so the downloads come back once the folder does.
    expect(appdata.settings[22], chosen);
    expect(Directory(chosen).existsSync(), isFalse);
  });

  test('transfer does not overwrite download records at the target', () async {
    final target = Directory('${root.path}/old')..createSync();
    writeDownloadDb(target.path);
    Directory('${target.path}/a').createSync();
    await DownloadManager().init();
    expect(DownloadManager().path, appDir);

    final res = await DownloadManager().updatePath(target.path);
    expect(res, isNot('ok'));
    expect(comicCount(target.path), 1);
    expect(File('$appDir/download.db').existsSync(), isTrue,
        reason: 'the source must not be emptied');
  });

  test('transfer copies nested folders before emptying the source', () async {
    await DownloadManager().init();
    File('$appDir/comic/1/001.jpg').createSync(recursive: true);
    final target = Directory('${root.path}/new')..createSync();
    // An empty database from an earlier fallback may be replaced.
    writeDownloadDb(target.path, withComic: false);

    final res = await DownloadManager().updatePath(target.path);
    expect(res, 'ok');
    expect(File('${target.path}/comic/1/001.jpg').existsSync(), isTrue);
    expect(Directory('$appDir/comic').existsSync(), isFalse);
  });

  test('moving to the folder already in use keeps its files', () async {
    await DownloadManager().init();
    File('$appDir/comic/001.jpg').createSync(recursive: true);

    final res = await DownloadManager().updatePath('');
    expect(res, 'ok');
    expect(File('$appDir/comic/001.jpg').existsSync(), isTrue);
  });
}
