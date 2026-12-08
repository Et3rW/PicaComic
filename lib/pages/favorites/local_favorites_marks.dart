import 'package:flutter/material.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/tools/translations.dart';

Color _readingStateBgColor(ReadingState state) {
  return switch (state) {
    ReadingState.reading => Colors.blue.shade700,
    ReadingState.finished => Colors.green.shade700,
    ReadingState.unread => Colors.transparent,
  };
}

/// Compact single-row strip showing a comic's reading state and custom labels.
/// Renders nothing for unread comics without labels, and fits within narrow
/// tiles without overflowing.
class ComicMarksStrip extends StatelessWidget {
  const ComicMarksStrip({
    super.key,
    required this.comic,
    this.brief = false,
    this.padding,
  });

  final FavoriteItem comic;
  final bool brief;
  final EdgeInsetsGeometry? padding;

  static const _chipSpacing = 4.0;
  static const _chipHorizontalPadding = 5.0;
  static const _chipVerticalPadding = 1.0;

  double _measureChipWidth(
    String text,
    TextStyle style,
    TextScaler scaler,
    TextDirection direction, {
    double extra = 0,
  }) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      maxLines: 1,
      textDirection: direction,
      textScaler: scaler,
    )..layout();
    // +1 prevents floating-point rounding overflows on narrow layouts.
    return painter.width + _chipHorizontalPadding * 2 + extra + 1.0;
  }

  Widget _buildChip(
    String text, {
    required Color background,
    required Color foreground,
    required TextStyle style,
    Color? borderColor,
    double? maxWidth,
  }) {
    Widget label = Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: style.copyWith(color: foreground),
    );
    if (maxWidth != null) {
      label = ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: (maxWidth - _chipHorizontalPadding * 2 - 2)
              .clamp(0.0, double.infinity),
        ),
        child: label,
      );
    }
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: _chipHorizontalPadding,
        vertical: _chipVerticalPadding,
      ),
      decoration: BoxDecoration(
        color: background,
        borderRadius: BorderRadius.circular(4),
        border: borderColor != null ? Border.all(color: borderColor) : null,
      ),
      child: label,
    );
  }

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<int>(
      valueListenable: LocalFavoritesManager().marksVersion,
      builder: (context, _, __) {
        final marks = LocalFavoritesManager().getMarks(comic);
        if (marks.isEmpty) {
          return const SizedBox.shrink();
        }
        return Padding(
          padding: padding ?? EdgeInsets.only(bottom: brief ? 3 : 2),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final maxWidth = constraints.maxWidth;
              if (!maxWidth.isFinite || maxWidth <= 0) {
                return const SizedBox.shrink();
              }

              final theme = Theme.of(context);
              final scaler = MediaQuery.textScalerOf(context);
              final direction = Directionality.of(context);
              final fontSize = brief ? 10.0 : 11.0;
              final baseStyle = TextStyle(
                fontSize: fontSize,
                height: 1.2,
                fontWeight: FontWeight.w500,
              );

              final labelBg = brief
                  ? Colors.black.withValues(alpha: 0.65)
                  : theme.colorScheme.primaryContainer;
              final labelFg = brief
                  ? Colors.white
                  : theme.colorScheme.onPrimaryContainer;
              final labelBorder = brief
                  ? Colors.white24
                  : theme.colorScheme.primary.withValues(alpha: 0.35);

              final chips = <Widget>[];
              var usedWidth = 0.0;

              if (marks.state != ReadingState.unread) {
                final stateText = marks.state.labelKey.tl;
                final stateWidth =
                    _measureChipWidth(stateText, baseStyle, scaler, direction);
                final clamped = stateWidth > maxWidth;
                chips.add(
                  _buildChip(
                    stateText,
                    background: _readingStateBgColor(marks.state),
                    foreground: Colors.white,
                    style: baseStyle,
                    maxWidth: clamped ? maxWidth : null,
                  ),
                );
                usedWidth = clamped ? maxWidth : stateWidth;
              }

              final labels = marks.labels;
              for (var i = 0; i < labels.length; i++) {
                final labelText = labels[i].name;
                final gap = chips.isEmpty ? 0.0 : _chipSpacing;
                final chipWidth = _measureChipWidth(
                  labelText,
                  baseStyle,
                  scaler,
                  direction,
                  extra: 2.0,
                );
                final remainingAfter = labels.length - 1 - i;
                final overflowAfterWidth = remainingAfter > 0
                    ? _chipSpacing +
                        _measureChipWidth(
                          '+$remainingAfter',
                          baseStyle,
                          scaler,
                          direction,
                          extra: 2.0,
                        )
                    : 0.0;

                if (usedWidth + gap + chipWidth + overflowAfterWidth <=
                    maxWidth) {
                  if (gap > 0) {
                    chips.add(const SizedBox(width: _chipSpacing));
                  }
                  chips.add(
                    _buildChip(
                      labelText,
                      background: labelBg,
                      foreground: labelFg,
                      borderColor: labelBorder,
                      style: baseStyle,
                    ),
                  );
                  usedWidth += gap + chipWidth;
                } else if (chips.isEmpty) {
                  // Always show at least the first label truncated to fit.
                  final reserved = remainingAfter > 0 ? overflowAfterWidth : 0.0;
                  final allowed =
                      (maxWidth - reserved).clamp(0.0, maxWidth);
                  if (allowed >= 24) {
                    chips.add(
                      _buildChip(
                        labelText,
                        background: labelBg,
                        foreground: labelFg,
                        borderColor: labelBorder,
                        style: baseStyle,
                        maxWidth: allowed,
                      ),
                    );
                    if (remainingAfter > 0) {
                      chips.add(const SizedBox(width: _chipSpacing));
                      chips.add(
                        _buildChip(
                          '+$remainingAfter',
                          background: labelBg,
                          foreground: labelFg,
                          borderColor: labelBorder,
                          style: baseStyle,
                        ),
                      );
                    }
                  } else {
                    chips.add(
                      _buildChip(
                        labelText,
                        background: labelBg,
                        foreground: labelFg,
                        borderColor: labelBorder,
                        style: baseStyle,
                        maxWidth: maxWidth,
                      ),
                    );
                  }
                  break;
                } else {
                  final skippedCount = labels.length - i;
                  final moreText = '+$skippedCount';
                  final moreWidth = _measureChipWidth(
                    moreText,
                    baseStyle,
                    scaler,
                    direction,
                    extra: 2.0,
                  );
                  if (usedWidth + _chipSpacing + moreWidth <= maxWidth) {
                    chips.add(const SizedBox(width: _chipSpacing));
                    chips.add(
                      _buildChip(
                        moreText,
                        background: labelBg,
                        foreground: labelFg,
                        borderColor: labelBorder,
                        style: baseStyle,
                      ),
                    );
                  }
                  break;
                }
              }

              return SizedBox(
                width: maxWidth,
                child: ClipRect(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: chips,
                  ),
                ),
              );
            },
          ),
        );
      },
    );
  }
}

/// Compact filter bar for reading state and custom labels.
class MarkFilterBar extends StatelessWidget {
  const MarkFilterBar({
    super.key,
    required this.filter,
    required this.onChanged,
    this.matchedCount,
    this.showCount = true,
    this.padding = const EdgeInsets.fromLTRB(12, 6, 12, 4),
  });

  final MarkFilter filter;
  final ValueChanged<MarkFilter> onChanged;
  final int? matchedCount;
  final bool showCount;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final labels = LocalFavoritesManager().getMarkLabels();
    final theme = Theme.of(context);

    Widget buildStateChip(String label, ReadingState? value) {
      return FilterChip(
        label: Text(label),
        selected: filter.state == value,
        showCheckmark: false,
        visualDensity: VisualDensity.compact,
        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
        onSelected: (_) {
          if (filter.state != value) {
            onChanged(filter.copyWith(state: () => value));
          }
        },
      );
    }

    return Padding(
      padding: padding,
      child: Row(
        children: [
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  buildStateChip("全部".tl, null),
                  const SizedBox(width: 6),
                  buildStateChip(ReadingState.unread.labelKey.tl,
                      ReadingState.unread),
                  const SizedBox(width: 6),
                  buildStateChip(ReadingState.reading.labelKey.tl,
                      ReadingState.reading),
                  const SizedBox(width: 6),
                  buildStateChip(ReadingState.finished.labelKey.tl,
                      ReadingState.finished),
                  if (labels.isNotEmpty) ...[
                    Container(
                      margin: const EdgeInsets.symmetric(horizontal: 8),
                      width: 1,
                      height: 20,
                      color: theme.colorScheme.outlineVariant,
                    ),
                    for (var i = 0; i < labels.length; i++) ...[
                      if (i > 0) const SizedBox(width: 6),
                      FilterChip(
                        label: Text(labels[i].name),
                        selected: filter.labelIds.contains(labels[i].id),
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        onSelected: (selected) {
                          final next = Set<int>.from(filter.labelIds);
                          if (selected) {
                            next.add(labels[i].id);
                          } else {
                            next.remove(labels[i].id);
                          }
                          onChanged(filter.copyWith(labelIds: next));
                        },
                      ),
                    ],
                  ],
                ],
              ),
            ),
          ),
          if (showCount && matchedCount != null) ...[
            const SizedBox(width: 8),
            Text(
              "@num 个结果".tlParams({"num": matchedCount.toString()}),
              style: TextStyle(
                fontSize: 13,
                color: theme.colorScheme.outline,
              ),
            ),
          ],
          if (filter.isActive) ...[
            const SizedBox(width: 4),
            Tooltip(
              message: "重置".tl,
              child: IconButton(
                icon: const Icon(Icons.close, size: 18),
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
                padding: EdgeInsets.zero,
                onPressed: () => onChanged(const MarkFilter()),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

Future<void> showComicMarksDialog(FavoriteItem comic, [BuildContext? context]) {
  return showDialog(
    context: context ?? App.globalContext!,
    builder: (context) => ComicMarksDialog(comic: comic),
  );
}

class ComicMarksDialog extends StatefulWidget {
  const ComicMarksDialog({super.key, required this.comic});

  final FavoriteItem comic;

  @override
  State<ComicMarksDialog> createState() => _ComicMarksDialogState();
}

class _ComicMarksDialogState extends State<ComicMarksDialog> {
  final _newLabelController = TextEditingController();
  String? _errorText;

  @override
  void dispose() {
    _newLabelController.dispose();
    super.dispose();
  }

  void _createLabel() {
    final text = _newLabelController.text;
    try {
      final created = LocalFavoritesManager().createMarkLabel(text);
      LocalFavoritesManager().addLabelToComic(
        widget.comic.target,
        widget.comic.type,
        created.id,
        comic: widget.comic,
      );
      _newLabelController.clear();
      setState(() {
        _errorText = null;
      });
    } on FormatException {
      setState(() {
        _errorText = "标签名称不能为空".tl;
      });
    } on StateError {
      setState(() {
        _errorText = "标签已存在".tl;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final manager = LocalFavoritesManager();
    final marks = manager.getMarks(widget.comic);
    final allLabels = manager.getMarkLabels();
    final theme = Theme.of(context);

    return Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 20, 20, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                "标记".tl,
                style: theme.textTheme.titleLarge,
              ),
              const SizedBox(height: 4),
              Text(
                widget.comic.name.trim().isNotEmpty
                    ? widget.comic.name.replaceAll("\n", "")
                    : "${widget.comic.type.displayName} · ${widget.comic.target}",
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.outline,
                ),
              ),
              const SizedBox(height: 16),
              Text(
                "阅读状态".tl,
                style: theme.textTheme.titleSmall,
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  for (final state in ReadingState.values)
                    ChoiceChip(
                      label: Text(state.labelKey.tl),
                      selected: marks.state == state,
                      onSelected: (_) {
                        if (marks.state != state) {
                          manager.setReadingState(
                            widget.comic.target,
                            widget.comic.type,
                            state,
                            comic: widget.comic,
                          );
                          setState(() {});
                        }
                      },
                    ),
                ],
              ),
              const SizedBox(height: 16),
              Text(
                "自定义标签".tl,
                style: theme.textTheme.titleSmall,
              ),
              const SizedBox(height: 8),
              if (allLabels.isEmpty)
                Text(
                  "暂无自定义标签".tl,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.outline,
                  ),
                )
              else
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  children: [
                    for (final label in allLabels)
                      FilterChip(
                        label: Text(label.name),
                        selected: marks.hasLabel(label.id),
                        onSelected: (selected) {
                          if (selected) {
                            manager.addLabelToComic(
                              widget.comic.target,
                              widget.comic.type,
                              label.id,
                              comic: widget.comic,
                            );
                          } else {
                            manager.removeLabelFromComic(
                              widget.comic.target,
                              widget.comic.type,
                              label.id,
                              comic: widget.comic,
                            );
                          }
                          setState(() {});
                        },
                      ),
                  ],
                ),
              const SizedBox(height: 12),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: TextField(
                      controller: _newLabelController,
                      decoration: InputDecoration(
                        isDense: true,
                        border: const OutlineInputBorder(),
                        hintText: "新建标签".tl,
                        errorText: _errorText,
                      ),
                      onChanged: (_) {
                        if (_errorText != null) {
                          setState(() {
                            _errorText = null;
                          });
                        }
                      },
                      onSubmitted: (_) => _createLabel(),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.tonal(
                    onPressed: _createLabel,
                    child: Text("添加".tl),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: Text("关闭".tl),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

Future<void> showBatchComicMarksDialog(
  List<FavoriteItem> comics, [
  BuildContext? context,
]) {
  return showDialog(
    context: context ?? App.globalContext!,
    builder: (context) => BatchComicMarksDialog(comics: comics),
  );
}

class BatchComicMarksDialog extends StatefulWidget {
  const BatchComicMarksDialog({super.key, required this.comics});

  final List<FavoriteItem> comics;

  @override
  State<BatchComicMarksDialog> createState() => _BatchComicMarksDialogState();
}

class _BatchComicMarksDialogState extends State<BatchComicMarksDialog> {
  final _newLabelController = TextEditingController();
  String? _errorText;

  @override
  void dispose() {
    _newLabelController.dispose();
    super.dispose();
  }

  void _createLabel() {
    final text = _newLabelController.text;
    try {
      final created = LocalFavoritesManager().createMarkLabel(text);
      LocalFavoritesManager().addLabelToComics(widget.comics, created.id);
      _newLabelController.clear();
      setState(() {
        _errorText = null;
      });
    } on FormatException {
      setState(() {
        _errorText = "标签名称不能为空".tl;
      });
    } on StateError {
      setState(() {
        _errorText = "标签已存在".tl;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final manager = LocalFavoritesManager();
    final marksMap = manager.getMarksForComics(widget.comics);
    final allLabels = manager.getMarkLabels();
    final theme = Theme.of(context);

    ReadingState? commonState;
    if (widget.comics.isNotEmpty) {
      final first =
          marksMap[(widget.comics.first.target, widget.comics.first.type.key)]
                  ?.state ??
              ReadingState.unread;
      final allSame = widget.comics.every((c) =>
          (marksMap[(c.target, c.type.key)]?.state ?? ReadingState.unread) ==
          first);
      if (allSame) {
        commonState = first;
      }
    }

    return Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(20, 20, 20, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                "标记".tl,
                style: theme.textTheme.titleLarge,
              ),
              const SizedBox(height: 4),
              Text(
                "已选择 @num 个项目"
                    .tlParams({"num": widget.comics.length.toString()}),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.outline,
                ),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Text(
                    "阅读状态".tl,
                    style: theme.textTheme.titleSmall,
                  ),
                  if (commonState == null && widget.comics.isNotEmpty) ...[
                    const SizedBox(width: 8),
                    Text(
                      "当前状态不一致".tl,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.outline,
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                children: [
                  for (final state in ReadingState.values)
                    ChoiceChip(
                      label: Text(state.labelKey.tl),
                      selected: commonState == state,
                      onSelected: (_) {
                        manager.setReadingStateForComics(widget.comics, state);
                        setState(() {});
                      },
                    ),
                ],
              ),
              const SizedBox(height: 16),
              Text(
                "自定义标签".tl,
                style: theme.textTheme.titleSmall,
              ),
              const SizedBox(height: 4),
              if (allLabels.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Text(
                    "暂无自定义标签".tl,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.outline,
                    ),
                  ),
                )
              else
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 220),
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: allLabels.length,
                    itemBuilder: (context, index) {
                      final label = allLabels[index];
                      var count = 0;
                      for (final c in widget.comics) {
                        final marks = marksMap[(c.target, c.type.key)] ??
                            ComicMarks.empty;
                        if (marks.hasLabel(label.id)) {
                          count++;
                        }
                      }
                      final bool? checkValue;
                      if (count == 0) {
                        checkValue = false;
                      } else if (count == widget.comics.length) {
                        checkValue = true;
                      } else {
                        checkValue = null;
                      }
                      return CheckboxListTile(
                        tristate: true,
                        dense: true,
                        visualDensity: VisualDensity.compact,
                        controlAffinity: ListTileControlAffinity.leading,
                        contentPadding: EdgeInsets.zero,
                        title: Text(label.name),
                        secondary: checkValue == null
                            ? Text(
                                "$count/${widget.comics.length}",
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: theme.colorScheme.outline,
                                ),
                              )
                            : null,
                        value: checkValue,
                        onChanged: (_) {
                          if (count == widget.comics.length) {
                            manager.removeLabelFromComics(
                                widget.comics, label.id);
                          } else {
                            manager.addLabelToComics(widget.comics, label.id);
                          }
                          setState(() {});
                        },
                      );
                    },
                  ),
                ),
              const SizedBox(height: 12),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: TextField(
                      controller: _newLabelController,
                      decoration: InputDecoration(
                        isDense: true,
                        border: const OutlineInputBorder(),
                        hintText: "新建标签".tl,
                        errorText: _errorText,
                      ),
                      onChanged: (_) {
                        if (_errorText != null) {
                          setState(() {
                            _errorText = null;
                          });
                        }
                      },
                      onSubmitted: (_) => _createLabel(),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton.tonal(
                    onPressed: _createLabel,
                    child: Text("添加".tl),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: Text("关闭".tl),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Page for managing custom mark labels (create, rename, delete, reorder).
class MarkLabelsManagePage extends StatefulWidget {
  const MarkLabelsManagePage({super.key});

  @override
  State<MarkLabelsManagePage> createState() => _MarkLabelsManagePageState();
}

class _MarkLabelsManagePageState extends State<MarkLabelsManagePage> {
  @override
  void initState() {
    super.initState();
    LocalFavoritesManager().marksVersion.addListener(_onMarksChanged);
  }

  @override
  void dispose() {
    LocalFavoritesManager().marksVersion.removeListener(_onMarksChanged);
    super.dispose();
  }

  void _onMarksChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  void _showNameDialog({MarkLabel? editing}) {
    showDialog(
      context: context,
      builder: (_) => _MarkLabelNameDialog(editing: editing),
    );
  }

  void _confirmDelete(MarkLabel label) {
    final count = LocalFavoritesManager().countComicsWithLabel(label.id);
    showDialog(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text("确认删除".tl),
        content: Text(
          "删除标签“@name”？当前有 @num 本漫画带有此标签，删除后将从这些漫画中移除。".tlParams({
            "name": label.name,
            "num": count.toString(),
          }),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text("取消".tl),
          ),
          FilledButton(
            onPressed: () {
              LocalFavoritesManager().deleteMarkLabel(label.id);
              Navigator.of(dialogContext).pop();
            },
            child: Text("删除".tl),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final manager = LocalFavoritesManager();
    final labels = manager.getMarkLabels();

    return Scaffold(
      appBar: AppBar(
        title: Text("管理标记".tl),
        actions: [
          Tooltip(
            message: "新建标签".tl,
            child: IconButton(
              icon: const Icon(Icons.add),
              onPressed: () => _showNameDialog(),
            ),
          ),
        ],
      ),
      body: labels.isEmpty
          ? Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    "暂无自定义标签".tl,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.outline,
                    ),
                  ),
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    onPressed: () => _showNameDialog(),
                    icon: const Icon(Icons.add),
                    label: Text("新建标签".tl),
                  ),
                ],
              ),
            )
          : ReorderableListView.builder(
              buildDefaultDragHandles: false,
              itemCount: labels.length,
              onReorderItem: (oldIndex, newIndex) {
                final reordered = List<MarkLabel>.from(labels);
                final moved = reordered.removeAt(oldIndex);
                reordered.insert(newIndex, moved);
                manager.reorderMarkLabels(reordered.map((e) => e.id).toList());
              },
              itemBuilder: (context, index) {
                final label = labels[index];
                final count = manager.countComicsWithLabel(label.id);
                return ListTile(
                  key: ValueKey('mark_label_${label.id}'),
                  leading: ReorderableDragStartListener(
                    index: index,
                    child: const Icon(Icons.drag_handle),
                  ),
                  title: Text(label.name),
                  subtitle: Text(
                    "@num 本漫画".tlParams({"num": count.toString()}),
                  ),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Tooltip(
                        message: "重命名".tl,
                        child: IconButton(
                          icon: const Icon(Icons.edit_outlined),
                          onPressed: () => _showNameDialog(editing: label),
                        ),
                      ),
                      Tooltip(
                        message: "删除".tl,
                        child: IconButton(
                          icon: const Icon(Icons.delete_outline),
                          onPressed: () => _confirmDelete(label),
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
    );
  }
}

class _MarkLabelNameDialog extends StatefulWidget {
  const _MarkLabelNameDialog({this.editing});

  final MarkLabel? editing;

  @override
  State<_MarkLabelNameDialog> createState() => _MarkLabelNameDialogState();
}

class _MarkLabelNameDialogState extends State<_MarkLabelNameDialog> {
  late final TextEditingController _controller;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.editing?.name ?? '');
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    try {
      if (widget.editing == null) {
        LocalFavoritesManager().createMarkLabel(_controller.text);
      } else {
        LocalFavoritesManager()
            .renameMarkLabel(widget.editing!.id, _controller.text);
      }
      Navigator.of(context).pop();
    } on FormatException {
      setState(() {
        _errorText = "标签名称不能为空".tl;
      });
    } on StateError {
      setState(() {
        _errorText = "标签已存在".tl;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.editing == null ? "新建标签".tl : "重命名".tl),
      content: TextField(
        controller: _controller,
        autofocus: true,
        decoration: InputDecoration(
          border: const OutlineInputBorder(),
          labelText: "名称".tl,
          errorText: _errorText,
        ),
        onChanged: (_) {
          if (_errorText != null) {
            setState(() {
              _errorText = null;
            });
          }
        },
        onSubmitted: (_) => _submit(),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text("取消".tl),
        ),
        FilledButton(
          onPressed: _submit,
          child: Text("确认".tl),
        ),
      ],
    );
  }
}
