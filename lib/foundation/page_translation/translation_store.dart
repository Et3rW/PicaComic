import 'dart:convert';

import 'package:sqlite3/sqlite3.dart';

import 'page_renderer.dart';

/// The text result of one translated page.
class StoredPage {
  StoredPage(this.width, this.height, this.blocks);

  /// Size of the page the block rectangles refer to.
  final int width;
  final int height;

  /// Empty when the page has no text worth translating.
  final List<TranslatedBlock> blocks;
}

/// One character/term name mapping kept for a comic and target language.
class NameEntry {
  const NameEntry({
    required this.source,
    required this.translation,
    required this.edited,
    required this.time,
  });

  final String source;
  final String translation;

  /// True when the user added or edited this entry.
  final bool edited;

  /// Milliseconds since epoch when last written.
  final int time;
}

/// Keeps what was recognized and translated on each page, so a page is paid
/// for once: the rendered image is only a cache and can be drawn again from
/// this. Nothing here expires; the user clears it in settings.
class TranslationStore {
  /// Maximum auto-learned names kept per comic and target language.
  static const maxNamesPerComic = 200;

  /// Maximum matching names included in a single translation request.
  static const maxNamesPerRequest = 40;

  /// Maximum previous-page lines and combined characters sent for context.
  static const maxPreviousLines = 6;
  static const maxPreviousChars = 300;

  static final _whitespace = RegExp(r'\s+');

  TranslationStore(String path) : _db = sqlite3.open(path) {
    _db.execute('''
      CREATE TABLE IF NOT EXISTS pages (
        key TEXT PRIMARY KEY NOT NULL,
        width INTEGER NOT NULL,
        height INTEGER NOT NULL,
        blocks TEXT NOT NULL,
        time INTEGER NOT NULL
      )
    ''');
    _db.execute('''
      CREATE TABLE IF NOT EXISTS names (
        comic TEXT NOT NULL,
        target TEXT NOT NULL,
        source TEXT NOT NULL,
        translation TEXT NOT NULL,
        edited INTEGER NOT NULL,
        time INTEGER NOT NULL,
        PRIMARY KEY (comic, target, source)
      )
    ''');
  }

  final Database _db;

  StoredPage? get(String key) {
    var rows = _db.select(
        'SELECT width, height, blocks FROM pages WHERE key = ?', [key]);
    if (rows.isEmpty) return null;
    var row = rows.first;
    try {
      return StoredPage(row['width'] as int, row['height'] as int, [
        for (var block in jsonDecode(row['blocks'] as String) as List)
          TranslatedBlock.fromJson(block as Map),
      ]);
    } catch (_) {
      // Written by a version with another format: translate again.
      remove(key);
      return null;
    }
  }

  void put(String key, StoredPage page) {
    _db.execute(
      'INSERT OR REPLACE INTO pages (key, width, height, blocks, time) '
      'VALUES (?, ?, ?, ?, ?)',
      [
        key,
        page.width,
        page.height,
        jsonEncode([for (var block in page.blocks) block.toJson()]),
        DateTime.now().millisecondsSinceEpoch,
      ],
    );
  }

  void remove(String key) =>
      _db.execute('DELETE FROM pages WHERE key = ?', [key]);

  int get count =>
      _db.select('SELECT COUNT(*) AS n FROM pages').first['n'] as int;

  /// Total rows in `names` (including user tombstones), used to decide whether
  /// the database has data worth backing up.
  int get nameCount =>
      _db.select('SELECT COUNT(*) AS n FROM names').first['n'] as int;

  /// Drops all stored pages and auto-learned names, keeping user edits and
  /// deletions.
  void clear() {
    _db.execute('DELETE FROM pages');
    _db.execute('DELETE FROM names WHERE edited = 0');
  }

  // ---------------------------------------------------------------- names

  static String _noSpace(String text) => text.replaceAll(_whitespace, '');

  /// Keeps only entries that satisfy the glossary criteria: source without
  /// whitespace is 2–30 chars, translation is non-empty and ≤40 chars, the two
  /// differ, and (when [sourceLines] is given) the source appears in the batch.
  static Map<String, String> filterLearnedNames(
    Map<String, String> incoming, {
    Iterable<String>? sourceLines,
  }) {
    var joined = sourceLines == null
        ? null
        : [for (var line in sourceLines) _noSpace(line)].join('\n');
    var result = <String, String>{};
    for (var entry in incoming.entries) {
      var source = entry.key.trim();
      var translation = entry.value.trim();
      var compactSource = _noSpace(source);
      var compactLen = compactSource.runes.length;
      if (compactLen < 2 || compactLen > 30) continue;
      var transLen = translation.runes.length;
      if (transLen == 0 || transLen > 40) continue;
      if (source == translation || compactSource == _noSpace(translation)) {
        continue;
      }
      if (joined != null && !joined.contains(compactSource)) continue;
      result[source] = translation;
    }
    return result;
  }

  /// Picks names from [entries] whose source appears in [lines] (ignoring
  /// whitespace), longest source first, up to [limit].
  static Map<String, String> selectNames(
    Iterable<NameEntry> entries,
    Iterable<String> lines, {
    int limit = maxNamesPerRequest,
  }) {
    var joined = [for (var line in lines) _noSpace(line)].join('\n');
    var matched = <NameEntry>[];
    for (var entry in entries) {
      var compact = _noSpace(entry.source);
      if (compact.isNotEmpty && joined.contains(compact)) {
        matched.add(entry);
      }
    }
    matched.sort((a, b) =>
        _noSpace(b.source).runes.length.compareTo(_noSpace(a.source).runes.length));
    return {
      for (var entry in matched.take(limit)) entry.source: entry.translation,
    };
  }

  /// Extracts the trailing lines from [page] to send as previous-page context,
  /// bounded by [maxLines] and [maxChars] (original + translation combined).
  static List<(String, String)> previousFrom(
    StoredPage? page, {
    int maxLines = maxPreviousLines,
    int maxChars = maxPreviousChars,
  }) {
    if (page == null || page.blocks.isEmpty) return const [];
    var picked = <(String, String)>[];
    var chars = 0;
    for (var i = page.blocks.length - 1;
        i >= 0 && picked.length < maxLines;
        i--) {
      var block = page.blocks[i];
      var len = block.original.runes.length + block.translation.runes.length;
      if (chars + len > maxChars) break;
      chars += len;
      picked.add((block.original, block.translation));
    }
    return picked.reversed.toList();
  }

  /// Visible (non-deleted) names for [comic] and [target] language code.
  List<NameEntry> namesOf(String comic, String target) {
    var rows = _db.select(
      'SELECT source, translation, edited, time FROM names '
      'WHERE comic = ? AND target = ? AND NOT (edited = 1 AND translation = \'\') '
      'ORDER BY edited DESC, time DESC, source ASC',
      [comic, target],
    );
    return [
      for (var row in rows)
        NameEntry(
          source: row['source'] as String,
          translation: row['translation'] as String,
          edited: (row['edited'] as int) != 0,
          time: row['time'] as int,
        ),
    ];
  }

  int _activeNameCount(String comic, String target) => _db.select(
        'SELECT COUNT(*) AS n FROM names '
        'WHERE comic = ? AND target = ? AND NOT (edited = 1 AND translation = \'\')',
        [comic, target],
      ).first['n'] as int;

  /// Records auto-learned [names] for [comic] and [target] without overwriting
  /// existing entries or user tombstones, capped at [maxNamesPerComic].
  int learnNames(
    String comic,
    String target,
    Map<String, String> names, {
    Iterable<String>? sourceLines,
    int? now,
  }) {
    var filtered = filterLearnedNames(names, sourceLines: sourceLines);
    if (filtered.isEmpty) return 0;
    var existing = _activeNameCount(comic, target);
    if (existing >= maxNamesPerComic) return 0;
    var ts = now ?? DateTime.now().millisecondsSinceEpoch;
    var added = 0;
    for (var entry in filtered.entries) {
      if (existing + added >= maxNamesPerComic) break;
      _db.execute(
        'INSERT OR IGNORE INTO names '
        '(comic, target, source, translation, edited, time) '
        'VALUES (?, ?, ?, ?, 0, ?)',
        [comic, target, entry.key, entry.value, ts],
      );
      if (_db.getUpdatedRows() > 0) added++;
    }
    return added;
  }

  /// Adds or edits a user name mapping (`edited = 1`). When [oldSource] is
  /// provided and differs from [source], the old source is tombstoned first.
  void setName(
    String comic,
    String target,
    String source,
    String translation, {
    String? oldSource,
    int? now,
  }) {
    source = source.trim();
    translation = translation.trim();
    if (source.isEmpty || translation.isEmpty) return;
    var ts = now ?? DateTime.now().millisecondsSinceEpoch;
    if (oldSource != null && oldSource.trim() != source) {
      removeName(comic, target, oldSource.trim(), now: ts);
    }
    _db.execute(
      'INSERT OR REPLACE INTO names '
      '(comic, target, source, translation, edited, time) '
      'VALUES (?, ?, ?, ?, 1, ?)',
      [comic, target, source, translation, ts],
    );
  }

  /// Tombstones [source] (`translation = ''`, `edited = 1`) so it is hidden
  /// and cannot be auto-learned again.
  void removeName(String comic, String target, String source, {int? now}) {
    source = source.trim();
    if (source.isEmpty) return;
    var ts = now ?? DateTime.now().millisecondsSinceEpoch;
    _db.execute(
      'INSERT OR REPLACE INTO names '
      '(comic, target, source, translation, edited, time) '
      'VALUES (?, ?, ?, \'\', 1, ?)',
      [comic, target, source, ts],
    );
  }

  /// Writes a copy of every stored page to a new database at [path], for a
  /// backup. The copy is consistent even while pages are being added.
  void exportTo(String path) => _db.execute('VACUUM INTO ?', [path]);

  /// Adds the pages (and names, if present) of the database at [path], written
  /// by [exportTo]. A page stored here too keeps whichever translation is
  /// newer. Names prefer user-edited entries over auto-learned ones, then
  /// newer timestamps. Returns how many pages were added or replaced.
  int importFrom(String path) {
    _db.execute("ATTACH DATABASE ? AS backup", [path]);
    try {
      _db.execute('''
        INSERT INTO pages (key, width, height, blocks, time)
        SELECT key, width, height, blocks, time FROM backup.pages WHERE true
        ON CONFLICT(key) DO UPDATE SET
          width = excluded.width,
          height = excluded.height,
          blocks = excluded.blocks,
          time = excluded.time
        WHERE excluded.time > pages.time
      ''');
      var updatedPages = _db.getUpdatedRows();
      var hasNames = _db
          .select(
            "SELECT 1 FROM backup.sqlite_master "
            "WHERE type = 'table' AND name = 'names'",
          )
          .isNotEmpty;
      if (hasNames) {
        _db.execute('''
          INSERT INTO names (comic, target, source, translation, edited, time)
          SELECT comic, target, source, translation, edited, time
          FROM backup.names WHERE true
          ON CONFLICT(comic, target, source) DO UPDATE SET
            translation = excluded.translation,
            edited = excluded.edited,
            time = excluded.time
          WHERE excluded.edited > names.edited
             OR (excluded.edited = names.edited AND excluded.time > names.time)
        ''');
      }
      return updatedPages;
    } finally {
      _db.execute('DETACH DATABASE backup');
    }
  }

  void close() => _db.dispose();
}
