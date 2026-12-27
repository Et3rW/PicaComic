import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/foundation/page_translation/batch_translation.dart';
import 'package:pica_comic/foundation/page_translation/page_translation_service.dart';
import 'package:pica_comic/foundation/page_translation/translation_requests.dart';

void main() {
  test('pages go from the one being read to the end, then the ones before', () {
    expect(BatchTranslation.orderFrom(5, 2), [2, 3, 4, 0, 1]);
    expect(BatchTranslation.orderFrom(3, 0), [0, 1, 2]);
    // The reader's index can be out of range while a chapter loads.
    expect(BatchTranslation.orderFrom(3, -1), [0, 1, 2]);
    expect(BatchTranslation.orderFrom(3, 9), [2, 0, 1]);
    expect(BatchTranslation.orderFrom(0, 0), isEmpty);
  });

  test('every page is translated, two at a time', () async {
    var active = 0, most = 0;
    var seen = <int>[];
    var batch = BatchTranslation(
      pages: BatchTranslation.orderFrom(6, 3),
      translatePage: (page) async {
        active++;
        most = active > most ? active : most;
        await Future<void>.delayed(const Duration(milliseconds: 5));
        seen.add(page);
        active--;
        return null;
      },
    );
    await batch.run();
    expect(seen.toSet(), {0, 1, 2, 3, 4, 5});
    expect(seen.take(2).toSet(), {3, 4});
    expect(most, 2);
    expect(batch.finished, 6);
    expect(batch.failed, 0);
    expect(batch.stopReason, isNull);
    expect(batch.isRunning, isFalse);
  });

  test('a failing page is counted and the rest go on', () async {
    var batch = BatchTranslation(
      pages: [0, 1, 2, 3],
      parallel: 1,
      translatePage: (page) async => page == 1 ? 'no text service' : null,
    );
    await batch.run();
    expect(batch.finished, 4);
    expect(batch.failed, 1);
    expect(batch.stopReason, isNull);
  });

  test('it gives up after failures in a row, and says why', () async {
    var tried = <int>[];
    var batch = BatchTranslation(
      pages: List.generate(10, (i) => i),
      parallel: 1,
      translatePage: (page) async {
        tried.add(page);
        if (page == 0) return null;
        if (page == 1) throw Exception('connection reset');
        return 'wrong key';
      },
    );
    await batch.run();
    expect(tried, [0, 1, 2, 3]);
    expect(batch.failed, 3);
    expect(batch.stopReason, 'wrong key');
  });

  test('a rejected key stays the reason when another page fails after', () async {
    var batch = BatchTranslation(
      pages: [0, 1, 2, 3],
      stopAfterFailures: 2,
      stopsAt: (error) => error.startsWith('Key rejected'),
      translatePage: (page) async {
        if (page == 0) return 'Key rejected: HTTP 401';
        // Still on its way when the key was rejected.
        await Future.delayed(const Duration(milliseconds: 10));
        return 'timeout';
      },
    );
    await batch.run();
    expect(batch.stopReason, 'Key rejected: HTTP 401');
  });

  test('a rejected key stops it at once', () async {
    var tried = <int>[];
    var batch = BatchTranslation(
      pages: List.generate(10, (i) => i),
      parallel: 1,
      stopsAt: (error) => error.startsWith('key'),
      translatePage: (page) async {
        tried.add(page);
        return page == 0 ? 'timeout' : 'key: HTTP 401';
      },
    );
    await batch.run();
    expect(tried, [0, 1]);
    expect(batch.stopReason, 'key: HTTP 401');
  });

  test('cancelling starts no more pages', () async {
    var started = <int>[];
    var gate = Completer<void>();
    late BatchTranslation batch;
    batch = BatchTranslation(
      pages: List.generate(10, (i) => i),
      translatePage: (page) async {
        started.add(page);
        await gate.future;
        return null;
      },
    );
    var running = batch.run();
    await Future<void>.delayed(Duration.zero);
    expect(started, [0, 1]);
    batch.cancel();
    gate.complete();
    await running;
    expect(started, [0, 1]);
    expect(batch.isCancelled, isTrue);
    expect(batch.isRunning, isFalse);
  });

  test('pages that failed or were never tried are recorded', () async {
    var batch = BatchTranslation(
      pages: List.generate(8, (i) => i),
      parallel: 1,
      translatePage: (page) async => page == 1 || page >= 4 ? 'quota' : null,
    );
    await batch.run();
    expect(batch.succeededPages, {0, 2, 3});
    expect(batch.failedPages, {1, 4, 5, 6});
    expect(batch.untriedPages, [7]);
    expect(batch.succeeded, 3);
    expect(batch.failed, 4);
    expect(batch.finished, 7);
    expect(batch.stopReason, 'quota');
    expect(batch.hasFailures, isTrue);
  });

  test('running again translates only the pages not translated', () async {
    var tried = <int>[];
    var broken = true;
    var batch = BatchTranslation(
      pages: BatchTranslation.orderFrom(6, 2),
      parallel: 1,
      translatePage: (page) async {
        tried.add(page);
        return broken && page >= 3 ? 'wrong key' : null;
      },
    );
    await batch.run();
    expect(tried, [2, 3, 4, 5]);
    expect(batch.untriedPages, [0, 1]);
    tried.clear();
    broken = false;
    await batch.run();
    // Page 2 was translated already; the failed and untried ones follow
    // the same order as before.
    expect(tried, [3, 4, 5, 0, 1]);
    expect(batch.succeeded, 6);
    expect(batch.failed, 0);
    expect(batch.stopReason, isNull);
    expect(batch.hasFailures, isFalse);
    expect(batch.untriedPages, isEmpty);
  });

  test('refused pages stop only after 10 in a row, while other errors stop after 3',
      () async {
    var stopped = 0;
    final batch = BatchTranslation(
      pages: List.generate(15, (i) => i),
      parallel: 1,
      isRefused: PageTranslationService.isRefused,
      onStop: () => stopped++,
      translatePage: (page) async {
        // Pages 0..3 refused (4 in a row): must NOT stop.
        if (page < 4) return '${PageTranslationService.contentRefused}safety';
        // Page 4 succeeds: resets streak.
        if (page == 4) return null;
        // Pages 5..14 refused (10 in a row): stops at page 14.
        return '${PageTranslationService.contentRefused}safety';
      },
    );
    await batch.run();
    expect(batch.succeededPages, {4});
    expect(batch.failedPages, hasLength(14));
    expect(batch.stopReason, '${PageTranslationService.contentRefused}safety');
    expect(PageTranslationService.shownReason(batch.stopReason), 'safety');
    expect(stopped, 1);
  });

  test('TranslationCancelled leaves pages untried and triggers onStop once',
      () async {
    var stopped = 0;
    final gate = Completer<void>();
    final batch = BatchTranslation(
      pages: const [0, 1, 2, 3],
      parallel: 4,
      stopsAt: PageTranslationService.isKeyRejected,
      onStop: () {
        stopped++;
        if (!gate.isCompleted) gate.complete();
      },
      translatePage: (page) async {
        if (page == 0) {
          return '${PageTranslationService.keyRejected}HTTP 401';
        }
        await gate.future;
        throw const TranslationCancelled();
      },
    );
    await batch.run();
    expect(stopped, 1);
    expect(batch.failedPages, {0});
    expect(batch.succeededPages, isEmpty);
    expect(batch.untriedPages, [1, 2, 3]);
  });
}
