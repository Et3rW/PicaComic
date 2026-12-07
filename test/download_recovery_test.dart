import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/custom_download_model.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/download_recovery.dart';
import 'package:pica_comic/network/htmanga_network/ht_download_model.dart';
import 'package:pica_comic/network/htmanga_network/models.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/network/rule34video/models.dart';
import 'package:pica_comic/tools/io_extensions.dart';
import 'package:pica_comic/tools/translations.dart';

import 'support/fake_http.dart';

void _writeBytes(String path, List<int> bytes) {
  final file = File(path);
  file.createSync(recursive: true);
  file.writeAsBytesSync(bytes);
}

void main() {
  final http = useFakeHttp();

  late Directory dataRoot;
  late Directory root;
  late String downloadDir;

  setUpAll(() {
    dataRoot = Directory.systemTemp.createTempSync('pica_recovery_data');
    App.dataPath = dataRoot.path;
    AppTranslation.translations = {};
  });

  tearDownAll(() {
    if (dataRoot.existsSync()) {
      dataRoot.deleteSync(recursive: true);
    }
  });

  setUp(() async {
    root = Directory.systemTemp.createTempSync('pica_download_recovery_test');
    downloadDir = '${root.path}/download';
    Directory(downloadDir).createSync(recursive: true);

    for (final name in ['local_favorite.db', 'history.db']) {
      final f = File('${dataRoot.path}/$name');
      if (f.existsSync()) f.deleteSync();
    }

    appdata = Appdata();
    DownloadManager.defaultPathOverride = () async => downloadDir;
    await DownloadManager().init();

    LocalFavoritesManager.cache = null;
    HistoryManager.cache = null;
  });

  tearDown(() {
    DownloadManager().dispose();
    DownloadManager.defaultPathOverride = null;
    if (LocalFavoritesManager().isInitialized) {
      LocalFavoritesManager().close();
    }
    LocalFavoritesManager.cache = null;
    HistoryManager.cache = null;
    ComicSource.sources.removeWhere((s) => s.key == 'test_custom');
    root.deleteSync(recursive: true);
  });

  group('name normalization and matching', () {
    test('matches sanitized titles and duplicate suffixes', () {
      const title = 'A:B/C?D*E<F>G|H"I';
      final dirName = sanitizeFileName(title);

      expect(isTitleMatchingFolder(dirName, title), isTrue);
      expect(isTitleMatchingFolder('$dirName(1)', title), isTrue);
      expect(isTitleMatchingFolder('$dirName(12)', title), isTrue);
      expect(isTitleMatchingFolder('${dirName}0', title), isTrue);
    });

    test('does not confuse titles ending in different numbers', () {
      expect(isTitleMatchingFolder('Comic Vol 2', 'Comic Vol 1'), isFalse);
      expect(isTitleMatchingFolder('Comic Vol 1(1)', 'Comic Vol 1'), isTrue);
      expect(isTitleMatchingFolder('Comic(1)', 'Comic(1)'), isTrue);
      expect(isTitleMatchingFolder('Comic(1)(2)', 'Comic(1)'), isTrue);
    });

    test('matches against local favorites and reading history', () async {
      await LocalFavoritesManager().init();
      await HistoryManager().init();

      LocalFavoritesManager().createFolder('Default');
      LocalFavoritesManager().addComic(
        'Default',
        FavoriteItem(
          target: '404929',
          name: 'Sample: Comic/Title',
          coverPath: 'https://example.com/cover.jpg',
          author: 'Author A',
          type: FavoriteType.htManga,
          tags: const [],
        ),
      );
      await HistoryManager().addHistory(
        History(
          HistoryType.jmComic,
          DateTime.now(),
          'History Only Comic',
          'Author B',
          'https://example.com/jm.jpg',
          1,
          0,
          '998877',
        ),
      );

      final favFolder = findValidDirectoryName(downloadDir, 'Sample: Comic/Title');
      _writeBytes('$downloadDir/$favFolder/0.jpg', [1, 2, 3]);
      final dupFolder = findValidDirectoryName(downloadDir, 'Sample: Comic/Title');
      _writeBytes('$downloadDir/$dupFolder/0.jpg', [1, 2, 3]);
      _writeBytes('$downloadDir/History Only Comic/1/0.jpg', [4, 5, 6]);

      final service = DownloadRecoveryService();
      final scanned = service.scan();
      // The page scans in another isolate; it must find the same.
      final inBackground = await service.scanInBackground();
      expect(inBackground.map((f) => f.directoryName).toSet(),
          scanned.map((f) => f.directoryName).toSet());
      expect(inBackground.map((f) => f.candidates.length),
          scanned.map((f) => f.candidates.length));

      expect(scanned.map((f) => f.directoryName).toSet(), {
        favFolder,
        dupFolder,
        'History Only Comic',
      });

      final matchedFav =
          scanned.firstWhere((f) => f.directoryName == dupFolder);
      expect(matchedFav.candidates, hasLength(1));
      expect(matchedFav.candidates.first.sourceKey, 'htmanga');
      expect(matchedFav.candidates.first.target, '404929');
      expect(matchedFav.candidates.first.origin, RecoveryCandidateOrigin.favorite);

      final matchedHistory =
          scanned.firstWhere((f) => f.directoryName == 'History Only Comic');
      expect(matchedHistory.candidates, hasLength(1));
      expect(matchedHistory.candidates.first.sourceKey, 'jm');
      expect(matchedHistory.candidates.first.target, '998877');
      expect(
        matchedHistory.candidates.first.origin,
        RecoveryCandidateOrigin.history,
      );
    });
  });

  group('folder scanning', () {
    test('detects unlinked chaptered/single folders and skips non-comics', () {
      // Already referenced folder should be excluded.
      final existingComic = DownloadedHtComic(
        const HtComicInfo('100', '', 'Existing', '', 1, {}, '', 'u', '', 0, []),
        0.5,
      );
      _writeBytes('$downloadDir/Existing/0.jpg', [1, 2, 3]);
      DownloadManager().addRecoveredDownload(existingComic, 'Existing');

      // Single-chapter comic folder with cover.jpg and 2 images.
      _writeBytes('$downloadDir/SingleComic/cover.jpg', [9, 9, 9]);
      _writeBytes('$downloadDir/SingleComic/0.jpg', [1, 2, 3, 4]);
      _writeBytes('$downloadDir/SingleComic/1.webp', [5, 6, 7, 8]);

      // Chaptered comic folder with chapters 1 and 3 (plus an empty chapter 2).
      _writeBytes('$downloadDir/ChapterComic/cover.jpg', [9, 9, 9]);
      _writeBytes('$downloadDir/ChapterComic/1/0.jpg', [1, 2]);
      _writeBytes('$downloadDir/ChapterComic/1/1.jpg', [3, 4]);
      Directory('$downloadDir/ChapterComic/2').createSync(recursive: true);
      _writeBytes('$downloadDir/ChapterComic/3/0.png', [5, 6]);

      // Non-comic / invalid folders that must be skipped.
      Directory('$downloadDir/.hidden').createSync(recursive: true);
      _writeBytes('$downloadDir/.hidden/0.jpg', [1]);
      Directory('$downloadDir/EmptyFolder').createSync(recursive: true);
      _writeBytes('$downloadDir/CoverOnly/cover.jpg', [1]);
      _writeBytes('$downloadDir/VideoOnly/cover.jpg', [1]);
      _writeBytes('$downloadDir/VideoOnly/video.mp4', [1, 2, 3]);
      _writeBytes('$downloadDir/stray_file.txt', [1]);

      final folders = DownloadRecoveryService().scan(candidatePool: const []);
      expect(folders.map((f) => f.directoryName).toList(), [
        'ChapterComic',
        'SingleComic',
      ]);

      final chaptered = folders[0];
      expect(chaptered.hasChapters, isTrue);
      expect(chaptered.chapterNumbers, [1, 3]);
      expect(chaptered.downloadedEps, [0, 2]);
      expect(chaptered.imageCount, 3);
      expect(chaptered.coverFile, isNotNull);

      final single = folders[1];
      expect(single.hasChapters, isFalse);
      expect(single.chapterNumbers, isEmpty);
      expect(single.downloadedEps, [0]);
      expect(single.imageCount, 2);
      expect(single.coverFile, isNotNull);
    });
  });

  group('recovery write-back and DownloadManager access', () {
    test('recovers single-chapter htmanga comic via FakeHttp without moving files',
        () async {
      http.file('photos-index-page-1-aid-404929', 'htmanga/info.html');

      const folderName = '样本标题(1)';
      _writeBytes('$downloadDir/$folderName/cover.jpg', [0xFF, 0xD8, 0xFF]);
      _writeBytes('$downloadDir/$folderName/0.jpg', [10, 20, 30]);
      _writeBytes('$downloadDir/$folderName/1.jpg', [40, 50, 60]);

      final service = DownloadRecoveryService();
      final scanned = service.scan(candidatePool: const []);
      expect(scanned, hasLength(1));
      final folder = scanned.first;

      const candidate = RecoveryCandidate(
        sourceKey: 'htmanga',
        sourceName: '绅士漫画',
        target: '404929',
        title: '样本标题',
        origin: RecoveryCandidateOrigin.search,
      );

      final result = await service.recoverFolder(folder, candidate);
      expect(result.status, RecoveryStatus.success);
      expect(result.item, isA<DownloadedHtComic>());
      expect(result.item!.id, 'Ht404929');

      // Record is persisted and readable via DownloadManager.
      final stored = await DownloadManager().getComicOrNull('Ht404929');
      expect(stored, isNotNull);
      expect(stored!.directory, folderName);
      expect(stored.comicSize, greaterThan(0));

      // Images are accessible at the existing folder path without moving files.
      expect(await DownloadManager().getComicLength('Ht404929'), 2);
      expect(
        DownloadManager().getImage('Ht404929', 0, 0).readAsBytesSync(),
        [10, 20, 30],
      );
      expect(
        DownloadManager().getImage('Ht404929', 0, 1).readAsBytesSync(),
        [40, 50, 60],
      );
      expect(Directory('$downloadDir/$folderName').existsSync(), isTrue);
      // Recovered folder no longer shows up in subsequent scans.
      expect(service.scan(candidatePool: const []), isEmpty);
    });

    test('recovers chaptered htmanga collection via FakeHttp with actual chapters',
        () async {
      http.file('photos-index-page-1-aid-500001', 'htmanga/collection.html');

      const folderName = '合集文件夹';
      _writeBytes('$downloadDir/$folderName/cover.jpg', [1, 2]);
      _writeBytes('$downloadDir/$folderName/1/0.jpg', [11, 12]);
      _writeBytes('$downloadDir/$folderName/1/1.jpg', [13, 14]);
      _writeBytes('$downloadDir/$folderName/3/0.webp', [31, 32]);

      final service = DownloadRecoveryService();
      final folder = service.scan(candidatePool: const []).single;
      expect(folder.hasChapters, isTrue);
      expect(folder.chapterNumbers, [1, 3]);

      const candidate = RecoveryCandidate(
        sourceKey: 'htmanga',
        sourceName: '绅士漫画',
        target: '500001',
        title: '合集样本',
        origin: RecoveryCandidateOrigin.search,
      );

      final result = await service.recoverFolder(folder, candidate);
      expect(result.status, RecoveryStatus.success);
      final stored = await DownloadManager().getComicOrNull('Ht500001');
      expect(stored, isNotNull);
      expect(stored!.downloadedEps, [0, 2]);

      expect(await DownloadManager().getEpLength('Ht500001', 1), 2);
      expect(await DownloadManager().getEpLength('Ht500001', 3), 1);
      expect(
        DownloadManager().getImage('Ht500001', 1, 0).readAsBytesSync(),
        [11, 12],
      );
      expect(
        DownloadManager().getImage('Ht500001', 3, 0).readAsBytesSync(),
        [31, 32],
      );
    });

    test('does not overwrite existing download record with the same ID',
        () async {
      http.file('photos-index-page-1-aid-404929', 'htmanga/info.html');

      final existing = DownloadedHtComic(
        const HtComicInfo(
          '404929',
          '',
          'Original Title',
          '',
          1,
          {},
          '',
          'u',
          '',
          0,
          [],
        ),
        1.25,
      );
      _writeBytes('$downloadDir/OriginalDir/0.jpg', [1]);
      expect(
        DownloadManager().addRecoveredDownload(existing, 'OriginalDir'),
        isTrue,
      );

      _writeBytes('$downloadDir/DuplicateDir/0.jpg', [2, 3]);
      final service = DownloadRecoveryService();
      final folder = service.scan(candidatePool: const []).single;
      expect(folder.directoryName, 'DuplicateDir');

      const candidate = RecoveryCandidate(
        sourceKey: 'htmanga',
        sourceName: '绅士漫画',
        target: '404929',
        title: '样本标题',
        origin: RecoveryCandidateOrigin.search,
      );

      final result = await service.recoverFolder(folder, candidate);
      expect(result.status, RecoveryStatus.alreadyExists);

      final stored = await DownloadManager().getComicOrNull('Ht404929');
      expect(stored, isNotNull);
      expect(stored!.name, 'Original Title');
      expect(stored.directory, 'OriginalDir');
    });

    test('supports custom comic source with null chapters and rejects rule34video',
        () async {
      final customSource = ComicSource.named(
        name: 'Test Custom',
        key: 'test_custom',
        filePath: '/tmp/test_custom.js',
        loadComicInfo: (id) async => Res(
          ComicInfoData(
            'Custom Comic',
            'Custom Author',
            'https://example.com/c.jpg',
            'desc',
            const {'Tags': ['tag1']},
            null,
            null,
            null,
            0,
            null,
            'test_custom',
            id,
          ),
        ),
      );
      ComicSource.sources.add(customSource);

      _writeBytes('$downloadDir/Custom Comic/cover.jpg', [1]);
      _writeBytes('$downloadDir/Custom Comic/0.jpg', [7, 8, 9]);

      final service = DownloadRecoveryService();
      final folder = service.scan(candidatePool: const []).single;

      // rule34video is explicitly unsupported.
      final unsupported = await service.recoverFolder(
        folder,
        const RecoveryCandidate(
          sourceKey: rule34videoKey,
          sourceName: 'rule34video',
          target: '123/video',
          title: 'Video',
          origin: RecoveryCandidateOrigin.search,
        ),
      );
      expect(unsupported.status, RecoveryStatus.unsupportedSource);

      // Custom source succeeds and round-trips through download.db cleanly.
      final recovered = await service.recoverFolder(
        folder,
        const RecoveryCandidate(
          sourceKey: 'test_custom',
          sourceName: 'Test Custom',
          target: 'c42',
          title: 'Custom Comic',
          origin: RecoveryCandidateOrigin.search,
        ),
      );
      expect(recovered.status, RecoveryStatus.success);
      final stored = await DownloadManager().getComicOrNull('test_custom-c42');
      expect(stored, isA<CustomDownloadedItem>());
      expect(stored!.directory, 'Custom Comic');
      expect(
        DownloadManager().getImage('test_custom-c42', 0, 0).readAsBytesSync(),
        [7, 8, 9],
      );
    });
  });
}
