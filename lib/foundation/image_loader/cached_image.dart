import 'dart:async' show Future, StreamController;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import '../../comic_source/comic_source.dart';
import '../image_manager.dart';
import 'base_image_provider.dart';
import 'cached_image.dart' as image_provider;

/// Function which is called after loading the image failed.
typedef ErrorListener = void Function();

/// The source key to load a cover through, for [CachedImageProvider]: only
/// a source of the user's, found and enabled. Built-in covers load as plain
/// images with the headers given, which keeps their own limits (E-Hentai)
/// and works when the source is turned off.
String? thumbnailSourceKey(String? key) {
  if (key == null) return null;
  if (ComicSource.builtIn.any((s) => s.key == key)) return null;
  return ComicSource.find(key)?.key;
}

class CachedImageProvider
    extends BaseImageProvider<image_provider.CachedImageProvider> {

  /// Image provider for normal image.
  const CachedImageProvider(this.url, {this.headers, this.sourceKey});

  final String url;

  final Map<String, String>? headers;

  final String? sourceKey;

  @override
  Future<Uint8List> load(StreamController<ImageChunkEvent> chunkEvents) async{
    chunkEvents.add(const ImageChunkEvent(
        cumulativeBytesLoaded: 0,
        expectedTotalBytes: 100)
    );
    var manager = ImageManager();
    DownloadProgress? finishProgress;

    var stream = sourceKey == null 
      ? manager.getImage(url, headers)
      : manager.getCustomThumbnail(url, sourceKey!, headers);
    await for (var progress in stream) {
      if (progress.currentBytes == progress.expectedBytes) {
        finishProgress = progress;
      }
      chunkEvents.add(ImageChunkEvent(
          cumulativeBytesLoaded: progress.currentBytes,
          expectedTotalBytes: progress.expectedBytes)
      );
    }

    if(finishProgress!.data != null){
      return finishProgress.data!;
    }

    var file = finishProgress.getFile();
    return await file.readAsBytes();
  }

  @override
  Future<CachedImageProvider> obtainKey(ImageConfiguration configuration) {
    return SynchronousFuture(this);
  }

  @override
  String get key => url;
}
