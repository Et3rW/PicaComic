import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/foundation/page_translation/ocr_types.dart';
import 'package:pica_comic/foundation/page_translation/page_renderer.dart';
import 'package:pica_comic/foundation/page_translation/translation_backup.dart';
import 'package:pica_comic/foundation/page_translation/translation_settings.dart';
import 'package:pica_comic/foundation/page_translation/translation_store.dart';
import 'package:pica_comic/foundation/page_translation/translator.dart';
import 'package:sqlite3/sqlite3.dart';

// Exporting the user data takes page translation's settings and translated
// pages along; importing it brings them into another install.
void main() {
  late Directory root;
  late TranslationSettings settings;
  late TranslationStore store;

  const claude = TranslatorProvider(
    id: 'p1',
    name: 'Claude',
    kind: TranslatorKind.anthropic,
    url: 'https://api.anthropic.com',
    key: 'secret-1',
    model: 'm',
  );

  setUp(() {
    root = Directory.systemTemp.createTempSync('pica_backup_test');
    settings = TranslationSettings(File('${root.path}/a/settings.json'))
      ..saveProvider(claude)
      ..setTarget('en')
      ..setPrompt('Be brief.');
    store = TranslationStore('${root.path}/a.db')
      ..put('page-1', StoredPage(100, 200, const []))
      ..put('page-2', StoredPage(300, 400, const []));
  });

  tearDown(() {
    store.close();
    root.deleteSync(recursive: true);
  });

  TranslationSettings otherSettings() =>
      TranslationSettings(File('${root.path}/b/settings.json'));

  test('a backup restores the settings, keys and pages elsewhere', () {
    var dir = Directory('${root.path}/backup');
    var files = TranslationBackup.write(dir, settings: settings, store: store);
    expect(files.map((f) => f.split('/').last),
        [TranslationBackup.settingsFile, TranslationBackup.pagesFile]);

    var settings2 = otherSettings();
    var store2 = TranslationStore('${root.path}/b.db');
    addTearDown(store2.close);
    expect(TranslationBackup.read(dir, settings: settings2, store: store2), 2);
    expect(settings2.target.code, 'en');
    expect(settings2.customPrompt, 'Be brief.');
    expect(settings2.activeProvider?.key, 'secret-1');
    expect(store2.count, 2);
    expect(store2.get('page-2')?.width, 300);

    // What was imported is kept.
    var reloaded = TranslationSettings(File('${root.path}/b/settings.json'));
    expect(reloaded.activeProvider?.key, 'secret-1');
  });

  test('without keys and pages, as for a sync server', () {
    var dir = Directory('${root.path}/backup');
    var files = TranslationBackup.write(dir,
        settings: settings, store: store, keys: false, pages: false);
    expect(files, hasLength(1));
    var json = File(files.single).readAsStringSync();
    expect(json, isNot(contains('secret-1')));
    expect(jsonDecode(json)['providers'][0]['url'], claude.url);
  });

  test('a service saved without its key keeps the key it has here', () {
    var dir = Directory('${root.path}/backup');
    TranslationBackup.write(dir,
        settings: settings, store: store, keys: false, pages: false);

    var here = otherSettings()
      ..saveProvider(claude.copyWith(key: 'secret-here', model: 'old'))
      ..saveProvider(const TranslatorProvider(
          id: 'p2',
          name: 'Only here',
          kind: TranslatorKind.google,
          url: '',
          key: '',
          model: ''));
    var store2 = TranslationStore('${root.path}/b.db');
    addTearDown(store2.close);
    TranslationBackup.read(dir, settings: here, store: store2);
    var p1 = here.providers.firstWhere((p) => p.id == 'p1');
    expect(p1.key, 'secret-here');
    expect(p1.model, 'm');
    expect(here.providers.map((p) => p.id), ['p1', 'p2']);
    expect(store2.count, 0);
  });

  group('the same service added on two devices', () {
    // Ids are creation times, so each device has its own id for the service.
    final there = claude.copyWith(name: 'Claude there');

    TranslationSettings deviceWithKey() => otherSettings()
      ..saveProvider(const TranslatorProvider(
          id: 'here-1',
          name: 'Claude here',
          kind: TranslatorKind.anthropic,
          url: 'https://api.anthropic.com/',
          key: 'secret-here',
          model: 'm'));

    test('a backup without keys keeps the key and the entry here', () {
      var here = deviceWithKey();
      here.importJson(
          {'providers': [there.copyWith(key: '').toJson()], 'active': 'p1'},
          importKeys: false);
      expect(here.providers.map((p) => p.id), ['here-1']);
      expect(here.activeProvider?.key, 'secret-here');
      expect(here.activeProvider?.name, 'Claude there');
    });

    test('a backup with keys updates the key of the entry here', () {
      var here = deviceWithKey();
      here.importJson({'providers': [there.toJson()], 'active': 'p1'});
      expect(here.providers.map((p) => p.id), ['here-1']);
      expect(here.activeProvider?.key, 'secret-1');
    });

    test('importing only keys finds the entry here', () {
      var here = deviceWithKey();
      here.importJson({'providers': [there.toJson()]}, importSettings: false);
      expect(here.activeProvider?.key, 'secret-1');
    });

    test('a service without a key does not replace one that has it', () {
      var here = deviceWithKey();
      here.importJson({
        'providers': [
          const TranslatorProvider(
                  id: 'p9', name: 'Other', kind: TranslatorKind.gemini, model: 'g')
              .toJson()
        ],
        'active': 'p9',
      });
      expect(here.providers.map((p) => p.id), ['here-1', 'p9']);
      expect(here.activeProvider?.id, 'here-1');
    });

    test('an empty address means the vendor address', () {
      var here = deviceWithKey();
      here.importJson({
        'providers': [there.copyWith(url: '', key: '').toJson()],
        'active': 'p1',
      }, importKeys: false);
      expect(here.providers.map((p) => p.id), ['here-1']);
      expect(here.activeProvider?.key, 'secret-here');
    });

    test('an OpenAI-style address matches however it is spelled', () {
      var here = otherSettings()
        ..saveProvider(const TranslatorProvider(
            id: 'here-2',
            name: 'OpenAI here',
            kind: TranslatorKind.openai,
            url: 'https://api.openai.com/v1/chat/completions',
            key: 'secret-here',
            model: 'gpt'));
      here.importJson({
        'providers': [
          const TranslatorProvider(
                  id: 'p7',
                  name: 'OpenAI there',
                  kind: TranslatorKind.openai,
                  url: 'https://api.openai.com',
                  model: 'gpt')
              .toJson()
        ],
        'active': 'p7',
      }, importKeys: false);
      expect(here.providers.map((p) => p.id), ['here-2']);
      expect(here.activeProvider?.key, 'secret-here');
    });

    test('two copies of one service with their own keys stay two', () {
      var here = TranslationSettings(File('${root.path}/d/settings.json'));
      here.importJson({
        'providers': [
          claude.withId('a1').copyWith(key: 'k1').toJson(),
          claude.withId('a2').copyWith(key: 'k2').toJson(),
        ],
        'active': 'a1',
      });
      expect(here.providers.map((p) => p.key), ['k1', 'k2']);

      var withOne = deviceWithKey();
      withOne.importJson({
        'providers': [
          claude.withId('a1').copyWith(key: 'k1').toJson(),
          claude.withId('a2').copyWith(key: 'k2').toJson(),
        ],
      });
      expect(withOne.providers.map((p) => p.key), ['k1', 'k2']);
    });

    test('importing only keys is not blocked by a keyless copy first', () {
      var here = otherSettings()
        ..saveProvider(const TranslatorProvider(
            id: 'here-3',
            name: 'Claude here',
            kind: TranslatorKind.anthropic,
            url: 'https://api.anthropic.com',
            model: 'm'));
      here.importJson({
        'providers': [
          claude.withId('dup').copyWith(key: '').toJson(),
          claude.withId('orig').copyWith(key: 'sk-1').toJson(),
        ],
      }, importSettings: false);
      expect(here.providers.single.key, 'sk-1');
    });

    test('a local model needs no key to become active', () {
      var here = deviceWithKey();
      here.importJson({
        'providers': [
          const TranslatorProvider(
                  id: 'ollama',
                  name: 'Ollama',
                  kind: TranslatorKind.openai,
                  url: 'http://localhost:11434/v1',
                  model: 'qwen')
              .toJson()
        ],
        'active': 'ollama',
      });
      expect(here.activeProvider?.id, 'ollama');
    });

    test('a keyless copy first in a backup does not split the service', () {
      var here = deviceWithKey();
      here.importJson({
        'providers': [
          claude.withId('b1').copyWith(key: '').toJson(),
          claude.withId('b2').copyWith(key: 'new-key').toJson(),
        ],
        'active': 'b2',
      });
      expect(here.providers.map((p) => p.key), ['new-key']);
      expect(here.activeProvider?.key, 'new-key');
    });

    test('on an empty install the choice in the backup stands in any order', () {
      for (final order in [
        ['g1', 'o1'],
        ['o1', 'g1'],
      ]) {
        final providers = {
          'g1': const TranslatorProvider(
              id: 'g1', name: 'Google', kind: TranslatorKind.google),
          'o1': const TranslatorProvider(
              id: 'o1',
              name: 'Cloud',
              kind: TranslatorKind.openai,
              url: 'https://api.example.com/v1',
              model: 'm'),
        };
        var fresh = TranslationSettings(
            File('${root.path}/fresh-${order.join()}/settings.json'));
        fresh.importJson({
          'providers': [for (final id in order) providers[id]!.toJson()],
          'active': 'o1',
        }, importKeys: false);
        expect(fresh.activeProvider?.id, 'o1', reason: order.join(','));
      }
    });

    test('keyless copies left by older imports are merged on load', () {
      var file = File('${root.path}/c/settings.json')..createSync(recursive: true);
      file.writeAsStringSync(jsonEncode({
        'providers': [
          claude.copyWith(key: 'secret-here').toJson(),
          claude.withId('p2').copyWith(key: '').toJson(),
        ],
        'active': 'p2',
      }));
      var loaded = TranslationSettings(file);
      expect(loaded.providers.map((p) => p.id), ['p1']);
      expect(loaded.activeProvider?.key, 'secret-here');
    });
  });

  test('a page translated on both sides keeps the newer translation', () async {
    var store2 = TranslationStore('${root.path}/b.db')
      ..put('page-1', StoredPage(1, 1, const []))
      ..put('page-3', StoredPage(7, 7, const []));
    addTearDown(store2.close);
    await Future<void>.delayed(const Duration(milliseconds: 5));
    store.put('page-2', StoredPage(999, 999, const []));
    // page-3 in the backup is newer than here.
    store.put('page-3', StoredPage(8, 8, const []));
    // page-1 in the backup is older than here, page-2 is newer.
    await Future<void>.delayed(const Duration(milliseconds: 5));
    store2.put('page-2', StoredPage(2, 2, const []));
    store.put('page-1', StoredPage(5, 5, const []));
    // Make page-1 here newer than the backup's.
    await Future<void>.delayed(const Duration(milliseconds: 5));
    store2.put('page-1', StoredPage(1, 1, const []));

    var dir = Directory('${root.path}/backup');
    TranslationBackup.write(dir, settings: settings, store: store);
    expect(TranslationBackup.read(dir, settings: otherSettings(), store: store2),
        1);
    expect(store2.get('page-1')?.width, 1);
    expect(store2.get('page-2')?.width, 2);
    expect(store2.get('page-3')?.width, 8);
  });

  test('an older backup file there is replaced', () {
    var dir = Directory('${root.path}/backup');
    TranslationBackup.write(dir, settings: settings, store: store);
    store.put('page-3', StoredPage(5, 5, const []));
    TranslationBackup.write(dir, settings: settings, store: store);
    var store2 = TranslationStore('${root.path}/b.db');
    addTearDown(store2.close);
    expect(TranslationBackup.read(dir, settings: otherSettings(), store: store2),
        3);
  });

  test('a backup without page translation changes nothing', () {
    var dir = Directory('${root.path}/empty')..createSync();
    var here = otherSettings()..saveProvider(claude);
    var store2 = TranslationStore('${root.path}/b.db');
    addTearDown(store2.close);
    expect(TranslationBackup.read(dir, settings: here, store: store2), 0);
    expect(here.providers.single.key, 'secret-1');
  });

  test('orientation and lettering mode persist, back up, and default when absent',
      () {
    settings
      ..setOrientation(TranslationOrientation.horizontal)
      ..setLetteringMode(TranslationLetteringMode.cover);

    var dir = Directory('${root.path}/render_prefs');
    TranslationBackup.write(dir, settings: settings, store: store);

    var restored = otherSettings();
    var store2 = TranslationStore('${root.path}/b.db');
    addTearDown(store2.close);
    TranslationBackup.read(dir, settings: restored, store: store2);
    expect(restored.orientation, TranslationOrientation.horizontal);
    expect(restored.letteringMode, TranslationLetteringMode.cover);

    // Older backup without these fields keeps defaults.
    var legacy = TranslationSettings(File('${root.path}/legacy/settings.json'));
    legacy.importJson({'target': 'ja'});
    expect(legacy.orientation, TranslationOrientation.followOriginal);
    expect(legacy.letteringMode, TranslationLetteringMode.erase);
    expect(legacy.parallelComics, 2);

    // parallelComics persists, clamps to 1..3, and survives backup/import.
    settings.setParallelComics(9);
    expect(settings.parallelComics, 3);
    settings.setParallelComics(0);
    expect(settings.parallelComics, 1);
    settings.setParallelComics(3);
    var dir2 = Directory('${root.path}/parallel_prefs');
    TranslationBackup.write(dir2, settings: settings, store: store);
    var restored2 = otherSettings();
    var store3 = TranslationStore('${root.path}/c.db');
    addTearDown(store3.close);
    TranslationBackup.read(dir2, settings: restored2, store: store3);
    expect(restored2.parallelComics, 3);
  });

  group('name glossary, tombstones, limits, and backup merge', () {
    test('filtering, tombstones, rename, clear, and limits', () {
      const comic = 'picacg@c1';
      // Filter checks: source 2..30 without spaces, translation 1..40, distinct,
      // and must appear in sourceLines (ignoring whitespace).
      final added = store.learnNames(
        comic,
        'zh',
        {
          'A': '一', // too short (1 char)
          'x' * 31: '太长', // too long
          'Alice': '', // empty translation
          'Bob': '长' * 41, // translation too long
          'Same': 'Same', // identical
          'Ghost': '幽灵', // not in sourceLines
          'Tanaka Taro': '田中太郎', // matches with space difference
          'Hanako': '花子',
        },
        sourceLines: const ['Hello TanakaTaro!', 'Where is Hanako?'],
      );
      expect(added, 2);
      final map = {
        for (var e in store.namesOf(comic, 'zh')) e.source: e.translation,
      };
      expect(map, {'Tanaka Taro': '田中太郎', 'Hanako': '花子'});

      // First translation sticks; model cannot overwrite an existing name.
      expect(store.learnNames(comic, 'zh', {'Hanako': '华子'}), 0);
      expect(
        store.namesOf(comic, 'zh').firstWhere((e) => e.source == 'Hanako').translation,
        '花子',
      );

      // Tombstone hides the entry and blocks model re-learning.
      store.removeName(comic, 'zh', 'Hanako');
      expect(store.namesOf(comic, 'zh').map((e) => e.source), ['Tanaka Taro']);
      expect(store.learnNames(comic, 'zh', {'Hanako': '花子'}), 0);

      // Rename source = tombstone old + insert new with edited=1.
      store.setName(comic, 'zh', 'Taro', '太郎', oldSource: 'Tanaka Taro');
      expect(store.namesOf(comic, 'zh').map((e) => e.source), ['Taro']);
      expect(store.namesOf(comic, 'zh').single.edited, isTrue);
      expect(store.learnNames(comic, 'zh', {'Tanaka Taro': '田中太郎'}), 0);

      // clear() removes pages and auto-learned names but preserves edited ones
      // and tombstones.
      store.learnNames(comic, 'zh', {'AutoName': '自动名'});
      store.clear();
      expect(store.count, 0);
      expect(store.namesOf(comic, 'zh').map((e) => e.source), ['Taro']);
      expect(store.learnNames(comic, 'zh', {'Hanako': '花子'}), 0);

      // Per-comic cap of 200 entries.
      final bulk = {
        for (var i = 0; i < 250; i++) 'Char$i': '角色$i',
      };
      store.learnNames('picacg@cap', 'zh', bulk);
      expect(store.namesOf('picacg@cap', 'zh'),
          hasLength(TranslationStore.maxNamesPerComic));

      // selectNames returns only names appearing in lines, longest first, max 40.
      final many = [
        for (var i = 0; i < 50; i++)
          NameEntry(
            source: 'N${'x' * (i + 1)}',
            translation: '名$i',
            edited: false,
            time: 1,
          ),
      ];
      final picked = TranslationStore.selectNames(
        many,
        [for (var e in many) e.source],
      );
      expect(picked, hasLength(TranslationStore.maxNamesPerRequest));
      // Longest names are selected before the shortest.
      expect(picked.containsKey(many.last.source), isTrue);
      expect(picked.containsKey(many.first.source), isFalse);
    });

    test('previousFrom takes up to 6 trailing lines within 300 chars', () {
      TranslatedBlock mk(String src, String dst) => TranslatedBlock(
            rect: const PixelRect(0, 0, 10, 10),
            lineRects: const [PixelRect(0, 0, 10, 10)],
            original: src,
            translation: dst,
            vertical: false,
            background: 0xFFFFFF,
            foreground: 0,
          );

      expect(TranslationStore.previousFrom(null), isEmpty);
      final page = StoredPage(100, 100, [
        for (var i = 0; i < 8; i++) mk('src$i', '译$i'),
      ]);
      final prev = TranslationStore.previousFrom(page);
      expect(prev, hasLength(6));
      expect(prev.first, ('src2', '译2'));
      expect(prev.last, ('src7', '译7'));

      // Character cap of 300.
      final longPage = StoredPage(100, 100, [
        mk('a' * 60, '甲' * 60), // 120 chars
        mk('b' * 60, '乙' * 60), // 120 chars
        mk('c' * 60, '丙' * 60), // 120 chars
      ]);
      final capped = TranslationStore.previousFrom(longPage);
      expect(capped, hasLength(2)); // 240 <= 300, adding 3rd would be 360
      expect(capped.first.$1, 'b' * 60);
    });

    test('imports legacy backup without names table and merges names by edited then time',
        () {
      // Legacy backup DB containing only the `pages` table.
      final legacyPath = '${root.path}/legacy_backup.db';
      final db = sqlite3.open(legacyPath);
      db.execute('''
        CREATE TABLE pages (
          key TEXT PRIMARY KEY NOT NULL,
          width INTEGER NOT NULL,
          height INTEGER NOT NULL,
          blocks TEXT NOT NULL,
          time INTEGER NOT NULL
        )
      ''');
      db.execute(
        'INSERT INTO pages VALUES (?, 50, 60, ?, 9999999999999)',
        ['legacy-page', '[]'],
      );
      db.dispose();

      final target = TranslationStore('${root.path}/merge.db');
      addTearDown(target.close);
      expect(target.importFrom(legacyPath), 1);
      expect(target.get('legacy-page')?.width, 50);

      // Merge priority: edited beats auto; same edited level keeps newer time.
      final src = TranslationStore('${root.path}/src.db');
      addTearDown(src.close);
      // Case 1: local edited (older) vs incoming auto (newer) -> local wins.
      target.setName('c', 'zh', 'Hero', '本地编辑', now: 100);
      src.learnNames('c', 'zh', {'Hero': '自动译名'}, now: 500);

      // Case 2: local auto (newer) vs incoming edited (older) -> incoming wins.
      target.learnNames('c', 'zh', {'Villain': '本地自动'}, now: 500);
      src.setName('c', 'zh', 'Villain', '远端编辑', now: 100);

      // Case 3: both edited -> newer time wins.
      target.setName('c', 'zh', 'Boss', '旧编辑', now: 100);
      src.setName('c', 'zh', 'Boss', '新编辑', now: 200);

      // Case 4: both auto -> newer time wins.
      target.learnNames('c', 'zh', {'Sidekick': '新自动'}, now: 300);
      src.learnNames('c', 'zh', {'Sidekick': '旧自动'}, now: 100);

      // Case 5: incoming tombstone (edited=1) beats local auto.
      target.learnNames('c', 'zh', {'Deleted': '自动'}, now: 500);
      src.removeName('c', 'zh', 'Deleted', now: 100);

      final exported = '${root.path}/src_export.db';
      src.exportTo(exported);
      target.importFrom(exported);

      final result = {
        for (var e in target.namesOf('c', 'zh')) e.source: e.translation,
      };
      expect(result, {
        'Hero': '本地编辑',
        'Villain': '远端编辑',
        'Boss': '新编辑',
        'Sidekick': '新自动',
      });
      // Tombstone survived merge.
      expect(target.learnNames('c', 'zh', {'Deleted': '再学'}), 0);
    });
  });
}
