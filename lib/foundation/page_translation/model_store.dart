import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/network/app_dio.dart';
import 'package:pica_comic/network/http_client.dart';

import 'ocr_engine.dart';

/// One file of the OCR models, with the public places it can be fetched from.
/// They are tried in order, so one blocked host does not prevent the install.
class ModelFile {
  const ModelFile(
    this.name,
    this.minBytes,
    this.urls, {
    this.expectedBytes,
    this.sha256,
    int? approxBytes,
  }) : approxBytes = approxBytes ?? expectedBytes ?? minBytes;

  final String name;

  /// A download smaller than this is an error page, not the model.
  final int minBytes;

  /// Exact byte length when pinned to a fixed revision.
  final int? expectedBytes;

  /// Lowercase hex SHA-256 digest checked after download, when pinned.
  final String? sha256;

  /// Expected size shown before and during download.
  final int approxBytes;

  final List<String> urls;
}

/// Downloads and keeps the OCR models. Nothing is shipped with the app: the
/// four models are about 30 MB together and only needed by people who use
/// page translation.
///
/// - Bubble and text-region detection: comic-text-and-bubble-detector v4-s int8
///   (Apache-2.0).
/// - Second-pass text line detection: PP-OCRv6 tiny detection (PaddleOCR,
///   Apache-2.0), replacing the legacy PP-OCRv4 mobile detector.
/// - Text recognition: PP-OCRv5 mobile recognition, which reads Simplified
///   and Traditional Chinese, Japanese and English, horizontal and vertical.
class ModelStore extends ChangeNotifier {
  ModelStore(
    this.directory, {
    @visibleForTesting List<ModelFile>? files,
    @visibleForTesting ModelFile? legacyDetector,
  })  : _files = files ?? ModelStore.files,
        _legacyDetector = legacyDetector ?? ModelStore.legacyDetector;

  static ModelStore? _instance;

  /// Created on first use, in the app's data directory.
  static ModelStore get instance =>
      _instance ??= ModelStore('${App.dataPath}/translation_models');

  /// Tests install their own.
  @visibleForTesting
  static set instance(ModelStore value) => _instance = value;

  final String directory;
  final List<ModelFile> _files;
  final ModelFile _legacyDetector;

  static const bubbleFileName = 'bubble.onnx';
  static const det6FileName = 'det6.onnx';
  static const recFileName = 'rec.onnx';
  static const dictFileName = 'dict.txt';
  static const legacyDetFileName = 'det.onnx';

  static const bubbleModel = ModelFile(
    bubbleFileName,
    11120765,
    [
      'https://hf-mirror.com/ogkalu/comic-text-and-bubble-detector/resolve/16e8a622f91fabc6b5b65c96d32d1183f8843546/detector-v4-s_int8.onnx',
      'https://huggingface.co/ogkalu/comic-text-and-bubble-detector/resolve/16e8a622f91fabc6b5b65c96d32d1183f8843546/detector-v4-s_int8.onnx',
    ],
    expectedBytes: 11120765,
    sha256: '5fe9e4f576e49d4e7e8b0e029d6d3cdc252abd4694113e1cae120e62c931ea79',
  );

  static const det6Model = ModelFile(
    det6FileName,
    1780590,
    [
      'https://hf-mirror.com/PaddlePaddle/PP-OCRv6_tiny_det_onnx/resolve/2ba1506c0380b8f0b03dd142459aac66d4421f6c/inference.onnx',
      'https://huggingface.co/PaddlePaddle/PP-OCRv6_tiny_det_onnx/resolve/2ba1506c0380b8f0b03dd142459aac66d4421f6c/inference.onnx',
    ],
    expectedBytes: 1780590,
    sha256: '193bab7a04fca699a6c82e6abb5b81bdb28177f0abd4062552b04908dafb19f8',
  );

  static const recModel = ModelFile(
    recFileName,
    10 * 1000 * 1000,
    [
      'https://www.modelscope.cn/models/RapidAI/RapidOCR/resolve/master/onnx/PP-OCRv5/rec/ch_PP-OCRv5_rec_mobile.onnx',
    ],
    approxBytes: 16631306,
  );

  static const dictModel = ModelFile(
    dictFileName,
    30 * 1000,
    [
      'https://www.modelscope.cn/models/RapidAI/RapidOCR/resolve/master/paddle/PP-OCRv5/rec/ch_PP-OCRv5_rec_mobile/ppocrv5_dict.txt',
    ],
    approxBytes: 74012,
  );

  /// Kept only so existing installs with PP-OCRv4 continue working until the
  /// user upgrades to the bubble + PP-OCRv6 models.
  static const legacyDetector = ModelFile(
    legacyDetFileName,
    3 * 1000 * 1000,
    [
      'https://hf-mirror.com/SWHL/RapidOCR/resolve/main/PP-OCRv4/ch_PP-OCRv4_det_infer.onnx',
      'https://huggingface.co/SWHL/RapidOCR/resolve/main/PP-OCRv4/ch_PP-OCRv4_det_infer.onnx',
    ],
  );

  /// Files downloaded for a fresh install.
  static const files = [bubbleModel, det6Model, recModel, dictModel];

  var _downloading = false;
  var _received = 0;
  var _downloadTotal = 0;
  String? _error;
  CancelToken? _cancel;

  bool get isDownloading => _downloading;

  /// Bytes received in the running download.
  int get received => _received;

  /// Total bytes expected for the running download, or for the files missing
  /// right now when idle.
  int get downloadTotal => _downloading ? _downloadTotal : missingBytes;

  /// Why the last download failed, if it did.
  String? get error => _error;

  File _file(String name) => File('$directory/$name');

  ModelFile _byName(String name) =>
      _files.firstWhere((file) => file.name == name);

  bool _has(ModelFile file) {
    var local = _file(file.name);
    if (!local.existsSync()) return false;
    var length = local.lengthSync();
    if (file.expectedBytes != null) return length == file.expectedBytes;
    return length >= file.minBytes;
  }

  bool get _hasBase =>
      _has(_byName(recFileName)) && _has(_byName(dictFileName));

  /// Whether both new detection models (bubble + det6) are in place.
  bool get hasNewModels =>
      _has(_byName(bubbleFileName)) && _has(_byName(det6FileName));

  bool get _hasLegacyDetector => _has(_legacyDetector);

  /// Translation can run once recognition files are present together with
  /// either both new detectors or the legacy detector.
  bool get isInstalled => _hasBase && (hasNewModels || _hasLegacyDetector);

  /// Usable right now with the legacy detector, but missing one or both new
  /// detection models.
  bool get canUpgrade => isInstalled && !hasNewModels;

  /// Approximate bytes of the files that still need to be downloaded.
  int get missingBytes {
    var total = 0;
    for (var file in _files) {
      if (!_has(file)) total += file.approxBytes;
    }
    return total;
  }

  OcrModelPaths get paths {
    if (hasNewModels) {
      return OcrModelPaths(
        detector: _file(det6FileName).path,
        recognizer: _file(recFileName).path,
        dictionary: _file(dictFileName).path,
        bubbleDetector: _file(bubbleFileName).path,
      );
    }
    return OcrModelPaths(
      detector: _file(_legacyDetector.name).path,
      recognizer: _file(recFileName).path,
      dictionary: _file(dictFileName).path,
    );
  }

  /// Space the installed files take.
  int get installedBytes {
    var total = 0;
    for (var file in [..._files, _legacyDetector]) {
      var local = _file(file.name);
      if (local.existsSync()) total += local.lengthSync();
    }
    return total;
  }

  /// Fetches every file in the current model set that is missing. On an
  /// upgrade from the legacy detector, removes `det.onnx` only after every new
  /// file is verified on disk. Returns whether the models are usable
  /// afterwards; [error] says why a download failed.
  Future<bool> download() async {
    if (_downloading) return false;
    var missing = [
      for (var file in _files)
        if (!_has(file)) file,
    ];
    _downloading = true;
    _received = 0;
    _downloadTotal = missing.fold(0, (sum, file) => sum + file.approxBytes);
    _error = null;
    _cancel = CancelToken();
    notifyListeners();
    try {
      await setNetworkProxy();
      Directory(directory).createSync(recursive: true);
      var done = 0;
      for (var file in missing) {
        var local = _file(file.name);
        await _fetch(file, local, done);
        done += local.lengthSync();
        _received = done;
        notifyListeners();
      }
      if (_files.every(_has)) {
        var legacy = _file(_legacyDetector.name);
        if (legacy.existsSync()) legacy.deleteSync();
      }
    } on DioException catch (e) {
      _error = CancelToken.isCancel(e) ? null : (e.message ?? '${e.error}');
    } catch (e) {
      _error = '$e';
    } finally {
      _downloading = false;
      _downloadTotal = 0;
      _cancel = null;
      notifyListeners();
    }
    return isInstalled;
  }

  Future<void> _fetch(ModelFile file, File local, int alreadyDone) async {
    var partial = File('${local.path}.part');
    Object? lastError;
    for (var url in file.urls) {
      try {
        // Large one-off transfer: no logging and no overall time limit.
        var dio = plainDio(BaseOptions(
          connectTimeout: const Duration(seconds: 15),
          receiveTimeout: const Duration(seconds: 60),
        ));
        await dio.download(
          url,
          partial.path,
          cancelToken: _cancel,
          onReceiveProgress: (received, _) {
            _received = alreadyDone + received;
            notifyListeners();
          },
        );
        var length = partial.lengthSync();
        if (file.expectedBytes != null) {
          if (length != file.expectedBytes) {
            throw Exception(
                '${file.name}: unexpected size ($length != ${file.expectedBytes})');
          }
        } else if (length < file.minBytes) {
          throw Exception('${file.name}: the download is too small');
        }
        if (file.sha256 != null) {
          // Stream the file in chunks instead of loading it all into memory.
          var digest = await sha256.bind(partial.openRead()).first;
          if (digest.toString() != file.sha256) {
            throw Exception('${file.name}: checksum mismatch');
          }
        }
        if (local.existsSync()) local.deleteSync();
        partial.renameSync(local.path);
        return;
      } catch (e) {
        if (partial.existsSync()) partial.deleteSync();
        if (e is DioException && CancelToken.isCancel(e)) rethrow;
        lastError = e;
      }
    }
    throw lastError ?? Exception('${file.name}: no download address');
  }

  void cancelDownload() => _cancel?.cancel();

  /// Removes all installed model files, including any legacy detector.
  void remove() {
    OcrWorker.instance.release();
    _error = null;
    for (var file in [..._files, _legacyDetector]) {
      var local = _file(file.name);
      if (local.existsSync()) local.deleteSync();
    }
    notifyListeners();
  }
}
