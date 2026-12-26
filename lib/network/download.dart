import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/network/custom_download_model.dart';
import 'package:pica_comic/network/download_model.dart';
import 'package:pica_comic/network/eh_network/eh_download_model.dart';
import 'package:pica_comic/network/eh_network/eh_models.dart';
import 'package:pica_comic/network/eh_network/get_gallery_id.dart';
import 'package:pica_comic/network/favorite_download.dart';
import 'package:pica_comic/network/hitomi_network/hitomi_download_model.dart';
import 'package:pica_comic/network/hitomi_network/hitomi_models.dart';
import 'package:pica_comic/network/htmanga_network/ht_download_model.dart';
import 'package:pica_comic/network/htmanga_network/models.dart';
import 'package:pica_comic/network/jm_network/jm_download.dart';
import 'package:pica_comic/network/jm_network/jm_models.dart';
import 'package:pica_comic/network/nhentai_network/download.dart';
import 'package:pica_comic/network/picacg_network/picacg_download_model.dart';
import 'package:pica_comic/network/rule34video/download.dart';
import 'package:pica_comic/network/rule34video/models.dart';
import 'package:pica_comic/pages/download_page.dart';
import 'package:pica_comic/tools/extensions.dart';
import 'package:pica_comic/tools/io_extensions.dart';
import 'package:pica_comic/tools/io_tools.dart';
import 'package:pica_comic/tools/translations.dart';
import 'package:sqlite3/sqlite3.dart';

import 'nhentai_network/models.dart';
import 'picacg_network/models.dart';

typedef DownloadingCallback = void Function();

class DownloadManager with _DownloadDb implements Listenable {
  static DownloadManager? cache;

  factory DownloadManager() => cache ?? (cache = DownloadManager._create());

  DownloadManager._create();

  ///下载目录
  String? path;

  ///下载队列
  var downloading = Queue<DownloadingItem>();

  ///是否正在下载
  bool isDownloading = false;

  ///是否出现了错误
  bool _error = false;

  ///是否出现了错误
  bool get error => _error;

  ///是否初始化
  bool _runInit = false;

  @override
  Database? _db;

  final List<VoidCallback> _listeners = [];

  @override
  void addListener(VoidCallback listener) {
    _listeners.add(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    _listeners.remove(listener);
  }

  void notifyListeners() {
    for (var listener in _listeners) {
      listener();
    }
  }

  /// Stands in for the app's own download directory in tests, which have no
  /// path provider.
  @visibleForTesting
  static Future<String> Function()? defaultPathOverride;

  /// The download directory the user chose, when it could not be found at
  /// startup (storage permission gone, SD card not mounted). The setting is
  /// kept and the app directory is used until the next start.
  String? unavailablePath;

  /// The folder [updatePath] is trying to open. The setting is changed only
  /// once that worked: anything may save the settings meanwhile.
  String? _tryingPath;

  String get _chosenPath => _tryingPath ?? appdata.settings[22];

  ///获取下载目录
  Future<void> _getPath() async {
    unavailablePath = null;
    final defaultPath = _defaultPath;
    final chosen = _chosenPath;
    if (chosen == "") {
      path = await defaultPath();
    } else if (_readable(chosen)) {
      path = chosen;
    } else {
      // An iOS update moves the app container, and the downloads with it.
      final movedContainer = App.isIOS &&
          chosen.startsWith('/var/mobile/Containers/Data/Application/');
      if (!movedContainer) {
        unavailablePath = chosen;
        Log.error("IO", "Download directory not found: $chosen");
      }
      path = await defaultPath();
    }
  }

  /// Creates the download folder if needed; Android's gallery is told to
  /// leave it alone.
  Future<void> _prepareFolder() async {
    var dir = Directory(path!);
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    if (App.isAndroid) {
      var file = File("$path/.nomedia");
      if (!file.existsSync()) {
        await file.create();
      }
    }
  }

  /// Whether [dir] exists and can be listed. Without the storage
  /// permission Android may still report a folder as existing.
  static bool _readable(String dir) {
    try {
      var d = Directory(dir);
      if (!d.existsSync()) return false;
      d.listSync();
      return true;
    } catch (e) {
      Log.error("IO", "Download directory not readable: $dir\n$e");
      return false;
    }
  }

  Future<String> _defaultPath() async =>
      await defaultPathOverride?.call() ??
      "${(await getApplicationSupportDirectory()).path}/download";

  ///更换下载目录
  ///
  /// Stores [newPath] in the settings when it returns "ok", and leaves them
  /// alone otherwise.
  Future<String> updatePath(String newPath, {bool transform = true}) async {
    await _finishing;
    // A task may have started after the settings page checked the queue.
    if (downloading.isNotEmpty) {
      return "请在下载任务完成后进行操作".tl;
    }
    if (newPath != "" && !_readable(newPath)) {
      return "无法访问该目录, 请检查存储权限".tl;
    }
    var source = Directory(path!);
    // Restored with the old folder if the new one cannot be opened.
    var wasUnavailable = unavailablePath;
    // Cleared once the new folder is in use and remembered.
    Directory? toEmpty;
    // Takes back what a move copied, when it cannot be completed.
    void Function()? takeBack;
    if (transform) {
      // The folder in use is gone (a card taken out while running): there
      // is nothing to move, and its records cannot be read.
      if (!_readable(source.path)) {
        return "当前下载目录无法访问, 无法转移数据, 请取消勾选转移数据".tl;
      }
      var destination =
          Directory(newPath == "" ? await _defaultPath() : newPath);
      if (_samePath(destination, source)) {
        // Already there, e.g. the app directory used while the chosen one
        // was missing.
      } else if (_isInside(destination, source)) {
        // Copying would copy the copy again, until the disk is full.
        return "不能转移到当前下载目录里面的文件夹".tl;
      } else if (_isInside(source, destination)) {
        // A comic folder named like the current folder would be copied
        // into the current folder, then deleted with it.
        return "不能转移到包含当前下载目录的文件夹".tl;
      } else if (_hasDownloads("${destination.path}${pathSep}download.db")) {
        // Copying would replace those records with the ones here.
        return "目标目录里已有下载记录, 如需使用其中的下载, 请取消勾选转移数据".tl;
      } else if (_sharesFolders(source, destination)) {
        // Copying would write over the files of a comic there, e.g. a
        // folder whose records were lost.
        return "目标目录里已有同名的漫画文件夹, 如需使用其中的下载, 请取消勾选转移数据".tl;
      } else {
        // Nothing may write to the old directory while it is copied, or the
        // new files would be deleted with it.
        _close();
        // What was there before, so a failed copy takes back only its own.
        var before = <String>{};
        // Set once the copied database is in place; an empty one that was
        // there before is replaced by then, and holds nothing to keep.
        var dbWritten = false;
        // Take back the folders copied so far, so that trying again does
        // not find them in the way; never one that was there before.
        takeBack = () {
          try {
            for (var entry in source.listSync()) {
              if (entry is! Directory) continue;
              if (before.contains(entry.name.toLowerCase())) continue;
              var copy =
                  Directory("${destination.path}$pathSep${entry.name}");
              try {
                if (copy.existsSync()) copy.deleteSync(recursive: true);
              } catch (_) {}
            }
            var db = File("${destination.path}${pathSep}download.db");
            if (dbWritten && db.existsSync()) db.deleteSync();
          } catch (e) {
            Log.error("IO", "Failed to take back a partial move: $e");
          }
        };
        try {
          if (destination.existsSync()) {
            before = {
              for (var e in destination.listSync())
                if (e is Directory) e.name.toLowerCase(),
            };
          }
          await destination.create(recursive: true);
          // The records go last, the database renamed into place: a copy
          // that stops halfway leaves no database there, so the move can
          // simply be tried again.
          // The queue is not copied: it is empty here (moves wait for it),
          // and a queue there is kept.
          const records = {"download.db", "newDownload.json"};
          await copyDirectory(source, destination, skip: records);
          var db = File("${source.path}${pathSep}download.db");
          if (db.existsSync()) {
            var part = File("${destination.path}$pathSep.download.db.part");
            try {
              db.copySync(part.path);
              part.renameSync("${destination.path}${pathSep}download.db");
              dbWritten = true;
            } catch (_) {
              if (part.existsSync()) part.deleteSync();
              rethrow;
            }
          }
        } catch (e) {
          // A failure taking back must not keep the old folder from being
          // reopened.
          takeBack();
          // Keep using the old directory, which is still complete.
          await _reopen(source, wasUnavailable);
          return e.toString();
        }
        toEmpty = source;
      }
    }

    _close();
    _tryingPath = newPath;
    try {
      await init();
    } catch (e) {
      Log.error("IO", "Failed to open the download folder $newPath: $e");
      _close();
      takeBack?.call();
      await _reopen(source, wasUnavailable);
      return e.toString();
    } finally {
      _tryingPath = null;
    }
    // init falls back to the app folder when the chosen one cannot be read,
    // which may have happened since the check above.
    if (newPath != "" && unavailablePath != null) {
      _close();
      takeBack?.call();
      await _reopen(source, wasUnavailable);
      return "无法访问该目录, 请检查存储权限".tl;
    }
    // Remembered before the old folder is emptied: if the app is closed
    // meanwhile, it opens the new folder, which is complete.
    appdata.settings[22] = newPath;
    await appdata.updateSettings(false);
    // Never the folder now in use.
    // The move is done: what cannot be removed stays, and is only logged.
    if (toEmpty != null && !_samePath(toEmpty, Directory(path!))) {
      try {
        for (var i in toEmpty.listSync()) {
          try {
            await i.delete(recursive: true);
          } catch (e) {
            Log.error("IO", "Failed to delete ${i.path} after moving: $e");
          }
        }
      } catch (e) {
        Log.error("IO", "Failed to empty ${toEmpty.path} after moving: $e");
      }
    }
    notifyListeners();
    return "ok";
  }

  /// Goes back to [dir], the folder in use before a move that failed, and to
  /// the folder the user chose but could not be found, if any.
  Future<void> _reopen(Directory dir, String? wasUnavailable) async {
    _close();
    path = dir.path;
    unavailablePath = wasUnavailable;
    _runInit = true;
    try {
      await _getInfo();
      await _initDb();
    } catch (e) {
      // The old folder is gone too (a card taken out, say): the app folder,
      // with the warning, as at a start without the chosen folder.
      Log.error("IO", "Failed to reopen ${dir.path}: $e");
      _close();
      var fallback = await _defaultPath();
      if (!_samePath(Directory(fallback), dir)) {
        unavailablePath ??= dir.path;
      }
      path = fallback;
      _runInit = true;
      await Directory(fallback).create(recursive: true);
      await _getInfo();
      await _initDb();
    }
    notifyListeners();
  }

  /// Lets go of the current directory without touching its files: the
  /// queue is paused, not cancelled, and is read again by [init].
  void _close() {
    _runInit = false;
    if (isDownloading && downloading.isNotEmpty) {
      try {
        downloading.first.pause();
      } catch (e) {
        // A task that has barely started must not keep the folder open.
        Log.error("Download", "Failed to pause: $e");
      }
    }
    isDownloading = false;
    downloading.clear();
    _downloadedFileName.clear();
    _DownloadDb._cache.clear();
    _db?.dispose();
    _db = null;
  }

  /// A path as the file system sees it, so that two spellings of one
  /// directory compare equal.
  static String _canonical(Directory dir) {
    var p = dir.absolute.path;
    try {
      if (dir.existsSync()) p = dir.resolveSymbolicLinksSync();
    } catch (_) {}
    p = p.replaceAll('\\', '/').replaceFirst(RegExp(r'/+$'), '');
    // The default file systems of Windows and macOS ignore case.
    if (Platform.isWindows || Platform.isMacOS) p = p.toLowerCase();
    return p;
  }

  static bool _samePath(Directory a, Directory b) {
    if (_canonical(a) == _canonical(b)) return true;
    // Also asked of the file system when both exist, which knows its own
    // rules on case (Android's shared storage ignores it, say).
    try {
      if (a.existsSync() && b.existsSync()) {
        return FileSystemEntity.identicalSync(a.path, b.path);
      }
    } catch (_) {}
    return false;
  }

  @visibleForTesting
  static bool isInsideForTest(Directory dir, Directory parent) =>
      _isInside(dir, parent);

  static bool _isInside(Directory dir, Directory parent) {
    // Spell the path out without "." and "..". A Windows network path
    // (\\server\share) keeps its double slash and its share as the root.
    var full = dir.absolute.path;
    var unc = RegExp(r'^[\\/]{2}[^\\/]+[\\/][^\\/]+').firstMatch(full);
    var parts = <String>[];
    var rootLength = 1;
    if (unc != null) {
      parts.add('/${unc[0]!.replaceAll('\\', '/').replaceFirst(RegExp(r'^/+'), '/')}');
      full = full.substring(unc.end);
    }
    for (var part in full.split(RegExp(r'[\\/]'))) {
      if (part == '..') {
        if (parts.length > rootLength) parts.removeLast();
      } else if (part != '.' && (part.isNotEmpty || parts.isEmpty)) {
        parts.add(part);
      }
    }
    // A directory that does not exist yet may still lie under a link:
    // resolve its nearest existing ancestor and add the rest.
    var rest = <String>[];
    while (parts.length > 1 &&
        !Directory(parts.length == 1 ? '/' : parts.join('/')).existsSync()) {
      rest.insert(0, parts.removeLast());
    }
    var base = parts.length == 1 ? '${parts.first}/' : parts.join('/');
    var path = [_canonical(Directory(base)), ...rest].join('/');
    if (Platform.isWindows || Platform.isMacOS) path = path.toLowerCase();
    if (path.startsWith('${_canonical(parent)}/')) return true;
    // Also asked of the file system for each existing ancestor, which knows
    // its own rules on case (Android's shared storage ignores it, say).
    if (!parent.existsSync()) return false;
    var ancestor = Directory(base);
    // The folder itself is not inside itself, nor is the root.
    if (rest.isEmpty) {
      var up = ancestor.parent;
      if (up.path == ancestor.path) return false;
      ancestor = up;
    }
    while (true) {
      try {
        if (FileSystemEntity.identicalSync(ancestor.path, parent.path)) {
          return true;
        }
      } catch (_) {}
      var up = ancestor.parent;
      if (up.path == ancestor.path) return false;
      ancestor = up;
    }
  }

  /// Whether a folder in [source] has a namesake in [destination]. Case is
  /// ignored: most of the places downloads live (Windows, macOS, Android's
  /// shared storage and SD cards) ignore it too, and refusing a move is
  /// safer than writing into another comic's folder.
  static bool _sharesFolders(Directory source, Directory destination) {
    try {
      if (!destination.existsSync()) return false;
      var there = {
        for (var e in destination.listSync())
          if (e is Directory) e.name.toLowerCase(),
      };
      return source
          .listSync()
          .any((e) => e is Directory && there.contains(e.name.toLowerCase()));
    } catch (_) {
      // Cannot tell: refusing is the safe side.
      return true;
    }
  }

  /// Whether the download database at [dbPath] holds any comic. A file that
  /// cannot be read counts as holding some, so it is never overwritten.
  static bool _hasDownloads(String dbPath) {
    if (!File(dbPath).existsSync()) return false;
    try {
      final db = sqlite3.open(dbPath, mode: OpenMode.readOnly);
      try {
        return db.select("select 1 from download limit 1").isNotEmpty;
      } finally {
        db.dispose();
      }
    } catch (e) {
      return !e.toString().contains("no such table");
    }
  }

  ///读取数据, 获取未完成的下载和已下载的漫画ID
  Future<void> _getInfo() async {
    //读取数据
    var file = File("$path${pathSep}newDownload.json");
    if (!file.existsSync()) {
      await _saveInfo();
    } else {
      try {
        var json = const JsonDecoder().convert(file.readAsStringSync());
        for (var item in json["downloading"]) {
          downloading.add(
              downloadingItemFromMap(item, _onFinish, _onError, _saveInfo));
        }
      } catch (e, s) {
        LogManager.addLog(LogLevel.error, "IO",
            "Failed to read downloaded information\n$e\n$s");
        file.deleteSync();
        await _saveInfo();
      }
    }
  }

  Future<void> _initDb() async {
    var oldData = <String, DownloadedItem>{};
    if (!File("$path/download.db").existsSync()) {
      for (var entry in Directory(path!).listSync()) {
        if (entry is Directory) {
          var infoFile = File("${entry.path}/info.json");
          if (infoFile.existsSync()) {
            var id = entry.name;
            var json = infoFile.readAsStringSync();
            var time = infoFile.lastModifiedSync();
            var comic = _getComicFromJson(id, json, time);
            if (comic != null) {
              infoFile.delete();
              var directory = comic.name;
              int i = -1;
              while (entry is Directory) {
                try {
                  entry = entry.renameX(directory);
                  break;
                } catch (e) {
                  i++;
                  if(i > 20) {
                    // it seems that the error is unrelated to the directory name
                    Log.error("IO", "Failed to rename directory: Trying rename ${entry.name} to ${comic.name}\n$e");
                    break;
                  }
                  directory = comic.name + i.toString();
                }
              }
              oldData[entry.name] = comic;
            }
          }
        }
      }
    }
    _db = sqlite3.open("$path/download.db");
    _createTable();
    for (var entry in oldData.entries) {
      _addToDb(entry.value, entry.key);
    }
  }

  /// Lets go of the download folder, so that something else can replace what
  /// is in it. Nothing is deleted: the tasks are paused, and [init] reads
  /// them again.
  Future<void> close() async {
    await _finishing;
    _close();
  }

  @visibleForTesting
  void dispose() => _close();

  ///初始化下载管理器
  Future<void> init() async {
    if (_runInit) return;
    try {
      await _open();
    } catch (_) {
      // Half open: a later init must try again rather than return at once.
      _close();
      rethrow;
    }
  }

  Future<void> _open() async {
    _runInit = true;
    await _getPath();
    try {
      await _prepareFolder();
      await _getInfo();
      await _initDb();
    } catch (e) {
      // Listed but not writable (a read-only card, permission half gone):
      // the app folder, with the warning, as when the folder is missing.
      var fallback = await _defaultPath();
      if (_samePath(Directory(path!), Directory(fallback))) rethrow;
      Log.error("IO", "Failed to open the download folder $path: $e");
      var chosen = _chosenPath;
      _close();
      _runInit = true;
      unavailablePath = chosen == "" ? null : chosen;
      path = fallback;
      await _prepareFolder();
      await _getInfo();
      await _initDb();
    }
  }

  ///储存当前的下载队列信息, 每完成一张图片的下载调用一次
  Future<void> _saveInfo() async {
    // While closed the queue is empty in memory but not on disk.
    if (!_runInit) return;
    notifyListeners();
    var data = <String, dynamic>{};
    data["downloading"] = <Map<String, dynamic>>[];
    for (var item in downloading) {
      data["downloading"].add(item.toMap());
    }
    var file = File("$path${pathSep}newDownload.json");
    await file.writeAsString(const JsonEncoder().convert(data));
  }

  /// move comic to first
  void moveToFirst(DownloadingItem item) {
    if (downloading.first == item) {
      return;
    }
    pause();
    downloading.remove(item);
    downloading.addFirst(item);
    start();
  }

  String generateId(String source, String id) {
    var comicSource = ComicSource.find(source)!;
    if (comicSource.matchBriefIdReg != null) {
      id = RegExp(comicSource.matchBriefIdReg!).firstMatch(id)!.group(1)!;
    }
    id = "$source-$id";
    return id;
  }

  ///当一个下载任务完成时, 调用此函数
  /// A finished task being written to the records; the folder must not
  /// change before it is.
  Future<void>? _finishing;

  /// The task being recorded: out of the queue, not yet in the records.
  DownloadingItem? _finishingTask;

  /// Whether [id] is queued or being recorded right now.
  bool isBeingDownloaded(String id) =>
      _finishingTask?.id == id || downloading.any((task) => task.id == id);

  void _onFinish() async {
    var done = Completer<void>();
    _finishing = done.future;
    try {
      var task = downloading.removeFirst();
      _finishingTask = task;
      _addToDb(await task.toDownloadedItem(), task.directory!);
      await _saveInfo();
    } finally {
      _finishingTask = null;
      done.complete();
      _finishing = null;
    }
    StateController.findOrNull<DownloadPageLogic>()?.reload();
    if (downloading.isNotEmpty) {
      //清除已完成的任务, 开始下一个任务
      downloading.first.start();
    } else {
      //标记状态为未在下载
      isDownloading = false;
      notifications.endProgress();
    }
  }

  ///暂停下载
  void pause() {
    isDownloading = false;
    downloading.first.pause();
  }

  ///出现错误时调用此函数
  void _onError() {
    pause();
    _error = true;
    notifications.sendNotification("下载出错".tl, "点击查看详情".tl);
    notifyListeners();
  }

  ///开始或继续下载
  void start() {
    _error = false;
    if (isDownloading) return;
    downloading.first.start();
    isDownloading = true;
  }

  ///取消指定的下载
  void cancel(String id) {
    var index = 0;
    for (var i in downloading) {
      if (i.id == id) break;
      index++;
    }

    if (index == 0) {
      _error = false;
      downloading.first.stop();
      downloading.removeFirst();
    } else {
      downloading.removeWhere((element) => element.id == id);
    }

    notifyListeners();

    if (downloading.isEmpty) {
      isDownloading = false;
      notifications.endProgress();
    } else {
      downloading.first.start();
    }
    _saveInfo();
  }

  Future<DownloadedItem?> getComicOrNull(String id) async {
    return _getComicWithDb(id);
  }

  ///删除已下载的漫画
  Future<void> delete(List<String> ids) async {
    for (var id in ids) {
      if (!isExists(id)) continue;
      // Looked up in the record, so before the record is gone.
      var comic = Directory("$path/${getDirectory(id)}");
      _deleteFromDb(id);
      try {
        comic.delete(recursive: true);
      } catch (e) {
        if (e is PathNotFoundException) {
          //忽略
        } else {
          rethrow;
        }
      }
    }
  }

  /// return error message when error, or null if success.
  Future<String?> deleteEpisode(DownloadedItem comic, int ep) async {
    try {
      if (comic.downloadedEps.length == 1) {
        return "Delete Error: only one downloaded episode";
      }
      if (Directory("$path/${getDirectory(comic.id)}/${ep + 1}").existsSync()) {
        Directory("$path/${getDirectory(comic.id)}/${ep + 1}")
            .deleteSync(recursive: true);
      }
      var size = Directory("$path/${getDirectory(comic.id)}").getMBSizeSync();
      comic.downloadedEps.remove(ep);
      comic.comicSize = size;
      _addToDb(comic, comic.directory ?? getDirectory(comic.id));
      return null;
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, "IO", "$e/n$s");
      return e.toString();
    }
  }

  /// 获取漫画章节的长度, 适用于有章节的漫画
  Future<int> getEpLength(String id, int ep) async {
    return _countPages(Directory("$path/${getDirectory(id)}/$ep"));
  }

  /// Pages are named by their index, as [getImage] looks them up; the
  /// cover and anything else (.DS_Store, Thumbs.db) is not a page.
  static Future<int> _countPages(Directory directory) async {
    int count = 0;
    await for (var entity in directory.list()) {
      if (entity is! File) continue;
      if (RegExp(r"^(0|[1-9]\d*)$")
          .hasMatch(entity.name.replaceFirst(RegExp(r"\..+"), ""))) {
        count++;
      }
    }
    return count;
  }

  /// 获取漫画的长度, 适用于无章节的漫画
  Future<int> getComicLength(String id) async {
    return _countPages(Directory("$path/${getDirectory(id)}"));
  }

  ///获取图片, 对于无章节的漫画, ep参数为0
  File getImage(String id, int ep, int index) {
    String downloadPath;
    if (ep == 0) {
      downloadPath = "$path/${getDirectory(id)}/";
    } else {
      downloadPath = "$path/${getDirectory(id)}/$ep/";
    }
    for (var file in Directory(downloadPath).listSync()) {
      if (file.uri.pathSegments.last.replaceFirst(RegExp(r"\..+"), "") ==
          index.toString()) {
        return file as File;
      }
    }
    throw Exception("File not found");
  }

  Future<File> getImageAsync(String id, int ep, int index) async {
    String downloadPath;
    if (ep == 0) {
      downloadPath = "$path/${getDirectory(id)}/";
    } else {
      downloadPath = "$path/${getDirectory(id)}/$ep/";
    }
    var fileName  = _downloadedFileName["$id$ep$index"];
    if(fileName != null) {
      var file = File(downloadPath + fileName);
      // A chapter downloaded again may have pages of another format.
      if (file.existsSync()) return file;
      _downloadedFileName.remove("$id$ep$index");
    }
    await for (var file in Directory(downloadPath).list()) {
      var i = file.uri.pathSegments.last.replaceFirst(RegExp(r"\..+"), "");
      if(i.isNum) {
        if(_downloadedFileName.length > 2000) {
          _downloadedFileName.remove(_downloadedFileName.keys.first);
        }
        _downloadedFileName["$id$ep$i"] = file.name;
      }
    }
    if(_downloadedFileName["$id$ep$index"] == null) {
      throw Exception("File not found");
    }
    return File(downloadPath + _downloadedFileName["$id$ep$index"]!);
  }

  static final _downloadedFileName = <String, String>{};

  ///获取封面, 所有漫画源通用
  File getCover(String id) {
    return File("$path/${getDirectory(id)}/cover.jpg");
  }

  /// Returns directory names currently referenced by downloaded records or
  /// active download tasks.
  Set<String> getReferencedDirectories() {
    final dirs = <String>{};
    if (_db != null) {
      final rows = _db!.select('select directory from download');
      for (final row in rows) {
        final raw = row['directory'] as String?;
        if (raw == null || raw.isEmpty) continue;
        dirs.add(raw);
        try {
          dirs.add(_findAccurateDirectory(raw));
        } catch (_) {
          // Keep the raw name if sanitization fails.
        }
      }
    }
    for (final task in [
      ...downloading,
      if (_finishingTask != null) _finishingTask!,
    ]) {
      final dir = task.directory;
      if (dir != null && dir.isNotEmpty) {
        dirs.add(dir);
      }
    }
    return dirs;
  }

  /// Whether a record already uses [directory], whatever its case.
  bool isDirectoryReferenced(String directory) {
    var name = directory.toLowerCase();
    return getReferencedDirectories().any((d) => d.toLowerCase() == name);
  }

  /// Writes a recovered [item] pointing to an existing folder [directory]
  /// without moving or renaming any files.
  ///
  /// Returns `false` if a record with the same [item.id] already exists,
  /// leaving the existing record untouched.
  bool addRecoveredDownload(
    DownloadedItem item,
    String directory, {
    DateTime? time,
  }) {
    if (isExists(item.id)) {
      return false;
    }
    // Being downloaded: its record, written when done, would replace this.
    if (isBeingDownloaded(item.id)) {
      return false;
    }
    // Two records on one folder: deleting either would delete the other.
    if (isDirectoryReferenced(directory)) {
      return false;
    }
    item.directory = directory;
    _DownloadDb._cache.remove(item.id);
    _addToDb(item, directory, time);
    return true;
  }

  @override
  String _findAccurateDirectory(String directory) {
    if (path != null && Directory("$path/$directory").existsSync()) {
      return directory;
    }
    return sanitizeFileName(directory);
  }
}

DownloadingItem downloadingItemFromMap(
    Map<String, dynamic> map,
    void Function() whenFinish,
    void Function() whenError,
    Future<void> Function() updateInfo) {
  switch (map["type"]) {
    case 0:
      return PicDownloadingItem.fromMap(
          map, whenFinish, whenError, updateInfo, map["id"]);
    case 1:
      return EhDownloadingItem.fromMap(
          map, whenFinish, whenError, updateInfo, map["id"]);
    case 2:
      return JmDownloadingItem.fromMap(
          map, whenFinish, whenError, updateInfo, map["id"]);
    case 3:
      return HitomiDownloadingItem.fromMap(
          map, whenFinish, whenError, updateInfo, map["id"]);
    case 4:
      return DownloadingHtComic.fromMap(
          map, whenFinish, whenError, updateInfo, map["id"]);
    case 5:
      return NhentaiDownloadingItem.fromMap(
          map, whenFinish, whenError, updateInfo, map["id"]);
    case 6:
      return CustomDownloadingItem.fromMap(
          map, whenFinish, whenError, updateInfo, map["id"]);
    case 7:
      return FavoriteDownloading.fromMap(
          map, whenFinish, whenError, updateInfo, map["id"]);
    case 8:
      return R34VideoDownloadingItem.fromMap(
          map, whenFinish, whenError, updateInfo);
    default:
      throw UnimplementedError();
  }
}

extension AddDownloadExt on DownloadManager {
  ///添加哔咔漫画下载
  void addPicDownload(ComicItem comic, List<int> downloadEps) {
    downloading.addLast(PicDownloadingItem(
        comic, downloadEps, _onFinish, _onError, _saveInfo, comic.id));
    _saveInfo();
    if (!isDownloading) {
      downloading.first.start();
      isDownloading = true;
    }
  }

  ///添加E-Hentai下载
  void addEhDownload(Gallery gallery, [int type = 0]) {
    final id = getGalleryId(gallery.link);
    downloading.addLast(
        EhDownloadingItem(gallery, _onFinish, _onError, _saveInfo, id, type));
    _saveInfo();
    if (!isDownloading) {
      downloading.first.start();
      isDownloading = true;
    }
  }

  ///添加禁漫下载
  void addJmDownload(JmComicInfo comic, List<int> downloadEps) {
    downloading.addLast(JmDownloadingItem(
        comic, downloadEps, _onFinish, _onError, _saveInfo, "jm${comic.id}"));
    _saveInfo();
    if (!isDownloading) {
      downloading.first.start();
      isDownloading = true;
    }
  }

  ///添加Hitomi下载
  void addHitomiDownload(HitomiComic comic, String cover, String link) {
    final id = "hitomi${comic.id}";
    downloading.addLast(HitomiDownloadingItem(
        comic, cover, link, _onFinish, _onError, _saveInfo, id));
    _saveInfo();
    if (!isDownloading) {
      downloading.first.start();
      isDownloading = true;
    }
  }

  ///添加绅士漫画下载
  void addHtDownload(HtComicInfo comic, [List<int>? downloadEps]) {
    final id = "Ht${comic.id}";
    downloading.addLast(DownloadingHtComic(
        comic, _onFinish, _onError, _saveInfo, id,
        downloadEps: downloadEps));
    _saveInfo();
    if (!isDownloading) {
      downloading.first.start();
      isDownloading = true;
    }
  }

  void addNhentaiDownload(NhentaiComic comic) {
    final id = "nhentai${comic.id}";
    downloading.addLast(
        NhentaiDownloadingItem(comic, _onFinish, _onError, _saveInfo, id));
    _saveInfo();
    if (!isDownloading) {
      downloading.first.start();
      isDownloading = true;
    }
  }

  void addCustomDownload(ComicInfoData comic, List<int> downloadEps) {
    var id = generateId(comic.sourceKey, comic.comicId);
    downloading.addLast(CustomDownloadingItem(
        comic, downloadEps, _onFinish, _onError, _saveInfo, id));
    _saveInfo();
    if (!isDownloading) {
      downloading.first.start();
      isDownloading = true;
    }
  }

  /// Adds the video in the quality labelled [quality].
  void addR34VideoDownload(R34Video video, String quality) {
    downloading.addLast(R34VideoDownloadingItem(
        video, quality, _onFinish, _onError, _saveInfo));
    _saveInfo();
    if (!isDownloading) {
      downloading.first.start();
      isDownloading = true;
    }
  }

  void addFavoriteDownload(FavoriteItem comic) {
    var id = switch (comic.type.key) {
      0 => comic.target,
      1 => getGalleryId(comic.target),
      2 => "jm${comic.target}",
      3 => "hitomi${RegExp(r"\d+(?=\.html)").firstMatch(comic.target)![0]!}",
      4 => "Ht${comic.target}",
      6 => "nhentai${comic.target}",
      _ => generateId(comic.type.comicSource.key, comic.target)
    };
    downloading.addLast(
        FavoriteDownloading(comic, _onFinish, _onError, _saveInfo, id));
    _saveInfo();
    if (!isDownloading) {
      downloading.first.start();
      isDownloading = true;
    }
  }
}

DownloadedItem? _getComicFromJson(String id, String json, DateTime time, [String? directory]) {
  DownloadedItem comic;
  try {
    if (id.startsWith('$rule34videoKey-')) {
      comic = R34DownloadedVideo.fromJson(jsonDecode(json));
    } else if (id.contains('-')) {
      comic = CustomDownloadedItem.fromJson(jsonDecode(json));
    } else if (id.startsWith("jm")) {
      comic = DownloadedJmComic.fromMap(jsonDecode(json));
    } else if (id.startsWith("hitomi")) {
      comic = DownloadedHitomiComic.fromMap(jsonDecode(json));
    } else if (id.startsWith("nhentai")) {
      comic = NhentaiDownloadedComic.fromJson(jsonDecode(json));
    } else if (id.startsWith("Ht")) {
      comic = DownloadedHtComic.fromJson(jsonDecode(json));
    } else if (id.isNum) {
      comic = DownloadedGallery.fromJson(jsonDecode(json));
    } else {
      comic = DownloadedComic.fromJson(jsonDecode(json));
    }
    comic.time = time;
    comic.directory = directory;
    return comic;
  } catch (e, s) {
    LogManager.addLog(
        LogLevel.error, "IO", "Failed to get a downloaded comic info:\n$e\n$s");
    return null;
  }
}

abstract mixin class _DownloadDb {
  Database? get _db;

  void _createTable() {
    _db!.execute('''
      create table if not exists download (
        id text primary key,
        title text,
        subtitle text,
        time int,
        directory text,
        size int,
        json text
      )
    ''');
  }

  /// Writes [item] over its record, keeping its folder and time.
  void rewriteRecord(DownloadedItem item) {
    if (_db == null) return;
    var row = _db!.select(
        'select directory, time from download where id = ?', [item.id]);
    if (row.isEmpty) return;
    _DownloadDb._cache.remove(item.id);
    _addToDb(item, row.first['directory'] as String,
        DateTime.fromMillisecondsSinceEpoch(row.first['time'] as int));
  }

  void _addToDb(DownloadedItem item, String directory, [DateTime? time]) {
    _db!.execute('''
      insert or replace into download
      values (?,?,?,?,?,?,?)
    ''', [
      item.id,
      item.name,
      item.subTitle,
      (time ?? DateTime.now()).millisecondsSinceEpoch,
      directory,
      item.comicSize,
      jsonEncode(item.toJson()),
    ]);
  }

  bool isExists(String id) {
    var result = _db!.select('''
      select id from download
      where id = ?
    ''', [id]);
    return result.isNotEmpty;
  }

  void _deleteFromDb(String id) {
    _db!.execute('''
      delete from download
      where id = ?
    ''', [id]);
  }

  DownloadedItem? _getComicWithDb(String id) {
    var result = _db!.select('''
      select * from download
      where id = ?
    ''', [id]);
    if (result.isEmpty) return null;
    var data = result.first;
    return _getComicFromJson(
      data['id'],
      data['json'],
      DateTime.fromMillisecondsSinceEpoch(data['time']),
      data['directory'],
    );
  }

  int get total {
    var result = _db!.select('''
      select count(*) from download
    ''');
    return result.first['count(*)'];
  }

  /// order: time, title, subtitle, size
  List<DownloadedItem> getAll(
      [String order = 'time', String direction = 'desc']) {
    var result = _db!.select('''
      select * from download
      order by $order $direction
    ''');
    return result
        .map(
          (e) => _getComicFromJson(
            e['id'],
            e['json'],
            DateTime.fromMillisecondsSinceEpoch(e['time']),
            e['directory']
          )!,
        )
        .toList();
  }

  static final _cache = <String, String>{};

  String getDirectory(String id) {
    var directory = _cache[id];
    if(directory == null) {
      var result = _db!.select('''
      select directory from download
      where id = ?
    ''', [id]);
      directory = result.first['directory'];
      directory = _findAccurateDirectory(directory!);
      if(_cache.length > 50) {
        _cache.remove(_cache.keys.first);
      }
      _cache[id] = directory;
    }
    return directory;
  }

  String _findAccurateDirectory(String directory) {
    return sanitizeFileName(directory);
  }
}
