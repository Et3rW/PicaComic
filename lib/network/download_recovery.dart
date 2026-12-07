import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/custom_download_model.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/download_model.dart';
import 'package:pica_comic/network/eh_network/eh_download_model.dart';
import 'package:pica_comic/network/eh_network/eh_main_network.dart';
import 'package:pica_comic/network/hitomi_network/hitomi_download_model.dart';
import 'package:pica_comic/network/hitomi_network/hitomi_main_network.dart';
import 'package:pica_comic/network/htmanga_network/ht_download_model.dart';
import 'package:pica_comic/network/htmanga_network/htmanga_main_network.dart';
import 'package:pica_comic/network/jm_network/jm_download.dart';
import 'package:pica_comic/network/jm_network/jm_network.dart';
import 'package:pica_comic/network/nhentai_network/download.dart';
import 'package:pica_comic/network/nhentai_network/nhentai_main_network.dart';
import 'package:pica_comic/network/picacg_network/methods.dart';
import 'package:pica_comic/network/picacg_network/picacg_download_model.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/network/rule34video/models.dart';
import 'package:pica_comic/tools/extensions.dart';
import 'package:pica_comic/tools/io_extensions.dart';
import 'package:pica_comic/tools/translations.dart';

const _imageExtensions = <String>{
  'jpg',
  'jpeg',
  'png',
  'webp',
  'gif',
  'bmp',
  'avif',
  'heic',
  'heif',
  'jxl',
  'tif',
  'tiff',
};

const _nonImageExtensions = <String>{
  'db',
  'db-journal',
  'db-wal',
  'db-shm',
  'json',
  'txt',
  'log',
  'mp4',
  'mkv',
  'webm',
  'mov',
  'avi',
  'zip',
  'cbz',
  'rar',
  '7z',
  'pdf',
  'tmp',
  'part',
  'nomedia',
};

const _builtInComicRecoverySources = <String>{
  'picacg',
  'ehentai',
  'jm',
  'hitomi',
  'htmanga',
  'nhentai',
};

enum RecoveryCandidateOrigin {
  favorite,
  history,
  search,
}

class RecoveryCandidate {
  const RecoveryCandidate({
    required this.sourceKey,
    required this.sourceName,
    required this.target,
    required this.title,
    this.subTitle = '',
    this.cover = '',
    required this.origin,
    this.extra,
  });

  final String sourceKey;
  final String sourceName;
  final String target;
  final String title;
  final String subTitle;
  final String cover;
  final RecoveryCandidateOrigin origin;
  final String? extra;

  bool get isSupported => isRecoverySourceSupported(sourceKey);

  String get dedupKey => '$sourceKey::${target.trim()}';
}

class UnlinkedDownloadFolder {
  const UnlinkedDownloadFolder({
    required this.directoryName,
    required this.path,
    required this.hasChapters,
    required this.chapterNumbers,
    required this.imageCount,
    required this.sizeMB,
    required this.coverFile,
    required this.candidates,
  });

  /// Exact folder name inside the download directory. Never renamed or moved.
  final String directoryName;

  final String path;

  /// `true` when numbered chapter subfolders (1, 2, ...) hold images.
  final bool hasChapters;

  /// 1-based sorted chapter numbers found as non-empty numeric subfolders.
  final List<int> chapterNumbers;

  /// Number of comic page images (excluding `cover.jpg`).
  final int imageCount;

  /// Directory size in MB.
  final double sizeMB;

  final File? coverFile;

  final List<RecoveryCandidate> candidates;

  /// 0-based episode indices matching `DownloadedItem.downloadedEps`.
  List<int> get downloadedEps =>
      hasChapters ? chapterNumbers.map((e) => e - 1).toList() : const [0];
}

enum RecoveryStatus {
  success,
  alreadyExists,
  unsupportedSource,
  failed,
}

class RecoveryResult {
  const RecoveryResult({
    required this.status,
    this.item,
    this.message,
  });

  final RecoveryStatus status;
  final DownloadedItem? item;
  final String? message;

  bool get isSuccess => status == RecoveryStatus.success;
}

typedef RecoveryItemFetcher = Future<Res<DownloadedItem>> Function(
  RecoveryCandidate candidate,
  UnlinkedDownloadFolder folder,
);

/// Sanitizes [name] the same way [sanitizeFileName] does, returning an empty
/// string instead of throwing when [name] has no valid characters.
String sanitizeNameForRecovery(String name) {
  const maxLength = 255;
  final invalidChars = RegExp(r'[<>:"/\\|?*]');
  var trimmed = name.replaceAll(invalidChars, ' ').trim();
  if (trimmed.isEmpty) return '';
  while (utf8.encode(trimmed).length > maxLength) {
    trimmed = trimmed.substring(0, trimmed.length - 1);
  }
  return trimmed;
}

/// Removes trailing disambiguation suffixes like `(1)` added by
/// [findValidDirectoryName].
String stripDuplicateSuffix(String folderName) {
  return folderName.replaceFirst(RegExp(r'\s*\(\d+\)$'), '').trim();
}

/// Produces a normalized key for comparing titles against folder names.
String normalizeRecoveryName(String name) {
  final sanitized = sanitizeNameForRecovery(name);
  if (sanitized.isEmpty) return '';
  return sanitized.replaceAll(RegExp(r'\s+'), ' ').toLowerCase();
}

/// Suggests a default search keyword from [folderName].
String suggestedSearchKeyword(String folderName) {
  final stripped = stripDuplicateSuffix(folderName);
  return stripped.isNotEmpty ? stripped : folderName.trim();
}

/// Whether [comicTitle] matches [folderName] after applying the same character
/// replacement as [findValidDirectoryName] and stripping trailing numeric
/// disambiguation suffixes (`(1)` or legacy trailing digits).
bool isTitleMatchingFolder(String folderName, String comicTitle) {
  final normTitle = normalizeRecoveryName(comicTitle);
  final normFolder = normalizeRecoveryName(folderName);
  if (normTitle.isEmpty || normFolder.isEmpty) return false;
  if (normFolder == normTitle) return true;

  final strippedParen =
      normalizeRecoveryName(stripDuplicateSuffix(folderName));
  if (strippedParen.isNotEmpty && strippedParen == normTitle) {
    return true;
  }

  // Also match legacy migration naming (`$title$i`) or parenthesized suffixes
  // after sanitization without stripping digits that belong to the title itself.
  if (normFolder.startsWith(normTitle)) {
    final suffix = normFolder.substring(normTitle.length);
    if (RegExp(r'^\s*(?:\(\d+\)|\d+)$').hasMatch(suffix)) {
      return true;
    }
  }
  return false;
}

/// Whether [sourceKey] can construct a [DownloadedItem] for comic image
/// recovery.
bool isRecoverySourceSupported(String sourceKey) {
  if (sourceKey == rule34videoKey) return false;
  if (_builtInComicRecoverySources.contains(sourceKey)) return true;
  final source = ComicSource.find(sourceKey);
  return source != null && source.loadComicInfo != null;
}

/// Whether [source] supports searching from the recovery page.
bool isRecoverySearchSupported(ComicSource source) {
  if (!isRecoverySourceSupported(source.key)) return false;
  if (source.key == 'hitomi') return true;
  return source.searchPageData?.loadPage != null;
}

String? sourceKeyFromFavoriteType(FavoriteType type) {
  switch (type.key) {
    case 0:
      return 'picacg';
    case 1:
      return 'ehentai';
    case 2:
      return 'jm';
    case 3:
      return 'hitomi';
    case 4:
      return 'htmanga';
    case 6:
      return 'nhentai';
    default:
      if (type.key == rule34videoKey.hashCode) return rule34videoKey;
      return ComicSource.fromIntKey(type.key)?.key;
  }
}

String? sourceKeyFromHistoryType(HistoryType type) {
  switch (type.value) {
    case 0:
      return 'picacg';
    case 1:
      return 'ehentai';
    case 2:
      return 'jm';
    case 3:
      return 'hitomi';
    case 4:
      return 'htmanga';
    case 5:
      return 'nhentai';
    default:
      if (type.value == rule34videoKey.hashCode) return rule34videoKey;
      return ComicSource.fromIntKey(type.value)?.key;
  }
}

String displayNameForSourceKey(String sourceKey, {String? fallback}) {
  final source = ComicSource.find(sourceKey);
  if (source != null) return source.name;
  for (final builtIn in ComicSource.builtIn) {
    if (builtIn.key == sourceKey) return builtIn.name;
  }
  return fallback ?? sourceKey;
}

bool _isImageFile(File file) {
  final name = file.name;
  if (name.isEmpty || name.startsWith('.')) return false;
  final lower = name.toLowerCase();
  if (lower == 'cover.jpg') return false;
  final dot = lower.lastIndexOf('.');
  if (dot != -1) {
    final ext = lower.substring(dot + 1);
    if (_imageExtensions.contains(ext)) return true;
    if (_nonImageExtensions.contains(ext)) return false;
    final stem = lower.substring(0, dot);
    return stem.isNotEmpty && RegExp(r'^\d+$').hasMatch(stem);
  }
  return RegExp(r'^\d+$').hasMatch(lower);
}

int _countDirectImages(Directory dir) {
  int count = 0;
  try {
    for (final entity in dir.listSync()) {
      if (entity is File && _isImageFile(entity)) {
        count++;
      }
    }
  } catch (_) {
    // Ignore unreadable subdirectories.
  }
  return count;
}

/// Collects candidate comics from local favorites and reading history using
/// their existing public APIs.
List<RecoveryCandidate> collectLocalRecoveryCandidates() {
  final results = <RecoveryCandidate>[];
  final seen = <String>{};

  final favManager = LocalFavoritesManager();
  if (favManager.isInitialized) {
    try {
      for (final itemWithFolder in favManager.allComics()) {
        final comic = itemWithFolder.comic;
        final sourceKey = sourceKeyFromFavoriteType(comic.type);
        if (sourceKey == null) continue;
        final candidate = RecoveryCandidate(
          sourceKey: sourceKey,
          sourceName: displayNameForSourceKey(
            sourceKey,
            fallback: comic.type.displayName,
          ),
          target: comic.target,
          title: comic.name,
          subTitle: comic.author,
          cover: comic.coverPath,
          origin: RecoveryCandidateOrigin.favorite,
          extra: itemWithFolder.folder,
        );
        if (seen.add(candidate.dedupKey)) {
          results.add(candidate);
        }
      }
    } catch (_) {
      // Ignore if local favorites database is unavailable.
    }
  }

  final historyManager = HistoryManager();
  if (historyManager.isInitialized) {
    try {
      for (final history in historyManager.getAll()) {
        final sourceKey = sourceKeyFromHistoryType(history.type);
        if (sourceKey == null) continue;
        final candidate = RecoveryCandidate(
          sourceKey: sourceKey,
          sourceName: displayNameForSourceKey(
            sourceKey,
            fallback: history.type.name,
          ),
          target: history.target,
          title: history.title,
          subTitle: history.subtitle,
          cover: history.cover,
          origin: RecoveryCandidateOrigin.history,
        );
        if (seen.add(candidate.dedupKey)) {
          results.add(candidate);
        }
      }
    } catch (_) {
      // Ignore if history database is unavailable.
    }
  }

  return results;
}

/// Matches [folderName] against [pool], returning unique candidates with
/// favorites ordered before history.
List<RecoveryCandidate> findMatchingCandidates(
  String folderName,
  List<RecoveryCandidate> pool,
) {
  final matches = <RecoveryCandidate>[];
  final seen = <String>{};
  for (final candidate in pool) {
    if (!isTitleMatchingFolder(folderName, candidate.title)) continue;
    if (seen.add(candidate.dedupKey)) {
      matches.add(candidate);
    }
  }
  return matches;
}

/// Scans [downloadDir] for subdirectories not referenced in
/// [referencedDirectories], inspecting their layout without modifying any file.
List<UnlinkedDownloadFolder> scanUnlinkedFolders({
  required Directory downloadDir,
  required Set<String> referencedDirectories,
  List<RecoveryCandidate>? candidatePool,
}) {
  if (!downloadDir.existsSync()) {
    return const [];
  }

  final normalizedReferenced = <String>{};
  for (final dir in referencedDirectories) {
    normalizedReferenced.add(dir);
    final sanitized = sanitizeNameForRecovery(dir);
    if (sanitized.isNotEmpty) {
      normalizedReferenced.add(sanitized);
    }
  }

  final pool = candidatePool ?? collectLocalRecoveryCandidates();
  final found = <UnlinkedDownloadFolder>[];

  List<FileSystemEntity> entries;
  try {
    entries = downloadDir.listSync();
  } catch (_) {
    return const [];
  }

  for (final entity in entries) {
    if (entity is! Directory) continue;
    final dirName = entity.name;
    if (dirName.isEmpty || dirName.startsWith('.')) continue;

    final sanitizedName = sanitizeNameForRecovery(dirName);
    if (referencedDirectories.contains(dirName) ||
        normalizedReferenced.contains(dirName) ||
        (sanitizedName.isNotEmpty &&
            normalizedReferenced.contains(sanitizedName))) {
      continue;
    }

    final chapterNumbers = <int>[];
    int chapterImageCount = 0;
    int rootImageCount = 0;
    File? coverFile;

    List<FileSystemEntity> children;
    try {
      children = entity.listSync();
    } catch (_) {
      continue;
    }

    for (final child in children) {
      final childName = child.name;
      if (childName.isEmpty || childName.startsWith('.')) continue;

      if (child is Directory) {
        if (RegExp(r'^[1-9]\d*$').hasMatch(childName)) {
          final epNum = int.tryParse(childName);
          if (epNum != null) {
            final count = _countDirectImages(child);
            if (count > 0) {
              chapterNumbers.add(epNum);
              chapterImageCount += count;
            }
          }
        }
      } else if (child is File) {
        if (childName.toLowerCase() == 'cover.jpg') {
          coverFile = child;
        } else if (_isImageFile(child)) {
          rootImageCount++;
        }
      }
    }

    final bool hasChapters = chapterNumbers.isNotEmpty;
    final int imageCount = hasChapters ? chapterImageCount : rootImageCount;
    if (imageCount <= 0) {
      continue;
    }
    chapterNumbers.sort();

    final sizeMB = entity.getMBSizeSync();
    final candidates = findMatchingCandidates(dirName, pool);

    found.add(
      UnlinkedDownloadFolder(
        directoryName: dirName,
        path: entity.path,
        hasChapters: hasChapters,
        chapterNumbers: chapterNumbers,
        imageCount: imageCount,
        sizeMB: sizeMB,
        coverFile: coverFile,
        candidates: candidates,
      ),
    );
  }

  found.sort(
    (a, b) => a.directoryName.toLowerCase().compareTo(
          b.directoryName.toLowerCase(),
        ),
  );
  return found;
}

List<int> _resolveDownloadedEps(List<int> chapterNumbers, int totalEps) {
  final raw = chapterNumbers.map((n) => n - 1).where((i) => i >= 0).toSet().toList()
    ..sort();
  if (raw.isEmpty) {
    return totalEps > 0 ? [0] : const [0];
  }
  if (totalEps <= 0) {
    return raw;
  }
  final valid = raw.where((i) => i < totalEps).toList();
  return valid.isNotEmpty ? valid : raw;
}

String? _extractHitomiId(String target) {
  final trimmed = target.trim();
  if (trimmed.isNum) return trimmed;
  final stripped = trimmed.replaceFirst(RegExp(r'^hitomi', caseSensitive: false), '');
  if (stripped.isNum) return stripped;
  return RegExp(r'\d+(?=\.html)').firstMatch(trimmed)?.group(0);
}

class DownloadRecoveryService {
  DownloadRecoveryService({
    DownloadManager? downloadManager,
    RecoveryItemFetcher? itemFetcher,
  })  : _downloadManager = downloadManager ?? DownloadManager(),
        _itemFetcher = itemFetcher ?? fetchRecoveredItem;

  final DownloadManager _downloadManager;
  final RecoveryItemFetcher _itemFetcher;

  /// Scans the current download directory for unlinked folders.
  List<UnlinkedDownloadFolder> scan({
    List<RecoveryCandidate>? candidatePool,
  }) {
    final path = _downloadManager.path;
    if (path == null || path.isEmpty) return const [];
    return scanUnlinkedFolders(
      downloadDir: Directory(path),
      referencedDirectories: _downloadManager.getReferencedDirectories(),
      candidatePool: candidatePool,
    );
  }

  /// [scan] in another isolate: walking every folder and adding up its size
  /// takes long with many downloads and would freeze the page.
  Future<List<UnlinkedDownloadFolder>> scanInBackground() {
    final path = _downloadManager.path;
    if (path == null || path.isEmpty) return Future.value(const []);
    return _scanInIsolate(path, _downloadManager.getReferencedDirectories(),
        collectLocalRecoveryCandidates());
  }

  static Future<List<UnlinkedDownloadFolder>> _scanInIsolate(
      String path, Set<String> referenced, List<RecoveryCandidate> pool) {
    return Isolate.run(() => scanUnlinkedFolders(
          downloadDir: Directory(path),
          referencedDirectories: referenced,
          candidatePool: pool,
        ));
  }

  /// Searches [source] using its existing search API and converts results into
  /// [RecoveryCandidate] entries.
  Future<Res<List<RecoveryCandidate>>> searchSource(
    ComicSource source,
    String keyword, {
    int page = 1,
    List<int>? hitomiIdsCache,
  }) async {
    final trimmed = keyword.trim();
    if (trimmed.isEmpty) {
      return const Res(<RecoveryCandidate>[]);
    }
    if (!isRecoverySourceSupported(source.key)) {
      return Res.error("该漫画源暂不支持恢复".tl);
    }

    if (source.key == 'hitomi') {
      return _searchHitomi(source, trimmed, page: page, idsCache: hitomiIdsCache);
    }

    final searchData = source.searchPageData;
    if (searchData?.loadPage == null) {
      return Res.error("该漫画源暂不支持搜索".tl);
    }

    final options = searchData!.searchOptions
            ?.map((opt) => opt.defaultValue)
            .toList() ??
        <String>[];

    final res = await searchData.loadPage!(trimmed, page, options);
    if (res.error) {
      return Res.fromErrorRes(res);
    }

    final candidates = res.data
        .map(
          (comic) => RecoveryCandidate(
            sourceKey: source.key,
            sourceName: source.name,
            target: comic.id,
            title: comic.title,
            subTitle: comic.subTitle,
            cover: comic.cover,
            origin: RecoveryCandidateOrigin.search,
          ),
        )
        .toList();

    return Res(candidates, subData: res.subData);
  }

  Future<Res<List<RecoveryCandidate>>> _searchHitomi(
    ComicSource source,
    String keyword, {
    required int page,
    List<int>? idsCache,
  }) async {
    const pageSize = 20;
    List<int> ids;
    if (idsCache != null && page > 1) {
      ids = idsCache;
    } else {
      final searchRes = await HiNetwork().search(keyword);
      if (searchRes.error) {
        return Res.fromErrorRes(searchRes);
      }
      ids = searchRes.data;
      if (idsCache != null) {
        idsCache
          ..clear()
          ..addAll(ids);
      }
    }

    final start = (page - 1) * pageSize;
    if (start >= ids.length) {
      return Res(const <RecoveryCandidate>[], subData: page);
    }
    final end = (start + pageSize).clamp(0, ids.length);
    final slice = ids.sublist(start, end);

    final briefs = await Future.wait(
      slice.map((id) => HiNetwork().getComicInfoBrief(id.toString())),
    );
    final candidates = <RecoveryCandidate>[];
    for (final briefRes in briefs) {
      if (briefRes.error) continue;
      final brief = briefRes.data;
      candidates.add(
        RecoveryCandidate(
          sourceKey: source.key,
          sourceName: source.name,
          target: brief.link,
          title: brief.title,
          subTitle: brief.subTitle,
          cover: brief.cover,
          origin: RecoveryCandidateOrigin.search,
        ),
      );
    }
    final maxPage = (ids.length / pageSize).ceil();
    return Res(candidates, subData: maxPage);
  }

  /// Fetches full comic details for [candidate], constructs the matching
  /// [DownloadedItem], and writes it to `download.db` pointing at
  /// [folder.directoryName] without touching any files on disk.
  Future<RecoveryResult> recoverFolder(
    UnlinkedDownloadFolder folder,
    RecoveryCandidate candidate,
  ) async {
    if (!isRecoverySourceSupported(candidate.sourceKey)) {
      return RecoveryResult(
        status: RecoveryStatus.unsupportedSource,
        message: "该漫画源暂不支持恢复".tl,
      );
    }

    final fetched = await _itemFetcher(candidate, folder);
    if (fetched.error) {
      return RecoveryResult(
        status: RecoveryStatus.failed,
        message: fetched.errorMessage ?? "获取漫画详情失败".tl,
      );
    }

    final item = fetched.data;
    if (_downloadManager.isExists(item.id)) {
      return RecoveryResult(
        status: RecoveryStatus.alreadyExists,
        item: item,
        message: "该漫画已在下载记录中，未覆盖".tl,
      );
    }

    final written = _downloadManager.addRecoveredDownload(
      item,
      folder.directoryName,
    );
    if (!written) {
      return RecoveryResult(
        status: RecoveryStatus.alreadyExists,
        item: item,
        message: "该漫画已在下载记录中，未覆盖".tl,
      );
    }

    return RecoveryResult(
      status: RecoveryStatus.success,
      item: item,
    );
  }

  /// Default implementation that fetches comic details from the source's
  /// network client and builds the corresponding [DownloadedItem].
  static Future<Res<DownloadedItem>> fetchRecoveredItem(
    RecoveryCandidate candidate,
    UnlinkedDownloadFolder folder,
  ) async {
    final sourceKey = candidate.sourceKey;
    final target = candidate.target.trim();
    final size = folder.sizeMB;

    try {
      switch (sourceKey) {
        case 'picacg':
          final res = await PicacgNetwork().getComicInfo(target);
          if (res.error) return Res.fromErrorRes(res);
          final comic = res.data;
          final chapters = List<String>.from(comic.eps);
          final maxChapter = folder.chapterNumbers.isEmpty
              ? 0
              : folder.chapterNumbers.last;
          while (chapters.length < maxChapter) {
            chapters.add('EP ${chapters.length + 1}');
          }
          if (chapters.isEmpty) {
            chapters.add('EP 1');
          }
          final downloadedEps = folder.hasChapters
              ? _resolveDownloadedEps(folder.chapterNumbers, chapters.length)
              : [0];
          return Res(
            DownloadedComic(comic, chapters, size, downloadedEps),
          );

        case 'ehentai':
          final res = await EhNetwork().getGalleryInfo(target);
          if (res.error) return Res.fromErrorRes(res);
          return Res(DownloadedGallery(res.data, size));

        case 'jm':
          final id = target.replaceFirst(RegExp(r'^jm', caseSensitive: false), '');
          final res = await JmNetwork().getComicInfo(id);
          if (res.error) return Res.fromErrorRes(res);
          final comic = res.data;
          if (comic.series.isEmpty) {
            comic.series[1] = comic.id;
          }
          final totalEps = comic.epNames.isNotEmpty
              ? comic.epNames.length
              : (comic.series.isEmpty ? 1 : comic.series.length);
          final downloadedEps = folder.hasChapters
              ? _resolveDownloadedEps(folder.chapterNumbers, totalEps)
              : [0];
          return Res(DownloadedJmComic(comic, size, downloadedEps));

        case 'htmanga':
          final id = target.replaceFirst(RegExp(r'^ht', caseSensitive: false), '');
          final res = await HtmangaNetwork().getComicInfo(id);
          if (res.error) return Res.fromErrorRes(res);
          final comic = res.data;
          if (comic.hasChapters) {
            final downloadedEps = folder.hasChapters
                ? _resolveDownloadedEps(
                    folder.chapterNumbers,
                    comic.chapters!.length,
                  )
                : [0];
            return Res(DownloadedHtComic(comic, size, downloadedEps));
          }
          return Res(DownloadedHtComic(comic, size));

        case 'nhentai':
          final id = target.replaceFirst(
            RegExp(r'^(nhentai|nh)', caseSensitive: false),
            '',
          );
          final res = await NhentaiNetwork().getComicInfo(id);
          if (res.error) return Res.fromErrorRes(res);
          final comic = res.data;
          final tags = comic.tags['Tags'] ?? comic.tags['tags'] ?? const <String>[];
          return Res(
            NhentaiDownloadedComic(
              'nhentai${comic.id}',
              comic.title,
              size,
              comic.cover,
              List<String>.from(tags),
            ),
          );

        case 'hitomi':
          final id = _extractHitomiId(target);
          if (id == null) {
            return Res.error('Invalid Hitomi comic ID: $target');
          }
          var link = target.startsWith('http') ? target : '';
          var cover = candidate.cover;
          if (link.isEmpty || cover.isEmpty) {
            final briefRes = await HiNetwork().getComicInfoBrief(id);
            if (briefRes.error) return Res.fromErrorRes(briefRes);
            if (link.isEmpty) link = briefRes.data.link;
            if (cover.isEmpty) cover = briefRes.data.cover;
          }
          final res = await HiNetwork().getComicInfo(id);
          if (res.error) return Res.fromErrorRes(res);
          if (cover.isEmpty) {
            cover = res.data.cover;
          }
          return Res(DownloadedHitomiComic(res.data, size, link, cover));

        case rule34videoKey:
          return Res.error("该漫画源暂不支持恢复".tl);

        default:
          final source = ComicSource.find(sourceKey);
          if (source == null || source.loadComicInfo == null) {
            return Res.error("该漫画源暂不支持恢复".tl);
          }
          final res = await source.loadComicInfo!(target);
          if (res.error) return Res.fromErrorRes(res);
          final comic = res.data;
          String downloadId;
          try {
            downloadId = DownloadManager().generateId(source.key, comic.comicId);
          } catch (_) {
            downloadId = '${source.key}-${comic.comicId}';
          }
          final tags = <String>[];
          comic.tags.forEach((_, value) => tags.addAll(value));
          final downloadedEps = comic.chapters != null && folder.hasChapters
              ? _resolveDownloadedEps(
                  folder.chapterNumbers,
                  comic.chapters!.length,
                )
              : [0];
          return Res(
            CustomDownloadedItem(
              size,
              downloadedEps,
              comic.chapters,
              downloadId,
              comic.title,
              comic.subTitle ?? '',
              tags,
              comic.sourceKey,
              source.name,
              comic.cover,
              comic.comicId,
            ),
          );
      }
    } catch (e) {
      return Res.error(e.toString());
    }
  }
}
