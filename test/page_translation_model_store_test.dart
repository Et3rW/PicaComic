import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/foundation/page_translation/model_store.dart';

import 'support/fake_http.dart';

void main() {
  final http = useFakeHttp();
  late Directory root;

  final bubbleBytes = utf8.encode('bubble-model-payload-v4s-int8');
  final det6Bytes = utf8.encode('det6-model-payload-ppocrv6-tiny');
  final recBytes = utf8.encode('rec-model-payload-ppocrv5-mobile-long');
  final dictBytes = utf8.encode('dict-payload-chars');
  final legacyDetBytes = utf8.encode('legacy-det-v4-payload');

  final bubbleSha = sha256.convert(bubbleBytes).toString();
  final det6Sha = sha256.convert(det6Bytes).toString();

  late List<ModelFile> testFiles;
  late ModelFile testLegacy;

  ModelStore createStore() => ModelStore(
        '${root.path}/models',
        files: testFiles,
        legacyDetector: testLegacy,
      );

  void writeModel(String name, List<int> bytes) {
    final file = File('${root.path}/models/$name')
      ..parent.createSync(recursive: true);
    file.writeAsBytesSync(bytes);
  }

  setUp(() {
    root = Directory.systemTemp.createTempSync('pica_model_store_test');
    http.requests.clear();
    testFiles = [
      ModelFile(
        ModelStore.bubbleFileName,
        bubbleBytes.length,
        const [
          'https://mirror.example/bubble.onnx',
          'https://origin.example/bubble.onnx',
        ],
        expectedBytes: bubbleBytes.length,
        sha256: bubbleSha,
      ),
      ModelFile(
        ModelStore.det6FileName,
        det6Bytes.length,
        const [
          'https://mirror.example/det6.onnx',
          'https://origin.example/det6.onnx',
        ],
        expectedBytes: det6Bytes.length,
        sha256: det6Sha,
      ),
      ModelFile(
        ModelStore.recFileName,
        10,
        const ['https://mirror.example/rec.onnx'],
        approxBytes: recBytes.length,
      ),
      ModelFile(
        ModelStore.dictFileName,
        5,
        const ['https://mirror.example/dict.txt'],
        approxBytes: dictBytes.length,
      ),
    ];
    testLegacy = const ModelFile(
      ModelStore.legacyDetFileName,
      10,
      ['https://mirror.example/det.onnx'],
    );
  });

  tearDown(() {
    root.deleteSync(recursive: true);
  });

  test('production model definitions pin bubble and det6 and exclude det.onnx',
      () {
    final names = [for (final f in ModelStore.files) f.name];
    expect(names, ['bubble.onnx', 'det6.onnx', 'rec.onnx', 'dict.txt']);
    expect(ModelStore.bubbleModel.expectedBytes, 11120765);
    expect(ModelStore.bubbleModel.sha256,
        '5fe9e4f576e49d4e7e8b0e029d6d3cdc252abd4694113e1cae120e62c931ea79');
    expect(ModelStore.bubbleModel.urls.first, startsWith('https://hf-mirror.com/'));
    expect(ModelStore.bubbleModel.urls.last, startsWith('https://huggingface.co/'));

    expect(ModelStore.det6Model.expectedBytes, 1780590);
    expect(ModelStore.det6Model.sha256,
        '193bab7a04fca699a6c82e6abb5b81bdb28177f0abd4062552b04908dafb19f8');
    expect(ModelStore.det6Model.urls.first, startsWith('https://hf-mirror.com/'));
    expect(ModelStore.det6Model.urls.last, startsWith('https://huggingface.co/'));
  });

  test('fresh install downloads all four new files and skips det.onnx',
      () async {
    http.on('mirror.example/bubble.onnx', (_) => FakeResponse(bubbleBytes));
    http.on('mirror.example/det6.onnx', (_) => FakeResponse(det6Bytes));
    http.on('mirror.example/rec.onnx', (_) => FakeResponse(recBytes));
    http.on('mirror.example/dict.txt', (_) => FakeResponse(dictBytes));

    final store = createStore();
    expect(store.isInstalled, isFalse);
    expect(store.canUpgrade, isFalse);
    expect(
      store.downloadTotal,
      bubbleBytes.length + det6Bytes.length + recBytes.length + dictBytes.length,
    );

    final ok = await store.download();
    expect(ok, isTrue);
    expect(store.isInstalled, isTrue);
    expect(store.canUpgrade, isFalse);
    expect(store.paths.hasBubbleDetector, isTrue);
    expect(store.paths.detector, endsWith('det6.onnx'));
    expect(store.paths.bubbleDetector, endsWith('bubble.onnx'));
    expect(File('${root.path}/models/det.onnx').existsSync(), isFalse);
    expect(
      http.urls,
      [
        'https://mirror.example/bubble.onnx',
        'https://mirror.example/det6.onnx',
        'https://mirror.example/rec.onnx',
        'https://mirror.example/dict.txt',
      ],
    );
  });

  test('legacy install stays usable, upgrades only two files, then deletes det',
      () async {
    writeModel('det.onnx', legacyDetBytes);
    writeModel('rec.onnx', recBytes);
    writeModel('dict.txt', dictBytes);

    final store = createStore();
    expect(store.isInstalled, isTrue);
    expect(store.canUpgrade, isTrue);
    expect(store.paths.hasBubbleDetector, isFalse);
    expect(store.paths.detector, endsWith('det.onnx'));
    final oldSignature = store.paths.toList().map((e) => e ?? '').join('\n');
    expect(store.downloadTotal, bubbleBytes.length + det6Bytes.length);

    http.on('mirror.example/bubble.onnx', (_) => FakeResponse(bubbleBytes));
    http.on('mirror.example/det6.onnx', (_) => FakeResponse(det6Bytes));

    final observedTotals = <int>[];
    store.addListener(() {
      if (store.isDownloading) observedTotals.add(store.downloadTotal);
    });

    final ok = await store.download();
    expect(ok, isTrue);
    expect(store.isInstalled, isTrue);
    expect(store.canUpgrade, isFalse);
    expect(store.paths.hasBubbleDetector, isTrue);
    expect(store.paths.detector, endsWith('det6.onnx'));
    expect(
      store.paths.toList().map((e) => e ?? '').join('\n'),
      isNot(oldSignature),
    );
    // Only the two missing files were fetched, and det.onnx was removed.
    expect(http.urls, [
      'https://mirror.example/bubble.onnx',
      'https://mirror.example/det6.onnx',
    ]);
    expect(File('${root.path}/models/det.onnx').existsSync(), isFalse);
    expect(
      observedTotals,
      everyElement(bubbleBytes.length + det6Bytes.length),
    );
  });

  test('partial new models still route to legacy detector until both arrive',
      () {
    writeModel('det.onnx', legacyDetBytes);
    writeModel('rec.onnx', recBytes);
    writeModel('dict.txt', dictBytes);
    writeModel('bubble.onnx', bubbleBytes);

    final store = createStore();
    expect(store.isInstalled, isTrue);
    expect(store.canUpgrade, isTrue);
    expect(store.paths.hasBubbleDetector, isFalse);
    expect(store.paths.detector, endsWith('det.onnx'));
    expect(store.downloadTotal, det6Bytes.length);
  });

  test('sha256 mismatch falls back to the next mirror URL', () async {
    writeModel('rec.onnx', recBytes);
    writeModel('dict.txt', dictBytes);
    writeModel('det6.onnx', det6Bytes);

    // Same length as bubbleBytes, wrong content -> sha256 mismatch on mirror.
    final badSameLength = List<int>.filled(bubbleBytes.length, 0x41);
    http.on('mirror.example/bubble.onnx', (_) => FakeResponse(badSameLength));
    http.on('origin.example/bubble.onnx', (_) => FakeResponse(bubbleBytes));

    final store = createStore();
    final ok = await store.download();
    expect(ok, isTrue);
    expect(store.error, isNull);
    expect(http.urls, [
      'https://mirror.example/bubble.onnx',
      'https://origin.example/bubble.onnx',
    ]);
  });

  test('failed upgrade keeps legacy det.onnx intact and usable', () async {
    writeModel('det.onnx', legacyDetBytes);
    writeModel('rec.onnx', recBytes);
    writeModel('dict.txt', dictBytes);

    http.on('mirror.example/bubble.onnx', (_) => FakeResponse(bubbleBytes));
    http.on(
        'mirror.example/det6.onnx', (_) => FakeResponse('down', status: 503));
    http.on(
        'origin.example/det6.onnx', (_) => FakeResponse('down', status: 503));

    final store = createStore();
    await store.download();
    expect(store.error, isNotNull);
    expect(store.isInstalled, isTrue);
    expect(store.canUpgrade, isTrue);
    expect(store.paths.hasBubbleDetector, isFalse);
    expect(File('${root.path}/models/det.onnx').existsSync(), isTrue);
  });

  test('cancelled upgrade leaves legacy det.onnx intact and usable', () async {
    writeModel('det.onnx', legacyDetBytes);
    writeModel('rec.onnx', recBytes);
    writeModel('dict.txt', dictBytes);

    final store = createStore();
    http.on('mirror.example/bubble.onnx', (_) => FakeResponse(bubbleBytes));
    http.on('mirror.example/det6.onnx', (_) {
      store.cancelDownload();
      return FakeResponse.chunked([det6Bytes]);
    });

    await store.download();
    expect(store.error, isNull);
    expect(store.isInstalled, isTrue);
    expect(store.canUpgrade, isTrue);
    expect(store.paths.hasBubbleDetector, isFalse);
    expect(File('${root.path}/models/det.onnx').existsSync(), isTrue);
  });

  test('remove deletes both new models and legacy det.onnx', () {
    writeModel('det.onnx', legacyDetBytes);
    writeModel('bubble.onnx', bubbleBytes);
    writeModel('det6.onnx', det6Bytes);
    writeModel('rec.onnx', recBytes);
    writeModel('dict.txt', dictBytes);

    final store = createStore();
    store.remove();
    expect(store.isInstalled, isFalse);
    expect(File('${root.path}/models/det.onnx').existsSync(), isFalse);
    expect(File('${root.path}/models/bubble.onnx').existsSync(), isFalse);
    expect(File('${root.path}/models/det6.onnx').existsSync(), isFalse);
    expect(File('${root.path}/models/rec.onnx').existsSync(), isFalse);
    expect(File('${root.path}/models/dict.txt').existsSync(), isFalse);
  });
}
