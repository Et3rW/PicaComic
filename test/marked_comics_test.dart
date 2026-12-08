import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/cache_manager.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/image_manager.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/comic_page.dart';
import 'package:pica_comic/pages/favorites/local_favorites.dart';
import 'package:pica_comic/pages/favorites/main_favorites_page.dart';
import 'package:pica_comic/pages/favorites/marked_comics_page.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:pica_comic/tools/translations.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqlite3/sqlite3.dart';

import 'support/fake_http.dart';

final _dummyPngBytes = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=',
);

FavoriteItem _comic(
  String target,
  String name, {
  String author = 'Author',
  String coverPath = '',
  FavoriteType? type,
}) =>
    FavoriteItem(
      target: target,
      name: name,
      coverPath: coverPath.isNotEmpty
          ? coverPath
          : 'https://example.com/$target.png',
      author: author,
      type: type ?? FavoriteType.nhentai,
      tags: const [],
    );

/// Minimal pure-Dart STORE ZIP backend so backup roundtrip tests run under
/// `flutter test` without needing the native `zip_flutter` plugin.
class _TestZipBackend implements UserDataZipBackend {
  const _TestZipBackend();

  @override
  UserDataZipWriter openWrite(String zipPath) => _TestZipWriter(zipPath);

  @override
  UserDataZipReader openRead(String zipPath) => _TestZipReader(zipPath);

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

class _TestZipWriter implements UserDataZipWriter {
  _TestZipWriter(this._zipPath);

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

    _writeUint32(_builder, 0x04034b50);
    _writeUint16(_builder, 20);
    _writeUint16(_builder, 0x0800);
    _writeUint16(_builder, 0);
    _writeUint16(_builder, 0);
    _writeUint16(_builder, 0);
    _writeUint32(_builder, crc);
    _writeUint32(_builder, bytes.length);
    _writeUint32(_builder, bytes.length);
    _writeUint16(_builder, nameBytes.length);
    _writeUint16(_builder, 0);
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
      _writeUint16(_builder, 20);
      _writeUint16(_builder, 20);
      _writeUint16(_builder, 0x0800);
      _writeUint16(_builder, 0);
      _writeUint16(_builder, 0);
      _writeUint16(_builder, 0);
      _writeUint32(_builder, r.crc);
      _writeUint32(_builder, r.data.length);
      _writeUint32(_builder, r.data.length);
      _writeUint16(_builder, nameBytes.length);
      _writeUint16(_builder, 0);
      _writeUint16(_builder, 0);
      _writeUint16(_builder, 0);
      _writeUint16(_builder, 0);
      _writeUint32(_builder, 0);
      _writeUint32(_builder, r.localHeaderOffset);
      _builder.add(nameBytes);
    }
    final cdSize = _builder.length - cdOffset;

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

class _TestZipEntry implements UserDataZipEntry {
  _TestZipEntry(this.name, this._data);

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

class _TestZipReader implements UserDataZipReader {
  _TestZipReader(String zipPath) {
    final bytes = File(zipPath).readAsBytesSync();
    final bd = ByteData.sublistView(bytes);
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
      final method = bd.getUint16(offset + 10, Endian.little);
      final compSize = bd.getUint32(offset + 20, Endian.little);
      final nameLen = bd.getUint16(offset + 28, Endian.little);
      final extraLen = bd.getUint16(offset + 30, Endian.little);
      final commentLen = bd.getUint16(offset + 32, Endian.little);
      final localOffset = bd.getUint32(offset + 42, Endian.little);
      final name =
          utf8.decode(bytes.sublist(offset + 46, offset + 46 + nameLen));

      final localNameLen = bd.getUint16(localOffset + 26, Endian.little);
      final localExtraLen = bd.getUint16(localOffset + 28, Endian.little);
      final dataStart = localOffset + 30 + localNameLen + localExtraLen;
      final raw = bytes.sublist(dataStart, dataStart + compSize);
      final data = method == 0
          ? Uint8List.fromList(raw)
          : Uint8List.fromList(ZLibCodec(raw: true).decode(raw));
      _entries.add(_TestZipEntry(name, data));

      offset += 46 + nameLen + extraLen + commentLen;
    }
  }

  final _entries = <_TestZipEntry>[];

  @override
  List<UserDataZipEntry> getAllEntries() => List.unmodifiable(_entries);

  @override
  void close() {}
}

void _writeZip(String zipPath, Map<String, Object> entries) {
  final writer = const _TestZipBackend().openWrite(zipPath);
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

const _testCoverUrl = 'https://img.example/loaded.png';

void main() {
  final http = useFakeHttp();

  late Directory tempDir;
  late Directory dataDir;
  late Directory cacheDir;
  late Directory archivesDir;
  late File dummyCover;
  late List<String> savedSettings;
  late List<String> savedImplicitData;
  late List<ComicSource> savedSources;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    AppTranslation.translations = {};
    savedSettings = List.of(appdata.settings);
    savedImplicitData = List.of(appdata.implicitData);
    savedSources = List.of(ComicSource.sources);

    tempDir = Directory.systemTemp.createTempSync('pica_marked_comics_test_');
    dataDir = Directory('${tempDir.path}/data')..createSync(recursive: true);
    cacheDir = Directory('${tempDir.path}/cache')..createSync(recursive: true);
    archivesDir = Directory('${tempDir.path}/archives')
      ..createSync(recursive: true);
    Directory('${tempDir.path}/download').createSync(recursive: true);

    App.dataPath = dataDir.path;
    App.cachePath = cacheDir.path;
    appdata.settings[22] = '${tempDir.path}/download';
    appdata.settings[44] = '0,1.0';
    appdata.settings[45] = '';
    appdata.settings[50] = 'cn';
    appdata.settings[72] = '0';
    appdata.settings[73] = '0';
    appdata.implicitData[0] = '1;;';

    dummyCover = File('${tempDir.path}/cover.png')
      ..writeAsBytesSync(_dummyPngBytes);

    http.on(
      'https://img.example/',
      (_) => FakeResponse(
        _dummyPngBytes,
        headers: const {'content-type': 'image/png'},
      ),
    );
    await CacheManager().writeCache(_testCoverUrl, _dummyPngBytes);

    userDataZipBackendOverride = const _TestZipBackend();

    await LocalFavoritesManager().init();
    HistoryManager.cache = null;
    await HistoryManager().init();
    await DownloadManager().init();
  });

  setUp(() async {
    appdata.settings[44] = '0,1.0';
    appdata.settings[45] = '';
    appdata.settings[72] = '0';
    appdata.settings[73] = '0';
    await LocalFavoritesManager().clearAll();
    HistoryManager().clearHistory();
  });

  tearDown(() {
    LocalFavoriteTile.cache.clear();
    ImageManager.loadingItems.clear();
    StateController.remove<FavoritesPageController>();
    ComicSource.sources
      ..clear()
      ..addAll(savedSources);
  });

  tearDownAll(() {
    userDataZipBackendOverride = null;
    LocalFavoritesManager().close();
    DownloadManager().dispose();
    appdata.settings = savedSettings;
    appdata.implicitData = savedImplicitData;
    ComicSource.sources
      ..clear()
      ..addAll(savedSources);
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  group('Database upgrade & metadata persistence', () {
    test(
        'upgrades 5.4.0 database with existing marks (no comic_mark_info) without losing marks',
        () async {
      final manager = LocalFavoritesManager();
      manager.close();

      final dbPath = '${App.dataPath}/local_favorite.db';
      final dbFile = File(dbPath);
      if (dbFile.existsSync()) {
        dbFile.deleteSync();
      }

      // Build a 5.4.0-format database: mark tables exist, comic_mark_info does NOT.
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
        CREATE TABLE comic_marks (
          target TEXT NOT NULL,
          type INT NOT NULL,
          state INT NOT NULL,
          PRIMARY KEY (target, type)
        );
      """);
      oldDb.execute("""
        CREATE TABLE mark_labels (
          id INTEGER PRIMARY KEY,
          name TEXT NOT NULL UNIQUE,
          display_order INT NOT NULL DEFAULT 0
        );
      """);
      oldDb.execute("""
        CREATE TABLE comic_mark_labels (
          target TEXT NOT NULL,
          type INT NOT NULL,
          label_id INT NOT NULL,
          PRIMARY KEY (target, type, label_id)
        );
      """);
      oldDb.execute(
          "INSERT INTO mark_labels (id, name, display_order) VALUES (1, '精品', 0);");
      oldDb.execute(
          "INSERT INTO mark_labels (id, name, display_order) VALUES (2, '待看', 1);");
      oldDb.execute(
          "INSERT INTO comic_marks (target, type, state) VALUES ('old_state_and_label', 6, 1);");
      oldDb.execute(
          "INSERT INTO comic_mark_labels (target, type, label_id) VALUES ('old_state_and_label', 6, 1);");
      // Label-only comic (unread state, not in comic_marks).
      oldDb.execute(
          "INSERT INTO comic_mark_labels (target, type, label_id) VALUES ('old_label_only', 0, 2);");
      oldDb.dispose();

      await manager.init();

      expect(manager.folderNames, isNot(contains('comic_mark_info')));
      expect(manager.folderNames, isEmpty);

      final all = manager.getAllMarkedComics();
      expect(all.length, 2);

      final m1 = manager.getMarkedComic('old_state_and_label', FavoriteType.nhentai);
      expect(m1, isNotNull);
      expect(m1!.marks.state, ReadingState.reading);
      expect(m1.marks.labels.map((e) => e.name), ['精品']);
      expect(m1.hasInfo, isFalse);
      expect(m1.displayName, 'old_state_and_label');
      expect(m1.displaySource, 'nhentai');
      expect(m1.updatedAt, 0);

      final m2 = manager.getMarkedComic('old_label_only', FavoriteType.picacg);
      expect(m2, isNotNull);
      expect(m2!.marks.state, ReadingState.unread);
      expect(m2.marks.labels.map((e) => e.name), ['待看']);
      expect(m2.hasInfo, isFalse);
      expect(m2.displayName, 'old_label_only');
      expect(m2.displaySource, 'picacg');

      // Verify comic_mark_info table does NOT exist and comic_marks has the new info columns.
      final raw = sqlite3.open(dbPath);
      try {
        final tables = raw
            .select("SELECT name FROM sqlite_master WHERE type='table';")
            .map((r) => r['name'] as String)
            .toSet();
        expect(tables, isNot(contains('comic_mark_info')));
        expect(
          tables,
          containsAll(['comic_marks', 'mark_labels', 'comic_mark_labels']),
        );
        final cols = raw
            .select("PRAGMA table_info(comic_marks);")
            .map((r) => r['name'] as String)
            .toSet();
        expect(
          cols,
          containsAll([
            'target',
            'type',
            'state',
            'name',
            'author',
            'cover_path',
            'source',
            'updated_at',
            'info_checked',
          ]),
        );
      } finally {
        raw.dispose();
      }
    });

    test(
        'database written by new version stays compatible with 5.4.0 reader (no extra tables)',
        () async {
      final manager = LocalFavoritesManager();
      manager.close();

      final dbPath = '${App.dataPath}/local_favorite.db';
      final dbFile = File(dbPath);
      if (dbFile.existsSync()) {
        dbFile.deleteSync();
      }

      // Create a 5.4.0-format database: 5 system tables + 1 favorites folder.
      final v540 = sqlite3.open(dbPath);
      v540.execute("""
        CREATE TABLE folder_sync (
          folder_name text primary key,
          time TEXT,
          key TEXT,
          sync_data TEXT
        );
      """);
      v540.execute("""
        CREATE TABLE folder_order (
          folder_name text primary key,
          order_value int
        );
      """);
      v540.execute("""
        CREATE TABLE comic_marks (
          target TEXT NOT NULL,
          type INT NOT NULL,
          state INT NOT NULL,
          PRIMARY KEY (target, type)
        );
      """);
      v540.execute("""
        CREATE TABLE mark_labels (
          id INTEGER PRIMARY KEY,
          name TEXT NOT NULL UNIQUE,
          display_order INT NOT NULL DEFAULT 0
        );
      """);
      v540.execute("""
        CREATE TABLE comic_mark_labels (
          target TEXT NOT NULL,
          type INT NOT NULL,
          label_id INT NOT NULL,
          PRIMARY KEY (target, type, label_id)
        );
      """);
      v540.execute("""
        CREATE TABLE "MyFavs" (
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
      v540.execute("""
        INSERT INTO "MyFavs"
        VALUES ('f1', 'Fav Comic', 'Author A', 6, 'tag1,tag2', 'https://example.com/f1.png', '2026-01-01 00:00:00', 0);
      """);
      v540.dispose();

      // Open with new version and perform various mark writes (state + label-only).
      await manager.init();
      final label = manager.createMarkLabel('精品');
      final stateComic = _comic('s1', 'Reading Comic', author: 'AuthS');
      final labelOnlyComic = _comic('l1', 'Label Only Comic', author: 'AuthL');
      manager.setReadingState(
        stateComic.target,
        stateComic.type,
        ReadingState.reading,
        comic: stateComic,
      );
      manager.addLabelToComic(
        labelOnlyComic.target,
        labelOnlyComic.type,
        label.id,
        comic: labelOnlyComic,
      );

      // Simulate 5.4.0 reading the database: only the 5 original system tables are skipped.
      const v540SystemTables = {
        'folder_sync',
        'folder_order',
        'comic_marks',
        'mark_labels',
        'comic_mark_labels',
      };
      final raw = sqlite3.open(dbPath);
      try {
        final allTables = raw
            .select("SELECT name FROM sqlite_master WHERE type='table';")
            .map((r) => r['name'] as String)
            .toList();
        final nonSystemTables = allTables
            .where((t) =>
                !v540SystemTables.contains(t) && !t.startsWith('sqlite_'))
            .toList();
        expect(nonSystemTables, ['MyFavs']);

        // Every non-system table can be read as a favorites folder via FavoriteItem.fromRow.
        for (final folder in nonSystemTables) {
          final rows = raw.select('SELECT * FROM "$folder";');
          final items = rows.map(FavoriteItem.fromRow).toList();
          expect(items.length, 1);
          expect(items.first.target, 'f1');
        }

        // 5.4.0's comic_marks query works and ignores state=0 rows as unread.
        final stateRows = raw.select('SELECT target, type, state FROM comic_marks;');
        final v540States = <String, ReadingState>{};
        for (final row in stateRows) {
          final st = ReadingState.fromCode(row['state'] as int?);
          if (st != ReadingState.unread) {
            v540States[row['target'] as String] = st;
          }
        }
        expect(v540States, {'s1': ReadingState.reading});
      } finally {
        raw.dispose();
      }
    });

    test('a favorites folder named comic_mark_info is kept as a folder',
        () async {
      final manager = LocalFavoritesManager();
      manager.createFolder('comic_mark_info');
      manager.close();
      await manager.init();
      expect(manager.folderNames, contains('comic_mark_info'));
      manager.deleteFolder('comic_mark_info');
    });

    test(
        'migrates legacy comic_mark_info table into comic_marks and drops comic_mark_info',
        () async {
      final manager = LocalFavoritesManager();
      manager.close();

      final dbPath = '${App.dataPath}/local_favorite.db';
      final dbFile = File(dbPath);
      if (dbFile.existsSync()) {
        dbFile.deleteSync();
      }

      // Build an intermediate beta database containing comic_mark_info.
      final betaDb = sqlite3.open(dbPath);
      betaDb.execute("""
        CREATE TABLE folder_sync (
          folder_name text primary key,
          time TEXT,
          key TEXT,
          sync_data TEXT
        );
      """);
      betaDb.execute("""
        CREATE TABLE folder_order (
          folder_name text primary key,
          order_value int
        );
      """);
      betaDb.execute("""
        CREATE TABLE comic_marks (
          target TEXT NOT NULL,
          type INT NOT NULL,
          state INT NOT NULL,
          PRIMARY KEY (target, type)
        );
      """);
      betaDb.execute("""
        CREATE TABLE mark_labels (
          id INTEGER PRIMARY KEY,
          name TEXT NOT NULL UNIQUE,
          display_order INT NOT NULL DEFAULT 0
        );
      """);
      betaDb.execute("""
        CREATE TABLE comic_mark_labels (
          target TEXT NOT NULL,
          type INT NOT NULL,
          label_id INT NOT NULL,
          PRIMARY KEY (target, type, label_id)
        );
      """);
      betaDb.execute("""
        CREATE TABLE comic_mark_info (
          target TEXT NOT NULL,
          type INT NOT NULL,
          name TEXT NOT NULL DEFAULT '',
          author TEXT NOT NULL DEFAULT '',
          cover_path TEXT NOT NULL DEFAULT '',
          source TEXT NOT NULL DEFAULT '',
          updated_at INT NOT NULL DEFAULT 0,
          PRIMARY KEY (target, type)
        );
      """);
      betaDb.execute(
          "INSERT INTO mark_labels (id, name, display_order) VALUES (1, '精品', 0);");
      // 1) Comic with reading state + info.
      betaDb.execute(
          "INSERT INTO comic_marks (target, type, state) VALUES ('beta_state', 6, 2);");
      betaDb.execute("""
        INSERT INTO comic_mark_info (target, type, name, author, cover_path, source, updated_at)
        VALUES ('beta_state', 6, 'Beta State Comic', 'Author 1', 'https://example.com/b1.jpg', 'nhentai', 5000);
      """);
      // 2) Label-only comic (not in comic_marks, only in comic_mark_labels + comic_mark_info).
      betaDb.execute(
          "INSERT INTO comic_mark_labels (target, type, label_id) VALUES ('beta_label', 0, 1);");
      betaDb.execute("""
        INSERT INTO comic_mark_info (target, type, name, author, cover_path, source, updated_at)
        VALUES ('beta_label', 0, 'Beta Label Comic', 'Author 2', 'https://example.com/b2.jpg', 'picacg', 6000);
      """);
      // 3) Orphan info row with neither reading state nor labels.
      betaDb.execute("""
        INSERT INTO comic_mark_info (target, type, name, author, cover_path, source, updated_at)
        VALUES ('beta_orphan', 1, 'Orphan', '', '', 'ehentai', 7000);
      """);
      betaDb.dispose();

      await manager.init();

      expect(manager.folderNames, isEmpty);
      expect(manager.markedComicsCount, 2);

      final mState = manager.getMarkedComic('beta_state', FavoriteType.nhentai)!;
      expect(mState.marks.state, ReadingState.finished);
      expect(mState.name, 'Beta State Comic');
      expect(mState.author, 'Author 1');
      expect(mState.coverPath, 'https://example.com/b1.jpg');
      expect(mState.updatedAt, 5000);

      final mLabel = manager.getMarkedComic('beta_label', FavoriteType.picacg)!;
      expect(mLabel.marks.state, ReadingState.unread);
      expect(mLabel.marks.labels.map((e) => e.name), ['精品']);
      expect(mLabel.name, 'Beta Label Comic');
      expect(mLabel.author, 'Author 2');
      expect(mLabel.coverPath, 'https://example.com/b2.jpg');
      expect(mLabel.updatedAt, 6000);

      expect(manager.getMarkedComic('beta_orphan', FavoriteType.ehentai), isNull);

      // Verify comic_mark_info table was dropped and orphan was removed from comic_marks.
      final raw = sqlite3.open(dbPath);
      try {
        final tables = raw
            .select("SELECT name FROM sqlite_master WHERE type='table';")
            .map((r) => r['name'] as String)
            .toSet();
        expect(tables, isNot(contains('comic_mark_info')));
        final rows = raw.select("SELECT target, state FROM comic_marks ORDER BY target;");
        expect(
          rows.map((r) => (r['target'], r['state'])).toList(),
          [('beta_label', 0), ('beta_state', 2)],
        );
      } finally {
        raw.dispose();
      }
    });

    test(
        'stores and updates comic metadata on comic_marks, keeps state=0 row for label-only comics, and deletes row when all marks removed',
        () {
      final manager = LocalFavoritesManager();
      final c1 = _comic(
        'nh_100',
        'Original Title',
        author: 'Alice',
        coverPath: 'https://example.com/v1.jpg',
        type: FavoriteType.nhentai,
      );
      final label = manager.createMarkLabel('精品');

      // Label-only comic saves info into comic_marks with state = 0.
      final labelOnly = _comic(
        'nh_label_only',
        'Label Only Title',
        author: 'Bob',
        coverPath: 'https://example.com/lo.jpg',
        type: FavoriteType.nhentai,
      );
      final t0 = DateTime.fromMillisecondsSinceEpoch(1700000000000);
      manager.addLabelToComic(
        labelOnly.target,
        labelOnly.type,
        label.id,
        comic: labelOnly,
        now: t0,
      );
      final mLabelOnly =
          manager.getMarkedComic(labelOnly.target, labelOnly.type)!;
      expect(mLabelOnly.marks.state, ReadingState.unread);
      expect(mLabelOnly.name, 'Label Only Title');
      expect(mLabelOnly.author, 'Bob');
      expect(mLabelOnly.coverPath, 'https://example.com/lo.jpg');
      expect(mLabelOnly.updatedAt, t0.millisecondsSinceEpoch);
      // state = 0 must NOT appear when filtering by reading or finished.
      expect(
        manager.getAllMarkedComics(
          states: {ReadingState.reading, ReadingState.finished},
        ),
        isEmpty,
      );
      // Removing the label deletes the state=0 row completely.
      manager.removeLabelFromComic(labelOnly.target, labelOnly.type, label.id);
      expect(manager.getMarkedComic(labelOnly.target, labelOnly.type), isNull);

      final t1 = DateTime.fromMillisecondsSinceEpoch(1700000001000);
      manager.setReadingState(
        c1.target,
        c1.type,
        ReadingState.reading,
        comic: c1,
        now: t1,
      );

      var marked = manager.getMarkedComic(c1.target, c1.type)!;
      expect(marked.name, 'Original Title');
      expect(marked.author, 'Alice');
      expect(marked.coverPath, 'https://example.com/v1.jpg');
      expect(marked.displaySource, 'nhentai');
      expect(marked.updatedAt, t1.millisecondsSinceEpoch);

      // Updating mark with newer title/cover and empty author preserves existing author.
      final c1Updated = FavoriteItem(
        target: c1.target,
        name: 'Updated Title',
        author: '',
        coverPath: 'https://example.com/v2.jpg',
        type: c1.type,
        tags: const [],
      );
      final t2 = DateTime.fromMillisecondsSinceEpoch(1700000002000);
      manager.addLabelToComic(
        c1.target,
        c1.type,
        label.id,
        comic: c1Updated,
        now: t2,
      );

      marked = manager.getMarkedComic(c1.target, c1.type)!;
      expect(marked.name, 'Updated Title');
      expect(marked.author, 'Alice');
      expect(marked.coverPath, 'https://example.com/v2.jpg');
      expect(marked.updatedAt, t2.millisecondsSinceEpoch);

      // Resetting state to unread keeps comic_marks row (state=0) with metadata because it still has a label.
      final t3 = DateTime.fromMillisecondsSinceEpoch(1700000003000);
      manager.setReadingState(
        c1.target,
        c1.type,
        ReadingState.unread,
        comic: c1Updated,
        now: t3,
      );
      marked = manager.getMarkedComic(c1.target, c1.type)!;
      expect(marked.marks.state, ReadingState.unread);
      expect(marked.marks.hasLabel(label.id), isTrue);
      expect(marked.name, 'Updated Title');
      expect(marked.author, 'Alice');
      expect(marked.updatedAt, t3.millisecondsSinceEpoch);

      // Verify row is in comic_marks with state = 0.
      final rawKeep = sqlite3.open('${App.dataPath}/local_favorite.db');
      try {
        final rows = rawKeep.select('SELECT target, state, name FROM comic_marks;');
        expect(rows.length, 1);
        expect(rows.first['target'], c1.target);
        expect(rows.first['state'], 0);
        expect(rows.first['name'], 'Updated Title');
      } finally {
        rawKeep.dispose();
      }

      // Removing the last label removes the comic from marked list & comic_marks.
      manager.removeLabelFromComic(c1.target, c1.type, label.id);
      expect(manager.getMarkedComic(c1.target, c1.type), isNull);
      expect(manager.getAllMarkedComics(), isEmpty);

      final raw = sqlite3.open('${App.dataPath}/local_favorite.db');
      try {
        expect(raw.select('SELECT * FROM comic_marks;'), isEmpty);
      } finally {
        raw.dispose();
      }

      // Deleting a label cleans up comics that only had that label (state=0 rows).
      final label2 = manager.createMarkLabel('临时');
      manager.addLabelToComics([c1], label2.id, now: t1);
      expect(manager.markedComicsCount, 1);
      manager.deleteMarkLabel(label2.id);
      expect(manager.markedComicsCount, 0);
      final raw2 = sqlite3.open('${App.dataPath}/local_favorite.db');
      try {
        expect(raw2.select('SELECT * FROM comic_marks;'), isEmpty);
      } finally {
        raw2.dispose();
      }
    });
  });

  group('Backfill old marks from favorites, history, and detail page', () {
    test('a marked comic found nowhere gets its info once it is favorited',
        () async {
      final manager = LocalFavoritesManager();
      manager.setReadingState('late_1', FavoriteType.nhentai,
          ReadingState.reading);
      manager.backfillMarkedComicsInfo(save: false);
      expect(manager.getMarkedComic('late_1', FavoriteType.nhentai)!.name,
          isEmpty);

      manager.createFolder('Later');
      manager.addComic('Later', _comic('late_1', 'Found Later'));
      expect(manager.getMarkedComic('late_1', FavoriteType.nhentai)!.name,
          'Found Later');
    });

    test(
        'backfills from local favorites and history (including nhentai 5->6 and hitomi link->id) and preserves fallback for unfound marks',
        () async {
      final manager = LocalFavoritesManager();
      manager.createFolder('Favs');
      final favPicacg = _comic(
        'pica_1',
        'From Local Fav',
        author: 'Fav Author',
        coverPath: 'https://example.com/pica1.jpg',
        type: FavoriteType.picacg,
      );
      manager.addComic('Favs', favPicacg, 0);

      // Seed History: nhentai (HistoryType code 5 -> FavoriteType code 6),
      // hitomi (History target is numeric ID while Favorite target is full URL),
      // and JM with empty cover (falls back to JM cover URL).
      await HistoryManager().addHistory(
        History(
          HistoryType.nhentai,
          DateTime(2026, 1, 2),
          'From History Nhentai',
          'NH Author',
          'https://example.com/nh_hist.jpg',
          1,
          3,
          'nh_hist_1',
        ),
      );
      await HistoryManager().addHistory(
        History(
          HistoryType.hitomi,
          DateTime(2026, 1, 3),
          'From History Hitomi',
          'Hitomi Artist',
          'https://example.com/hitomi_hist.jpg',
          1,
          5,
          '987654',
        ),
      );
      await HistoryManager().addHistory(
        History(
          HistoryType.jmComic,
          DateTime(2026, 1, 4),
          'From History JM',
          'JM Author',
          '',
          1,
          2,
          '543210',
        ),
      );

      // Insert raw legacy marks without comic_mark_info rows.
      final raw = sqlite3.open('${App.dataPath}/local_favorite.db');
      try {
        raw.execute(
            "INSERT INTO comic_marks (target, type, state) VALUES ('pica_1', 0, 1);");
        raw.execute(
            "INSERT INTO comic_marks (target, type, state) VALUES ('nh_hist_1', 6, 2);");
        raw.execute(
            "INSERT INTO comic_marks (target, type, state) VALUES ('https://hitomi.la/doujinshi/title-987654.html', 3, 1);");
        raw.execute(
            "INSERT INTO comic_marks (target, type, state) VALUES ('543210', 2, 1);");
        raw.execute(
            "INSERT INTO comic_marks (target, type, state) VALUES ('https://e-hentai.org/g/111/abc/', 1, 2);");
      } finally {
        raw.dispose();
      }
      // Reload manager so cache picks up raw DB inserts.
      await manager.init();

      final updated = manager.backfillMarkedComicsInfo(save: false);
      expect(updated, 4);

      final mPica = manager.getMarkedComic('pica_1', FavoriteType.picacg)!;
      expect(mPica.name, 'From Local Fav');
      expect(mPica.author, 'Fav Author');
      expect(mPica.coverPath, 'https://example.com/pica1.jpg');
      expect(mPica.displaySource, 'picacg');

      final mNh = manager.getMarkedComic('nh_hist_1', FavoriteType.nhentai)!;
      expect(mNh.name, 'From History Nhentai');
      expect(mNh.author, 'NH Author');
      expect(mNh.coverPath, 'https://example.com/nh_hist.jpg');
      expect(mNh.displaySource, 'nhentai');

      final mHitomi = manager.getMarkedComic(
          'https://hitomi.la/doujinshi/title-987654.html', FavoriteType.hitomi)!;
      expect(mHitomi.name, 'From History Hitomi');
      expect(mHitomi.author, 'Hitomi Artist');
      expect(mHitomi.coverPath, 'https://example.com/hitomi_hist.jpg');

      final mJm = manager.getMarkedComic('543210', FavoriteType.jm)!;
      expect(mJm.name, 'From History JM');
      expect(mJm.author, 'JM Author');
      expect(mJm.coverPath, isNotEmpty);

      // Unfound comic shows ID & source until opened.
      final mEh = manager.getMarkedComic(
          'https://e-hentai.org/g/111/abc/', FavoriteType.ehentai)!;
      expect(mEh.hasInfo, isFalse);
      expect(mEh.displayName, 'https://e-hentai.org/g/111/abc/');
      expect(mEh.displaySource, 'ehentai');
      expect(mEh.updatedAt, 0);

      // Second backfill run is a no-op.
      expect(manager.backfillMarkedComicsInfo(save: false), 0);

      // Opening the detail page fills in metadata without changing updatedAt.
      final ehDetail = FavoriteItem(
        target: 'https://e-hentai.org/g/111/abc/',
        name: 'Loaded From Detail Page',
        author: 'EH Uploader',
        coverPath: 'https://example.com/eh_loaded.jpg',
        type: FavoriteType.ehentai,
        tags: const [],
      );
      expect(manager.refreshMarkInfoIfMarked(ehDetail, save: false), isTrue);
      final mEhAfter = manager.getMarkedComic(
          'https://e-hentai.org/g/111/abc/', FavoriteType.ehentai)!;
      expect(mEhAfter.hasInfo, isTrue);
      expect(mEhAfter.name, 'Loaded From Detail Page');
      expect(mEhAfter.author, 'EH Uploader');
      expect(mEhAfter.coverPath, 'https://example.com/eh_loaded.jpg');
      expect(mEhAfter.updatedAt, 0);

      // Calling again with same info returns false (no redundant write).
      expect(manager.refreshMarkInfoIfMarked(ehDetail, save: false), isFalse);
    });

    test(
        'backfill marks unfound entries as checked and skips scanning on subsequent calls until forceRecheck or refresh',
        () async {
      final manager = LocalFavoritesManager();
      manager.debugBackfillScanCount = 0;

      final label = manager.createMarkLabel('待查');
      // Create two marked comics with no metadata (one reading, one label-only).
      manager.setReadingState('missing_1', FavoriteType.nhentai, ReadingState.reading);
      manager.addLabelToComic('missing_2', FavoriteType.picacg, label.id);

      var historyReads = 0;
      Iterable<History> countingHistories() sync* {
        historyReads++;
      }

      // 1st call scans once, finds nothing, marks both entries info_checked = 1.
      expect(
        manager.backfillMarkedComicsInfo(
          histories: countingHistories(),
          save: false,
        ),
        0,
      );
      expect(manager.debugBackfillScanCount, 1);
      expect(historyReads, 1);

      // 2nd call skips scanning completely (neither folders nor history are read).
      expect(
        manager.backfillMarkedComicsInfo(
          histories: countingHistories(),
          save: false,
        ),
        0,
      );
      expect(manager.debugBackfillScanCount, 1);
      expect(historyReads, 1);

      // Persisted across restart: init() + backfill still skips scanning.
      await manager.init();
      expect(
        manager.backfillMarkedComicsInfo(
          histories: countingHistories(),
          save: false,
        ),
        0,
      );
      expect(manager.debugBackfillScanCount, 1);
      expect(historyReads, 1);

      // Now add history for missing_1 and run with forceRecheck (import/merge path).
      await HistoryManager().addHistory(
        History(
          HistoryType.nhentai,
          DateTime(2026, 2, 1),
          'Now In History',
          'Auth',
          'https://example.com/now.jpg',
          1,
          1,
          'missing_1',
        ),
      );
      expect(
        manager.backfillMarkedComicsInfo(save: false, forceRecheck: true),
        1,
      );
      expect(manager.debugBackfillScanCount, 2);
      expect(
        manager.getMarkedComic('missing_1', FavoriteType.nhentai)!.name,
        'Now In History',
      );

      // After forceRecheck, missing_2 is still checked, so normal call skips scanning again.
      expect(
        manager.backfillMarkedComicsInfo(
          histories: countingHistories(),
          save: false,
        ),
        0,
      );
      expect(manager.debugBackfillScanCount, 2);
      expect(historyReads, 1);

      // Partial refreshMarkInfoIfMarked (name without cover) resets info_checked = 0,
      // allowing the next backfill to try filling the remaining missing cover.
      final partial = FavoriteItem(
        target: 'missing_2',
        name: 'Partial Name',
        author: '',
        coverPath: '',
        type: FavoriteType.picacg,
        tags: const [],
      );
      expect(manager.refreshMarkInfoIfMarked(partial, save: false), isTrue);
      expect(
        manager.backfillMarkedComicsInfo(
          histories: countingHistories(),
          save: false,
        ),
        0,
      );
      expect(manager.debugBackfillScanCount, 3);
      expect(historyReads, 2);
    });
  });

  group('Filtering (multi-state OR, multi-label AND) and sorting', () {
    test('filters by multiple states (OR), multiple labels (AND), and sorts by time or name',
        () {
      final manager = LocalFavoritesManager();
      final lGood = manager.createMarkLabel('精品');
      final lLong = manager.createMarkLabel('长篇');
      final lDone = manager.createMarkLabel('完结');

      final cBeta = _comic('c1', 'Beta Story', type: FavoriteType.nhentai);
      final cAlpha = _comic('c2', 'alpha tale', type: FavoriteType.picacg);
      final cGamma = _comic('c3', 'Gamma Chronicle', type: FavoriteType.jm);
      final cDelta = _comic('c4', 'Delta Only Label', type: FavoriteType.ehentai);

      // cBeta: reading, labels [精品, 长篇], t=2000
      manager.setReadingState(
        cBeta.target,
        cBeta.type,
        ReadingState.reading,
        comic: cBeta,
        now: DateTime.fromMillisecondsSinceEpoch(2000),
      );
      manager.addLabelToComic(
        cBeta.target,
        cBeta.type,
        lGood.id,
        comic: cBeta,
        now: DateTime.fromMillisecondsSinceEpoch(2000),
      );
      manager.addLabelToComic(
        cBeta.target,
        cBeta.type,
        lLong.id,
        comic: cBeta,
        now: DateTime.fromMillisecondsSinceEpoch(2000),
      );

      // cAlpha: finished, labels [精品, 完结], t=4000
      manager.setReadingState(
        cAlpha.target,
        cAlpha.type,
        ReadingState.finished,
        comic: cAlpha,
        now: DateTime.fromMillisecondsSinceEpoch(4000),
      );
      manager.addLabelToComic(
        cAlpha.target,
        cAlpha.type,
        lGood.id,
        comic: cAlpha,
        now: DateTime.fromMillisecondsSinceEpoch(4000),
      );
      manager.addLabelToComic(
        cAlpha.target,
        cAlpha.type,
        lDone.id,
        comic: cAlpha,
        now: DateTime.fromMillisecondsSinceEpoch(4000),
      );

      // cGamma: reading, no labels, t=1000
      manager.setReadingState(
        cGamma.target,
        cGamma.type,
        ReadingState.reading,
        comic: cGamma,
        now: DateTime.fromMillisecondsSinceEpoch(1000),
      );

      // cDelta: unread, labels [精品, 长篇], t=3000
      manager.addLabelToComic(
        cDelta.target,
        cDelta.type,
        lGood.id,
        comic: cDelta,
        now: DateTime.fromMillisecondsSinceEpoch(3000),
      );
      manager.addLabelToComic(
        cDelta.target,
        cDelta.type,
        lLong.id,
        comic: cDelta,
        now: DateTime.fromMillisecondsSinceEpoch(3000),
      );

      // Default sort: timeDesc -> cAlpha (4000), cDelta (3000), cBeta (2000), cGamma (1000).
      expect(
        manager.getAllMarkedComics().map((e) => e.target),
        ['c2', 'c4', 'c1', 'c3'],
      );

      // timeAsc -> cGamma, cBeta, cDelta, cAlpha.
      expect(
        manager
            .getAllMarkedComics(sort: MarkedComicsSort.timeAsc)
            .map((e) => e.target),
        ['c3', 'c1', 'c4', 'c2'],
      );

      // nameAsc (case-insensitive) -> alpha, Beta, Delta, Gamma.
      expect(
        manager
            .getAllMarkedComics(sort: MarkedComicsSort.nameAsc)
            .map((e) => e.target),
        ['c2', 'c1', 'c4', 'c3'],
      );

      // nameDesc -> Gamma, Delta, Beta, alpha.
      expect(
        manager
            .getAllMarkedComics(sort: MarkedComicsSort.nameDesc)
            .map((e) => e.target),
        ['c3', 'c4', 'c1', 'c2'],
      );

      // Multi-state OR: reading OR finished -> cAlpha, cBeta, cGamma (excludes unread cDelta).
      expect(
        manager
            .getAllMarkedComics(
              states: {ReadingState.reading, ReadingState.finished},
            )
            .map((e) => e.target),
        ['c2', 'c1', 'c3'],
      );

      // Multi-state OR: unread OR finished -> cAlpha, cDelta.
      expect(
        manager
            .getAllMarkedComics(
              states: {ReadingState.unread, ReadingState.finished},
            )
            .map((e) => e.target),
        ['c2', 'c4'],
      );

      // Multi-label AND: 精品 AND 长篇 -> cDelta (3000), cBeta (2000).
      expect(
        manager
            .getAllMarkedComics(labelIds: {lGood.id, lLong.id})
            .map((e) => e.target),
        ['c4', 'c1'],
      );

      // Combined: (reading OR finished) AND (精品 AND 长篇) -> only cBeta.
      expect(
        manager
            .getAllMarkedComics(
              states: {ReadingState.reading, ReadingState.finished},
              labelIds: {lGood.id, lLong.id},
            )
            .map((e) => e.target),
        ['c1'],
      );

      // Impossible label combination: 长篇 AND 完结 -> empty.
      expect(
        manager.getAllMarkedComics(labelIds: {lLong.id, lDone.id}),
        isEmpty,
      );
    });
  });

  group('Export / import roundtrip & legacy backup import', () {
    test('export and import roundtrip preserves comic_marks metadata without exporting comic_mark_info table',
        () async {
      final manager = LocalFavoritesManager();
      final lGood = manager.createMarkLabel('精品');
      final lShort = manager.createMarkLabel('短篇');

      // Mark two comics NOT in any local favorite folder (one with state+labels, one label-only)
      // so metadata MUST come from comic_marks in the backup.
      final nonFavComic = _comic(
        'marked_only_1',
        'Standalone Marked Comic',
        author: 'Solo Author',
        coverPath: 'https://example.com/standalone.png',
        type: FavoriteType.nhentai,
      );
      final labelOnlyComic = _comic(
        'marked_label_only_2',
        'Standalone Label Only',
        author: 'Label Author',
        coverPath: 'https://example.com/label_only.png',
        type: FavoriteType.picacg,
      );
      final ts = DateTime.fromMillisecondsSinceEpoch(1710000123000);
      final ts2 = DateTime.fromMillisecondsSinceEpoch(1710000456000);
      manager.setReadingState(
        nonFavComic.target,
        nonFavComic.type,
        ReadingState.finished,
        comic: nonFavComic,
        now: ts,
      );
      manager.addLabelToComic(
        nonFavComic.target,
        nonFavComic.type,
        lGood.id,
        comic: nonFavComic,
        now: ts,
      );
      manager.addLabelToComic(
        nonFavComic.target,
        nonFavComic.type,
        lShort.id,
        comic: nonFavComic,
        now: ts,
      );
      manager.addLabelToComic(
        labelOnlyComic.target,
        labelOnlyComic.type,
        lGood.id,
        comic: labelOnlyComic,
        now: ts2,
      );

      final backupPath = '${archivesDir.path}/marks_roundtrip.picadata';
      await exportDataToFile(
        backupPath,
        categories: {UserDataCategory.localFavorites},
      );

      // Verify exported local_favorite.db does NOT contain comic_mark_info table.
      final inspectDbPath = '${tempDir.path}/exported_inspect.db';
      final reader = const _TestZipBackend().openRead(backupPath);
      try {
        final dbEntry = reader
            .getAllEntries()
            .firstWhere((e) => e.name == 'local_favorite.db');
        dbEntry.extractToFile(inspectDbPath);
      } finally {
        reader.close();
      }
      final exportedRaw = sqlite3.open(inspectDbPath);
      try {
        final exportedTables = exportedRaw
            .select("SELECT name FROM sqlite_master WHERE type='table';")
            .map((r) => r['name'] as String)
            .toSet();
        expect(exportedTables, isNot(contains('comic_mark_info')));
        expect(exportedTables, contains('comic_marks'));
      } finally {
        exportedRaw.dispose();
      }

      // Wipe local database completely and import back.
      await manager.clearAll();
      expect(manager.getAllMarkedComics(), isEmpty);

      final ok = await importData(backupPath, {UserDataCategory.localFavorites});
      expect(ok, isTrue);

      final restored = manager.getMarkedComic('marked_only_1', FavoriteType.nhentai);
      expect(restored, isNotNull);
      expect(restored!.name, 'Standalone Marked Comic');
      expect(restored.author, 'Solo Author');
      expect(restored.coverPath, 'https://example.com/standalone.png');
      expect(restored.displaySource, 'nhentai');
      expect(restored.updatedAt, ts.millisecondsSinceEpoch);
      expect(restored.marks.state, ReadingState.finished);
      expect(restored.marks.labels.map((e) => e.name), ['精品', '短篇']);

      final restoredLabelOnly =
          manager.getMarkedComic('marked_label_only_2', FavoriteType.picacg);
      expect(restoredLabelOnly, isNotNull);
      expect(restoredLabelOnly!.name, 'Standalone Label Only');
      expect(restoredLabelOnly.author, 'Label Author');
      expect(restoredLabelOnly.coverPath, 'https://example.com/label_only.png');
      expect(restoredLabelOnly.updatedAt, ts2.millisecondsSinceEpoch);
      expect(restoredLabelOnly.marks.state, ReadingState.unread);
      expect(restoredLabelOnly.marks.labels.map((e) => e.name), ['精品']);
      expect(manager.folderNames, isEmpty);
    });

    test(
        'imports beta backup containing legacy comic_mark_info table cleanly without creating folder',
        () async {
      final srcDbPath = '${tempDir.path}/beta_backup_fav.db';
      final src = sqlite3.open(srcDbPath);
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
      src.execute("""
        CREATE TABLE comic_mark_info (
          target TEXT NOT NULL,
          type INT NOT NULL,
          name TEXT NOT NULL DEFAULT '',
          author TEXT NOT NULL DEFAULT '',
          cover_path TEXT NOT NULL DEFAULT '',
          source TEXT NOT NULL DEFAULT '',
          updated_at INT NOT NULL DEFAULT 0,
          PRIMARY KEY (target, type)
        );
      """);
      src.execute(
          "INSERT INTO mark_labels (id, name, display_order) VALUES (1, '旧测标签', 0);");
      src.execute(
          "INSERT INTO comic_mark_labels (target, type, label_id) VALUES ('beta_imp_1', 6, 1);");
      src.execute("""
        INSERT INTO comic_mark_info (target, type, name, author, cover_path, source, updated_at)
        VALUES ('beta_imp_1', 6, 'Beta Imported', 'Beta Author', 'https://example.com/bi.png', 'nhentai', 8888);
      """);
      src.dispose();

      final zipPath = '${archivesDir.path}/beta_backup.picadata';
      _writeZip(zipPath, {'local_favorite.db': File(srcDbPath)});

      final ok = await importData(zipPath, {UserDataCategory.localFavorites});
      expect(ok, isTrue);

      final manager = LocalFavoritesManager();
      expect(manager.folderNames, isEmpty);
      final restored = manager.getMarkedComic('beta_imp_1', FavoriteType.nhentai)!;
      expect(restored.name, 'Beta Imported');
      expect(restored.author, 'Beta Author');
      expect(restored.coverPath, 'https://example.com/bi.png');
      expect(restored.updatedAt, 8888);
      expect(restored.marks.state, ReadingState.unread);
      expect(restored.marks.labels.map((e) => e.name), ['旧测标签']);
    });

    test(
        'imports 5.4.0 backup (no comic_mark_info) without error and backfills from favorites and history',
        () async {
      // Build a 5.4.0-style local_favorite.db + history.db archive.
      final srcFavDbPath = '${tempDir.path}/legacy_540_fav.db';
      final srcFav = sqlite3.open(srcFavDbPath);
      srcFav.execute("""
        CREATE TABLE folder_order (
          folder_name text primary key,
          order_value int
        );
      """);
      srcFav.execute("""
        CREATE TABLE "OldFolder" (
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
      srcFav.execute("""
        INSERT INTO "OldFolder"
        VALUES ('fav_legacy', 'Legacy Fav Name', 'Legacy Author', 0, '', 'https://example.com/lf.png', '2026-01-01 00:00:00', 0);
      """);
      srcFav.execute("""
        CREATE TABLE comic_marks (
          target TEXT NOT NULL,
          type INT NOT NULL,
          state INT NOT NULL,
          PRIMARY KEY (target, type)
        );
      """);
      srcFav.execute("""
        CREATE TABLE mark_labels (
          id INTEGER PRIMARY KEY,
          name TEXT NOT NULL UNIQUE,
          display_order INT NOT NULL DEFAULT 0
        );
      """);
      srcFav.execute("""
        CREATE TABLE comic_mark_labels (
          target TEXT NOT NULL,
          type INT NOT NULL,
          label_id INT NOT NULL,
          PRIMARY KEY (target, type, label_id)
        );
      """);
      srcFav.execute(
          "INSERT INTO mark_labels (id, name, display_order) VALUES (10, '收藏夹旧标', 0);");
      srcFav.execute(
          "INSERT INTO comic_marks (target, type, state) VALUES ('fav_legacy', 0, 1);");
      srcFav.execute(
          "INSERT INTO comic_marks (target, type, state) VALUES ('hist_legacy', 6, 2);");
      srcFav.execute(
          "INSERT INTO comic_marks (target, type, state) VALUES ('orphan_legacy', 1, 1);");
      srcFav.execute(
          "INSERT INTO comic_mark_labels (target, type, label_id) VALUES ('orphan_legacy', 1, 10);");
      srcFav.dispose();

      final srcHistDbPath = '${tempDir.path}/legacy_540_hist.db';
      final srcHist = sqlite3.open(srcHistDbPath);
      srcHist.execute("""
        CREATE TABLE history (
          target text primary key,
          title text,
          subtitle text,
          cover text,
          time int,
          type int,
          ep int,
          page int,
          readEpisode text,
          max_page int
        );
      """);
      srcHist.execute("""
        CREATE TABLE image_favorites (
          id text,
          cover text,
          title text,
          ep int,
          page int,
          other text,
          primary key (id, ep, page)
        );
      """);
      // HistoryType.nhentai is 5.
      srcHist.execute("""
        INSERT INTO history
        VALUES ('hist_legacy', 'Legacy Hist Comic', 'Hist Auth', 'https://example.com/lh.png', 1700000000000, 5, 1, 1, '', null);
      """);
      srcHist.dispose();

      final legacyZip = '${archivesDir.path}/legacy_540.picadata';
      _writeZip(legacyZip, {
        'local_favorite.db': File(srcFavDbPath),
        'history.db': File(srcHistDbPath),
      });

      final ok = await importData(
        legacyZip,
        {UserDataCategory.localFavorites, UserDataCategory.history},
      );
      expect(ok, isTrue);

      final manager = LocalFavoritesManager();
      final mFav = manager.getMarkedComic('fav_legacy', FavoriteType.picacg)!;
      expect(mFav.name, 'Legacy Fav Name');
      expect(mFav.author, 'Legacy Author');
      expect(mFav.coverPath, 'https://example.com/lf.png');
      expect(mFav.marks.state, ReadingState.reading);

      final mHist = manager.getMarkedComic('hist_legacy', FavoriteType.nhentai)!;
      expect(mHist.name, 'Legacy Hist Comic');
      expect(mHist.author, 'Hist Auth');
      expect(mHist.coverPath, 'https://example.com/lh.png');
      expect(mHist.marks.state, ReadingState.finished);

      final mOrphan =
          manager.getMarkedComic('orphan_legacy', FavoriteType.ehentai)!;
      expect(mOrphan.hasInfo, isFalse);
      expect(mOrphan.displayName, 'orphan_legacy');
      expect(mOrphan.displaySource, 'ehentai');
      expect(mOrphan.marks.state, ReadingState.reading);
      expect(mOrphan.marks.labels.map((e) => e.name), ['收藏夹旧标']);
    });

    test('imports pre-5.4.0 backup without mark tables while preserving existing mark info',
        () async {
      final manager = LocalFavoritesManager();
      final existing = _comic(
        'keep_me',
        'Keep Existing Info',
        author: 'Local Author',
        coverPath: 'https://example.com/keep.png',
      );
      final ts = DateTime.fromMillisecondsSinceEpoch(1711111111000);
      manager.setReadingState(
        existing.target,
        existing.type,
        ReadingState.reading,
        comic: existing,
        now: ts,
      );

      final srcDbPath = '${tempDir.path}/legacy_pre540.db';
      final src = sqlite3.open(srcDbPath);
      src.execute("""
        CREATE TABLE "Pre540Folder" (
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
        INSERT INTO "Pre540Folder"
        VALUES ('pre1', 'Old Comic', 'Old Auth', 6, '', 'https://example.com/pre1.png', '2025-01-01 00:00:00', 0);
      """);
      src.dispose();

      final zipPath = '${archivesDir.path}/legacy_pre540.picadata';
      _writeZip(zipPath, {'local_favorite.db': File(srcDbPath)});

      final ok = await importData(zipPath, {UserDataCategory.localFavorites});
      expect(ok, isTrue);
      expect(manager.folderNames, contains('Pre540Folder'));

      final kept = manager.getMarkedComic('keep_me', FavoriteType.nhentai)!;
      expect(kept.name, 'Keep Existing Info');
      expect(kept.author, 'Local Author');
      expect(kept.coverPath, 'https://example.com/keep.png');
      expect(kept.updatedAt, ts.millisecondsSinceEpoch);
      expect(kept.marks.state, ReadingState.reading);
    });
  });

  group('MarkedComicsPage & FavoritesPage widget tests', () {
    testWidgets('FavoritesPage has 已标记 entry that navigates to MarkedComicsPage',
        (tester) async {
      final controller = StateController.put(FavoritesPageController());
      controller.selectingFolder = true;
      controller.current = null;
      controller.isNetwork = null;

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.navigatorKey,
          home: Scaffold(body: FavoritesPage()),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('已标记'), findsOneWidget);
      await tester.tap(find.text('已标记'));
      await tester.pumpAndSettle();

      expect(find.byType(MarkedComicsPage), findsOneWidget);
      expect(find.text('已标记漫画'), findsOneWidget);
      expect(find.text('暂无已标记漫画'), findsOneWidget);
    });

    testWidgets(
        'MarkedComicsPage supports multi-state OR filter, multi-label AND filter, sorting, missing-info fallback, and opening ComicPage',
        (tester) async {
      final manager = LocalFavoritesManager();
      final lGood = manager.createMarkLabel('精品');
      final lLong = manager.createMarkLabel('长篇');

      String? openedSourceKey;
      String? openedId;
      String? openedCover;

      const stubSourceKey = 'nhentai';
      ComicSource.sources.removeWhere((s) => s.key == stubSourceKey);
      ComicSource.sources.add(
        ComicSource.named(
          name: 'nhentai',
          key: stubSourceKey,
          filePath: 'test',
          comicPageBuilder: (context, id, cover) {
            openedSourceKey = stubSourceKey;
            openedId = id;
            openedCover = cover;
            return Scaffold(body: Text('Opened $id'));
          },
        ),
      );

      final c1 = _comic('m1', 'Zeta Reading', author: 'Auth1');
      final c2 = _comic('m2', 'Alpha Finished', author: 'Auth2');
      final c3 = _comic('m3', 'Mid Label Only', author: 'Auth3');

      LocalFavoriteTile.cache['m1'] = dummyCover;
      LocalFavoriteTile.cache['m2'] = dummyCover;
      LocalFavoriteTile.cache['m3'] = dummyCover;

      manager.setReadingState(
        c1.target,
        c1.type,
        ReadingState.reading,
        comic: c1,
        now: DateTime.fromMillisecondsSinceEpoch(2000),
      );
      manager.addLabelToComic(
        c1.target,
        c1.type,
        lGood.id,
        comic: c1,
        now: DateTime.fromMillisecondsSinceEpoch(2000),
      );
      manager.addLabelToComic(
        c1.target,
        c1.type,
        lLong.id,
        comic: c1,
        now: DateTime.fromMillisecondsSinceEpoch(2000),
      );

      manager.setReadingState(
        c2.target,
        c2.type,
        ReadingState.finished,
        comic: c2,
        now: DateTime.fromMillisecondsSinceEpoch(4000),
      );
      manager.addLabelToComic(
        c2.target,
        c2.type,
        lGood.id,
        comic: c2,
        now: DateTime.fromMillisecondsSinceEpoch(4000),
      );

      manager.addLabelToComic(
        c3.target,
        c3.type,
        lGood.id,
        comic: c3,
        now: DateTime.fromMillisecondsSinceEpoch(3000),
      );
      manager.addLabelToComic(
        c3.target,
        c3.type,
        lLong.id,
        comic: c3,
        now: DateTime.fromMillisecondsSinceEpoch(3000),
      );

      // Also add a legacy mark without comic_mark_info.
      manager.setReadingState(
        'legacy_id_99',
        FavoriteType.nhentai,
        ReadingState.reading,
        now: DateTime.fromMillisecondsSinceEpoch(1000),
      );

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.navigatorKey,
          home: const MarkedComicsPage(),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('4 个结果'), findsOneWidget);
      expect(find.text('Zeta Reading'), findsOneWidget);
      expect(find.text('Alpha Finished'), findsOneWidget);
      expect(find.text('Mid Label Only'), findsOneWidget);
      expect(find.text('legacy_id_99'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // Multi-select reading states: 在看 + 看完 (OR) -> excludes unread c3.
      await tester.tap(find.widgetWithText(FilterChip, '在看'));
      await tester.pumpAndSettle();
      expect(find.text('2 个结果'), findsOneWidget);
      expect(find.text('Zeta Reading'), findsOneWidget);
      expect(find.text('legacy_id_99'), findsOneWidget);
      expect(find.text('Alpha Finished'), findsNothing);

      await tester.tap(find.widgetWithText(FilterChip, '看完'));
      await tester.pumpAndSettle();
      expect(find.text('3 个结果'), findsOneWidget);
      expect(find.text('Zeta Reading'), findsOneWidget);
      expect(find.text('Alpha Finished'), findsOneWidget);
      expect(find.text('legacy_id_99'), findsOneWidget);
      expect(find.text('Mid Label Only'), findsNothing);

      // Multi-select labels: 精品 + 长篇 (AND) combined with (在看 OR 看完) -> only Zeta Reading.
      await tester.tap(find.widgetWithText(FilterChip, '精品'));
      await tester.pumpAndSettle();
      expect(find.text('2 个结果'), findsOneWidget);
      await tester.tap(find.widgetWithText(FilterChip, '长篇'));
      await tester.pumpAndSettle();
      expect(find.text('1 个结果'), findsOneWidget);
      expect(find.text('Zeta Reading'), findsOneWidget);

      // Reset filter shows all 4 again.
      await tester.tap(find.byTooltip('重置'));
      await tester.pumpAndSettle();
      expect(find.text('4 个结果'), findsOneWidget);

      // Sort by Name A-Z -> Alpha Finished is before Zeta Reading.
      await tester.tap(find.byTooltip('排序方式'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('按名字 A-Z'));
      await tester.pumpAndSettle();

      final alphaPos = tester.getTopLeft(find.text('Alpha Finished'));
      final zetaPos = tester.getTopLeft(find.text('Zeta Reading'));
      expect(
        alphaPos.dy < zetaPos.dy ||
            (alphaPos.dy == zetaPos.dy && alphaPos.dx < zetaPos.dx),
        isTrue,
      );

      // Tap tile opens ComicPage with matching sourceKey, id, cover.
      await tester.tap(find.text('Alpha Finished'));
      await tester.pumpAndSettle();
      expect(openedSourceKey, 'nhentai');
      expect(openedId, 'm2');
      expect(openedCover, 'https://example.com/m2.png');
      expect(find.text('Opened m2'), findsOneWidget);

      // Go back and verify brief mode on narrow screen renders without overflow.
      Navigator.of(tester.element(find.text('Opened m2'))).pop();
      await tester.pumpAndSettle();

      appdata.settings[44] = '1,1.0';
      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.navigatorKey,
          home: const SizedBox(
            width: 360,
            height: 640,
            child: MarkedComicsPage(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.text('Alpha Finished'), findsOneWidget);
      expect(find.text('legacy_id_99'), findsOneWidget);
      // Long press opens menu and 清除标记 removes the comic live.
      await tester.longPress(
        find.ancestor(
          of: find.text('Alpha Finished'),
          matching: find.byType(MarkedComicTile),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('查看详情'), findsOneWidget);
      expect(find.text('标记'), findsOneWidget);
      expect(find.text('清除标记'), findsOneWidget);

      await tester.tap(find.text('清除标记'));
      await tester.pumpAndSettle();
      expect(find.text('Alpha Finished'), findsNothing);
      expect(find.text('3 个结果'), findsOneWidget);
      expect(manager.getMarkedComic('m2', FavoriteType.nhentai), isNull);
    });

    testWidgets(
        'opening ComicPage detail backfills missing mark info when detail loads',
        (tester) async {
      final manager = LocalFavoritesManager();
      const customKey = 'test_backfill_source';
      final customType = FavoriteType(customKey.hashCode);

      ComicSource.sources.removeWhere((s) => s.key == customKey);
      ComicSource.sources.add(
        ComicSource.named(
          name: 'TestBackfillSrc',
          key: customKey,
          filePath: 'test',
          loadComicInfo: (id) async => Res(
            ComicInfoData(
              'Loaded Title',
              'Loaded Author',
              _testCoverUrl,
              'Desc',
              const {},
              null,
              null,
              null,
              0,
              null,
              customKey,
              id,
            ),
          ),
        ),
      );

      // Create an old mark without info.
      final raw = sqlite3.open('${App.dataPath}/local_favorite.db');
      try {
        raw.execute(
          "INSERT INTO comic_marks (target, type, state) VALUES (?, ?, 1);",
          ['custom_42', customType.key],
        );
      } finally {
        raw.dispose();
      }
      await manager.init();
      expect(manager.getMarkedComic('custom_42', customType)!.hasInfo, isFalse);

      await tester.pumpWidget(
        MaterialApp(
          navigatorKey: App.navigatorKey,
          home: const ComicPage(
            sourceKey: customKey,
            id: 'custom_42',
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 400));

      final updated = manager.getMarkedComic('custom_42', customType)!;
      expect(updated.hasInfo, isTrue);
      expect(updated.name, 'Loaded Title');
      expect(updated.author, 'Loaded Author');
      expect(updated.coverPath, _testCoverUrl);
      expect(updated.displaySource, 'TestBackfillSrc');
      expect(updated.updatedAt, 0);
    });
  });
}
