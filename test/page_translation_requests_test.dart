import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/foundation/page_translation/translation_requests.dart';
import 'package:pica_comic/foundation/page_translation/translator.dart';

void main() {
  final zh = TargetLanguage.of('zh');

  PageLines makeJob(
    int page, {
    String? comic = 'src@c1',
    int ep = 1,
    List<String>? lines,
    bool urgent = false,
    String? group,
  }) {
    var pageKey = comic == null ? 'standalone/$page' : '$comic@$ep@$page';
    return PageLines(
      storeKey: 'pageTranslation@1@zh@$pageKey',
      pageKey: pageKey,
      group: group ?? (comic == null ? pageKey : '$comic@$ep@zh'),
      page: page,
      lines: lines ?? ['L$page'],
      urgent: urgent,
      target: zh,
      comic: comic,
    );
  }

  PagesAnswer okAnswer(List<PageLines> batch, {Map<String, String>? names}) =>
      PagesAnswer(
        [
          for (var p in batch) [for (var l in p.lines) 'T:$l'],
        ],
        names ?? const {},
      );

  test('batches grow 3 -> 6 -> 10 pages and sort pages inside each batch',
      () async {
    final sentBatches = <List<int>>[];
    final req = TranslationRequests(
      send: (batch, _, __) async {
        sentBatches.add([for (var p in batch) p.page]);
        return okAnswer(batch);
      },
      wait: (_) async {},
    );

    const group = 'src@c1@1@zh';
    // 20 pages: 3 + 6 + 10 + 1 (last flushed when OCR ends).
    for (var i = 0; i < 20; i++) {
      req.begin(group);
    }
    // Submit first 3 pages out of order to verify sorting within a batch.
    final futures = <Future<List<String>>>[];
    for (final p in [2, 0, 1]) {
      futures.add(req.submit(makeJob(p)));
      req.end(group);
    }
    for (var p = 3; p < 20; p++) {
      futures.add(req.submit(makeJob(p)));
      req.end(group);
    }
    final results = await Future.wait(futures);
    expect(results, hasLength(20));
    expect(sentBatches, [
      [0, 1, 2],
      [3, 4, 5, 6, 7, 8],
      [9, 10, 11, 12, 13, 14, 15, 16, 17, 18],
      [19],
    ]);
  });

  test('a chapter translated again starts with a small batch', () async {
    final sizes = <int>[];
    final req = TranslationRequests(
      send: (batch, _, __) async {
        sizes.add(batch.length);
        return okAnswer(batch);
      },
      wait: (_) async {},
    );
    const group = 'src@c1@1@zh';
    Future<void> chapter() async {
      final futures = <Future<List<String>>>[];
      for (var i = 0; i < 9; i++) {
        req.begin(group);
      }
      for (var i = 0; i < 9; i++) {
        futures.add(req.submit(makeJob(i)));
        req.end(group);
      }
      await Future.wait(futures);
    }

    await chapter();
    await chapter();
    expect(sizes, [3, 6, 3, 6]);
  });

  test('a page that cannot be saved does not hold up the comic', () async {
    final req = TranslationRequests(
      send: (batch, _, __) async => okAnswer(batch, names: {'a': 'b'}),
      onNames: (_, __) => throw StateError('disk full'),
      wait: (_) async {},
    );
    await expectLater(
      req.submit(makeJob(0), onResult: (_) => throw StateError('disk full')),
      throwsStateError,
    );
    expect(await req.submit(makeJob(1)), ['T:L1']);
  });

  test('flushes on line limit (100), char limit (2500), and single huge page',
      () async {
    final sentSizes = <int>[];
    final req = TranslationRequests(
      send: (batch, _, __) async {
        sentSizes.add(batch.length);
        return okAnswer(batch);
      },
      wait: (_) async {},
    );

    const group = 'src@big@1@zh';
    req.begin(group);
    // Two 60-line pages exceed 100 together: first flushes alone, then second
    // waits until another page or end().
    final f0 = req.submit(makeJob(0,
        comic: 'src@big', lines: List.filled(60, 'a')));
    final f1 = req.submit(makeJob(1,
        comic: 'src@big', lines: List.filled(60, 'b')));
    await f0;
    expect(sentSizes, [1]);

    // A single page over 2500 chars splits off p1 and flushes on its own.
    final f2 = req.submit(makeJob(2,
        comic: 'src@big', lines: ['x' * 2600]));
    await Future.wait([f1, f2]);
    expect(sentSizes, [1, 1, 1]);

    // Two pages totaling exactly 2500 chars stay together in one batch.
    final f3 = req.submit(makeJob(3,
        comic: 'src@big', lines: ['y' * 1250]));
    final f4 = req.submit(makeJob(4,
        comic: 'src@big', lines: ['z' * 1250]));
    await Future.wait([f3, f4]);
    expect(sentSizes, [1, 1, 1, 2]);
    req.end(group);
  });

  test('flushes partial batch when no OCR remains for its group', () async {
    final sent = <List<int>>[];
    final req = TranslationRequests(
      send: (batch, _, __) async {
        sent.add([for (var p in batch) p.page]);
        return okAnswer(batch);
      },
      wait: (_) async {},
    );

    const group = 'src@short@1@zh';
    req.begin(group);
    req.begin(group);
    final f0 = req.submit(makeJob(0, comic: 'src@short'));
    req.end(group);
    await Future<void>.delayed(Duration.zero);
    expect(sent, isEmpty);

    final f1 = req.submit(makeJob(1, comic: 'src@short'));
    req.end(group);
    await Future.wait([f0, f1]);
    expect(sent, [
      [0, 1],
    ]);
  });

  test('slots: max 2 background, 3rd reserved for urgent, urgent jumps queue',
      () async {
    final inFlight = <String, Completer<PagesAnswer>>{};
    final order = <String>[];
    var active = 0, maxActive = 0;

    final req = TranslationRequests(
      send: (batch, _, __) {
        active++;
        if (active > maxActive) maxActive = active;
        final id = batch.first.pageKey;
        order.add(id);
        final c = Completer<PagesAnswer>();
        inFlight[id] = c;
        return c.future.whenComplete(() => active--);
      },
      wait: (_) async {},
    );

    // Three different comics in background: only 2 run at once.
    final bg1 = req.submit(makeJob(0, comic: 'src@a'));
    final bg2 = req.submit(makeJob(0, comic: 'src@b'));
    final bg3 = req.submit(makeJob(0, comic: 'src@c'));
    await Future<void>.delayed(Duration.zero);
    expect(order, ['src@a@1@0', 'src@b@1@0']);
    expect(active, 2);

    // Urgent runs immediately in the 3rd slot even while 2 background are busy.
    final urg1 = req.submit(makeJob(9, comic: 'src@a', urgent: true));
    await Future<void>.delayed(Duration.zero);
    expect(order, ['src@a@1@0', 'src@b@1@0', 'src@a@1@9']);
    expect(maxActive, 3);

    // Another urgent waits for a slot, then runs BEFORE bg3 when one frees up.
    final urg2 = req.submit(makeJob(10, comic: 'src@d', urgent: true));
    await Future<void>.delayed(Duration.zero);
    expect(order, hasLength(3));

    inFlight['src@a@1@9']!.complete(okAnswer([makeJob(9, comic: 'src@a')]));
    await urg1;
    await Future<void>.delayed(Duration.zero);
    expect(order, ['src@a@1@0', 'src@b@1@0', 'src@a@1@9', 'src@d@1@10']);

    inFlight['src@d@1@10']!.complete(okAnswer([makeJob(10, comic: 'src@d')]));
    inFlight['src@a@1@0']!.complete(okAnswer([makeJob(0, comic: 'src@a')]));
    inFlight['src@b@1@0']!.complete(okAnswer([makeJob(0, comic: 'src@b')]));
    await Future.wait([urg2, bg1, bg2]);
    await Future<void>.delayed(Duration.zero);
    expect(order.last, 'src@c@1@0');
    inFlight['src@c@1@0']!.complete(okAnswer([makeJob(0, comic: 'src@c')]));
    await bg3;
  });

  test('same comic has at most one background batch in flight; pending keeps accumulating',
      () async {
    final batches = <List<int>>[];
    final gates = <Completer<void>>[];
    final learned = <String, String>{};
    final seenNames = <Map<String, String>>[];

    final req = TranslationRequests(
      prepareContext: (_) => (Map.of(learned), const []),
      onNames: (_, names) => learned.addAll(names),
      send: (batch, names, _) async {
        batches.add([for (var p in batch) p.page]);
        seenNames.add(names);
        final gate = Completer<void>();
        gates.add(gate);
        await gate.future;
        return okAnswer(batch, names: {'Hero': '勇者'});
      },
      wait: (_) async {},
    );

    const group = 'src@one@1@zh';
    for (var i = 0; i < 10; i++) {
      req.begin(group);
    }
    final futures = <Future<List<String>>>[];
    for (var i = 0; i < 3; i++) {
      futures.add(req.submit(makeJob(i, comic: 'src@one')));
      req.end(group);
    }
    await Future<void>.delayed(Duration.zero);
    expect(batches, [
      [0, 1, 2],
    ]);

    // While batch 1 is in flight, pages 3..9 finish OCR and queue up.
    for (var i = 3; i < 10; i++) {
      futures.add(req.submit(makeJob(i, comic: 'src@one')));
      req.end(group);
    }
    await Future<void>.delayed(Duration.zero);
    // Still only batch 1 in flight!
    expect(batches, hasLength(1));

    // Finish batch 1 -> batch 2 (6 pages) starts with learned names.
    gates[0].complete();
    await Future<void>.delayed(Duration.zero);
    expect(batches, [
      [0, 1, 2],
      [3, 4, 5, 6, 7, 8],
    ]);
    expect(seenNames[0], isEmpty);
    expect(seenNames[1], {'Hero': '勇者'});

    gates[1].complete();
    await Future<void>.delayed(Duration.zero);
    expect(batches, [
      [0, 1, 2],
      [3, 4, 5, 6, 7, 8],
      [9],
    ]);
    gates[2].complete();
    await Future.wait(futures);
  });

  test('hurry flushes a waiting batch immediately', () async {
    final sent = <List<int>>[];
    final req = TranslationRequests(
      send: (batch, _, __) async {
        sent.add([for (var p in batch) p.page]);
        return okAnswer(batch);
      },
      wait: (_) async {},
    );

    const group = 'src@h@1@zh';
    req.begin(group);
    req.begin(group);
    final j0 = makeJob(0, comic: 'src@h');
    final j1 = makeJob(1, comic: 'src@h');
    final f0 = req.submit(j0);
    final f1 = req.submit(j1);
    await Future<void>.delayed(Duration.zero);
    expect(sent, isEmpty);

    req.hurry(j1.storeKey);
    await Future.wait([f0, f1]);
    expect(sent, [
      [0, 1],
    ]);
    req.end(group);
    req.end(group);
  });

  test('partial null pages complete good ones and resend only failed ones',
      () async {
    final sent = <List<int>>[];
    var call = 0;
    final req = TranslationRequests(
      send: (batch, _, __) async {
        sent.add([for (var p in batch) p.page]);
        call++;
        if (call == 1) {
          return const PagesAnswer([
            ['A'],
            null,
            ['C'],
          ]);
        }
        return const PagesAnswer([
          ['B'],
        ]);
      },
      wait: (_) async {},
    );

    const group = 'src@part@1@zh';
    req.begin(group);
    final f0 = req.submit(makeJob(0, comic: 'src@part'));
    final f1 = req.submit(makeJob(1, comic: 'src@part'));
    final f2 = req.submit(makeJob(2, comic: 'src@part'));
    req.end(group);

    expect(await Future.wait([f0, f1, f2]), [
      ['A'],
      ['B'],
      ['C'],
    ]);
    expect(sent, [
      [0, 1, 2],
      [1],
    ]);
  });

  test('all null or badAnswer splits in half; single page retries once then fails',
      () async {
    final sent = <List<int>>[];
    final req = TranslationRequests(
      send: (batch, _, __) async {
        sent.add([for (var p in batch) p.page]);
        if (batch.length > 1) {
          throw TranslationException(TranslationFailure.badAnswer, 'cut off');
        }
        if (batch.single.page == 1) {
          return const PagesAnswer([null]);
        }
        return okAnswer(batch);
      },
      wait: (_) async {},
    );

    const group = 'src@split@1@zh';
    req.begin(group);
    final f0 = req.submit(makeJob(0, comic: 'src@split'));
    final f1 = req.submit(makeJob(1, comic: 'src@split'));
    final f2 = req.submit(makeJob(2, comic: 'src@split'));
    req.end(group);

    expect(await f0, ['T:L0']);
    await expectLater(
      f1,
      throwsA(isA<TranslationException>()
          .having((e) => e.failure, 'failure', TranslationFailure.badAnswer)),
    );
    expect(await f2, ['T:L2']);

    // [0,1,2] -> [0,1] + [2]; [0,1] -> [0] + [1]; [1] retried once then fails.
    expect(sent, [
      [0, 1, 2],
      [0, 1],
      [0],
      [1],
      [1],
      [2],
    ]);
  });

  test('refused multi-page splits to single pages and stops after 3 consecutive refusals',
      () async {
    final sent = <List<int>>[];
    final req = TranslationRequests(
      send: (batch, _, __) async {
        sent.add([for (var p in batch) p.page]);
        if (batch.length > 1 || batch.single.page != 0) {
          throw TranslationException(TranslationFailure.refused, 'blocked');
        }
        return okAnswer(batch);
      },
      wait: (_) async {},
    );

    // 5 pages: send batch [0..4] (wait for 3 then 2? No, make 5 pages in 2nd
    // batch or pass via urgent? Wait: batch 1 limit is 3, let's test 5 pages
    // using a 6-page 2nd batch!).
    const group = 'src@ref@1@zh';
    // First batch of 3 succeeds normally to advance limit to 6.
    final req2 = TranslationRequests(
      send: (batch, _, __) async {
        sent.add([for (var p in batch) p.page]);
        if (batch.first.page < 3) return okAnswer(batch);
        // Batch 2 (pages 3..8): batch refused; p3 succeeds, p4/p5/p6 refused ->
        // p7 and p8 fail immediately without being requested!
        if (batch.length > 1 || batch.single.page >= 4) {
          throw TranslationException(TranslationFailure.refused, 'blocked');
        }
        return okAnswer(batch);
      },
      wait: (_) async {},
    );
    // Keep req unused warning away by testing single-page refusal directly on it.
    await expectLater(
      req.submit(makeJob(1, comic: 'src@single', urgent: true)),
      throwsA(isA<TranslationException>()
          .having((e) => e.failure, 'failure', TranslationFailure.refused)),
    );
    expect(sent, [
      [1],
    ]);
    sent.clear();

    for (var i = 0; i < 9; i++) {
      req2.begin(group);
    }
    final futures = <Future<List<String>>>[];
    for (var i = 0; i < 9; i++) {
      futures.add(req2.submit(makeJob(i, comic: 'src@ref')));
      req2.end(group);
    }
    expect(await futures[0], ['T:L0']);
    expect(await futures[3], ['T:L3']);
    for (var i = 4; i <= 8; i++) {
      await expectLater(
        futures[i],
        throwsA(isA<TranslationException>()
            .having((e) => e.failure, 'failure', TranslationFailure.refused)),
      );
    }
    // Pages 7 and 8 were NEVER sent after 3 consecutive refusals (4, 5, 6).
    expect(sent, [
      [0, 1, 2],
      [3, 4, 5, 6, 7, 8],
      [3],
      [4],
      [5],
      [6],
    ]);
  });

  test('HTTP errors: 401 cascades to group, 404/400 do not retry, 500/408/network retry 2s then 6s',
      () async {
    final waits = <Duration>[];
    var calls = 0;
    final req = TranslationRequests(
      wait: (d) async => waits.add(d),
      send: (batch, _, __) async {
        calls++;
        final comic = batch.first.comic;
        if (comic == 'src@401') {
          throw TranslationException(
              TranslationFailure.unauthorized, 'HTTP 401', status: 401);
        }
        if (comic == 'src@404') {
          throw TranslationException(
              TranslationFailure.notFound, 'HTTP 404', status: 404);
        }
        if (comic == 'src@400') {
          throw TranslationException(
              TranslationFailure.other, 'HTTP 400', status: 400);
        }
        if (comic == 'src@500') {
          throw TranslationException(
              TranslationFailure.other, 'HTTP 500', status: 500);
        }
        if (comic == 'src@net') {
          throw TranslationException(TranslationFailure.other, 'socket closed');
        }
        return okAnswer(batch);
      },
    );

    // 401 fails both the sent batch and queued unsent pages of the same group.
    const g401 = 'src@401@1@zh';
    for (var i = 0; i < 4; i++) {
      req.begin(g401);
    }
    final a = [
      for (var i = 0; i < 4; i++) req.submit(makeJob(i, comic: 'src@401')),
    ];
    for (var i = 0; i < 4; i++) {
      req.end(g401);
    }
    for (final f in a) {
      await expectLater(
        f,
        throwsA(isA<TranslationException>().having(
            (e) => e.failure, 'failure', TranslationFailure.unauthorized)),
      );
    }
    expect(calls, 1);

    // 404 and 400: 1 attempt each, no retries.
    calls = 0;
    await expectLater(
      req.submit(makeJob(0, comic: 'src@404', urgent: true)),
      throwsA(isA<TranslationException>()
          .having((e) => e.failure, 'failure', TranslationFailure.notFound)),
    );
    await expectLater(
      req.submit(makeJob(0, comic: 'src@400', urgent: true)),
      throwsA(isA<TranslationException>().having((e) => e.status, 'status', 400)),
    );
    expect(calls, 2);
    expect(waits, isEmpty);

    // 500: 3 total attempts with 2s, 6s waits.
    calls = 0;
    await expectLater(
      req.submit(makeJob(0, comic: 'src@500', urgent: true)),
      throwsA(isA<TranslationException>().having((e) => e.status, 'status', 500)),
    );
    expect(calls, 3);
    expect(waits, [const Duration(seconds: 2), const Duration(seconds: 6)]);

    // Network error (status == null): 3 total attempts with 2s, 6s waits.
    calls = 0;
    waits.clear();
    await expectLater(
      req.submit(makeJob(0, comic: 'src@net', urgent: true)),
      throwsA(isA<TranslationException>()),
    );
    expect(calls, 3);
    expect(waits, [const Duration(seconds: 2), const Duration(seconds: 6)]);
  });

  test('429 cooldown: 5/10/20/40/60s up to 5 waits, Retry-After capped at 120s, blocks urgent, resets on success',
      () async {
    var clock = DateTime.utc(2026, 1, 1);
    final waits = <Duration>[];
    var calls = 0;
    var mode = 'always429';
    Completer<void>? cooldownGate;

    final req = TranslationRequests(
      now: () => clock,
      wait: (d) async {
        waits.add(d);
        if (cooldownGate != null) await cooldownGate.future;
        clock = clock.add(d);
      },
      send: (batch, _, __) async {
        calls++;
        if (mode == 'always429') {
          throw TranslationException(
              TranslationFailure.rateLimited, 'HTTP 429', status: 429);
        }
        if (mode == 'retryAfter') {
          mode = 'ok';
          throw TranslationException(
            TranslationFailure.rateLimited,
            'HTTP 429',
            status: 429,
            retryAfter: const Duration(seconds: 300),
          );
        }
        if (mode == 'once429') {
          mode = 'ok';
          throw TranslationException(
              TranslationFailure.rateLimited, 'HTTP 429', status: 429);
        }
        return okAnswer(batch);
      },
    );

    // Fails after 5 waits (6 attempts total) with 5, 10, 20, 40, 60s.
    await expectLater(
      req.submit(makeJob(0, comic: 'src@rl', urgent: true)),
      throwsA(isA<TranslationException>()
          .having((e) => e.failure, 'failure', TranslationFailure.rateLimited)),
    );
    expect(calls, 6);
    expect(waits, const [
      Duration(seconds: 5),
      Duration(seconds: 10),
      Duration(seconds: 20),
      Duration(seconds: 40),
      Duration(seconds: 60),
    ]);

    // Retry-After is capped at 120s and blocks urgent requests during cooldown.
    waits.clear();
    calls = 0;
    mode = 'retryAfter';
    cooldownGate = Completer<void>();
    final bg = req.submit(makeJob(1, comic: 'src@rl'));
    await Future<void>.delayed(Duration.zero);
    expect(waits, [const Duration(seconds: 120)]);

    // Submit urgent during cooldown: must NOT fire until cooldown completes.
    final urg = req.submit(makeJob(2, comic: 'src@rl', urgent: true));
    await Future<void>.delayed(Duration.zero);
    expect(calls, 1);

    final gate = cooldownGate;
    cooldownGate = null;
    gate.complete();
    await Future.wait([bg, urg]);
    expect(calls, 3);

    // After success, consecutive counter reset to 0 -> next 429 waits 5s again.
    waits.clear();
    mode = 'once429';
    await req.submit(makeJob(3, comic: 'src@rl', urgent: true));
    expect(waits, [const Duration(seconds: 5)]);
  });

  test('cancel drops unsent/retrying background pages without hurting in-flight or foreground',
      () async {
    final inFlightGate = Completer<void>();
    final retryGate = Completer<void>();
    final sent = <String>[];
    var retryFailedOnce = false;

    final req = TranslationRequests(
      wait: (_) => retryGate.future,
      send: (batch, _, __) async {
        sent.addAll([for (var p in batch) p.pageKey]);
        if (batch.first.comic == 'src@fly') {
          await inFlightGate.future;
          return okAnswer(batch);
        }
        if (batch.first.comic == 'src@ret' && !retryFailedOnce) {
          retryFailedOnce = true;
          throw TranslationException(
              TranslationFailure.other, 'HTTP 503', status: 503);
        }
        return okAnswer(batch);
      },
    );

    // 1. Pending group with 2 pages: p0 stays background, p1 is hurried.
    const gPend = 'src@pend@1@zh';
    req.begin(gPend);
    req.begin(gPend);
    final jPend0 = makeJob(0, comic: 'src@pend');
    final jPend1 = makeJob(1, comic: 'src@pend');
    final fPend0 = req.submit(jPend0);
    final fPend1 = req.submit(jPend1);

    // 2. In-flight background request on src@fly.
    final fFly = req.submit(makeJob(0, comic: 'src@fly'));

    // 3. Retry-sleeping background request on src@ret.
    final fRet = req.submit(makeJob(0, comic: 'src@ret'));
    await Future<void>.delayed(Duration.zero);

    // Mark jPend1 as hurried after putting another pending page? Actually
    // hurrying jPend1 would flush [jPend0, jPend1], so let's keep a separate
    // urgent page to verify urgent is never cancelled.
    final fUrgent = req.submit(makeJob(9, comic: 'src@urg', urgent: true));

    // Attach error matchers before synchronous cancel() completes them.
    final cPend0 = expectLater(fPend0, throwsA(isA<TranslationCancelled>()));
    final cPend1 = expectLater(fPend1, throwsA(isA<TranslationCancelled>()));
    final cRet = expectLater(fRet, throwsA(isA<TranslationCancelled>()));

    // Cancel everything matching 'src@' (should drop jPend0, jPend1, fRet;
    // must keep fFly in-flight and fUrgent foreground!).
    req.cancel((key) => key.contains('src@'));

    await Future.wait([cPend0, cPend1, cRet]);

    retryGate.complete();
    inFlightGate.complete();

    expect(await fFly, ['T:L0']);
    expect(await fUrgent, ['T:L9']);
    // src@pend was never sent; src@ret was only sent once (before retry cancel).
    expect(sent.where((k) => k.startsWith('src@pend')), isEmpty);
    expect(sent.where((k) => k.startsWith('src@ret')), hasLength(1));
    req.end(gPend);
    req.end(gPend);
  });

  test('a cancelled batch that fails on the wire is not sent again', () async {
    for (final failure in [
      TranslationException(TranslationFailure.badAnswer, 'cut off'),
      TranslationException(TranslationFailure.refused, 'no'),
      TranslationException(TranslationFailure.rateLimited, 'slow', status: 429),
      TranslationException(TranslationFailure.other, 'oops', status: 500),
      null, // some pages do not match
    ]) {
      var sends = 0;
      final onWire = Completer<void>();
      final waits = <Duration>[];
      final req = TranslationRequests(
        send: (batch, _, __) async {
          sends++;
          await onWire.future;
          if (failure != null) throw failure;
          return PagesAnswer([
            ['ok'],
            for (var i = 1; i < batch.length; i++) null,
          ]);
        },
        wait: (d) async => waits.add(d),
      );
      const group = 'src@c1@1@zh';
      for (var i = 0; i < 3; i++) {
        req.begin(group);
      }
      final results = [
        for (var i = 0; i < 3; i++)
          req.submit(makeJob(i)).then<Object>((v) => v, onError: (e) => e),
      ];
      for (var i = 0; i < 3; i++) {
        req.end(group);
      }
      req.cancel((_) => true);
      onWire.complete();
      final got = await Future.wait(results);
      expect(got.skip(failure == null ? 1 : 0),
          everyElement(isA<TranslationCancelled>()));
      if (failure == null) expect(got.first, ['ok']);
      expect(sends, 1, reason: '$failure');
      expect(waits, isEmpty, reason: '$failure');
    }
  });

  test('a page the reader waits for survives cancelling a refused batch',
      () async {
    final cooldown = Completer<void>();
    var refused = false, limited = false;
    final sent = <List<int>>[];
    final req = TranslationRequests(
      send: (batch, _, __) async {
        sent.add([for (var p in batch) p.page]);
        if (!refused) {
          refused = true;
          throw TranslationException(TranslationFailure.refused, 'no');
        }
        if (!limited) {
          limited = true;
          throw TranslationException(TranslationFailure.rateLimited, 'slow',
              status: 429);
        }
        return okAnswer(batch);
      },
      wait: (_) => cooldown.future,
    );
    const group = 'src@c1@1@zh';
    for (var i = 0; i < 3; i++) {
      req.begin(group);
    }
    final results = [
      for (var i = 0; i < 3; i++)
        req.submit(makeJob(i)).then<Object>((v) => v, onError: (e) => e),
    ];
    for (var i = 0; i < 3; i++) {
      req.end(group);
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
    // Refused together, then the first page alone met the rate limit.
    expect(sent, [
      [0, 1, 2],
      [0],
    ]);
    req.hurry(makeJob(2).storeKey);
    req.cancel((_) => true);
    cooldown.complete();
    final got =
        await Future.wait(results).timeout(const Duration(seconds: 5));
    expect(got[0], isA<TranslationCancelled>());
    expect(got[1], isA<TranslationCancelled>());
    expect(got[2], ['T:L2']);
    expect(sent.last, [2]);
  });

  test('cancel does not cancel a hurried page waiting in cooldown', () async {
    final cooldown = Completer<void>();
    var first = true;
    final req = TranslationRequests(
      wait: (_) => cooldown.future,
      send: (batch, _, __) async {
        if (first) {
          first = false;
          throw TranslationException(
              TranslationFailure.rateLimited, 'HTTP 429', status: 429);
        }
        return okAnswer(batch);
      },
    );

    final bg = makeJob(0, comic: 'src@c');
    final hurried = makeJob(1, comic: 'src@c');
    const group = 'src@c@1@zh';
    req.begin(group);
    final fBg = req.submit(bg);
    final fHurried = req.submit(hurried);
    req.end(group);
    await Future<void>.delayed(Duration.zero);

    // Batch [0, 1] hit 429 and is now waiting in _readyQueue during cooldown.
    final cBg = expectLater(fBg, throwsA(isA<TranslationCancelled>()));
    req.hurry(hurried.storeKey);
    req.cancel((_) => true);

    await cBg;
    cooldown.complete();
    expect(await fHurried, ['T:L1']);
  });
}
