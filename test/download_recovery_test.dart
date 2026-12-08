import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/base_comic.dart';
import 'package:pica_comic/network/custom_download_model.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/download_recovery.dart';
import 'package:pica_comic/network/htmanga_network/ht_download_model.dart';
import 'package:pica_comic/network/htmanga_network/models.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/network/rule34video/models.dart';
import 'package:pica_comic/pages/download_recovery_page.dart';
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
    ComicSource.sources.removeWhere(
      (s) => s.key.startsWith('test_custom'),
    );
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

    test('rejects layout mismatch without writing to database or creating cover',
        () async {
      http.file('photos-index-page-1-aid-404929', 'htmanga/info.html');
      http.file('photos-index-page-1-aid-500001', 'htmanga/collection.html');

      // Chaptered folder matched to a single-gallery (non-chaptered) comic.
      _writeBytes('$downloadDir/ChapteredFolder/1/0.jpg', [1, 2, 3]);
      // Flat folder matched to a chaptered collection comic.
      _writeBytes('$downloadDir/FlatFolder/0.jpg', [4, 5, 6]);

      final service = DownloadRecoveryService();
      final scanned = service.scan(candidatePool: const []);
      final chapteredFolder =
          scanned.firstWhere((f) => f.directoryName == 'ChapteredFolder');
      final flatFolder =
          scanned.firstWhere((f) => f.directoryName == 'FlatFolder');

      final res1 = await service.recoverFolder(
        chapteredFolder,
        const RecoveryCandidate(
          sourceKey: 'htmanga',
          sourceName: '绅士漫画',
          target: '404929',
          title: '样本标题',
          origin: RecoveryCandidateOrigin.search,
        ),
      );
      expect(res1.status, RecoveryStatus.failed);
      expect(res1.message, isNotEmpty);
      expect(await DownloadManager().getComicOrNull('Ht404929'), isNull);
      expect(
        File('$downloadDir/ChapteredFolder/cover.jpg').existsSync(),
        isFalse,
      );

      final res2 = await service.recoverFolder(
        flatFolder,
        const RecoveryCandidate(
          sourceKey: 'htmanga',
          sourceName: '绅士漫画',
          target: '500001',
          title: '合集样本',
          origin: RecoveryCandidateOrigin.search,
        ),
      );
      expect(res2.status, RecoveryStatus.failed);
      expect(res2.message, isNotEmpty);
      expect(await DownloadManager().getComicOrNull('Ht500001'), isNull);
      expect(
        File('$downloadDir/FlatFolder/cover.jpg').existsSync(),
        isFalse,
      );
    });

    test('maps chapter subfolders to 0-based downloadedEps and refuses out-of-range',
        () async {
      final customSource = ComicSource.named(
        name: 'Chapter Custom',
        key: 'test_custom_ch',
        filePath: '/tmp/test_custom_ch.js',
        loadComicInfo: (id) async => Res(
          ComicInfoData(
            'Three Chapter Comic',
            'Author',
            'https://example.com/c.jpg',
            'desc',
            const {},
            const {'c1': 'Ch 1', 'c2': 'Ch 2', 'c3': 'Ch 3'},
            null,
            null,
            0,
            null,
            'test_custom_ch',
            id,
          ),
        ),
      );
      ComicSource.sources.add(customSource);

      // Folder has chapters 1, 3 (missing 2).
      _writeBytes('$downloadDir/PartialChapters/cover.jpg', [1]);
      _writeBytes('$downloadDir/PartialChapters/1/0.jpg', [10]);
      _writeBytes('$downloadDir/PartialChapters/3/0.jpg', [30]);

      // Folder with a chapter the comic does not have, which the record
      // would hide and a later delete would remove.
      _writeBytes('$downloadDir/ExtraChapter/1/0.jpg', [10]);
      _writeBytes('$downloadDir/ExtraChapter/99/0.jpg', [99]);

      // Folder whose only chapter subfolder is out of range must be rejected.
      _writeBytes('$downloadDir/OutOfRangeOnly/5/0.jpg', [50]);

      final service = DownloadRecoveryService();
      final scanned = service.scan(candidatePool: const []);
      final partial =
          scanned.firstWhere((f) => f.directoryName == 'PartialChapters');
      final outOnly =
          scanned.firstWhere((f) => f.directoryName == 'OutOfRangeOnly');
      final extra =
          scanned.firstWhere((f) => f.directoryName == 'ExtraChapter');

      final ok = await service.recoverFolder(
        partial,
        const RecoveryCandidate(
          sourceKey: 'test_custom_ch',
          sourceName: 'Chapter Custom',
          target: 'ch-1',
          title: 'Three Chapter Comic',
          origin: RecoveryCandidateOrigin.search,
        ),
      );
      expect(ok.status, RecoveryStatus.success);
      final stored = await DownloadManager().getComicOrNull('test_custom_ch-ch-1');
      expect(stored, isNotNull);
      expect(stored!.downloadedEps, [0, 2]);

      final rejected = await service.recoverFolder(
        outOnly,
        const RecoveryCandidate(
          sourceKey: 'test_custom_ch',
          sourceName: 'Chapter Custom',
          target: 'ch-2',
          title: 'Three Chapter Comic',
          origin: RecoveryCandidateOrigin.search,
        ),
      );
      expect(rejected.status, RecoveryStatus.failed);
      expect(
        await DownloadManager().getComicOrNull('test_custom_ch-ch-2'),
        isNull,
      );

      final extraRes = await service.recoverFolder(
        extra,
        const RecoveryCandidate(
          sourceKey: 'test_custom_ch',
          sourceName: 'Chapter Custom',
          target: 'ch-3',
          title: 'Three Chapter Comic',
          origin: RecoveryCandidateOrigin.search,
        ),
      );
      expect(extraRes.status, RecoveryStatus.failed);
      expect(
        await DownloadManager().getComicOrNull('test_custom_ch-ch-3'),
        isNull,
      );
    });

    test('folders whose images the reader cannot find are not offered',
        () async {
      _writeBytes('$downloadDir/Padded/001.jpg', [1]);
      _writeBytes('$downloadDir/Padded/002.jpg', [2]);
      _writeBytes('$downloadDir/Named/page1.png', [1]);
      _writeBytes('$downloadDir/Ours/0.jpg', [1]);
      _writeBytes('$downloadDir/Ours/1.webp', [2]);

      final names = DownloadRecoveryService()
          .scan(candidatePool: const [])
          .map((f) => f.directoryName)
          .toList();
      expect(names, ['Ours']);
    });

    test('copies first image to cover.jpg when missing without touching originals and rejects empty folders',
        () async {
      http.file('photos-index-page-1-aid-404929', 'htmanga/info.html');

      // Missing cover.jpg; ensure numeric ordering picks 0.jpg rather than 10.jpg.
      _writeBytes('$downloadDir/NoCover/10.jpg', [10, 10]);
      _writeBytes('$downloadDir/NoCover/0.jpg', [0, 1, 2, 3]);
      _writeBytes('$downloadDir/NoCover/1.jpg', [4, 5, 6]);

      final service = DownloadRecoveryService();
      final folder = service.scan(candidatePool: const []).single;
      expect(folder.coverFile, isNull);

      const candidate = RecoveryCandidate(
        sourceKey: 'htmanga',
        sourceName: '绅士漫画',
        target: '404929',
        title: '样本标题',
        origin: RecoveryCandidateOrigin.search,
      );

      final res = await service.recoverFolder(folder, candidate);
      expect(res.status, RecoveryStatus.success);

      final cover = File('$downloadDir/NoCover/cover.jpg');
      expect(cover.existsSync(), isTrue);
      expect(cover.readAsBytesSync(), [0, 1, 2, 3]);
      // Original images remain untouched.
      expect(File('$downloadDir/NoCover/0.jpg').readAsBytesSync(), [0, 1, 2, 3]);
      expect(File('$downloadDir/NoCover/1.jpg').readAsBytesSync(), [4, 5, 6]);
      expect(File('$downloadDir/NoCover/10.jpg').readAsBytesSync(), [10, 10]);
      expect(await DownloadManager().getComicLength('Ht404929'), 3);

      // A folder with no images left on disk is rejected without DB writes.
      Directory('$downloadDir/NoImages').createSync(recursive: true);
      final ghostFolder = UnlinkedDownloadFolder(
        directoryName: 'NoImages',
        path: '$downloadDir/NoImages',
        hasChapters: false,
        chapterNumbers: const [],
        imageCount: 1,
        sizeMB: 0,
        coverFile: null,
        candidates: const [],
      );
      final emptyRes = await service.recoverFolder(
        ghostFolder,
        const RecoveryCandidate(
          sourceKey: 'htmanga',
          sourceName: '绅士漫画',
          target: '404930',
          title: 'Ghost',
          origin: RecoveryCandidateOrigin.search,
        ),
      );
      expect(emptyRes.status, RecoveryStatus.failed);
      expect(await DownloadManager().getComicOrNull('Ht404930'), isNull);
    });

    test('getComicLength counts only image files regardless of cover presence',
        () async {
      // With cover.jpg + hidden + non-image files.
      final withCover = DownloadedHtComic(
        const HtComicInfo('101', '', 'WithCover', '', 2, {}, '', 'u', '', 0, []),
        0.1,
      );
      _writeBytes('$downloadDir/WithCover/cover.jpg', [9]);
      _writeBytes('$downloadDir/WithCover/0.jpg', [1]);
      _writeBytes('$downloadDir/WithCover/1.webp', [2]);
      _writeBytes('$downloadDir/WithCover/.DS_Store', [3]);
      _writeBytes('$downloadDir/WithCover/notes.txt', [4]);
      DownloadManager().addRecoveredDownload(withCover, 'WithCover');
      expect(await DownloadManager().getComicLength('Ht101'), 2);

      // A chapter folder is counted the same way.
      _writeBytes('$downloadDir/WithCover/1/0.jpg', [1]);
      _writeBytes('$downloadDir/WithCover/1/.DS_Store', [3]);
      _writeBytes('$downloadDir/WithCover/1/Thumbs.db', [3]);
      expect(await DownloadManager().getEpLength('Ht101', 1), 1);

      // Without any cover file.
      final withoutCover = DownloadedHtComic(
        const HtComicInfo(
            '102', '', 'WithoutCover', '', 2, {}, '', 'u', '', 0, []),
        0.1,
      );
      _writeBytes('$downloadDir/WithoutCover/0.png', [1]);
      _writeBytes('$downloadDir/WithoutCover/1.jpg', [2]);
      DownloadManager().addRecoveredDownload(withoutCover, 'WithoutCover');
      expect(await DownloadManager().getComicLength('Ht102'), 2);

      // With cover.png (non-jpg cover) still excluded.
      final pngCover = DownloadedHtComic(
        const HtComicInfo('103', '', 'PngCover', '', 1, {}, '', 'u', '', 0, []),
        0.1,
      );
      _writeBytes('$downloadDir/PngCover/cover.png', [9]);
      _writeBytes('$downloadDir/PngCover/0.jpg', [1]);
      DownloadManager().addRecoveredDownload(pngCover, 'PngCover');
      expect(await DownloadManager().getComicLength('Ht103'), 1);
    });
  });

  group('DownloadRecoveryMatchPage search state and error handling', () {
    testWidgets(
      'load more uses the last searched keyword and ignores stale responses on source switch',
      (tester) async {
        final requests = <(String source, String keyword, int page)>[];
        final slowCompleter = Completer<Res<List<BaseComic>>>();

        final sourceA = ComicSource.named(
          name: 'Source A',
          key: 'test_custom_a',
          filePath: '/tmp/a.js',
          loadComicInfo: (id) async => const Res.error('unused'),
          searchPageData: SearchPageData.named(
            loadPage: (keyword, page, options) async {
              requests.add(('test_custom_a', keyword, page));
              if (keyword == 'slow') {
                return slowCompleter.future;
              }
              return Res<List<BaseComic>>(
                [
                  CustomComic(
                    'A-$keyword-p$page',
                    'sub',
                    '',
                    'id-$page',
                    const [],
                    '',
                    'test_custom_a',
                  ),
                ],
                subData: 3,
              );
            },
          ),
        );
        final sourceB = ComicSource.named(
          name: 'Source B',
          key: 'test_custom_b',
          filePath: '/tmp/b.js',
          loadComicInfo: (id) async => const Res.error('unused'),
          searchPageData: SearchPageData.named(
            loadPage: (keyword, page, options) async {
              requests.add(('test_custom_b', keyword, page));
              return const Res<List<BaseComic>>([], subData: 1);
            },
          ),
        );

        final prevSources = List<ComicSource>.from(ComicSource.sources);
        ComicSource.sources
          ..clear()
          ..addAll([sourceA, sourceB]);
        addTearDown(() {
          ComicSource.sources
            ..clear()
            ..addAll(prevSources);
        });

        _writeBytes('$downloadDir/MyComic/0.jpg', [1, 2]);
        final folder = DownloadRecoveryService().scan(candidatePool: const []).single;

        await tester.pumpWidget(
          MaterialApp(
            home: DownloadRecoveryMatchPage(
              folder: folder,
              service: DownloadRecoveryService(),
            ),
          ),
        );

        // Search page 1 with initial keyword "MyComic".
        await tester.tap(find.widgetWithText(FilledButton, '搜索'));
        await tester.pumpAndSettle();
        expect(find.text('A-MyComic-p1'), findsOneWidget);

        // Edit the text field WITHOUT running a new search, then tap Load More.
        await tester.enterText(find.byType(TextField), 'EditedKeyword');
        await tester.pump();
        await tester.ensureVisible(find.text('加载更多'));
        await tester.tap(find.text('加载更多'));
        await tester.pumpAndSettle();

        expect(
          requests,
          [
            ('test_custom_a', 'MyComic', 1),
            ('test_custom_a', 'MyComic', 2),
          ],
        );
        expect(find.text('A-MyComic-p2'), findsOneWidget);

        // Start a slow search, switch source while in flight, then complete the
        // old request: stale results must be ignored and loading state reset.
        await tester.enterText(find.byType(TextField), 'slow');
        await tester.tap(find.widgetWithText(FilledButton, '搜索'));
        await tester.pump();

        await tester.tap(find.byType(DropdownButtonFormField<String>));
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('Source B').last);
        await tester.pumpAndSettle();

        slowCompleter.complete(
          const Res<List<BaseComic>>([
            CustomComic(
              'Stale-Result',
              'sub',
              '',
              'stale',
              [],
              '',
              'test_custom_a',
            ),
          ]),
        );
        await tester.pumpAndSettle();

        expect(find.text('Stale-Result'), findsNothing);
        expect(find.byType(CircularProgressIndicator), findsNothing);
      },
    );

    testWidgets(
      'resets loading state and closes dialog when search or recover throws',
      (tester) async {
        final throwingSource = ComicSource.named(
          name: 'Throwing Source',
          key: 'test_custom_throw',
          filePath: '/tmp/throw.js',
          loadComicInfo: (id) async => throw StateError('boom recover'),
          searchPageData: SearchPageData.named(
            loadPage: (keyword, page, options) async =>
                throw StateError('boom search'),
          ),
        );

        final prevSources = List<ComicSource>.from(ComicSource.sources);
        ComicSource.sources
          ..clear()
          ..add(throwingSource);
        addTearDown(() {
          ComicSource.sources
            ..clear()
            ..addAll(prevSources);
        });

        _writeBytes('$downloadDir/BoomComic/0.jpg', [1, 2]);
        final folder = UnlinkedDownloadFolder(
          directoryName: 'BoomComic',
          path: '$downloadDir/BoomComic',
          hasChapters: false,
          chapterNumbers: const [],
          imageCount: 1,
          sizeMB: 0.01,
          coverFile: null,
          candidates: const [
            RecoveryCandidate(
              sourceKey: 'test_custom_throw',
              sourceName: 'Throwing Source',
              target: 'id1',
              title: 'BoomComic',
              origin: RecoveryCandidateOrigin.favorite,
            ),
          ],
        );

        final throwingService = DownloadRecoveryService(
          itemFetcher: (_, __) async => throw StateError('boom recover'),
        );

        await tester.pumpWidget(
          MaterialApp(
            home: DownloadRecoveryMatchPage(
              folder: folder,
              service: throwingService,
            ),
          ),
        );

        // Search throws -> spinner stops and error text is shown.
        await tester.tap(find.widgetWithText(FilledButton, '搜索'));
        await tester.pumpAndSettle();
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.textContaining('boom search'), findsOneWidget);

        // Recover throws -> loading dialog is closed instead of hanging.
        await tester.tap(find.byIcon(Icons.restore));
        await tester.pumpAndSettle();
        await tester.tap(find.widgetWithText(FilledButton, '确认'));
        await tester.pumpAndSettle();
        expect(find.text('正在获取漫画详情'), findsNothing);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        // Drain the auto-dismiss timer created by showToast.
        await tester.pump(const Duration(seconds: 3));
      },
    );
  });
}
