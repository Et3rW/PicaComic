import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_file_dialog/flutter_file_dialog.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/cache_manager.dart';
import 'package:pica_comic/foundation/history.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/foundation/page_translation/page_translation_service.dart';
import 'package:pica_comic/foundation/page_translation/translation_backup.dart';
import 'package:pica_comic/foundation/page_translation/translation_settings.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/download_model.dart';
import 'package:pica_comic/tools/io_extensions.dart';
import 'package:pica_comic/tools/user_data_categories.dart';
import 'package:zip_flutter/zip_flutter.dart';

import '../foundation/app.dart';

export 'package:pica_comic/tools/user_data_categories.dart';

Future<double> getFolderSize(Directory path) async {
  double total = 0;
  for (var f in path.listSync(recursive: true)) {
    if (FileSystemEntity.typeSync(f.path) == FileSystemEntityType.file) {
      total += File(f.path).lengthSync() / 1024 / 1024;
    }
  }
  return total;
}

Future<bool> exportComic(String id, String name,
    [List<String>? epNames]) async {
  try {
    name = sanitizeFileName(name);
    var data = ExportComicData(
      id,
      downloadManager.path!,
      name,
      epNames,
      downloadManager.getDirectory(id),
    );
    var res = await compute(runningExportComic, data);
    if (!res) {
      return false;
    }

    if (App.isMobile) {
      var params =
          SaveFileDialogParams(sourceFilePath: '${data.path}$pathSep$name.zip');
      await FlutterFileDialog.saveFile(params: params);
    } else {
      final FileSaveLocation? result =
          await getSaveLocation(suggestedName: '$name.zip');

      if (result != null) {
        const String mimeType = 'application/zip';
        final XFile textFile =
            XFile('${data.path}$pathSep$name.zip', mimeType: mimeType);
        await textFile.saveTo(result.path);
      }
    }

    var file = File('${data.path}$pathSep$name.zip');
    file.delete();
    return true;
  } catch (e) {
    return false;
  }
}

Future<bool> exportComics(List<DownloadedItem> comics) async {
  try {
    var exportDatas = <ExportComicData>[];
    for (var comic in comics) {
      var id = comic.id;
      var name = sanitizeFileName(comic.name);
      var path = downloadManager.path;
      var epNames = comic.eps;
      exportDatas.add(ExportComicData(
        id,
        path!,
        name,
        epNames,
        downloadManager.getDirectory(id),
      ));
    }
    await Isolate.run(() => runningExportComics(exportDatas));
    if (App.isMobile) {
      var params = SaveFileDialogParams(
          sourceFilePath: '${downloadManager.path}/comics.zip');
      await FlutterFileDialog.saveFile(params: params);
    } else {
      final FileSaveLocation? result =
          await getSaveLocation(suggestedName: 'comics.zip');

      if (result != null) {
        const String mimeType = 'application/zip';
        final XFile textFile =
            XFile('${downloadManager.path}/comics.zip', mimeType: mimeType);
        await textFile.saveTo(result.path);
      }
    }
    var file = File('${downloadManager.path}/comics.zip');
    if (file.existsSync()) {
      file.delete();
    }
    return true;
  } catch (e) {
    return false;
  }
}

Future<bool> exportPdf(String pdfPath) async {
  try {
    if (App.isMobile) {
      var params = SaveFileDialogParams(sourceFilePath: pdfPath);
      await FlutterFileDialog.saveFile(params: params);
    } else {
      final FileSaveLocation? result = await getSaveLocation(
        suggestedName: File(pdfPath).name,
        acceptedTypeGroups: [const XTypeGroup(label: 'pdf', extensions: ['pdf'])],
      );

      if (result != null) {
        const String mimeType = 'application/pdf';
        final XFile textFile = XFile(pdfPath, mimeType: mimeType);
        await textFile.saveTo(result.path);
      }
    }
    if (File(pdfPath).existsSync()) {
      File(pdfPath).delete();
    }
    return true;
  } catch (e) {
    return false;
  }
}

class ExportComicData {
  String id;
  String path;
  String name;
  String directory;
  List<String>? epNames;

  ExportComicData(this.id, this.path, this.name, this.epNames, this.directory);
}

Future<bool> runningExportComic(ExportComicData data) async {
  final fileName = '${data.path}/${data.name}.zip';
  try {
    final path = Directory("${data.path}/${data.directory}");
    var zipFile = ZipFile.open(fileName);
    String? currentDirName;

    void walk(String path) {
      for (var entry in Directory(path).listSync()) {
        if (entry is Directory) {
          var index = int.parse(entry.name) - 1;
          currentDirName = sanitizeFileName(
              data.epNames?.elementAtOrNull(index) ?? "Chapter ${index + 1}");
          walk(entry.path);
        } else {
          var filePathInZip = sanitizeFileName(data.name);
          if (currentDirName != null) {
            filePathInZip += "/$currentDirName";
          }
          filePathInZip += "/${entry.name}";
          zipFile.addFile(filePathInZip, entry.path);
        }
      }
    }

    walk(path.path);
    zipFile.close();
    return true;
  } catch (e, s) {
    LogManager.addLog(LogLevel.error, "IO", "$e\n$s");
    return false;
  }
}

Future<bool> runningExportComics(List<ExportComicData> datas) async {
  try {
    var result = "${datas.first.path}/comics.zip";
    if (File(result).existsSync()) {
      File(result).deleteSync();
    }
    var zipFile = ZipFile.open(result);
    for (var data in datas) {
      final directory = Directory('${data.path}/${data.directory}');

      String? currentDirName;

      void walk(String path) {
        for (var entry in Directory(path).listSync()) {
          if (entry is Directory) {
            var index = int.parse(entry.name) - 1;
            currentDirName = sanitizeFileName(
                data.epNames?.elementAtOrNull(index) ?? "Chapter ${index + 1}");
            walk(entry.path);
          } else {
            var filePathInZip = sanitizeFileName(data.name);
            if (currentDirName != null) {
              filePathInZip += "/$currentDirName";
            }
            filePathInZip += "/${entry.name}";
            zipFile.addFile(filePathInZip, entry.path);
          }
        }
      }

      walk(directory.path);
    }
    zipFile.close();
    return true;
  } catch (e, s) {
    LogManager.addLog(LogLevel.error, "IO", "$e\n$s");
    return false;
  }
}

Future<void> eraseCache() async {
  return CacheManager().clear();
}

/// Copies the contents of [source] into [destination]; names in [skip] are
/// left out at the top level.
Future<void> copyDirectory(Directory source, Directory destination,
    {Set<String> skip = const {}}) async {
  try {
    List<FileSystemEntity> contents = source.listSync();
    for (FileSystemEntity content in contents) {
      if (skip.contains(content.name)) continue;
      String newPath = destination.path + Platform.pathSeparator + content.name;

      if (content is File) {
        content.copySync(newPath);
      } else if (content is Directory) {
        Directory newDirectory = Directory(newPath);
        newDirectory.createSync(recursive: true);
        await copyDirectory(content.absolute, newDirectory.absolute);
      }
    }
  } catch (e, s) {
    LogManager.addLog(LogLevel.error, "IO", "$e\n$s");
    rethrow;
  }
}

/// move all files and directories from source to destination
Future<void> moveDirectory(Directory source, Directory destination) async {
  try {
    source = source.absolute;
    destination = destination.absolute;
    List<FileSystemEntity> contents = source.listSync();
    for (FileSystemEntity content in contents) {
      if (content is File) {
        await content
            .rename(destination.path + Platform.pathSeparator + content.name);
      } else if (content is Directory) {
        Directory newDirectory =
            Directory(destination.path + Platform.pathSeparator + content.name);
        newDirectory.createSync(recursive: true);
        await moveDirectory(content, newDirectory);
      }
    }
    await source.deleteIgnoreError(recursive: true);
  } catch (e, s) {
    LogManager.addLog(LogLevel.error, "IO", "$e\n$s");
    rethrow;
  }
}

@visibleForTesting
abstract class UserDataZipWriter {
  void addFile(String entryName, String sourcePath);
  void addBytes(String entryName, Uint8List bytes);
  void close();
}

@visibleForTesting
abstract class UserDataZipEntry {
  String get name;
  bool get isDir;
  int get size;
  Uint8List readBytes();
  void extractToFile(String path);
}

@visibleForTesting
abstract class UserDataZipReader {
  List<UserDataZipEntry> getAllEntries();
  void close();
}

@visibleForTesting
abstract class UserDataZipBackend {
  UserDataZipWriter openWrite(String zipPath);
  UserDataZipReader openRead(String zipPath);
  void extractAll(String zipPath, String destinationDir);
}

/// Optional zip backend override for unit tests where native zip_flutter is
/// unavailable. Production code leaves this null and uses [ZipFile].
@visibleForTesting
UserDataZipBackend? userDataZipBackendOverride;

/// Optional override for [ComicSource.reload] in tests without JS runtime.
@visibleForTesting
Future<void> Function()? reloadComicSourcesOverride;

class _FlutterZipWriter implements UserDataZipWriter {
  _FlutterZipWriter(String path) : _zip = ZipFile.open(path);

  final ZipFile _zip;

  @override
  void addFile(String entryName, String sourcePath) =>
      _zip.addFile(entryName, sourcePath);

  @override
  void addBytes(String entryName, Uint8List bytes) =>
      _zip.addFileFromBytes(entryName, bytes);

  @override
  void close() => _zip.close();
}

class _FlutterZipEntry implements UserDataZipEntry {
  _FlutterZipEntry(this._entry);

  final ZipEntry _entry;

  @override
  String get name => _entry.name;

  @override
  bool get isDir => _entry.isDir;

  @override
  int get size => _entry.size;

  @override
  Uint8List readBytes() => _entry.size == 0 ? Uint8List(0) : _entry.read();

  @override
  void extractToFile(String path) => _entry.writeToFile(path);
}

class _FlutterZipReader implements UserDataZipReader {
  _FlutterZipReader(String path) : _zip = ZipFile.openRead(path);

  final ZipFile _zip;

  @override
  List<UserDataZipEntry> getAllEntries() =>
      [for (final entry in _zip.getAllEntries()) _FlutterZipEntry(entry)];

  @override
  void close() => _zip.close();
}

class _FlutterZipBackend implements UserDataZipBackend {
  const _FlutterZipBackend();

  @override
  UserDataZipWriter openWrite(String zipPath) => _FlutterZipWriter(zipPath);

  @override
  UserDataZipReader openRead(String zipPath) => _FlutterZipReader(zipPath);

  @override
  void extractAll(String zipPath, String destinationDir) =>
      ZipFile.openAndExtract(zipPath, destinationDir);
}

String _normalizeZipEntryName(String name) {
  var normalized = name.replaceAll('\\', '/');
  while (normalized.startsWith('/')) {
    normalized = normalized.substring(1);
  }
  return normalized;
}

bool _isSafeRelativeZipPath(String normalizedName) {
  if (normalizedName.isEmpty) return false;
  for (final segment in normalizedName.split('/')) {
    if (segment == '..' || segment.isEmpty) return false;
  }
  return true;
}

bool _isDownloadZipEntry(String normalizedName) {
  final slash = normalizedName.indexOf('/');
  if (slash <= 0) return false;
  final top = normalizedName.substring(0, slash);
  return top != 'comic_source' && top != '__MACOSX' && top != '.';
}

class _ExportDataArgs {
  const _ExportDataArgs({
    required this.dataPath,
    required this.appdataString,
    required this.downloadPath,
    required this.outPath,
    required this.extraFiles,
    required this.categories,
  });

  final String dataPath;
  final String? appdataString;
  final String? downloadPath;
  final String outPath;
  final List<String> extraFiles;
  final Set<UserDataCategory> categories;
}

Future<String?> _exportDataInIsolate(_ExportDataArgs args) =>
    _exportDataWithBackend(args, const _FlutterZipBackend());

Future<String?> _exportDataWithBackend(
  _ExportDataArgs args,
  UserDataZipBackend backend,
) async {
  final outFile = File(args.outPath);
  if (outFile.existsSync()) {
    outFile.deleteSync();
  }
  final writer = backend.openWrite(args.outPath);
  try {
    final written = <UserDataCategory>{};
    final path = args.dataPath;

    if (args.appdataString != null) {
      writer.addBytes(
        'appdata',
        Uint8List.fromList(utf8.encode(args.appdataString!)),
      );
      if (args.categories.contains(UserDataCategory.settings)) {
        written.add(UserDataCategory.settings);
      }
      if (args.categories.contains(UserDataCategory.syncConfig)) {
        written.add(UserDataCategory.syncConfig);
      }
    }

    if (args.categories.contains(UserDataCategory.localFavorites)) {
      final localFavorite = File("$path${pathSep}local_favorite.db");
      if (localFavorite.existsSync()) {
        writer.addFile(
          localFavorite.name,
          localFavorite.path.replaceAll("\\", "/"),
        );
        written.add(UserDataCategory.localFavorites);
      }
    }

    if (args.categories.contains(UserDataCategory.history)) {
      final history = File("$path${pathSep}history.db");
      if (history.existsSync()) {
        writer.addFile(history.name, history.path);
        written.add(UserDataCategory.history);
      }
    }

    if (args.categories.contains(UserDataCategory.accounts)) {
      final cookies = File("$path/cookies.db");
      if (cookies.existsSync()) {
        writer.addFile('cookies.db', cookies.path);
        written.add(UserDataCategory.accounts);
      }
    }

    for (final extra in args.extraFiles) {
      final name = File(extra).name;
      writer.addFile(name, extra);
      if (name == TranslationBackup.settingsFile) {
        if (args.categories.contains(UserDataCategory.translationSettings)) {
          written.add(UserDataCategory.translationSettings);
        }
        if (args.categories.contains(UserDataCategory.translationKeys)) {
          written.add(UserDataCategory.translationKeys);
        }
      } else if (name == TranslationBackup.pagesFile) {
        written.add(UserDataCategory.translatedPages);
      }
    }

    if (args.categories.contains(UserDataCategory.comicSources)) {
      final comicSourceDir = Directory("$path/comic_source");
      if (comicSourceDir.existsSync()) {
        var addedAny = false;
        await for (final entry in comicSourceDir.list()) {
          if (entry is File) {
            writer.addFile('comic_source/${entry.name}', entry.path);
            addedAny = true;
          }
        }
        if (addedAny) {
          written.add(UserDataCategory.comicSources);
        }
      }
    }

    if (args.downloadPath != null) {
      var downloadPath = args.downloadPath!.replaceAll('\\', '/');
      while (downloadPath.endsWith('/') && downloadPath.length > 1) {
        downloadPath = downloadPath.substring(0, downloadPath.length - 1);
      }
      final downloadDir = Directory(args.downloadPath!);
      if (downloadDir.existsSync()) {
        final slash = downloadPath.lastIndexOf('/');
        final sourceFolder = slash >= 0 ? downloadPath.substring(0, slash) : '';
        var addedAny = false;
        void walk(String dirPath) {
          for (final entry in Directory(dirPath).listSync()) {
            if (entry is Directory) {
              walk(entry.path);
            } else if (entry is File) {
              final normalizedEntryPath = entry.path.replaceAll('\\', '/');
              var filePathInZip = sourceFolder.isEmpty
                  ? normalizedEntryPath
                  : normalizedEntryPath.replaceFirst(sourceFolder, "");
              if (filePathInZip.startsWith('/') ||
                  filePathInZip.startsWith('\\')) {
                filePathInZip = filePathInZip.substring(1);
              }
              writer.addFile(filePathInZip, entry.path);
              addedAny = true;
            }
          }
        }

        walk(args.downloadPath!);
        if (addedAny) {
          written.add(UserDataCategory.downloads);
        }
      }
    }

    final manifest = jsonEncode(encodeUserDataManifest(written));
    writer.addBytes(
      userDataManifestFile,
      Uint8List.fromList(utf8.encode(manifest)),
    );
    return null;
  } catch (e) {
    return e.toString();
  } finally {
    writer.close();
  }
}

/// Writes the chosen [categories] of user data to [outPath] along with a
/// `manifest.json` describing what is inside.
Future<String> exportDataToFile(
  String outPath, {
  required Set<UserDataCategory> categories,
}) async {
  final path = App.dataPath;
  final translationDir = Directory('${App.cachePath}/translation_backup');
  try {
    final includeSettings = categories.contains(UserDataCategory.settings);
    final includeSyncConfig = categories.contains(UserDataCategory.syncConfig);

    String? appdataString;
    if (includeSettings) {
      final map = Map<String, dynamic>.from(appdata.toJson());
      final settingsCopy = List<String>.from(appdata.settings);
      if (!includeSyncConfig && settingsCopy.length > 45) {
        settingsCopy[45] = "";
      }
      map["settings"] = settingsCopy;
      appdataString = const JsonEncoder().convert(map);
    } else if (includeSyncConfig) {
      final len = appdata.settings.length > 46 ? appdata.settings.length : 47;
      final minimalSettings = List<String>.filled(len, "");
      if (appdata.settings.length > 45) {
        minimalSettings[45] = appdata.settings[45];
      }
      if (appdata.settings.length > 46) {
        minimalSettings[46] = appdata.settings[46];
      }
      appdataString = const JsonEncoder().convert({
        "settings": minimalSettings,
      });
    }

    final includeTranslationSettings =
        categories.contains(UserDataCategory.translationSettings);
    final includeTranslationKeys =
        categories.contains(UserDataCategory.translationKeys);
    final includeTranslatedPages =
        categories.contains(UserDataCategory.translatedPages);
    var extraFiles = <String>[];
    if (includeTranslationSettings ||
        includeTranslationKeys ||
        includeTranslatedPages) {
      extraFiles = TranslationBackup.write(
        translationDir,
        settings: TranslationSettings.instance,
        store: PageTranslationService.instance.store,
        includeSettings: includeTranslationSettings,
        keys: includeTranslationKeys,
        pages: includeTranslatedPages,
      );
    }

    // Not the app folder used while the chosen one cannot be reached.
    final downloadPath = categories.contains(UserDataCategory.downloads) &&
            DownloadManager().unavailablePath == null
        ? DownloadManager().path
        : null;

    final args = _ExportDataArgs(
      dataPath: path,
      appdataString: appdataString,
      downloadPath: downloadPath,
      outPath: outPath,
      extraFiles: extraFiles,
      categories: Set<UserDataCategory>.from(categories),
    );

    final backend = userDataZipBackendOverride;
    final res = backend != null
        ? await _exportDataWithBackend(args, backend)
        : await compute(_exportDataInIsolate, args);

    if (res != null) {
      throw Exception(res);
    }
  } catch (e, s) {
    LogManager.addLog(LogLevel.error, "IO", "$e\n$s");
    rethrow;
  } finally {
    // It may hold API keys; the backup file has them now.
    if (translationDir.existsSync()) {
      translationDir.deleteSync(recursive: true);
    }
  }
  return outPath;
}

Future<bool> runExportData(Set<UserDataCategory> categories) async {
  try {
    var outPath = '${App.cachePath}/userdata.picadata';
    if (App.isDesktop) {
      final FileSaveLocation? result =
          await getSaveLocation(suggestedName: 'userData.picadata');
      if (result == null) {
        return true;
      }
      outPath = result.path;
    }
    if (await File(outPath).exists()) {
      await File(outPath).delete();
    }
    await exportDataToFile(outPath, categories: categories);

    if (App.isMobile) {
      final dialog = showLoadingDialog(
        App.globalContext!,
        barrierDismissible: false,
        allowCancel: false,
      );
      try {
        final params = SaveFileDialogParams(sourceFilePath: outPath);
        await FlutterFileDialog.saveFile(params: params);
        if (File(outPath).existsSync()) {
          File(outPath).deleteSync();
        }
      } finally {
        dialog.close();
      }
    }
  } catch (e, s) {
    LogManager.addLog(LogLevel.error, "IO", "$e\n$s");
    return false;
  }
  return true;
}

Set<UserDataCategory> _inspectUserDataInIsolate(String filePath) =>
    _inspectUserDataWithBackend(filePath, const _FlutterZipBackend());

Set<UserDataCategory> _inspectUserDataWithBackend(
  String filePath,
  UserDataZipBackend backend,
) {
  final reader = backend.openRead(filePath);
  try {
    final files = <String, UserDataZipEntry>{};
    for (final entry in reader.getAllEntries()) {
      if (entry.isDir) continue;
      final name = _normalizeZipEntryName(entry.name);
      if (name.isNotEmpty) {
        files[name] = entry;
      }
    }

    final hasAppdata = files.containsKey('appdata');
    final hasLocalFavorites = files.containsKey('local_favorite.db') ||
        files.containsKey('localFavorite');
    final hasHistory = files.containsKey('history.db');
    final hasAccounts = files.containsKey('cookies.db');
    final hasComicSources = files.keys.any(
      (k) => k.startsWith('comic_source/') && k.length > 'comic_source/'.length,
    );
    final hasTranslationSettings =
        files.containsKey(TranslationBackup.settingsFile);
    final hasTranslatedPages = files.containsKey(TranslationBackup.pagesFile);
    final hasDownloads = files.keys.any(_isDownloadZipEntry);

    bool hasBackingFile(UserDataCategory category) => switch (category) {
          UserDataCategory.settings => hasAppdata,
          UserDataCategory.syncConfig => hasAppdata,
          UserDataCategory.localFavorites => hasLocalFavorites,
          UserDataCategory.history => hasHistory,
          UserDataCategory.accounts => hasAccounts,
          UserDataCategory.comicSources => hasComicSources,
          UserDataCategory.translationSettings => hasTranslationSettings,
          UserDataCategory.translationKeys => hasTranslationSettings,
          UserDataCategory.translatedPages => hasTranslatedPages,
          UserDataCategory.downloads => hasDownloads,
        };

    final manifestEntry = files[userDataManifestFile];
    if (manifestEntry != null) {
      try {
        final decoded = jsonDecode(utf8.decode(manifestEntry.readBytes()));
        final parsed = parseUserDataManifest(decoded);
        if (parsed != null) {
          return {
            for (final category in UserDataCategory.values)
              if (parsed.contains(category) && hasBackingFile(category))
                category,
          };
        }
      } catch (_) {
        // Malformed manifest: fall back to inferring from entries.
      }
    }

    final inferred = <UserDataCategory>{};
    if (hasAppdata) {
      inferred.add(UserDataCategory.settings);
      try {
        final decoded = jsonDecode(utf8.decode(files['appdata']!.readBytes()));
        if (decoded is Map && decoded['settings'] is List) {
          final settings = decoded['settings'] as List;
          if (settings.length > 45 &&
              settings[45] is String &&
              (settings[45] as String).trim().isNotEmpty) {
            inferred.add(UserDataCategory.syncConfig);
          }
        }
      } catch (_) {
        // Ignore unreadable appdata when checking for syncConfig.
      }
    }
    if (hasLocalFavorites) inferred.add(UserDataCategory.localFavorites);
    if (hasHistory) inferred.add(UserDataCategory.history);
    if (hasAccounts) inferred.add(UserDataCategory.accounts);
    if (hasComicSources) inferred.add(UserDataCategory.comicSources);
    if (hasTranslationSettings) {
      inferred.add(UserDataCategory.translationSettings);
      try {
        final decoded = jsonDecode(
          utf8.decode(files[TranslationBackup.settingsFile]!.readBytes()),
        );
        if (TranslationBackup.hasKeys(decoded)) {
          inferred.add(UserDataCategory.translationKeys);
        }
      } catch (_) {
        // Ignore unreadable translation settings when checking for keys.
      }
    }
    if (hasTranslatedPages) inferred.add(UserDataCategory.translatedPages);
    if (hasDownloads) inferred.add(UserDataCategory.downloads);

    return {
      for (final category in UserDataCategory.values)
        if (inferred.contains(category)) category,
    };
  } finally {
    reader.close();
  }
}

/// Lists the categories available in a backup archive without extracting it.
Future<Set<UserDataCategory>> inspectUserDataFile(String filePath) async {
  try {
    final backend = userDataZipBackendOverride;
    if (backend != null) {
      return _inspectUserDataWithBackend(filePath, backend);
    }
    return await compute(_inspectUserDataInIsolate, filePath);
  } catch (e, s) {
    LogManager.addLog(LogLevel.error, "importData", "$e\n$s");
    rethrow;
  }
}

/// Opens the platform file picker for selecting a user data backup file.
Future<String?> pickImportDataFile() async {
  if (App.isMobile) {
    const params = OpenFileDialogParams();
    return FlutterFileDialog.pickFile(params: params);
  } else {
    const typeGroup = XTypeGroup(label: 'data');
    final file = await openFile(acceptedTypeGroups: <XTypeGroup>[typeGroup]);
    return file?.path;
  }
}

class _StageImportArgs {
  const _StageImportArgs({
    required this.dataPath,
    required this.filePath,
    required this.downloadPath,
    required this.localVersion,
    required this.enableCheck,
    required this.categories,
  });

  final String dataPath;
  final String filePath;
  final String? downloadPath;
  final String localVersion;
  final bool enableCheck;
  final Set<UserDataCategory> categories;
}

class _StageImportResult {
  const _StageImportResult({
    this.appdataJson,
    this.versionSkipped = false,
    this.fileVersion,
    this.appVersion,
  });

  final String? appdataJson;
  final bool versionSkipped;
  final int? fileVersion;
  final int? appVersion;
}

Future<_StageImportResult> _stageImportInIsolate(_StageImportArgs args) =>
    _stageImportWithBackend(args, const _FlutterZipBackend());

bool _shouldExtractEntry(
  String normalizedName,
  Set<UserDataCategory> categories,
  bool needAppdataForCheck,
) {
  if (normalizedName == 'appdata') {
    return needAppdataForCheck ||
        categories.contains(UserDataCategory.settings) ||
        categories.contains(UserDataCategory.syncConfig);
  }
  if (normalizedName == 'local_favorite.db' ||
      normalizedName == 'localFavorite') {
    return categories.contains(UserDataCategory.localFavorites);
  }
  if (normalizedName == 'history.db') {
    return categories.contains(UserDataCategory.history);
  }
  if (normalizedName == 'cookies.db') {
    return categories.contains(UserDataCategory.accounts);
  }
  if (normalizedName.startsWith('comic_source/')) {
    return categories.contains(UserDataCategory.comicSources);
  }
  if (normalizedName == TranslationBackup.settingsFile) {
    return categories.contains(UserDataCategory.translationSettings) ||
        categories.contains(UserDataCategory.translationKeys);
  }
  if (normalizedName == TranslationBackup.pagesFile) {
    return categories.contains(UserDataCategory.translatedPages);
  }
  return false;
}

Future<_StageImportResult> _stageImportWithBackend(
  _StageImportArgs args,
  UserDataZipBackend backend,
) async {
  final path = args.dataPath;
  final tempDir = Directory("$path/dataTemp");
  if (tempDir.existsSync()) {
    tempDir.deleteSync(recursive: true);
  }
  tempDir.createSync(recursive: true);

  final importDownloads = args.categories.contains(UserDataCategory.downloads);
  if (importDownloads) {
    backend.extractAll(args.filePath, tempDir.path);
    for (final item in tempDir.listSync()) {
      if (item is Directory &&
          item.name != "comic_source" &&
          item.name != "download" &&
          item.name != "__MACOSX") {
        item.renameSync('${tempDir.path}/download');
        break;
      }
    }
  } else {
    final reader = backend.openRead(args.filePath);
    try {
      for (final entry in reader.getAllEntries()) {
        if (entry.isDir) continue;
        final normalized = _normalizeZipEntryName(entry.name);
        if (!_isSafeRelativeZipPath(normalized)) continue;
        if (_shouldExtractEntry(normalized, args.categories, args.enableCheck)) {
          entry.extractToFile('${tempDir.path}/$normalized');
        }
      }
    } finally {
      reader.close();
    }
  }

  String? appdataJson;
  final appdataFile = File("${tempDir.path}/appdata");
  if (appdataFile.existsSync()) {
    appdataJson = appdataFile.readAsStringSync();
  }

  if (args.enableCheck && appdataJson != null) {
    final decoded = const JsonDecoder().convert(appdataJson);
    final fileVersion = int.tryParse(
          ((decoded["settings"] as List?)?.elementAtOrNull(46) ?? "1")
              .toString(),
        ) ??
        1;
    final appVersion = int.tryParse(args.localVersion) ?? 0;
    if (fileVersion <= appVersion) {
      return _StageImportResult(
        appdataJson: appdataJson,
        versionSkipped: true,
        fileVersion: fileVersion,
        appVersion: appVersion,
      );
    }
  }

  if (args.categories.contains(UserDataCategory.localFavorites)) {
    final localFavorite = File('${tempDir.path}/localFavorite');
    if (localFavorite.existsSync()) {
      localFavorite.copySync('$path/localFavorite');
    } else {
      final localFavorite2 = File('${tempDir.path}/local_favorite.db');
      if (localFavorite2.existsSync()) {
        localFavorite2.copySync('$path/local_favorite_temp.db');
      }
    }
  }

  if (args.categories.contains(UserDataCategory.history)) {
    final history = File('${tempDir.path}/history.db');
    if (history.existsSync()) {
      history.copySync('$path/history_temp.db');
    }
  }

  if (args.categories.contains(UserDataCategory.comicSources)) {
    final comicSource = Directory('${tempDir.path}/comic_source');
    if (comicSource.existsSync() && comicSource.listSync().isNotEmpty) {
      final localComicSource = Directory("$path/comic_source");
      if (localComicSource.existsSync()) {
        localComicSource.deleteSync(recursive: true);
      }
      comicSource.renameSync('$path/comic_source');
    }
  }

  if (args.categories.contains(UserDataCategory.accounts)) {
    final cookies = File('${tempDir.path}/cookies.db');
    if (cookies.existsSync()) {
      cookies.copySync('$path/cookies.db');
    }
  }

  if (importDownloads && args.downloadPath != null) {
    final downloadData = Directory("${tempDir.path}/download");
    if (downloadData.existsSync() && downloadData.listSync().isNotEmpty) {
      final downloadDir = Directory(args.downloadPath!);
      if (downloadDir.existsSync()) {
        downloadDir.deleteSync(recursive: true);
      }
      downloadDir.createSync(recursive: true);
      await moveDirectory(downloadData, downloadDir);
    }
  }

  return _StageImportResult(appdataJson: appdataJson);
}

/// Imports user data from [filePath] (or a user-picked file when null).
///
/// When [categories] is null (used by WebDAV sync), every category present in
/// the archive is imported except [UserDataCategory.syncConfig] so the local
/// WebDAV credentials are preserved, and the WebDAV version check applies.
Future<bool> importData([
  String? filePath,
  Set<UserDataCategory>? categories,
]) async {
  final enableCheck = filePath != null && categories == null;
  final path = App.dataPath;
  if (filePath == null) {
    filePath = await pickImportDataFile();
    if (filePath == null) {
      LogManager.addLog(LogLevel.error, "importData", "filePath is null");
      return false;
    }
  }

  Set<UserDataCategory> available;
  try {
    available = await inspectUserDataFile(filePath);
  } catch (e, s) {
    Log.error("importData", "$e\n$s");
    return false;
  }
  if (available.isEmpty) {
    LogManager.addLog(LogLevel.error, "importData", "no data found in archive");
    return false;
  }

  final effective = categories == null
      ? (Set<UserDataCategory>.from(available)
        ..remove(UserDataCategory.syncConfig))
      : available.intersection(categories);
  // Downloads would go to the app folder used while the chosen folder
  // cannot be reached, and stay there when it comes back.
  if (DownloadManager().unavailablePath != null &&
      effective.remove(UserDataCategory.downloads)) {
    LogManager.addLog(LogLevel.warning, "importData",
        "downloads skipped: the download folder cannot be reached");
  }
  if (effective.isEmpty) {
    return true;
  }

  final importSettings = effective.contains(UserDataCategory.settings);
  final importSyncConfig = effective.contains(UserDataCategory.syncConfig);
  final importLocalFavorites =
      effective.contains(UserDataCategory.localFavorites);
  final importHistory = effective.contains(UserDataCategory.history);
  final importAccounts = effective.contains(UserDataCategory.accounts);
  final importComicSources = effective.contains(UserDataCategory.comicSources);
  final importTranslationSettings =
      effective.contains(UserDataCategory.translationSettings);
  final importTranslationKeys =
      effective.contains(UserDataCategory.translationKeys);
  final importTranslatedPages =
      effective.contains(UserDataCategory.translatedPages);
  final importDownloads = effective.contains(UserDataCategory.downloads);

  if (importAccounts) {
    SingleInstanceCookieJar.instance?.dispose();
  }
  if (importDownloads) {
    // Paused, not cancelled: the import may fail or be skipped, and the queue
    // then goes on with the pages it has.
    await DownloadManager().close();
  }

  late _StageImportResult result;
  try {
    final args = _StageImportArgs(
      dataPath: path,
      filePath: filePath,
      downloadPath: importDownloads ? DownloadManager().path : null,
      localVersion: appdata.settings[46],
      enableCheck: enableCheck,
      categories: effective,
    );
    final backend = userDataZipBackendOverride;
    result = backend != null
        ? await _stageImportWithBackend(args, backend)
        : await compute(_stageImportInIsolate, args);

    if (!result.versionSkipped &&
        (importTranslationSettings ||
            importTranslationKeys ||
            importTranslatedPages)) {
      try {
        TranslationBackup.read(
          Directory("$path/dataTemp"),
          settings: TranslationSettings.instance,
          store: PageTranslationService.instance.store,
          importSettings: importTranslationSettings,
          importKeys: importTranslationKeys,
          importPages: importTranslatedPages,
        );
      } catch (e, s) {
        // The rest of the data is in; only the translations are missing.
        Log.error("importData", "page translation: $e\n$s");
      }
    }
  } catch (e, s) {
    Log.error("importData", "$e\n$s");
    return false;
  } finally {
    if (importComicSources) {
      if (reloadComicSourcesOverride != null) {
        await reloadComicSourcesOverride!();
      } else {
        await ComicSource.reload();
      }
    }
    if (importAccounts) {
      SingleInstanceCookieJar.instance?.init();
    }
    if (importDownloads) {
      await DownloadManager().init();
    }
    final tempDir = Directory("$path/dataTemp");
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  }

  if (result.versionSkipped) {
    LogManager.addLog(
      LogLevel.info,
      "Appdata",
      "The data file version is ${result.fileVersion}, while the app data version is "
          "${result.appVersion}\nStop importing data",
    );
    return true;
  }

  if (result.appdataJson != null && (importSettings || importSyncConfig)) {
    final json = const JsonDecoder().convert(result.appdataJson!);
    if (importSettings) {
      final dataReadRes = appdata.readDataFromJson(
        json,
        includeSyncConfig: importSyncConfig,
      );
      if (!dataReadRes) {
        LogManager.addLog(LogLevel.error, "Appdata",
            "appdata.readDataFromJson(json) failed");
        return false;
      }
    } else if (importSyncConfig) {
      final syncReadRes = appdata.readSyncConfigFromJson(json);
      if (!syncReadRes) {
        LogManager.addLog(LogLevel.error, "Appdata",
            "appdata.readSyncConfigFromJson(json) failed");
        return false;
      }
    }
  }

  if (importLocalFavorites) {
    await LocalFavoritesManager().readData();
    LocalFavoritesManager().updateUI();
  }
  if (importHistory) {
    await HistoryManager().tryUpdateDb();
  }
  if ((importLocalFavorites || importHistory) &&
      LocalFavoritesManager().isInitialized) {
    LocalFavoritesManager()
        .backfillMarkedComicsInfo(save: false, forceRecheck: true);
  }
  return true;
}

void saveLog(String log) async {
  var path = (await getTemporaryDirectory()).path;
  var file = File("$path${pathSep}logs.txt");
  file.writeAsStringSync(log);
  if (App.isMobile) {
    var params =
        SaveFileDialogParams(sourceFilePath: "$path${pathSep}logs.txt");
    await FlutterFileDialog.saveFile(params: params);
  } else {
    final String? directoryPath = await getDirectoryPath();
    if (directoryPath != null) {
      await file.copy("$directoryPath${pathSep}logs.txt");
    }
  }
}

Future<void> exportStringDataAsFile(String data, String fileName) async {
  if (App.isMobile) {
    var cachePath = (await getApplicationCacheDirectory()).path;
    var file = File("$cachePath$pathSep$fileName");
    if (!file.existsSync()) {
      file.createSync();
    }
    file.writeAsStringSync(data);
    var params = SaveFileDialogParams(sourceFilePath: file.path);
    await FlutterFileDialog.saveFile(params: params);
  } else {
    final FileSaveLocation? result =
        await getSaveLocation(suggestedName: fileName);
    if (result == null) {
      return;
    }

    final Uint8List fileData =
        Uint8List.fromList(const Utf8Encoder().convert(data));
    const String mimeType = 'text/plain';
    final XFile textFile =
        XFile.fromData(fileData, mimeType: mimeType, name: fileName);
    await textFile.saveTo(result.path);
  }
}

Future<String?> getDataFromUserSelectedFile(List<String> extensions) async {
  String? filePath;
  if (App.isMobile) {
    var params = const OpenFileDialogParams();
    filePath = await FlutterFileDialog.pickFile(params: params);
  } else {
    XTypeGroup typeGroup = XTypeGroup(
      label: 'data',
      extensions: extensions,
    );
    final XFile? file =
        await openFile(acceptedTypeGroups: <XTypeGroup>[typeGroup]);
    filePath = file?.path;
  }
  if (filePath == null) {
    return null;
  }
  return File(filePath).readAsStringSync();
}

extension FileExtension on File {
  String get name => uri.pathSegments.last;
}

String bytesLengthToReadableSize(int size) {
  if (size < 1024) {
    return "$size B";
  } else if (size < 1024 * 1024) {
    return "${(size / 1024).toStringAsFixed(2)} KB";
  } else if (size < 1024 * 1024 * 1024) {
    return "${(size / 1024 / 1024).toStringAsFixed(2)} MB";
  } else {
    return "${(size / 1024 / 1024 / 1024).toStringAsFixed(2)} GB";
  }
}
