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
    // As the settings page does before moving.
    appdata.settings[22] = target.path;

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

  test('transfer into a folder inside the current one is refused', () async {
    await DownloadManager().init();
    File('$appDir/comic/001.jpg').createSync(recursive: true);
    final inside = Directory('$appDir/sub')..createSync();

    final res = await DownloadManager().updatePath(inside.path);
    expect(res, isNot('ok'));
    expect(File('$appDir/comic/001.jpg').existsSync(), isTrue);
    expect(Directory('${inside.path}/comic').existsSync(), isFalse);
  });

  test('the same folder spelled with a trailing slash or a link is kept',
      () async {
    await DownloadManager().init();
    File('$appDir/comic/001.jpg').createSync(recursive: true);

    expect(await DownloadManager().updatePath('$appDir/'), 'ok');
    expect(File('$appDir/comic/001.jpg').existsSync(), isTrue);

    final link = Link('${root.path}/link')..createSync(appDir);
    expect(await DownloadManager().updatePath(link.path), 'ok');
    expect(File('$appDir/comic/001.jpg').existsSync(), isTrue);
  });

  test('a new folder under a link into the current one is refused', () async {
    await DownloadManager().init();
    File('$appDir/comic/001.jpg').createSync(recursive: true);
    final link = Link('${root.path}/link')..createSync(appDir);

    final res = await DownloadManager().updatePath('${link.path}/sub');
    expect(res, isNot('ok'));
    expect(File('$appDir/comic/001.jpg').existsSync(), isTrue);
  });

  test('after a move the records open from the new folder', () async {
    Directory(appDir).createSync(recursive: true);
    writeDownloadDb(appDir);
    await DownloadManager().init();
    expect(DownloadManager().isExists('jm1'), isTrue);

    final target = '${root.path}/moved';
    Directory(target).createSync();
    // The settings page stores the new path before moving.
    appdata.settings[22] = target;
    expect(await DownloadManager().updatePath(target), 'ok');
    expect(DownloadManager().path, target);
    expect(DownloadManager().isExists('jm1'), isTrue);
    expect(File('$appDir/download.db').existsSync(), isFalse);
  });

  test('a folder that cannot be read is refused, moved or not', () async {
    await DownloadManager().init();
    final missing = '${root.path}/missing';
    expect(await DownloadManager().updatePath(missing, transform: false),
        isNot('ok'));
    expect(await DownloadManager().updatePath(missing), isNot('ok'));
    expect(DownloadManager().path, appDir);
  });

  test('a new folder several levels under a link into the current one is '
      'refused', () async {
    await DownloadManager().init();
    File('$appDir/comic/001.jpg').createSync(recursive: true);
    final link = Link('${root.path}/link')..createSync(appDir);
    final other = Directory('${root.path}/other')..createSync();

    final current = Directory(appDir);
    for (final p in ['${link.path}/a/b', '${other.path}/../link/a/b']) {
      expect(DownloadManager.isInsideForTest(Directory(p), current), isTrue,
          reason: p);
    }
    expect(
        DownloadManager.isInsideForTest(
            Directory('${link.path}/../other/a'), current),
        isFalse);
  });

  test('a move that fails halfway can be tried again', () async {
    Directory(appDir).createSync(recursive: true);
    writeDownloadDb(appDir);
    await DownloadManager().init();
    File('$appDir/a/001.jpg').createSync(recursive: true);
    File('$appDir/b/001.jpg').createSync(recursive: true);
    final target = Directory('${root.path}/half')..createSync();
    // A file where a comic folder should go makes the copy fail, after the
    // other comic may have been copied.
    final blocker = File('${target.path}/b')..createSync();
    appdata.settings[22] = target.path;

    expect(await DownloadManager().updatePath(target.path), isNot('ok'));
    expect(File('${target.path}/download.db').existsSync(), isFalse);
    // What was copied is taken back, so the retry is not refused.
    expect(Directory('${target.path}/a').existsSync(), isFalse);
    expect(DownloadManager().path, appDir);
    expect(DownloadManager().isExists('jm1'), isTrue);

    blocker.deleteSync();
    expect(await DownloadManager().updatePath(target.path), 'ok');
    expect(DownloadManager().path, target.path);
    expect(DownloadManager().isExists('jm1'), isTrue);
    expect(File('${target.path}/a/001.jpg').existsSync(), isTrue);
  });

  test('transfer into a folder that holds the current one is refused',
      () async {
    await DownloadManager().init();
    // A comic named like the download folder itself.
    File('$appDir/download/001.jpg').createSync(recursive: true);

    final res = await DownloadManager().updatePath('${root.path}/app');
    expect(res, isNot('ok'));
    expect(File('$appDir/download/001.jpg').existsSync(), isTrue);
  });

  test('a folder that cannot be opened leaves the current one in use',
      () async {
    Directory(appDir).createSync(recursive: true);
    writeDownloadDb(appDir);
    await DownloadManager().init();
    final broken = Directory('${root.path}/broken')..createSync();
    File('${broken.path}/download.db').writeAsStringSync('not a database');
    appdata.settings[22] = broken.path;

    final res =
        await DownloadManager().updatePath(broken.path, transform: false);
    expect(res, isNot('ok'));
    expect(DownloadManager().path, appDir);
    expect(DownloadManager().isExists('jm1'), isTrue);
  });

  test('the new folder is remembered before the old one is emptied',
      () async {
    await DownloadManager().init();
    final target = Directory('${root.path}/kept')..createSync();
    appdata.settings[22] = target.path;
    expect(await DownloadManager().updatePath(target.path), 'ok');
    final saved = File('${App.dataPath}/settings').readAsStringSync();
    expect(saved, contains(target.path));
  });

  test('a failed move keeps the warning that the chosen folder is missing',
      () async {
    final chosen = '${root.path}/sdcard/PicaComic';
    appdata.settings[22] = chosen;
    await DownloadManager().init();
    expect(DownloadManager().unavailablePath, chosen);

    final broken = Directory('${root.path}/broken2')..createSync();
    File('${broken.path}/download.db').writeAsStringSync('not a database');
    appdata.settings[22] = broken.path;
    expect(await DownloadManager().updatePath(broken.path, transform: false),
        isNot('ok'));
    expect(DownloadManager().unavailablePath, chosen);
    expect(DownloadManager().path, appDir);
  });

  test('transfer onto a folder holding a comic of the same name is refused',
      () async {
    await DownloadManager().init();
    File('$appDir/a/001.jpg')
      ..createSync(recursive: true)
      ..writeAsStringSync('new');
    final target = Directory('${root.path}/lost')..createSync();
    // A folder whose records were lost, as in issue #10.
    File('${target.path}/a/001.jpg')
      ..createSync(recursive: true)
      ..writeAsStringSync('old');
    appdata.settings[22] = target.path;

    expect(await DownloadManager().updatePath(target.path), isNot('ok'));
    expect(File('${target.path}/a/001.jpg').readAsStringSync(), 'old');
    expect(File('$appDir/a/001.jpg').existsSync(), isTrue);
  });

  test('a namesake folder differing in case is refused too', () async {
    await DownloadManager().init();
    File('$appDir/MyComic/0.jpg').createSync(recursive: true);
    final target = Directory('${root.path}/cased')..createSync();
    final theirs = Directory('${target.path}/mycomic')..createSync();
    File('${theirs.path}/0.jpg').writeAsStringSync('theirs');
    appdata.settings[22] = target.path;

    expect(await DownloadManager().updatePath(target.path), isNot('ok'));
    expect(File('${theirs.path}/0.jpg').readAsStringSync(), 'theirs');
  });

  test('a failed move keeps folders that were in the target before',
      () async {
    await DownloadManager().init();
    File('$appDir/a/0.jpg').createSync(recursive: true);
    File('$appDir/b/0.jpg').createSync(recursive: true);
    final target = Directory('${root.path}/kept2')..createSync();
    File('${target.path}/x/0.jpg').createSync(recursive: true);
    File('${target.path}/b').createSync();
    appdata.settings[22] = target.path;

    expect(await DownloadManager().updatePath(target.path), isNot('ok'));
    expect(File('${target.path}/x/0.jpg').existsSync(), isTrue);
    expect(Directory('${target.path}/a').existsSync(), isFalse);
  });

  test('a folder used by a record is found whatever its case', () async {
    Directory(appDir).createSync(recursive: true);
    writeDownloadDb(appDir);
    await DownloadManager().init();
    expect(DownloadManager().isDirectoryReferenced('a'), isTrue);
    expect(DownloadManager().isDirectoryReferenced('A'), isTrue);
    expect(DownloadManager().isDirectoryReferenced('b'), isFalse);
  });

  test('a chosen folder that lists but cannot be opened falls back at start',
      () async {
    final broken = Directory('${root.path}/readonly')..createSync();
    File('${broken.path}/download.db').writeAsStringSync('not a database');
    appdata.settings[22] = broken.path;

    await DownloadManager().init();
    expect(DownloadManager().path, appDir);
    expect(DownloadManager().unavailablePath, broken.path);
    expect(DownloadManager().isExists('jm1'), isFalse);
  });

  test('the setting changes only once the new folder is in use', () async {
    Directory(appDir).createSync(recursive: true);
    writeDownloadDb(appDir);
    await DownloadManager().init();
    final broken = Directory('${root.path}/broken')..createSync();
    File('${broken.path}/download.db').writeAsStringSync('not a database');

    // Whatever saves the settings meanwhile must not save the new path.
    final failing =
        DownloadManager().updatePath(broken.path, transform: false);
    final seen = <String>{};
    var done = false;
    failing.whenComplete(() => done = true);
    while (!done) {
      seen.add(appdata.settings[22]);
      await Future<void>.delayed(Duration.zero);
    }
    expect(await failing, isNot('ok'));
    expect(seen, {''});
    expect(appdata.settings[22], '');
    expect(DownloadManager().path, appDir);
    expect(DownloadManager().isExists('jm1'), isTrue);

    final target = Directory('${root.path}/fresh')..createSync();
    expect(await DownloadManager().updatePath(target.path), 'ok');
    expect(appdata.settings[22], target.path);
    expect(DownloadManager().path, target.path);
    expect(File('${App.dataPath}/settings').readAsStringSync(),
        contains(target.path));
  });

  test('a queue waiting in the target is kept by a move', () async {
    await DownloadManager().init();
    final target = Directory('${root.path}/queued')..createSync();
    // Marked, so a copy of the empty queue here would show.
    final queue = File('${target.path}/newDownload.json')
      ..writeAsStringSync('{"downloading":[],"mark":"theirs"}');
    appdata.settings[22] = target.path;

    expect(await DownloadManager().updatePath(target.path), 'ok');
    expect(queue.readAsStringSync(), contains('"mark":"theirs"'));
  });

  test('a Windows network path keeps its share when checking nesting', () {
    final share = Directory('//nas/comics/dl');
    expect(DownloadManager.isInsideForTest(Directory('//nas/comics/dl/sub'), share),
        isTrue);
    expect(
        DownloadManager.isInsideForTest(
            Directory('//nas/comics/dl/../../x'), share),
        isFalse);
  });

  test('the root is not inside itself', () {
    expect(DownloadManager.isInsideForTest(Directory('/'), Directory('/')),
        isFalse);
  });
}
