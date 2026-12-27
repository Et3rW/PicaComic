import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:pica_comic/foundation/app.dart';

import 'translator.dart';

/// Direction of typeset translations on the page.
enum TranslationOrientation {
  /// Follow the original text's direction (vertical CJK stays vertical).
  followOriginal('auto'),

  /// Always lay out horizontally.
  horizontal('horizontal');

  const TranslationOrientation(this.token);

  /// Stored in settings and render cache keys; never rename.
  final String token;

  static TranslationOrientation fromToken(Object? token) =>
      values.firstWhere((v) => v.token == token, orElse: () => followOriginal);
}

/// How original lettering is removed and translations are placed on the page.
enum TranslationLetteringMode {
  /// Erase original strokes, fit to bubble shape, and typeset cleanly.
  erase('erase'),

  /// Legacy mode: cover each block with a solid background plate.
  cover('cover');

  const TranslationLetteringMode(this.token);

  /// Stored in settings and render cache keys; never rename.
  final String token;

  static TranslationLetteringMode fromToken(Object? token) =>
      values.firstWhere((v) => v.token == token, orElse: () => erase);
}

/// Page translation settings, kept in their own file
/// (`page_translation.json` in the app's data directory).
///
/// They are not part of the app settings: the file holds API keys. A data
/// export takes them along, a WebDAV sync only without the keys (see
/// TranslationBackup).
class TranslationSettings extends ChangeNotifier {
  TranslationSettings(this._file) {
    _load();
  }

  final File _file;

  static TranslationSettings? _instance;

  /// Created on first use, from the app's data directory.
  static TranslationSettings get instance => _instance ??=
      TranslationSettings(File('${App.dataPath}/page_translation.json'));

  /// Tests install their own.
  @visibleForTesting
  static set instance(TranslationSettings value) => _instance = value;

  var _targetCode = 'zh';
  var _orientation = TranslationOrientation.followOriginal;
  var _letteringMode = TranslationLetteringMode.erase;
  var _parallelComics = 2;
  var _providers = <TranslatorProvider>[];
  String? _activeId;
  var _prompt = '';

  TargetLanguage get target => TargetLanguage.of(_targetCode);

  TranslationOrientation get orientation => _orientation;

  TranslationLetteringMode get letteringMode => _letteringMode;

  /// Number of comics translated concurrently by the whole-comic queue (1–3).
  int get parallelComics => _parallelComics;

  List<TranslatorProvider> get providers => List.unmodifiable(_providers);

  /// The service in use: the chosen one, or the first if that was removed.
  TranslatorProvider? get activeProvider =>
      _providers.where((p) => p.id == _activeId).firstOrNull ??
      _providers.firstOrNull;

  /// Whether [value] is blank or matches the current or legacy built-in prompt.
  static bool _isBuiltInPrompt(String value) {
    var trimmed = value.trim();
    return trimmed.isEmpty ||
        trimmed == builtInTranslationPrompt.trim() ||
        trimmed == legacyBuiltInTranslationPrompt.trim();
  }

  /// The user's own system message, or '' when the built-in one is used.
  String get customPrompt => _isBuiltInPrompt(_prompt) ? '' : _prompt;

  /// The system message sent to models.
  String get prompt =>
      _isBuiltInPrompt(_prompt) ? builtInTranslationPrompt : _prompt;

  /// Whether the active prompt speaks the multi-page `pages`/`names` format.
  bool get promptSupportsPages => Translator.promptSupportsPages(prompt);

  /// Whether the active service and prompt can use the character name glossary.
  bool get canUseNames =>
      (activeProvider?.kind.usesModel ?? false) && promptSupportsPages;

  void _load() {
    try {
      if (!_file.existsSync()) return;
      var json = jsonDecode(_file.readAsStringSync());
      if (json is! Map) return;
      _targetCode = TargetLanguage.of(json['target'] as String?).code;
      _orientation = TranslationOrientation.fromToken(json['orientation']);
      _letteringMode = TranslationLetteringMode.fromToken(json['lettering']);
      if (json['parallelComics'] is int) {
        _parallelComics = (json['parallelComics'] as int).clamp(1, 3);
      }
      _providers = [
        if (json['providers'] is List)
          for (var item in json['providers'] as List)
            if (TranslatorProvider.fromJson(item) case var provider?) provider,
      ];
      _activeId = json['active'] as String?;
      var rawPrompt = json['prompt'] is String ? json['prompt'] as String : '';
      _prompt = _isBuiltInPrompt(rawPrompt) ? '' : rawPrompt.trim();
      _dropKeylessCopies();
    } catch (_) {
      // A damaged file is treated as no settings.
    }
  }

  /// Everything as stored. Without [keys], the services' API keys are left
  /// out, for copies kept on a server.
  Map<String, dynamic> toJson({bool keys = true}) => {
        'target': _targetCode,
        'orientation': _orientation.token,
        'lettering': _letteringMode.token,
        'parallelComics': _parallelComics,
        'providers': [
          for (var provider in _providers)
            (keys ? provider : provider.copyWith(key: '')).toJson(),
        ],
        'active': _activeId,
        'prompt': _prompt,
      };

  /// For each of [incoming], where it is in the list: the entry with its id,
  /// or else the same service added separately on another device (ids are
  /// creation times, so they differ between devices). Each entry here is
  /// taken by one at most, ids first, so two copies of one service (two
  /// keys, say) stay two. Unmatched ones are left out of the result.
  Map<int, int> _match(List<TranslatorProvider> incoming) {
    var result = <int, int>{};
    var taken = <int>{};
    for (var i = 0; i < incoming.length; i++) {
      var index = _providers.indexWhere((p) => p.id == incoming[i].id);
      if (index >= 0 && taken.add(index)) result[i] = index;
    }
    // Copies with a key first: a keyless copy of the same service (left by
    // older imports) must not take the entry here that the keyed one should
    // update.
    var order = [
      for (var i = 0; i < incoming.length; i++)
        if (incoming[i].key.trim().isNotEmpty) i,
      for (var i = 0; i < incoming.length; i++)
        if (incoming[i].key.trim().isEmpty) i,
    ];
    for (var i in order) {
      if (result.containsKey(i)) continue;
      for (var index = 0; index < _providers.length; index++) {
        if (!taken.contains(index) &&
            _providers[index].sameService(incoming[i])) {
          taken.add(index);
          result[i] = index;
          break;
        }
      }
    }
    return result;
  }

  static List<TranslatorProvider> _providersIn(Map json) => [
        if (json['providers'] is List)
          for (var item in json['providers'] as List)
            if (TranslatorProvider.fromJson(item) case var p?) p,
      ];

  /// A service without its key: a copy left by an import, which would fail
  /// with 401. Google needs none, nor does a model served on this machine
  /// or the local network (Ollama, LM Studio).
  static bool _lacksKey(TranslatorProvider p) =>
      p.kind != TranslatorKind.google &&
      p.key.trim().isEmpty &&
      !(p.kind == TranslatorKind.openai && _isLocal(p.url));

  static bool _isLocal(String url) {
    var host = Uri.tryParse(url.trim())?.host.toLowerCase() ?? '';
    if (host == 'localhost' || host == '::1' || host.endsWith('.local')) {
      return true;
    }
    var parts = host.split('.').map(int.tryParse).toList();
    if (parts.length != 4 || parts.contains(null)) return false;
    var a = parts[0]!, b = parts[1]!;
    return a == 127 ||
        a == 10 ||
        (a == 192 && b == 168) ||
        (a == 172 && b >= 16 && b <= 31);
  }

  /// Removes services that are a keyless copy of another entry with a key,
  /// left behind by imports from before services were matched this way.
  void _dropKeylessCopies() {
    _providers.removeWhere((copy) {
      if (!_lacksKey(copy)) return false;
      var keyed = _providers
          .where((p) => p.id != copy.id && !_lacksKey(p) && p.sameService(copy))
          .firstOrNull;
      if (keyed == null) return false;
      if (_activeId == copy.id) _activeId = keyed.id;
      return true;
    });
  }

  /// Takes on settings from a backup written by [toJson]. When [importSettings]
  /// is true, target, prompt, active provider, and provider configs are taken
  /// on (with keys only when [importKeys] is also true; a service saved without
  /// its key keeps the key it has here). When only [importKeys] is true, only
  /// non-empty API keys of matching providers are updated.
  void importJson(
    Object? json, {
    bool importSettings = true,
    bool importKeys = true,
  }) {
    if (json is! Map || (!importSettings && !importKeys)) return;
    if (importSettings) {
      if (json['target'] is String) {
        _targetCode = TargetLanguage.of(json['target'] as String).code;
      }
      if (json['orientation'] is String) {
        _orientation = TranslationOrientation.fromToken(json['orientation']);
      }
      if (json['lettering'] is String) {
        _letteringMode = TranslationLetteringMode.fromToken(json['lettering']);
      }
      if (json['parallelComics'] is int) {
        _parallelComics = (json['parallelComics'] as int).clamp(1, 3);
      }
      if (json['prompt'] is String) {
        var rawPrompt = json['prompt'] as String;
        _prompt = _isBuiltInPrompt(rawPrompt) ? '' : rawPrompt.trim();
      }
      // The service in use here before this import: with none, the backup's
      // own choice stands, whatever order its services come in.
      var current = activeProvider;
      // Ids of the backup's services that are known here under another id.
      var localIds = <String, String>{};
      var incoming = _providersIn(json);
      // Matched against the entries from before this import only.
      var matches = _match(incoming);
      for (var i = 0; i < incoming.length; i++) {
        var provider = incoming[i];
        if (!importKeys) {
          provider = provider.copyWith(key: '');
        }
        var index = matches[i];
        if (index == null) {
          _providers.add(provider);
          continue;
        }
        var local = _providers[index];
        localIds[provider.id] = local.id;
        if (provider.key.isEmpty) {
          provider = provider.copyWith(key: local.key);
        }
        _providers[index] = provider.withId(local.id);
      }
      var active = json['active'];
      if (active is String) {
        var next = _providers
            .where((p) => p.id == (localIds[active] ?? active))
            .firstOrNull;
        // A keyless copy stands for the same service with its key here.
        if (next != null && _lacksKey(next)) {
          var target = next;
          next = _providers
                  .where((p) => !_lacksKey(p) && p.sameService(target))
                  .firstOrNull ??
              next;
        }
        // Never trade a service that has its key for a copy without one.
        if (current != null) {
          current = _providers.where((p) => p.id == current!.id).firstOrNull;
        }
        if (next != null &&
            !(_lacksKey(next) && current != null && !_lacksKey(current))) {
          _activeId = next.id;
        }
      }
      _dropKeylessCopies();
    } else if (importKeys) {
      // Copies without a key would take the entries here that a copy with
      // one should reach.
      var incoming =
          _providersIn(json).where((p) => p.key.isNotEmpty).toList();
      var matches = _match(incoming);
      for (var i = 0; i < incoming.length; i++) {
        var index = matches[i];
        if (index == null) continue;
        _providers[index] = _providers[index].copyWith(key: incoming[i].key);
      }
      _dropKeylessCopies();
    }
    _save();
  }

  void _save() {
    _file.parent.createSync(recursive: true);
    _file.writeAsStringSync(jsonEncode(toJson()));
    notifyListeners();
  }

  void setTarget(String code) {
    _targetCode = TargetLanguage.of(code).code;
    _save();
  }

  void setOrientation(TranslationOrientation value) {
    if (_orientation == value) return;
    _orientation = value;
    _save();
  }

  void setLetteringMode(TranslationLetteringMode value) {
    if (_letteringMode == value) return;
    _letteringMode = value;
    _save();
  }

  void setParallelComics(int value) {
    var clamped = value.clamp(1, 3);
    if (_parallelComics == clamped) return;
    _parallelComics = clamped;
    _save();
  }

  /// Stores [value] as the system message; blank or the built-in text goes
  /// back to following the built-in one.
  void setPrompt(String value) {
    _prompt = _isBuiltInPrompt(value) ? '' : value.trim();
    _save();
  }

  /// Adds [provider], or replaces the entry with the same id. The first
  /// service added becomes the active one.
  void saveProvider(TranslatorProvider provider) {
    var index = _providers.indexWhere((p) => p.id == provider.id);
    if (index < 0) {
      _providers.add(provider);
    } else {
      _providers[index] = provider;
    }
    _activeId ??= provider.id;
    _save();
  }

  void removeProvider(String id) {
    _providers.removeWhere((p) => p.id == id);
    if (_activeId == id) _activeId = _providers.firstOrNull?.id;
    _save();
  }

  void setActive(String id) {
    if (_providers.any((p) => p.id == id)) {
      _activeId = id;
      _save();
    }
  }
}
