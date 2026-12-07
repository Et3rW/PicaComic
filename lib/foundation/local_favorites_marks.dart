part of 'local_favorites.dart';

enum ReadingState {
  unread(0, "未看"),
  reading(1, "在看"),
  finished(2, "看完");

  const ReadingState(this.code, this.labelKey);

  final int code;

  /// Chinese source string key for `.tl` translation.
  final String labelKey;

  static ReadingState fromCode(int? code) {
    return switch (code) {
      1 => ReadingState.reading,
      2 => ReadingState.finished,
      _ => ReadingState.unread,
    };
  }
}

class MarkLabel {
  const MarkLabel({
    required this.id,
    required this.name,
    required this.displayOrder,
  });

  final int id;
  final String name;
  final int displayOrder;

  @override
  bool operator ==(Object other) {
    return other is MarkLabel &&
        other.id == id &&
        other.name == name &&
        other.displayOrder == displayOrder;
  }

  @override
  int get hashCode => Object.hash(id, name, displayOrder);

  @override
  String toString() => 'MarkLabel(id: $id, name: $name, order: $displayOrder)';
}

class ComicMarks {
  const ComicMarks({
    required this.state,
    required this.labels,
  });

  static const empty = ComicMarks(
    state: ReadingState.unread,
    labels: <MarkLabel>[],
  );

  final ReadingState state;
  final List<MarkLabel> labels;

  bool get isEmpty => state == ReadingState.unread && labels.isEmpty;

  bool get isNotEmpty => !isEmpty;

  bool hasLabel(int labelId) => labels.any((l) => l.id == labelId);
}

class MarkFilter {
  const MarkFilter({
    this.state,
    this.labelIds = const <int>{},
  });

  /// Null matches every reading state.
  final ReadingState? state;

  /// A comic matches only if it has all selected labels.
  final Set<int> labelIds;

  bool get isActive => state != null || labelIds.isNotEmpty;

  bool matches(ComicMarks marks) {
    if (state != null && marks.state != state) {
      return false;
    }
    if (labelIds.isNotEmpty) {
      for (final id in labelIds) {
        if (!marks.hasLabel(id)) {
          return false;
        }
      }
    }
    return true;
  }

  MarkFilter copyWith({
    ReadingState? Function()? state,
    Set<int>? labelIds,
  }) {
    return MarkFilter(
      state: state != null ? state() : this.state,
      labelIds: labelIds ?? this.labelIds,
    );
  }

  MarkFilter sanitize(Set<int> existingLabelIds) {
    if (labelIds.isEmpty) return this;
    final valid = labelIds.intersection(existingLabelIds);
    if (valid.length == labelIds.length) return this;
    return MarkFilter(state: state, labelIds: valid);
  }

  @override
  bool operator ==(Object other) {
    return other is MarkFilter &&
        other.state == state &&
        const SetEquality<int>().equals(other.labelIds, labelIds);
  }

  @override
  int get hashCode =>
      Object.hash(state, const SetEquality<int>().hash(labelIds));
}

enum MarkedComicsSort {
  timeDesc("最近标记"),
  timeAsc("最早标记"),
  nameAsc("按名字 A-Z"),
  nameDesc("按名字 Z-A");

  const MarkedComicsSort(this.labelKey);

  final String labelKey;
}

class MarkedComicsFilter {
  const MarkedComicsFilter({
    this.states = const <ReadingState>{},
    this.labelIds = const <int>{},
  });

  /// Empty matches every reading state; non-empty matches ANY selected state (OR).
  final Set<ReadingState> states;

  /// Empty matches every comic; non-empty requires ALL selected labels (AND).
  final Set<int> labelIds;

  bool get isActive => states.isNotEmpty || labelIds.isNotEmpty;

  bool matches(ComicMarks marks) {
    if (states.isNotEmpty && !states.contains(marks.state)) {
      return false;
    }
    if (labelIds.isNotEmpty) {
      for (final id in labelIds) {
        if (!marks.hasLabel(id)) {
          return false;
        }
      }
    }
    return true;
  }

  MarkedComicsFilter copyWith({
    Set<ReadingState>? states,
    Set<int>? labelIds,
  }) {
    return MarkedComicsFilter(
      states: states ?? this.states,
      labelIds: labelIds ?? this.labelIds,
    );
  }

  MarkedComicsFilter sanitize(Set<int> existingLabelIds) {
    if (labelIds.isEmpty) return this;
    final valid = labelIds.intersection(existingLabelIds);
    if (valid.length == labelIds.length) return this;
    return MarkedComicsFilter(states: states, labelIds: valid);
  }

  @override
  bool operator ==(Object other) {
    return other is MarkedComicsFilter &&
        const SetEquality<ReadingState>().equals(other.states, states) &&
        const SetEquality<int>().equals(other.labelIds, labelIds);
  }

  @override
  int get hashCode => Object.hash(
        const SetEquality<ReadingState>().hash(states),
        const SetEquality<int>().hash(labelIds),
      );
}

class _MarkedComicInfo {
  const _MarkedComicInfo({
    required this.name,
    required this.author,
    required this.coverPath,
    required this.source,
    required this.updatedAt,
  });

  final String name;
  final String author;
  final String coverPath;
  final String source;
  final int updatedAt;
}

class MarkedComic {
  const MarkedComic({
    required this.target,
    required this.type,
    required this.marks,
    this.name = '',
    this.author = '',
    this.coverPath = '',
    this.source = '',
    this.updatedAt = 0,
  });

  final String target;
  final FavoriteType type;
  final ComicMarks marks;
  final String name;
  final String author;
  final String coverPath;
  final String source;

  /// Milliseconds since epoch when the comic's marks were last modified,
  /// or 0 when not recorded (e.g. migrated from an older database).
  final int updatedAt;

  bool get hasInfo => name.trim().isNotEmpty;

  /// Display title: comic name when available, otherwise its target ID.
  String get displayName => name.trim().isNotEmpty ? name : target;

  /// Display source name: stored source name when present, otherwise resolved
  /// from [type].
  String get displaySource {
    if (source.trim().isNotEmpty) {
      return source;
    }
    return type.displayName;
  }

  FavoriteItem toFavoriteItem() {
    return FavoriteItem(
      target: target,
      name: name,
      coverPath: coverPath,
      author: author,
      type: type,
      tags: const [],
    );
  }
}

/// Converts a [HistoryType] to the corresponding [FavoriteType].
/// Note that [HistoryType.nhentai] has code 5 whereas [FavoriteType.nhentai]
/// has code 6.
FavoriteType favoriteTypeFromHistoryType(HistoryType type) {
  return switch (type.value) {
    0 => FavoriteType.picacg,
    1 => FavoriteType.ehentai,
    2 => FavoriteType.jm,
    3 => FavoriteType.hitomi,
    4 => FavoriteType.htManga,
    5 => FavoriteType.nhentai,
    _ => FavoriteType(type.value),
  };
}

final _hitomiLinkIdRegex = RegExp(r"\d+(?=\.html)");

extension LocalFavoritesMarks on LocalFavoritesManager {
  void _createMarkTablesIfMissing(List<String> existingTables) {
    if (!existingTables.contains('comic_marks')) {
      _db.execute("""
        CREATE TABLE comic_marks (
          target TEXT NOT NULL,
          type INT NOT NULL,
          state INT NOT NULL,
          PRIMARY KEY (target, type)
        );
      """);
    }
    if (!existingTables.contains('mark_labels')) {
      _db.execute("""
        CREATE TABLE mark_labels (
          id INTEGER PRIMARY KEY,
          name TEXT NOT NULL UNIQUE,
          display_order INT NOT NULL DEFAULT 0
        );
      """);
    }
    if (!existingTables.contains('comic_mark_labels')) {
      _db.execute("""
        CREATE TABLE comic_mark_labels (
          target TEXT NOT NULL,
          type INT NOT NULL,
          label_id INT NOT NULL,
          PRIMARY KEY (target, type, label_id)
        );
      """);
    }
    if (!existingTables.contains('comic_mark_info')) {
      _db.execute("""
        CREATE TABLE comic_mark_info (
          target TEXT NOT NULL,
          type INT NOT NULL,
          name TEXT NOT NULL DEFAULT '',
          author TEXT NOT NULL DEFAULT '',
          cover_path TEXT NOT NULL DEFAULT '',
          source TEXT NOT NULL DEFAULT '',
          updated_at INT NOT NULL DEFAULT 0,
          PRIMARY KEY (target, type)
        );
      """);
    }
    _db.execute("""
      CREATE INDEX IF NOT EXISTS idx_comic_mark_labels_label_id
      ON comic_mark_labels (label_id);
    """);
  }

  void _invalidateMarksCache({bool notify = true}) {
    _marksCacheDirty = true;
    if (notify) {
      marksVersion.value++;
    }
  }

  void _ensureMarksCache() {
    if (!_marksCacheDirty) return;
    _marksCacheDirty = false;

    final labelRows = _db.select("""
      SELECT id, name, display_order
      FROM mark_labels
      ORDER BY display_order ASC, id ASC;
    """);
    final labels = <MarkLabel>[];
    final labelById = <int, MarkLabel>{};
    final labelRank = <int, int>{};
    for (var i = 0; i < labelRows.length; i++) {
      final row = labelRows[i];
      final label = MarkLabel(
        id: row["id"] as int,
        name: row["name"] as String,
        displayOrder: (row["display_order"] as int?) ?? 0,
      );
      labels.add(label);
      labelById[label.id] = label;
      labelRank[label.id] = i;
    }

    final states = <(String, int), ReadingState>{};
    final stateRows = _db.select("""
      SELECT target, type, state
      FROM comic_marks;
    """);
    for (final row in stateRows) {
      final state = ReadingState.fromCode(row["state"] as int?);
      if (state != ReadingState.unread) {
        states[(row["target"] as String, row["type"] as int)] = state;
      }
    }

    final comicLabelIds = <(String, int), List<int>>{};
    final labelCounts = <int, int>{};
    final linkRows = _db.select("""
      SELECT target, type, label_id
      FROM comic_mark_labels;
    """);
    for (final row in linkRows) {
      final labelId = row["label_id"] as int;
      if (!labelById.containsKey(labelId)) continue;
      final key = (row["target"] as String, row["type"] as int);
      (comicLabelIds[key] ??= <int>[]).add(labelId);
      labelCounts[labelId] = (labelCounts[labelId] ?? 0) + 1;
    }

    final marksByComic = <(String, int), ComicMarks>{};
    final allKeys = <(String, int)>{...states.keys, ...comicLabelIds.keys};
    for (final key in allKeys) {
      final ids = comicLabelIds[key];
      List<MarkLabel> comicLabels;
      if (ids == null || ids.isEmpty) {
        comicLabels = const <MarkLabel>[];
      } else {
        ids.sort((a, b) => (labelRank[a] ?? 0) - (labelRank[b] ?? 0));
        comicLabels = List<MarkLabel>.unmodifiable(
          ids.map((id) => labelById[id]!),
        );
      }
      marksByComic[key] = ComicMarks(
        state: states[key] ?? ReadingState.unread,
        labels: comicLabels,
      );
    }

    final markInfo = <(String, int), _MarkedComicInfo>{};
    final infoRows = _db.select("""
      SELECT target, type, name, author, cover_path, source, updated_at
      FROM comic_mark_info;
    """);
    for (final row in infoRows) {
      final key = (row["target"] as String, row["type"] as int);
      markInfo[key] = _MarkedComicInfo(
        name: (row["name"] as String?) ?? '',
        author: (row["author"] as String?) ?? '',
        coverPath: (row["cover_path"] as String?) ?? '',
        source: (row["source"] as String?) ?? '',
        updatedAt: (row["updated_at"] as int?) ?? 0,
      );
    }

    _cachedMarkLabels = List<MarkLabel>.unmodifiable(labels);
    _cachedComicMarks = marksByComic;
    _cachedLabelCounts = labelCounts;
    _cachedMarkInfo = markInfo;
  }

  ComicMarks getComicMarks(String target, FavoriteType type) {
    _ensureMarksCache();
    return _cachedComicMarks[(target, type.key)] ?? ComicMarks.empty;
  }

  ComicMarks getMarks(FavoriteItem comic) {
    return getComicMarks(comic.target, comic.type);
  }

  ReadingState getReadingState(String target, FavoriteType type) {
    return getComicMarks(target, type).state;
  }

  List<MarkLabel> getComicLabels(String target, FavoriteType type) {
    return getComicMarks(target, type).labels;
  }

  Map<(String, int), ComicMarks> getMarksForComics(
      Iterable<FavoriteItem> comics) {
    _ensureMarksCache();
    final result = <(String, int), ComicMarks>{};
    for (final comic in comics) {
      final key = (comic.target, comic.type.key);
      result[key] = _cachedComicMarks[key] ?? ComicMarks.empty;
    }
    return result;
  }

  static String _sourceNameForType(FavoriteType type) {
    final name = type.displayName;
    return name == "**Unknown**" ? '' : name;
  }

  bool _hasAnyMarkInDb(String target, int typeKey) {
    final hasState = _db.select("""
      SELECT 1 FROM comic_marks
      WHERE target = ? AND type = ? AND state != 0
      LIMIT 1;
    """, [target, typeKey]).isNotEmpty;
    if (hasState) return true;
    return _db.select("""
      SELECT 1 FROM comic_mark_labels cml
      INNER JOIN mark_labels ml ON ml.id = cml.label_id
      WHERE cml.target = ? AND cml.type = ?
      LIMIT 1;
    """, [target, typeKey]).isNotEmpty;
  }

  void _upsertMarkInfo(
    String target,
    FavoriteType type, {
    FavoriteItem? comic,
    int? updatedAt,
  }) {
    final name = comic?.name.trim() ?? '';
    final author = comic?.author.trim() ?? '';
    final coverPath = comic?.coverPath.trim() ?? '';
    final source = _sourceNameForType(type);
    final timestamp = updatedAt ?? DateTime.now().millisecondsSinceEpoch;
    _db.execute("""
      INSERT INTO comic_mark_info (
        target, type, name, author, cover_path, source, updated_at
      )
      VALUES (?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(target, type) DO UPDATE SET
        name = CASE WHEN excluded.name != '' THEN excluded.name ELSE comic_mark_info.name END,
        author = CASE WHEN excluded.author != '' THEN excluded.author ELSE comic_mark_info.author END,
        cover_path = CASE WHEN excluded.cover_path != '' THEN excluded.cover_path ELSE comic_mark_info.cover_path END,
        source = CASE WHEN excluded.source != '' THEN excluded.source ELSE comic_mark_info.source END,
        updated_at = excluded.updated_at;
    """, [target, type.key, name, author, coverPath, source, timestamp]);
  }

  void _deleteMarkInfo(String target, int typeKey) {
    _db.execute("""
      DELETE FROM comic_mark_info
      WHERE target = ? AND type = ?;
    """, [target, typeKey]);
  }

  void _cleanupOrphanMarkInfo() {
    _db.execute("""
      DELETE FROM comic_mark_info
      WHERE NOT EXISTS (
        SELECT 1 FROM comic_marks cm
        WHERE cm.target = comic_mark_info.target
          AND cm.type = comic_mark_info.type
          AND cm.state != 0
      ) AND NOT EXISTS (
        SELECT 1 FROM comic_mark_labels cml
        INNER JOIN mark_labels ml ON ml.id = cml.label_id
        WHERE cml.target = comic_mark_info.target
          AND cml.type = comic_mark_info.type
      );
    """);
  }

  void setReadingState(
    String target,
    FavoriteType type,
    ReadingState state, {
    FavoriteItem? comic,
    DateTime? now,
  }) {
    final timestamp = (now ?? DateTime.now()).millisecondsSinceEpoch;
    _runInTransaction(() {
      if (state == ReadingState.unread) {
        _db.execute("""
          DELETE FROM comic_marks
          WHERE target = ? AND type = ?;
        """, [target, type.key]);
        if (_hasAnyMarkInDb(target, type.key)) {
          _upsertMarkInfo(target, type, comic: comic, updatedAt: timestamp);
        } else {
          _deleteMarkInfo(target, type.key);
        }
      } else {
        _db.execute("""
          INSERT OR REPLACE INTO comic_marks (target, type, state)
          VALUES (?, ?, ?);
        """, [target, type.key, state.code]);
        _upsertMarkInfo(target, type, comic: comic, updatedAt: timestamp);
      }
    });
    _invalidateMarksCache();
    saveData();
  }

  void setReadingStateForComics(
    Iterable<FavoriteItem> comics,
    ReadingState state, {
    DateTime? now,
  }) {
    final list = comics.toList();
    if (list.isEmpty) return;
    final timestamp = (now ?? DateTime.now()).millisecondsSinceEpoch;
    _runInTransaction(() {
      if (state == ReadingState.unread) {
        final stmt = _db.prepare("""
          DELETE FROM comic_marks
          WHERE target = ? AND type = ?;
        """);
        try {
          for (final comic in list) {
            stmt.execute([comic.target, comic.type.key]);
            if (_hasAnyMarkInDb(comic.target, comic.type.key)) {
              _upsertMarkInfo(comic.target, comic.type,
                  comic: comic, updatedAt: timestamp);
            } else {
              _deleteMarkInfo(comic.target, comic.type.key);
            }
          }
        } finally {
          stmt.dispose();
        }
      } else {
        final stmt = _db.prepare("""
          INSERT OR REPLACE INTO comic_marks (target, type, state)
          VALUES (?, ?, ?);
        """);
        try {
          for (final comic in list) {
            stmt.execute([comic.target, comic.type.key, state.code]);
            _upsertMarkInfo(comic.target, comic.type,
                comic: comic, updatedAt: timestamp);
          }
        } finally {
          stmt.dispose();
        }
      }
    });
    _invalidateMarksCache();
    saveData();
  }

  void addLabelToComic(
    String target,
    FavoriteType type,
    int labelId, {
    FavoriteItem? comic,
    DateTime? now,
  }) {
    final timestamp = (now ?? DateTime.now()).millisecondsSinceEpoch;
    _runInTransaction(() {
      _db.execute("""
        INSERT OR IGNORE INTO comic_mark_labels (target, type, label_id)
        VALUES (?, ?, ?);
      """, [target, type.key, labelId]);
      _upsertMarkInfo(target, type, comic: comic, updatedAt: timestamp);
    });
    _invalidateMarksCache();
    saveData();
  }

  void removeLabelFromComic(
    String target,
    FavoriteType type,
    int labelId, {
    FavoriteItem? comic,
    DateTime? now,
  }) {
    final timestamp = (now ?? DateTime.now()).millisecondsSinceEpoch;
    _runInTransaction(() {
      _db.execute("""
        DELETE FROM comic_mark_labels
        WHERE target = ? AND type = ? AND label_id = ?;
      """, [target, type.key, labelId]);
      if (_hasAnyMarkInDb(target, type.key)) {
        _upsertMarkInfo(target, type, comic: comic, updatedAt: timestamp);
      } else {
        _deleteMarkInfo(target, type.key);
      }
    });
    _invalidateMarksCache();
    saveData();
  }

  void addLabelToComics(
    Iterable<FavoriteItem> comics,
    int labelId, {
    DateTime? now,
  }) {
    final list = comics.toList();
    if (list.isEmpty) return;
    final timestamp = (now ?? DateTime.now()).millisecondsSinceEpoch;
    _runInTransaction(() {
      final stmt = _db.prepare("""
        INSERT OR IGNORE INTO comic_mark_labels (target, type, label_id)
        VALUES (?, ?, ?);
      """);
      try {
        for (final comic in list) {
          stmt.execute([comic.target, comic.type.key, labelId]);
          _upsertMarkInfo(comic.target, comic.type,
              comic: comic, updatedAt: timestamp);
        }
      } finally {
        stmt.dispose();
      }
    });
    _invalidateMarksCache();
    saveData();
  }

  void removeLabelFromComics(
    Iterable<FavoriteItem> comics,
    int labelId, {
    DateTime? now,
  }) {
    final list = comics.toList();
    if (list.isEmpty) return;
    final timestamp = (now ?? DateTime.now()).millisecondsSinceEpoch;
    _runInTransaction(() {
      final stmt = _db.prepare("""
        DELETE FROM comic_mark_labels
        WHERE target = ? AND type = ? AND label_id = ?;
      """);
      try {
        for (final comic in list) {
          stmt.execute([comic.target, comic.type.key, labelId]);
          if (_hasAnyMarkInDb(comic.target, comic.type.key)) {
            _upsertMarkInfo(comic.target, comic.type,
                comic: comic, updatedAt: timestamp);
          } else {
            _deleteMarkInfo(comic.target, comic.type.key);
          }
        }
      } finally {
        stmt.dispose();
      }
    });
    _invalidateMarksCache();
    saveData();
  }

  void clearComicMarks(String target, FavoriteType type) {
    _runInTransaction(() {
      _db.execute("""
        DELETE FROM comic_marks
        WHERE target = ? AND type = ?;
      """, [target, type.key]);
      _db.execute("""
        DELETE FROM comic_mark_labels
        WHERE target = ? AND type = ?;
      """, [target, type.key]);
      _deleteMarkInfo(target, type.key);
    });
    _invalidateMarksCache();
    saveData();
  }

  /// Updates stored comic metadata if the comic is currently marked,
  /// without modifying its mark timestamp (`updated_at`).
  bool refreshMarkInfoIfMarked(FavoriteItem comic, {bool save = true}) {
    if (!_dbOpen) return false;
    _ensureMarksCache();
    final key = (comic.target, comic.type.key);
    final marks = _cachedComicMarks[key];
    if (marks == null || marks.isEmpty) {
      return false;
    }

    final existing = _cachedMarkInfo[key];
    final nextName = comic.name.trim();
    final nextAuthor = comic.author.trim();
    final nextCover = comic.coverPath.trim();
    final nextSource = _sourceNameForType(comic.type);

    final mergedName = nextName.isNotEmpty ? nextName : (existing?.name ?? '');
    final mergedAuthor =
        nextAuthor.isNotEmpty ? nextAuthor : (existing?.author ?? '');
    final mergedCover =
        nextCover.isNotEmpty ? nextCover : (existing?.coverPath ?? '');
    final mergedSource =
        nextSource.isNotEmpty ? nextSource : (existing?.source ?? '');

    if (existing != null &&
        existing.name == mergedName &&
        existing.author == mergedAuthor &&
        existing.coverPath == mergedCover &&
        existing.source == mergedSource) {
      return false;
    }

    _db.execute("""
      INSERT INTO comic_mark_info (
        target, type, name, author, cover_path, source, updated_at
      )
      VALUES (?, ?, ?, ?, ?, ?, 0)
      ON CONFLICT(target, type) DO UPDATE SET
        name = CASE WHEN excluded.name != '' THEN excluded.name ELSE comic_mark_info.name END,
        author = CASE WHEN excluded.author != '' THEN excluded.author ELSE comic_mark_info.author END,
        cover_path = CASE WHEN excluded.cover_path != '' THEN excluded.cover_path ELSE comic_mark_info.cover_path END,
        source = CASE WHEN excluded.source != '' THEN excluded.source ELSE comic_mark_info.source END;
    """, [
      comic.target,
      comic.type.key,
      mergedName,
      mergedAuthor,
      mergedCover,
      mergedSource,
    ]);
    _invalidateMarksCache();
    if (save) {
      saveData();
    }
    return true;
  }

  /// Backfills missing comic metadata (name, author, cover, source) for marked
  /// comics from local favorites and reading history.
  int backfillMarkedComicsInfo({
    Iterable<History>? histories,
    bool save = true,
  }) {
    if (!_dbOpen) return 0;
    _ensureMarksCache();
    if (_cachedComicMarks.isEmpty) return 0;

    final missingKeys = <(String, int)>{};
    for (final key in _cachedComicMarks.keys) {
      final info = _cachedMarkInfo[key];
      if (info == null || info.name.isEmpty || info.coverPath.isEmpty) {
        missingKeys.add(key);
      }
    }
    if (missingKeys.isEmpty) return 0;

    final resolved = <(String, int), _MarkedComicInfo>{};

    // 1. Match from local favorites folders.
    for (final folder in folderNames) {
      if (missingKeys.isEmpty) break;
      final rows = _db.select("""
        SELECT target, type, name, author, cover_path
        FROM "$folder";
      """);
      for (final row in rows) {
        final key = (row["target"] as String, row["type"] as int);
        if (!missingKeys.contains(key)) continue;
        final name = ((row["name"] as String?) ?? '').trim();
        final author = ((row["author"] as String?) ?? '').trim();
        final coverPath = ((row["cover_path"] as String?) ?? '').trim();
        final source = _sourceNameForType(FavoriteType(key.$2));
        if (name.isEmpty && coverPath.isEmpty && author.isEmpty) continue;
        final prev = resolved[key];
        resolved[key] = _MarkedComicInfo(
          name: name.isNotEmpty ? name : (prev?.name ?? ''),
          author: author.isNotEmpty ? author : (prev?.author ?? ''),
          coverPath: coverPath.isNotEmpty ? coverPath : (prev?.coverPath ?? ''),
          source: source.isNotEmpty ? source : (prev?.source ?? ''),
          updatedAt: 0,
        );
        if (resolved[key]!.name.isNotEmpty &&
            resolved[key]!.coverPath.isNotEmpty) {
          missingKeys.remove(key);
        }
      }
    }

    // 2. Match remaining from reading history.
    if (missingKeys.isNotEmpty) {
      final historyList = histories ??
          (HistoryManager().isInitialized
              ? HistoryManager().getAll()
              : const <History>[]);
      final historyByKey = <(String, int), History>{};
      for (final h in historyList) {
        final favType = favoriteTypeFromHistoryType(h.type);
        historyByKey.putIfAbsent((h.target, favType.key), () => h);
      }
      if (historyByKey.isNotEmpty) {
        for (final key in missingKeys.toList()) {
          History? match = historyByKey[key];
          if (match == null && key.$2 == FavoriteType.hitomi.key) {
            final hitomiId = _hitomiLinkIdRegex.firstMatch(key.$1)?[0];
            if (hitomiId != null) {
              match = historyByKey[(hitomiId, FavoriteType.hitomi.key)];
            }
          }
          if (match == null) continue;
          final name = match.title.trim();
          final author = match.subtitle.trim();
          final rawCover = match.cover.trim();
          final coverPath = rawCover.isNotEmpty
              ? rawCover
              : (match.type == HistoryType.jmComic
                  ? getJmCoverUrl(match.target)
                  : '');
          final source = _sourceNameForType(FavoriteType(key.$2));
          if (name.isEmpty && coverPath.isEmpty && author.isEmpty) continue;
          final prev = resolved[key];
          resolved[key] = _MarkedComicInfo(
            name: (prev != null && prev.name.isNotEmpty) ? prev.name : name,
            author:
                (prev != null && prev.author.isNotEmpty) ? prev.author : author,
            coverPath: (prev != null && prev.coverPath.isNotEmpty)
                ? prev.coverPath
                : coverPath,
            source:
                (prev != null && prev.source.isNotEmpty) ? prev.source : source,
            updatedAt: 0,
          );
        }
      }
    }

    if (resolved.isEmpty) return 0;

    var updatedCount = 0;
    _runInTransaction(() {
      final stmt = _db.prepare("""
        INSERT INTO comic_mark_info (
          target, type, name, author, cover_path, source, updated_at
        )
        VALUES (?, ?, ?, ?, ?, ?, 0)
        ON CONFLICT(target, type) DO UPDATE SET
          name = CASE WHEN comic_mark_info.name = '' AND excluded.name != '' THEN excluded.name ELSE comic_mark_info.name END,
          author = CASE WHEN comic_mark_info.author = '' AND excluded.author != '' THEN excluded.author ELSE comic_mark_info.author END,
          cover_path = CASE WHEN comic_mark_info.cover_path = '' AND excluded.cover_path != '' THEN excluded.cover_path ELSE comic_mark_info.cover_path END,
          source = CASE WHEN comic_mark_info.source = '' AND excluded.source != '' THEN excluded.source ELSE comic_mark_info.source END;
      """);
      try {
        for (final entry in resolved.entries) {
          final key = entry.key;
          final candidate = entry.value;
          final existing = _cachedMarkInfo[key];
          final willChange = existing == null ||
              (existing.name.isEmpty && candidate.name.isNotEmpty) ||
              (existing.author.isEmpty && candidate.author.isNotEmpty) ||
              (existing.coverPath.isEmpty && candidate.coverPath.isNotEmpty) ||
              (existing.source.isEmpty && candidate.source.isNotEmpty);
          if (!willChange) continue;
          stmt.execute([
            key.$1,
            key.$2,
            candidate.name,
            candidate.author,
            candidate.coverPath,
            candidate.source,
          ]);
          updatedCount++;
        }
      } finally {
        stmt.dispose();
      }
    });

    if (updatedCount > 0) {
      _invalidateMarksCache();
      if (save) {
        saveData();
      }
    }
    return updatedCount;
  }

  int get markedComicsCount {
    _ensureMarksCache();
    return _cachedComicMarks.length;
  }

  MarkedComic? getMarkedComic(String target, FavoriteType type) {
    _ensureMarksCache();
    final key = (target, type.key);
    final marks = _cachedComicMarks[key];
    if (marks == null || marks.isEmpty) {
      return null;
    }
    final info = _cachedMarkInfo[key];
    return MarkedComic(
      target: target,
      type: type,
      marks: marks,
      name: info?.name ?? '',
      author: info?.author ?? '',
      coverPath: info?.coverPath ?? '',
      source: info?.source ?? '',
      updatedAt: info?.updatedAt ?? 0,
    );
  }

  List<MarkedComic> getAllMarkedComics({
    Set<ReadingState> states = const <ReadingState>{},
    Set<int> labelIds = const <int>{},
    MarkedComicsSort sort = MarkedComicsSort.timeDesc,
  }) {
    _ensureMarksCache();
    final filter = MarkedComicsFilter(states: states, labelIds: labelIds);
    final result = <MarkedComic>[];
    for (final entry in _cachedComicMarks.entries) {
      final marks = entry.value;
      if (marks.isEmpty) continue;
      if (filter.isActive && !filter.matches(marks)) continue;
      final key = entry.key;
      final info = _cachedMarkInfo[key];
      result.add(
        MarkedComic(
          target: key.$1,
          type: FavoriteType(key.$2),
          marks: marks,
          name: info?.name ?? '',
          author: info?.author ?? '',
          coverPath: info?.coverPath ?? '',
          source: info?.source ?? '',
          updatedAt: info?.updatedAt ?? 0,
        ),
      );
    }

    int compareName(MarkedComic a, MarkedComic b) {
      final cmp =
          a.displayName.toLowerCase().compareTo(b.displayName.toLowerCase());
      if (cmp != 0) return cmp;
      final exact = a.displayName.compareTo(b.displayName);
      if (exact != 0) return exact;
      final targetCmp = a.target.compareTo(b.target);
      if (targetCmp != 0) return targetCmp;
      return a.type.key.compareTo(b.type.key);
    }

    result.sort((a, b) {
      switch (sort) {
        case MarkedComicsSort.timeDesc:
          final cmp = b.updatedAt.compareTo(a.updatedAt);
          if (cmp != 0) return cmp;
          return compareName(a, b);
        case MarkedComicsSort.timeAsc:
          final cmp = a.updatedAt.compareTo(b.updatedAt);
          if (cmp != 0) return cmp;
          return compareName(a, b);
        case MarkedComicsSort.nameAsc:
          final cmp = compareName(a, b);
          if (cmp != 0) return cmp;
          return b.updatedAt.compareTo(a.updatedAt);
        case MarkedComicsSort.nameDesc:
          final cmp = compareName(b, a);
          if (cmp != 0) return cmp;
          return b.updatedAt.compareTo(a.updatedAt);
      }
    });
    return result;
  }

  List<MarkLabel> getMarkLabels() {
    _ensureMarksCache();
    return _cachedMarkLabels;
  }

  int countComicsWithLabel(int labelId) {
    _ensureMarksCache();
    return _cachedLabelCounts[labelId] ?? 0;
  }

  MarkLabel createMarkLabel(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) {
      throw const FormatException("Label name cannot be empty");
    }
    final existing = _db.select("""
      SELECT id FROM mark_labels WHERE name = ?;
    """, [trimmed]);
    if (existing.isNotEmpty) {
      throw StateError("Label already exists");
    }
    final nextOrder = (_db.select("""
          SELECT COALESCE(MAX(display_order), -1) + 1 AS next_order
          FROM mark_labels;
        """).first["next_order"] as int?) ??
        0;
    _db.execute("""
      INSERT INTO mark_labels (name, display_order)
      VALUES (?, ?);
    """, [trimmed, nextOrder]);
    final id = _db.lastInsertRowId;
    _invalidateMarksCache();
    saveData();
    return MarkLabel(id: id, name: trimmed, displayOrder: nextOrder);
  }

  void renameMarkLabel(int id, String newName) {
    final trimmed = newName.trim();
    if (trimmed.isEmpty) {
      throw const FormatException("Label name cannot be empty");
    }
    final conflict = _db.select("""
      SELECT id FROM mark_labels WHERE name = ? AND id != ?;
    """, [trimmed, id]);
    if (conflict.isNotEmpty) {
      throw StateError("Label already exists");
    }
    _db.execute("""
      UPDATE mark_labels
      SET name = ?
      WHERE id = ?;
    """, [trimmed, id]);
    _invalidateMarksCache();
    saveData();
  }

  void deleteMarkLabel(int id) {
    _runInTransaction(() {
      _db.execute("""
        DELETE FROM comic_mark_labels
        WHERE label_id = ?;
      """, [id]);
      _db.execute("""
        DELETE FROM mark_labels
        WHERE id = ?;
      """, [id]);
      _cleanupOrphanMarkInfo();
    });
    _invalidateMarksCache();
    saveData();
  }

  void reorderMarkLabels(List<int> orderedIds) {
    if (orderedIds.isEmpty) return;
    _runInTransaction(() {
      final stmt = _db.prepare("""
        UPDATE mark_labels
        SET display_order = ?
        WHERE id = ?;
      """);
      try {
        for (var i = 0; i < orderedIds.length; i++) {
          stmt.execute([i, orderedIds[i]]);
        }
      } finally {
        stmt.dispose();
      }
    });
    _invalidateMarksCache();
    saveData();
  }

  List<FavoriteItem> filterComicsByMarks(
    Iterable<FavoriteItem> comics, {
    ReadingState? state,
    Set<int> labelIds = const <int>{},
  }) {
    final filter = MarkFilter(state: state, labelIds: labelIds);
    if (!filter.isActive) {
      return comics.toList();
    }
    _ensureMarksCache();
    final result = <FavoriteItem>[];
    for (final comic in comics) {
      final marks =
          _cachedComicMarks[(comic.target, comic.type.key)] ?? ComicMarks.empty;
      if (filter.matches(marks)) {
        result.add(comic);
      }
    }
    return result;
  }

  void _runInTransaction(void Function() action) {
    _db.execute('BEGIN TRANSACTION;');
    try {
      action();
      _db.execute('COMMIT;');
    } catch (_) {
      _db.execute('ROLLBACK;');
      rethrow;
    }
  }

  void _mergeMarksFromDb(Database srcDb, Set<String> srcTables) {
    final hasLabels = srcTables.contains('mark_labels');
    final hasStates = srcTables.contains('comic_marks');
    final hasLinks = srcTables.contains('comic_mark_labels');
    final hasInfo = srcTables.contains('comic_mark_info');
    if (!hasLabels && !hasStates && !hasLinks && !hasInfo) {
      return;
    }

    final existingLabelByName = <String, int>{};
    for (final row in _db.select("SELECT id, name FROM mark_labels;")) {
      existingLabelByName[row["name"] as String] = row["id"] as int;
    }
    var nextOrder = (_db.select("""
          SELECT COALESCE(MAX(display_order), -1) + 1 AS next_order
          FROM mark_labels;
        """).first["next_order"] as int?) ??
        0;

    final labelIdMap = <int, int>{};
    _runInTransaction(() {
      if (hasLabels) {
        final rows = srcDb.select("""
          SELECT id, name, display_order
          FROM mark_labels
          ORDER BY display_order ASC, id ASC;
        """);
        for (final row in rows) {
          final srcId = row["id"] as int;
          final name = (row["name"] as String).trim();
          if (name.isEmpty) continue;
          final existingId = existingLabelByName[name];
          if (existingId != null) {
            labelIdMap[srcId] = existingId;
          } else {
            _db.execute("""
              INSERT INTO mark_labels (name, display_order)
              VALUES (?, ?);
            """, [name, nextOrder++]);
            final newId = _db.lastInsertRowId;
            existingLabelByName[name] = newId;
            labelIdMap[srcId] = newId;
          }
        }
      }

      if (hasStates) {
        final rows = srcDb.select("""
          SELECT target, type, state
          FROM comic_marks;
        """);
        final stmt = _db.prepare("""
          INSERT OR REPLACE INTO comic_marks (target, type, state)
          VALUES (?, ?, ?);
        """);
        try {
          for (final row in rows) {
            final state = ReadingState.fromCode(row["state"] as int?);
            if (state != ReadingState.unread) {
              stmt.execute([row["target"], row["type"], state.code]);
            }
          }
        } finally {
          stmt.dispose();
        }
      }

      if (hasLinks && labelIdMap.isNotEmpty) {
        final rows = srcDb.select("""
          SELECT target, type, label_id
          FROM comic_mark_labels;
        """);
        final stmt = _db.prepare("""
          INSERT OR IGNORE INTO comic_mark_labels (target, type, label_id)
          VALUES (?, ?, ?);
        """);
        try {
          for (final row in rows) {
            final mappedId = labelIdMap[row["label_id"] as int];
            if (mappedId != null) {
              stmt.execute([row["target"], row["type"], mappedId]);
            }
          }
        } finally {
          stmt.dispose();
        }
      }

      if (hasInfo) {
        final rows = srcDb.select("""
          SELECT target, type, name, author, cover_path, source, updated_at
          FROM comic_mark_info;
        """);
        final stmt = _db.prepare("""
          INSERT INTO comic_mark_info (
            target, type, name, author, cover_path, source, updated_at
          )
          VALUES (?, ?, ?, ?, ?, ?, ?)
          ON CONFLICT(target, type) DO UPDATE SET
            name = CASE
              WHEN excluded.updated_at >= comic_mark_info.updated_at AND excluded.name != '' THEN excluded.name
              WHEN comic_mark_info.name = '' THEN excluded.name
              ELSE comic_mark_info.name
            END,
            author = CASE
              WHEN excluded.updated_at >= comic_mark_info.updated_at AND excluded.author != '' THEN excluded.author
              WHEN comic_mark_info.author = '' THEN excluded.author
              ELSE comic_mark_info.author
            END,
            cover_path = CASE
              WHEN excluded.updated_at >= comic_mark_info.updated_at AND excluded.cover_path != '' THEN excluded.cover_path
              WHEN comic_mark_info.cover_path = '' THEN excluded.cover_path
              ELSE comic_mark_info.cover_path
            END,
            source = CASE
              WHEN excluded.updated_at >= comic_mark_info.updated_at AND excluded.source != '' THEN excluded.source
              WHEN comic_mark_info.source = '' THEN excluded.source
              ELSE comic_mark_info.source
            END,
            updated_at = MAX(comic_mark_info.updated_at, excluded.updated_at);
        """);
        try {
          for (final row in rows) {
            final target = row["target"];
            final type = row["type"];
            if (target is! String || type is! int) continue;
            stmt.execute([
              target,
              type,
              ((row["name"] as String?) ?? '').trim(),
              ((row["author"] as String?) ?? '').trim(),
              ((row["cover_path"] as String?) ?? '').trim(),
              ((row["source"] as String?) ?? '').trim(),
              (row["updated_at"] as int?) ?? 0,
            ]);
          }
        } finally {
          stmt.dispose();
        }
      }

      _cleanupOrphanMarkInfo();
    });
    _invalidateMarksCache();
  }
}
