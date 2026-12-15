import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/foundation/page_translation/translation_backup.dart';
import 'package:pica_comic/foundation/page_translation/translation_settings.dart';
import 'package:pica_comic/foundation/page_translation/translation_store.dart';
import 'package:pica_comic/foundation/page_translation/translator.dart';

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
  });
}
