import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/foundation/page_translation/model_store.dart';
import 'package:pica_comic/foundation/page_translation/page_translation_service.dart';
import 'package:pica_comic/foundation/page_translation/translation_backup.dart';
import 'package:pica_comic/foundation/page_translation/translation_settings.dart';
import 'package:pica_comic/foundation/page_translation/translation_store.dart';
import 'package:pica_comic/foundation/page_translation/translator.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/htmanga_network/ht_download_model.dart';
import 'package:pica_comic/network/htmanga_network/models.dart';
import 'package:pica_comic/pages/settings/settings_page.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:pica_comic/tools/translations.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Minimal standard ZIP (method 0 / STORE) backend for tests so backup tests
/// run under `flutter test` without needing the native `zip_flutter` library.
class _PureDartZipBackend implements UserDataZipBackend {
  const _PureDartZipBackend();

  @override
  UserDataZipWriter openWrite(String zipPath) => _PureDartZipWriter(zipPath);

  @override
  UserDataZipReader openRead(String zipPath) => _PureDartZipReader(zipPath);

  @override
  void extractAll(String zipPath, String destinationDir) {
    final reader = openRead(zipPath);
    try {
      for (final entry in reader.getAllEntries()) {
        if (entry.isDir) {
          Directory('$destinationDir/${entry.name}').createSync(recursive: true);
        } else {
          entry.extractToFile('$destinationDir/${entry.name}');
        }
      }
    } finally {
      reader.close();
    }
  }
}

class _ZipEntryRecord {
  _ZipEntryRecord(this.name, this.data, this.crc, this.localHeaderOffset);

  final String name;
  final Uint8List data;
  final int crc;
  final int localHeaderOffset;
}

int _crc32(Uint8List bytes) {
  var crc = 0xFFFFFFFF;
  for (final b in bytes) {
    crc ^= b;
    for (var i = 0; i < 8; i++) {
      crc = (crc & 1) != 0 ? (crc >>> 1) ^ 0xEDB88320 : (crc >>> 1);
    }
  }
  return crc ^ 0xFFFFFFFF;
}

class _PureDartZipWriter implements UserDataZipWriter {
  _PureDartZipWriter(this._zipPath);

  final String _zipPath;
  final _builder = BytesBuilder(copy: false);
  final _records = <_ZipEntryRecord>[];

  void _writeUint16(BytesBuilder b, int v) =>
      b.add([v & 0xFF, (v >> 8) & 0xFF]);

  void _writeUint32(BytesBuilder b, int v) => b.add([
        v & 0xFF,
        (v >> 8) & 0xFF,
        (v >> 16) & 0xFF,
        (v >> 24) & 0xFF,
      ]);

  @override
  void addFile(String entryName, String sourcePath) {
    addBytes(entryName, File(sourcePath).readAsBytesSync());
  }

  @override
  void addBytes(String entryName, Uint8List bytes) {
    final nameBytes = Uint8List.fromList(utf8.encode(entryName));
    final crc = _crc32(bytes);
    final offset = _builder.length;

    // Local file header.
    _writeUint32(_builder, 0x04034b50);
    _writeUint16(_builder, 20); // version needed
    _writeUint16(_builder, 0x0800); // UTF-8 filename flag
    _writeUint16(_builder, 0); // compression method: STORE
    _writeUint16(_builder, 0); // mod time
    _writeUint16(_builder, 0); // mod date
    _writeUint32(_builder, crc);
    _writeUint32(_builder, bytes.length);
    _writeUint32(_builder, bytes.length);
    _writeUint16(_builder, nameBytes.length);
    _writeUint16(_builder, 0); // extra len
    _builder.add(nameBytes);
    _builder.add(bytes);

    _records.add(_ZipEntryRecord(entryName, bytes, crc, offset));
  }

  @override
  void close() {
    final cdOffset = _builder.length;
    for (final r in _records) {
      final nameBytes = Uint8List.fromList(utf8.encode(r.name));
      _writeUint32(_builder, 0x02014b50);
      _writeUint16(_builder, 20); // version made by
      _writeUint16(_builder, 20); // version needed
      _writeUint16(_builder, 0x0800); // UTF-8
      _writeUint16(_builder, 0); // STORE
      _writeUint16(_builder, 0);
      _writeUint16(_builder, 0);
      _writeUint32(_builder, r.crc);
      _writeUint32(_builder, r.data.length);
      _writeUint32(_builder, r.data.length);
      _writeUint16(_builder, nameBytes.length);
      _writeUint16(_builder, 0); // extra len
      _writeUint16(_builder, 0); // comment len
      _writeUint16(_builder, 0); // disk start
      _writeUint16(_builder, 0); // internal attr
      _writeUint32(_builder, 0); // external attr
      _writeUint32(_builder, r.localHeaderOffset);
      _builder.add(nameBytes);
    }
    final cdSize = _builder.length - cdOffset;

    // End of central directory record.
    _writeUint32(_builder, 0x06054b50);
    _writeUint16(_builder, 0);
    _writeUint16(_builder, 0);
    _writeUint16(_builder, _records.length);
    _writeUint16(_builder, _records.length);
    _writeUint32(_builder, cdSize);
    _writeUint32(_builder, cdOffset);
    _writeUint16(_builder, 0);

    final file = File(_zipPath);
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(_builder.takeBytes());
  }
}

class _PureDartZipEntry implements UserDataZipEntry {
  _PureDartZipEntry(this.name, this._data);

  @override
  final String name;

  final Uint8List _data;

  @override
  bool get isDir => name.endsWith('/');

  @override
  int get size => _data.length;

  @override
  Uint8List readBytes() => Uint8List.fromList(_data);

  @override
  void extractToFile(String path) {
    final f = File(path);
    f.parent.createSync(recursive: true);
    f.writeAsBytesSync(_data);
  }
}

class _PureDartZipReader implements UserDataZipReader {
  _PureDartZipReader(String zipPath) {
    final bytes = File(zipPath).readAsBytesSync();
    final bd = ByteData.sublistView(bytes);
    // Find EOCD signature 0x06054b50 from the end.
    var eocd = -1;
    for (var i = bytes.length - 22; i >= 0; i--) {
      if (bd.getUint32(i, Endian.little) == 0x06054b50) {
        eocd = i;
        break;
      }
    }
    if (eocd < 0) {
      throw const FormatException('Not a valid ZIP archive');
    }
    final entryCount = bd.getUint16(eocd + 10, Endian.little);
    var offset = bd.getUint32(eocd + 16, Endian.little);
    for (var i = 0; i < entryCount; i++) {
      if (bd.getUint32(offset, Endian.little) != 0x02014b50) {
        throw const FormatException('Corrupt central directory');
      }
      final method = bd.getUint16(offset + 10, Endian.little);
      final compSize = bd.getUint32(offset + 20, Endian.little);
      final nameLen = bd.getUint16(offset + 28, Endian.little);
      final extraLen = bd.getUint16(offset + 30, Endian.little);
      final commentLen = bd.getUint16(offset + 32, Endian.little);
      final localOffset = bd.getUint32(offset + 42, Endian.little);
      final name = utf8.decode(bytes.sublist(offset + 46, offset + 46 + nameLen));

      final localNameLen = bd.getUint16(localOffset + 26, Endian.little);
      final localExtraLen = bd.getUint16(localOffset + 28, Endian.little);
      final dataStart = localOffset + 30 + localNameLen + localExtraLen;
      final raw = bytes.sublist(dataStart, dataStart + compSize);
      final data = method == 0
          ? Uint8List.fromList(raw)
          : Uint8List.fromList(ZLibCodec(raw: true).decode(raw));
      _entries.add(_PureDartZipEntry(name, data));

      offset += 46 + nameLen + extraLen + commentLen;
    }
  }

  final _entries = <_PureDartZipEntry>[];

  @override
  List<UserDataZipEntry> getAllEntries() => List.unmodifiable(_entries);

  @override
  void close() {}
}

Map<String, Uint8List> _readZipMap(String zipPath) {
  final reader = const _PureDartZipBackend().openRead(zipPath);
  try {
    return {
      for (final e in reader.getAllEntries())
        if (!e.isDir) e.name: e.readBytes(),
    };
  } finally {
    reader.close();
  }
}

/// Fails while unpacking, as when the disk is full.
class _FailingZipBackend extends _PureDartZipBackend {
  const _FailingZipBackend();

  @override
  void extractAll(String zipPath, String destinationDir) =>
      throw const FileSystemException('No space left on device');
}

void _writeRawZip(String zipPath, Map<String, Object> entries) {
  final writer = const _PureDartZipBackend().openWrite(zipPath);
  try {
    for (final entry in entries.entries) {
      final value = entry.value;
      if (value is Uint8List) {
        writer.addBytes(entry.key, value);
      } else if (value is String) {
        writer.addBytes(entry.key, Uint8List.fromList(utf8.encode(value)));
      } else if (value is File) {
        writer.addFile(entry.key, value.path);
      }
    }
  } finally {
    writer.close();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late Directory dataDir;
  late Directory cacheDir;
  late Directory downloadDir;
  late Directory archivesDir;
  late List<String> baselineSettings;
  var comicSourceReloadCount = 0;

  const claude = TranslatorProvider(
    id: 'p1',
    name: 'Claude',
    kind: TranslatorKind.anthropic,
    url: 'https://api.anthropic.com',
    key: 'sk-ant-secret',
    model: 'claude-3-5-sonnet',
  );

  Future<void> resetLocalState() async {
    LocalFavoritesManager().close();
    SingleInstanceCookieJar.instance?.dispose();
    SingleInstanceCookieJar.instance = null;
    DownloadManager().dispose();
    PageTranslationService.instance.store.close();

    // Reset data directory contents while keeping App.dataPath valid.
    for (final entity in dataDir.listSync()) {
      entity.deleteSync(recursive: true);
    }
    for (final entity in cacheDir.listSync()) {
      entity.deleteSync(recursive: true);
    }
    if (downloadDir.existsSync()) {
      downloadDir.deleteSync(recursive: true);
    }
    downloadDir.createSync(recursive: true);

    appdata = Appdata();
    appdata.settings = List<String>.from(baselineSettings);
    appdata.settings[22] = downloadDir.path;
    appdata.settings[45] = '';
    appdata.settings[46] = '0';
    appdata.blockingKeyword = [];
    appdata.favoriteTags = {};

    SingleInstanceCookieJar('${dataDir.path}/cookies.db');
    await LocalFavoritesManager().init();
    HistoryManager.cache = null;
    await HistoryManager().init();
    await DownloadManager().init();

    TranslationSettings.instance =
        TranslationSettings(File('${dataDir.path}/page_translation.json'));
    PageTranslationService.instance = PageTranslationService(
      settings: TranslationSettings.instance,
      models: ModelStore('${dataDir.path}/translation_models'),
      store: TranslationStore('${dataDir.path}/page_translation.db'),
    );
    comicSourceReloadCount = 0;
  }

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    AppTranslation.translations = {};

    root = Directory.systemTemp.createTempSync('pica_user_data_cat_test_');
    dataDir = Directory('${root.path}/data')..createSync(recursive: true);
    cacheDir = Directory('${root.path}/cache')..createSync(recursive: true);
    downloadDir = Directory('${root.path}/download')..createSync(recursive: true);
    archivesDir = Directory('${root.path}/archives')..createSync(recursive: true);

    App.dataPath = dataDir.path;
    App.cachePath = cacheDir.path;
    baselineSettings = List<String>.from(Appdata().settings);

    userDataZipBackendOverride = const _PureDartZipBackend();
    reloadComicSourcesOverride = () async {
      comicSourceReloadCount++;
    };

    // Initial bootstrap before resetLocalState closes stores in setUp.
    SingleInstanceCookieJar('${dataDir.path}/cookies.db');
    await LocalFavoritesManager().init();
    await HistoryManager().init();
    appdata.settings[22] = downloadDir.path;
    await DownloadManager().init();
    TranslationSettings.instance =
        TranslationSettings(File('${dataDir.path}/page_translation.json'));
    PageTranslationService.instance = PageTranslationService(
      settings: TranslationSettings.instance,
      models: ModelStore('${dataDir.path}/translation_models'),
      store: TranslationStore('${dataDir.path}/page_translation.db'),
    );
  });

  setUp(() async {
    await resetLocalState();
  });

  tearDownAll(() {
    userDataZipBackendOverride = null;
    reloadComicSourcesOverride = null;
    LocalFavoritesManager().close();
    SingleInstanceCookieJar.instance?.dispose();
    SingleInstanceCookieJar.instance = null;
    DownloadManager().dispose();
    PageTranslationService.instance.store.close();
    if (root.existsSync()) {
      root.deleteSync(recursive: true);
    }
  });

  Future<void> seedRichLocalData({
    String syncConfig = 'https://dav.example.com;alice;pw123;/pica;0',
    String version = '500',
  }) async {
    // Seed DBs first while syncConfig is empty so saveData hooks are no-ops.
    appdata.settings[45] = '';
    appdata.settings[0] = '0';
    appdata.settings[27] = '3';
    appdata.blockingKeyword = ['nsfw-block'];
    appdata.favoriteTags = {'favorite-tag'};

    LocalFavoritesManager().createFolder('FavA');
    LocalFavoritesManager().addComic(
      'FavA',
      FavoriteItem(
        target: 'comic-1',
        name: 'Comic One',
        author: 'Auth',
        type: FavoriteType.nhentai,
        tags: const ['tagA'],
        coverPath: 'https://example.com/1.png',
      ),
    );

    await HistoryManager().addHistory(
      History(
        HistoryType.nhentai,
        DateTime.fromMillisecondsSinceEpoch(1700000000000),
        'Hist One',
        'Sub',
        'https://example.com/h1.png',
        1,
        5,
        'hist-1',
      ),
    );
    ImageFavoriteManager.add(
      const ImageFavorite('hist-1', 'cover.jpg', 'Hist One', 1, 2, {}),
    );

    SingleInstanceCookieJar.instance!.saveFromResponse(
      Uri.parse('https://example.com/'),
      [Cookie('session', 'tok-source')..domain = 'example.com'],
    );

    final comicSourceDir = Directory('${dataDir.path}/comic_source')
      ..createSync(recursive: true);
    File('${comicSourceDir.path}/src_a.js')
        .writeAsStringSync('class SourceA {}');

    TranslationSettings.instance
      ..saveProvider(claude)
      ..setTarget('en')
      ..setPrompt('Keep it short.');
    PageTranslationService.instance.store
        .put('page-1', StoredPage(800, 1200, const []));

    File('${downloadDir.path}/comic_dl/1/0.jpg')
      ..createSync(recursive: true)
      ..writeAsBytesSync([1, 2, 3, 4]);

    appdata.settings[45] = syncConfig;
    appdata.settings[46] = version;
  }

  group('Export subset & manifest', () {
    test(
        'exporting a subset writes only those files and manifest; blanks settings[45] while keeping [46] and leaves out keys',
        () async {
      await seedRichLocalData();
      final outPath = '${archivesDir.path}/subset.picadata';

      await exportDataToFile(
        outPath,
        categories: {
          UserDataCategory.settings,
          UserDataCategory.history,
          UserDataCategory.translationSettings,
        },
      );

      final entries = _readZipMap(outPath);
      expect(
        entries.keys.toSet(),
        equals({
          'appdata',
          'history.db',
          TranslationBackup.settingsFile,
          userDataManifestFile,
        }),
      );

      // Live settings[45] must not be mutated.
      expect(
        appdata.settings[45],
        'https://dav.example.com;alice;pw123;/pica;0',
      );

      // Exported appdata blanks settings[45] and keeps settings[46].
      final exportedAppdata = jsonDecode(utf8.decode(entries['appdata']!));
      expect(exportedAppdata['settings'][45], '');
      expect(exportedAppdata['settings'][46], '500');
      expect(exportedAppdata['settings'][27], '3');

      // Translation JSON omits API key.
      final exportedTrans =
          utf8.decode(entries[TranslationBackup.settingsFile]!);
      expect(exportedTrans, isNot(contains('sk-ant-secret')));
      expect(jsonDecode(exportedTrans)['target'], 'en');

      // Manifest lists only exported categories.
      final manifest = jsonDecode(utf8.decode(entries[userDataManifestFile]!));
      expect(manifest['version'], 1);
      expect(
        manifest['categories'],
        ['settings', 'history', 'translationSettings'],
      );
    });

    test('exporting syncConfig without settings writes minimal appdata with [45] and [46]',
        () async {
      await seedRichLocalData();
      final outPath = '${archivesDir.path}/sync_only.picadata';

      await exportDataToFile(
        outPath,
        categories: {UserDataCategory.syncConfig},
      );

      final entries = _readZipMap(outPath);
      expect(entries.keys.toSet(), equals({'appdata', userDataManifestFile}));

      final exportedAppdata = jsonDecode(utf8.decode(entries['appdata']!));
      expect(
        exportedAppdata['settings'][45],
        'https://dav.example.com;alice;pw123;/pica;0',
      );
      expect(exportedAppdata['settings'][46], '500');
      expect(exportedAppdata.containsKey('blockingKeywords'), isFalse);

      final detected = await inspectUserDataFile(outPath);
      expect(detected, equals({UserDataCategory.syncConfig}));
    });

    test('WebDAV export excludes settings[45], API keys, translated pages, and downloads',
        () async {
      await seedRichLocalData();
      final outPath = '${archivesDir.path}/webdav.picadata';

      await exportDataToFile(
        outPath,
        categories: UserDataCategory.webdavSyncCategories,
      );

      final entries = _readZipMap(outPath);
      expect(entries.containsKey(TranslationBackup.pagesFile), isFalse);
      expect(entries.keys.any((k) => k.startsWith('download/')), isFalse);

      final exportedAppdata = jsonDecode(utf8.decode(entries['appdata']!));
      expect(exportedAppdata['settings'][45], '');
      expect(exportedAppdata['settings'][46], '500');

      final exportedTrans =
          utf8.decode(entries[TranslationBackup.settingsFile]!);
      expect(exportedTrans, isNot(contains('sk-ant-secret')));

      final detected = await inspectUserDataFile(outPath);
      expect(detected, equals(UserDataCategory.webdavSyncCategories));
    });
  });

  group('Category detection (new & legacy archives)', () {
    test('detects categories from manifest in a new archive', () async {
      await seedRichLocalData();
      final outPath = '${archivesDir.path}/new_detect.picadata';

      await exportDataToFile(
        outPath,
        categories: {
          UserDataCategory.localFavorites,
          UserDataCategory.comicSources,
          UserDataCategory.translationKeys,
          UserDataCategory.translatedPages,
        },
      );

      final detected = await inspectUserDataFile(outPath);
      expect(
        detected,
        equals({
          UserDataCategory.localFavorites,
          UserDataCategory.comicSources,
          UserDataCategory.translationKeys,
          UserDataCategory.translatedPages,
        }),
      );
    });

    test('infers categories from an old-style archive without manifest',
        () async {
      final legacyPath = '${archivesDir.path}/legacy_full.picadata';
      final legacySettings = List<String>.from(baselineSettings);
      legacySettings[45] = 'https://old.example.com;bob;oldpass;/dav';
      legacySettings[46] = '123';

      _writeRawZip(legacyPath, {
        'appdata': jsonEncode({
          'settings': legacySettings,
          'firstUse': ['1', '1', '1', '1', '1'],
          'blockingKeywords': [],
          'favoriteTags': [],
        }),
        'localFavorite': jsonEncode({}),
        'history.db': Uint8List.fromList([1, 2, 3]),
        'cookies.db': Uint8List.fromList([4, 5, 6]),
        'comic_source/custom.js': 'class Custom {}',
        TranslationBackup.settingsFile: jsonEncode({
          'target': 'zh',
          'providers': [claude.toJson()],
          'active': claude.id,
          'prompt': '',
        }),
        TranslationBackup.pagesFile: Uint8List.fromList([7, 8, 9]),
        'my_downloads/comic/1/0.jpg': Uint8List.fromList([10, 11]),
      });

      final detected = await inspectUserDataFile(legacyPath);
      expect(detected, equals(UserDataCategory.values.toSet()));
    });

    test(
        'infers old-style archive without syncConfig or keys when they are blank',
        () async {
      final legacyPath = '${archivesDir.path}/legacy_no_creds.picadata';
      final legacySettings = List<String>.from(baselineSettings);
      legacySettings[45] = '';

      _writeRawZip(legacyPath, {
        'appdata': jsonEncode({
          'settings': legacySettings,
          'firstUse': ['1', '1', '1', '1', '1'],
          'blockingKeywords': [],
          'favoriteTags': [],
        }),
        TranslationBackup.settingsFile: jsonEncode({
          'target': 'zh',
          'providers': [claude.copyWith(key: '').toJson()],
          'active': claude.id,
          'prompt': '',
        }),
      });

      final detected = await inspectUserDataFile(legacyPath);
      expect(
        detected,
        equals({
          UserDataCategory.settings,
          UserDataCategory.translationSettings,
        }),
      );
    });
  });

  group('Selective import', () {
    test(
        'importing only history merges history and leaves favorites, settings, cookies, comic sources, and translations untouched',
        () async {
      await seedRichLocalData(
        syncConfig: 'https://backup.example.com;u;p;/dav;0',
        version: '900',
      );
      final backupPath = '${archivesDir.path}/all.picadata';
      await exportDataToFile(
        backupPath,
        categories: UserDataCategory.values.toSet(),
      );

      // Prepare distinct local state.
      await resetLocalState();
      appdata.settings[27] = '9';
      appdata.settings[45] = 'https://local.example.com;me;localpw;/dav;0';
      appdata.blockingKeyword = ['local-only-kw'];
      LocalFavoritesManager().createFolder('LocalFav');
      SingleInstanceCookieJar.instance!.saveFromResponse(
        Uri.parse('https://example.com/'),
        [Cookie('session', 'tok-local')..domain = 'example.com'],
      );
      final localComicSourceDir = Directory('${dataDir.path}/comic_source')
        ..createSync(recursive: true);
      File('${localComicSourceDir.path}/local_src.js')
          .writeAsStringSync('class LocalSource {}');

      final ok = await importData(backupPath, {UserDataCategory.history});
      expect(ok, isTrue);

      // History and image favorites were merged.
      expect(HistoryManager().findSync('hist-1')?.title, 'Hist One');
      expect(ImageFavoriteManager.exist('hist-1', 1, 2), isTrue);

      // Everything else is untouched.
      expect(appdata.settings[27], '9');
      expect(
        appdata.settings[45],
        'https://local.example.com;me;localpw;/dav;0',
      );
      expect(appdata.blockingKeyword, ['local-only-kw']);
      expect(LocalFavoritesManager().folderNames, ['LocalFav']);
      final cookies = SingleInstanceCookieJar.instance!
          .loadForRequest(Uri.parse('https://example.com/'));
      expect(cookies.single.value, 'tok-local');
      expect(File('${localComicSourceDir.path}/local_src.js').existsSync(),
          isTrue);
      expect(
          File('${localComicSourceDir.path}/src_a.js').existsSync(), isFalse);
      expect(comicSourceReloadCount, 0);
      expect(TranslationSettings.instance.providers, isEmpty);
      expect(PageTranslationService.instance.store.count, 0);
      expect(Directory('${dataDir.path}/dataTemp').existsSync(), isFalse);
    });

    test('importing settings without syncConfig keeps local settings[45]',
        () async {
      await seedRichLocalData(
        syncConfig: 'https://backup.example.com;u;p;/dav;0',
        version: '900',
      );
      final backupPath = '${archivesDir.path}/with_sync.picadata';
      await exportDataToFile(
        backupPath,
        categories: {
          UserDataCategory.settings,
          UserDataCategory.syncConfig,
        },
      );

      await resetLocalState();
      appdata.settings[27] = '1';
      appdata.settings[45] = 'https://local.example.com;me;keepme;/dav;0';
      appdata.settings[13] = '1';

      final ok = await importData(backupPath, {UserDataCategory.settings});
      expect(ok, isTrue);

      expect(appdata.settings[27], '3');
      expect(appdata.blockingKeyword, contains('nsfw-block'));
      expect(appdata.settings[13], '1');
      expect(
        appdata.settings[45],
        'https://local.example.com;me;keepme;/dav;0',
      );
    });

    test('importing only syncConfig updates only settings[45]', () async {
      await seedRichLocalData(
        syncConfig: 'https://new-dav.example.com;u;p;/dav;0',
        version: '900',
      );
      final backupPath = '${archivesDir.path}/sync_only_imp.picadata';
      await exportDataToFile(
        backupPath,
        categories: {
          UserDataCategory.settings,
          UserDataCategory.syncConfig,
        },
      );

      await resetLocalState();
      appdata.settings[27] = '7';
      appdata.blockingKeyword = ['keep-kw'];
      appdata.settings[45] = 'https://old.example.com;old;old;/dav;0';

      final ok = await importData(backupPath, {UserDataCategory.syncConfig});
      expect(ok, isTrue);

      expect(
        appdata.settings[45],
        'https://new-dav.example.com;u;p;/dav;0',
      );
      expect(appdata.settings[27], '7');
      expect(appdata.blockingKeyword, ['keep-kw']);
    });

    test('importing translationKeys without translationSettings updates only keys',
        () async {
      await seedRichLocalData();
      final backupPath = '${archivesDir.path}/keys_only.picadata';
      await exportDataToFile(
        backupPath,
        categories: {UserDataCategory.translationKeys},
      );

      await resetLocalState();
      TranslationSettings.instance
        ..saveProvider(claude.copyWith(key: '', model: 'local-model'))
        ..setTarget('ja')
        ..setPrompt('Local prompt');

      final ok =
          await importData(backupPath, {UserDataCategory.translationKeys});
      expect(ok, isTrue);

      expect(TranslationSettings.instance.target.code, 'ja');
      expect(TranslationSettings.instance.customPrompt, 'Local prompt');
      final p1 = TranslationSettings.instance.providers.single;
      expect(p1.model, 'local-model');
      expect(p1.key, 'sk-ant-secret');
    });

    test('comic sources are kept when unticked and replaced when ticked',
        () async {
      await seedRichLocalData();
      final backupPath = '${archivesDir.path}/sources.picadata';
      await exportDataToFile(
        backupPath,
        categories: {
          UserDataCategory.settings,
          UserDataCategory.comicSources,
        },
      );

      await resetLocalState();
      final dir = Directory('${dataDir.path}/comic_source')
        ..createSync(recursive: true);
      File('${dir.path}/existing.js').writeAsStringSync('class Existing {}');

      // Import without comicSources: local source remains intact.
      expect(await importData(backupPath, {UserDataCategory.settings}), isTrue);
      expect(File('${dir.path}/existing.js').existsSync(), isTrue);
      expect(File('${dir.path}/src_a.js').existsSync(), isFalse);
      expect(comicSourceReloadCount, 0);

      // Import with comicSources: local folder replaced and reload triggered.
      expect(
        await importData(backupPath, {UserDataCategory.comicSources}),
        isTrue,
      );
      expect(File('${dir.path}/existing.js').existsSync(), isFalse);
      expect(File('${dir.path}/src_a.js').existsSync(), isTrue);
      expect(comicSourceReloadCount, 1);
    });

    test('WebDAV-style import (categories == null) keeps local settings[45] for both new and legacy backups',
        () async {
      await seedRichLocalData(
        syncConfig: 'https://remote.example.com;r;r;/dav;0',
        version: '500',
      );
      final webdavPath = '${archivesDir.path}/webdav_sync.picadata';
      await exportDataToFile(
        webdavPath,
        categories: UserDataCategory.webdavSyncCategories,
      );

      await resetLocalState();
      appdata.settings[45] = 'https://local.example.com;me;pw;/dav;0';
      appdata.settings[46] = '100';

      // Newer WebDAV backup imports data and preserves local settings[45].
      expect(await importData(webdavPath), isTrue);
      expect(appdata.settings[27], '3');
      expect(appdata.settings[45], 'https://local.example.com;me;pw;/dav;0');
      expect(LocalFavoritesManager().folderNames, contains('FavA'));
      expect(HistoryManager().findSync('hist-1')?.title, 'Hist One');

      // Older WebDAV backup (no manifest, non-empty settings[45] in archive)
      // must also preserve local settings[45].
      final legacySyncPath = '${archivesDir.path}/legacy_webdav.picadata';
      final legacySettings = List<String>.from(baselineSettings);
      legacySettings[27] = '5';
      legacySettings[45] = 'https://other-device.example.com;x;y;/dav';
      legacySettings[46] = '800';
      _writeRawZip(legacySyncPath, {
        'appdata': jsonEncode({
          'settings': legacySettings,
          'firstUse': ['1', '1', '1', '1', '1'],
          'blockingKeywords': [],
          'favoriteTags': [],
        }),
      });

      // Reset local version below legacy archive version (merging history
      // bumps settings[46] via Webdav.uploadData).
      appdata.settings[46] = '500';
      expect(await importData(legacySyncPath), isTrue);
      expect(appdata.settings[27], '5');
      expect(appdata.settings[45], 'https://local.example.com;me;pw;/dav;0');

      // Version check: archive with version <= local version does not apply.
      appdata.settings[27] = '2';
      appdata.settings[46] = '999';
      expect(await importData(legacySyncPath), isTrue);
      expect(appdata.settings[27], '2');
    });
  });

  group('Importing downloads', () {
    // A half-downloaded comic, as the queue file and its folder hold it.
    Future<File> seedUnfinishedDownload() async {
      DownloadManager().dispose();
      final task = DownloadingHtComic(
          const HtComicInfo('1', 'https://example.com/c.jpg', 'Half', '', 3, {},
              '', '', '', 0, []),
          null,
          null,
          null,
          'Ht1')
        ..directory = 'Half'
        ..index = 1
        ..links = {
          0: ['https://example.com/0.jpg', 'https://example.com/1.jpg'],
        };
      File('${downloadDir.path}/newDownload.json').writeAsStringSync(
          jsonEncode({
        'downloading': [task.toMap()],
      }));
      final page = File('${downloadDir.path}/Half/0.jpg')
        ..createSync(recursive: true)
        ..writeAsBytesSync([1, 2, 3]);
      await DownloadManager().init();
      expect(DownloadManager().downloading.single.id, 'Ht1');
      return page;
    }

    String archive(String name, String version) {
      final path = '${archivesDir.path}/$name.picadata';
      final settings = List<String>.from(baselineSettings)..[46] = version;
      _writeRawZip(path, {
        'appdata': jsonEncode({
          'settings': settings,
          'firstUse': ['1', '1', '1', '1', '1'],
          'blockingKeywords': [],
          'favoriteTags': [],
        }),
        'download/Other/0.jpg': Uint8List.fromList([9]),
      });
      return path;
    }

    test('one that is skipped keeps the unfinished downloads', () async {
      final page = await seedUnfinishedDownload();
      final path = archive('older', '5');
      appdata.settings[46] = '10';
      expect(await importData(path), isTrue);
      await Future.delayed(const Duration(milliseconds: 200));
      expect(page.existsSync(), isTrue);
      expect(DownloadManager().downloading.single.id, 'Ht1');
      expect(DownloadManager().downloading.single.index, 1);
    });

    test('one that fails keeps the unfinished downloads', () async {
      final page = await seedUnfinishedDownload();
      final path = archive('broken', '5');
      userDataZipBackendOverride = const _FailingZipBackend();
      addTearDown(
          () => userDataZipBackendOverride = const _PureDartZipBackend());
      expect(await importData(path, {UserDataCategory.downloads}), isFalse);
      await Future.delayed(const Duration(milliseconds: 200));
      expect(page.existsSync(), isTrue);
      expect(DownloadManager().downloading.single.id, 'Ht1');
    });

    test('one that works still replaces the folder', () async {
      final page = await seedUnfinishedDownload();
      final path = archive('good', '5');
      expect(await importData(path, {UserDataCategory.downloads}), isTrue);
      expect(page.existsSync(), isFalse);
      expect(File('${downloadDir.path}/Other/0.jpg').existsSync(), isTrue);
      expect(DownloadManager().downloading, isEmpty);
    });
  });

  group('Export & Import dialogs (widget tests)', () {
    testWidgets(
        'export dialog has expected defaults, credential warnings, and disables export when nothing is ticked',
        (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: UserDataExportDialog(
              initialSelection: UserDataCategory.defaultExportCategories,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      CheckboxListTile tileFor(UserDataCategory cat) =>
          tester.widget<CheckboxListTile>(
            find.ancestor(
              of: find.text(cat.labelKey),
              matching: find.byType(CheckboxListTile),
            ),
          );

      for (final cat in UserDataCategory.values) {
        expect(tileFor(cat).value, cat.defaultExport, reason: cat.name);
      }

      // Credential warning is hidden while credential categories are unticked.
      expect(
        find.text('包含密码或登录信息, 请妥善保管导出的文件'),
        findsNothing,
      );

      // Ticking accounts shows the credential warning.
      await tester.tap(find.text(UserDataCategory.accounts.labelKey));
      await tester.pumpAndSettle();
      expect(
        find.text('包含密码或登录信息, 请妥善保管导出的文件'),
        findsOneWidget,
      );

      // Untick every ticked category.
      final toUntick = [
        ...UserDataCategory.defaultExportCategories,
        UserDataCategory.accounts,
      ];
      for (final cat in toUntick) {
        await tester.ensureVisible(find.text(cat.labelKey));
        await tester.tap(find.text(cat.labelKey));
        await tester.pumpAndSettle();
      }

      final exportButton = tester.widget<TextButton>(
        find.widgetWithText(TextButton, '导出'),
      );
      expect(exportButton.onPressed, isNull);
    });

    testWidgets(
        'import dialog shows only available categories, leaves downloads unticked, and shows replace warnings',
        (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: UserDataImportDialog(
              availableCategories: {
                UserDataCategory.history,
                UserDataCategory.comicSources,
                UserDataCategory.downloads,
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Only the 3 available categories are shown.
      expect(find.byType(CheckboxListTile), findsNWidgets(3));
      expect(find.text(UserDataCategory.settings.labelKey), findsNothing);

      CheckboxListTile tileFor(UserDataCategory cat) =>
          tester.widget<CheckboxListTile>(
            find.ancestor(
              of: find.text(cat.labelKey),
              matching: find.byType(CheckboxListTile),
            ),
          );

      expect(tileFor(UserDataCategory.history).value, isTrue);
      expect(tileFor(UserDataCategory.comicSources).value, isTrue);
      expect(tileFor(UserDataCategory.downloads).value, isFalse);

      // Mode labels and replace warning for comicSources.
      expect(find.text('合并'), findsOneWidget);
      expect(find.text('整个替换'), findsNWidgets(2));
      expect(find.text('将删除本机现有的漫画源, 换成文件里的'), findsOneWidget);
      expect(find.text('将删除本机现有的下载内容, 换成文件里的'), findsNothing);

      // Ticking downloads shows its replace warning too.
      await tester.tap(find.text(UserDataCategory.downloads.labelKey));
      await tester.pumpAndSettle();
      expect(find.text('将删除本机现有的下载内容, 换成文件里的'), findsOneWidget);

      // Unticking all disables 导入.
      for (final cat in [
        UserDataCategory.history,
        UserDataCategory.comicSources,
        UserDataCategory.downloads,
      ]) {
        await tester.tap(find.text(cat.labelKey));
        await tester.pumpAndSettle();
      }
      final importButton = tester.widget<TextButton>(
        find.widgetWithText(TextButton, '导入'),
      );
      expect(importButton.onPressed, isNull);
    });
  });
}
