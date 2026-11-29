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

    _cachedMarkLabels = List<MarkLabel>.unmodifiable(labels);
    _cachedComicMarks = marksByComic;
    _cachedLabelCounts = labelCounts;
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

  void setReadingState(String target, FavoriteType type, ReadingState state) {
    if (state == ReadingState.unread) {
      _db.execute("""
        DELETE FROM comic_marks
        WHERE target = ? AND type = ?;
      """, [target, type.key]);
    } else {
      _db.execute("""
        INSERT OR REPLACE INTO comic_marks (target, type, state)
        VALUES (?, ?, ?);
      """, [target, type.key, state.code]);
    }
    _invalidateMarksCache();
    saveData();
  }

  void setReadingStateForComics(
      Iterable<FavoriteItem> comics, ReadingState state) {
    final list = comics.toList();
    if (list.isEmpty) return;
    _runInTransaction(() {
      if (state == ReadingState.unread) {
        final stmt = _db.prepare("""
          DELETE FROM comic_marks
          WHERE target = ? AND type = ?;
        """);
        try {
          for (final comic in list) {
            stmt.execute([comic.target, comic.type.key]);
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
          }
        } finally {
          stmt.dispose();
        }
      }
    });
    _invalidateMarksCache();
    saveData();
  }

  void addLabelToComic(String target, FavoriteType type, int labelId) {
    _db.execute("""
      INSERT OR IGNORE INTO comic_mark_labels (target, type, label_id)
      VALUES (?, ?, ?);
    """, [target, type.key, labelId]);
    _invalidateMarksCache();
    saveData();
  }

  void removeLabelFromComic(String target, FavoriteType type, int labelId) {
    _db.execute("""
      DELETE FROM comic_mark_labels
      WHERE target = ? AND type = ? AND label_id = ?;
    """, [target, type.key, labelId]);
    _invalidateMarksCache();
    saveData();
  }

  void addLabelToComics(Iterable<FavoriteItem> comics, int labelId) {
    final list = comics.toList();
    if (list.isEmpty) return;
    _runInTransaction(() {
      final stmt = _db.prepare("""
        INSERT OR IGNORE INTO comic_mark_labels (target, type, label_id)
        VALUES (?, ?, ?);
      """);
      try {
        for (final comic in list) {
          stmt.execute([comic.target, comic.type.key, labelId]);
        }
      } finally {
        stmt.dispose();
      }
    });
    _invalidateMarksCache();
    saveData();
  }

  void removeLabelFromComics(Iterable<FavoriteItem> comics, int labelId) {
    final list = comics.toList();
    if (list.isEmpty) return;
    _runInTransaction(() {
      final stmt = _db.prepare("""
        DELETE FROM comic_mark_labels
        WHERE target = ? AND type = ? AND label_id = ?;
      """);
      try {
        for (final comic in list) {
          stmt.execute([comic.target, comic.type.key, labelId]);
        }
      } finally {
        stmt.dispose();
      }
    });
    _invalidateMarksCache();
    saveData();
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
    if (!hasLabels && !hasStates && !hasLinks) {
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
    });
    _invalidateMarksCache();
  }
}
