import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/image_loader/cached_image.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/download.dart';
import 'package:pica_comic/network/eh_network/eh_main_network.dart';
import 'package:pica_comic/network/jm_network/headers.dart';
import 'package:pica_comic/pages/comic_page.dart';
import 'package:pica_comic/pages/favorites/local_favorites_marks.dart';
import 'package:pica_comic/pages/pre_search_page.dart' show PreSearchPage;
import 'package:pica_comic/tools/time.dart';
import 'package:pica_comic/tools/translations.dart';

/// Page listing all marked comics across every source with multi-state (OR) and
/// multi-label (AND) filtering and sorting by mark time or name.
class MarkedComicsPage extends StatefulWidget {
  const MarkedComicsPage({super.key});

  @override
  State<MarkedComicsPage> createState() => _MarkedComicsPageState();
}

class _MarkedComicsPageState extends State<MarkedComicsPage> {
  final _scrollController = ScrollController();
  MarkedComicsFilter _filter = const MarkedComicsFilter();
  MarkedComicsSort _sort = MarkedComicsSort.timeDesc;

  @override
  void initState() {
    super.initState();
    // Comics read or added since the last look may now have a name and
    // cover; opening this page is rare enough to look again. After the
    // first frame: what it finds is announced to the pages below, which
    // must not be rebuilt while this one is being built.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      LocalFavoritesManager()
          .backfillMarkedComicsInfo(save: false, forceRecheck: true);
    });
    LocalFavoritesManager().marksVersion.addListener(_onMarksChanged);
  }

  @override
  void dispose() {
    LocalFavoritesManager().marksVersion.removeListener(_onMarksChanged);
    _scrollController.dispose();
    super.dispose();
  }

  void _onMarksChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  MarkedComicsFilter _sanitizedFilter() {
    final validLabelIds =
        LocalFavoritesManager().getMarkLabels().map((e) => e.id).toSet();
    final sanitized = _filter.sanitize(validLabelIds);
    if (sanitized != _filter) {
      _filter = sanitized;
    }
    return sanitized;
  }

  void _openComic(BuildContext context, MarkedComic item) {
    final source = item.type.comicSourceOrNull;
    if (source == null) {
      showToast(message: "未找到对应的漫画源".tl);
      return;
    }
    context.to(
      () => ComicPage(
        sourceKey: source.key,
        id: item.target,
        // A cover of a download is not an address to fetch.
        cover: item.coverPath.startsWith("http") ? item.coverPath : null,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final manager = LocalFavoritesManager();
    final totalCount = manager.markedComicsCount;
    final filter = _sanitizedFilter();
    final comics = manager.getAllMarkedComics(
      states: filter.states,
      labelIds: filter.labelIds,
      sort: _sort,
    );

    return Scaffold(
      appBar: AppBar(
        title: Text("已标记漫画".tl),
        actions: [
          PopupMenuButton<MarkedComicsSort>(
            tooltip: "排序方式".tl,
            icon: const Icon(Icons.sort),
            initialValue: _sort,
            onSelected: (value) {
              if (_sort != value) {
                setState(() {
                  _sort = value;
                });
              }
            },
            itemBuilder: (context) => [
              for (final option in MarkedComicsSort.values)
                PopupMenuItem<MarkedComicsSort>(
                  value: option,
                  child: Row(
                    children: [
                      SizedBox(
                        width: 24,
                        child: _sort == option
                            ? Icon(
                                Icons.check,
                                size: 18,
                                color: Theme.of(context).colorScheme.primary,
                              )
                            : null,
                      ),
                      Text(option.labelKey.tl),
                    ],
                  ),
                ),
            ],
          ),
          Tooltip(
            message: "管理标记".tl,
            child: IconButton(
              icon: const Icon(Icons.label_outline),
              onPressed: () {
                context.to(() => const MarkLabelsManagePage());
              },
            ),
          ),
        ],
      ),
      body: totalCount == 0
          ? _buildEmptyAll(context)
          : Column(
              children: [
                MarkedComicsFilterBar(
                  filter: filter,
                  matchedCount: comics.length,
                  onChanged: (next) {
                    setState(() {
                      _filter = next;
                    });
                  },
                ),
                Expanded(
                  child: comics.isEmpty
                      ? _buildEmptyFiltered(context, filter)
                      : Scrollbar(
                          controller: _scrollController,
                          interactive: true,
                          thickness: App.isMobile ? 12 : null,
                          radius: const Radius.circular(8),
                          child: ScrollConfiguration(
                            behavior: const ScrollBehavior()
                                .copyWith(scrollbars: false),
                            child: SmoothScrollProvider(
                              controller: _scrollController,
                              builder: (context, controller, physics) {
                                return GridView.builder(
                                  primary: false,
                                  controller: controller,
                                  physics: physics,
                                  gridDelegate: SliverGridDelegateWithComics(),
                                  padding: EdgeInsets.only(
                                    bottom:
                                        MediaQuery.of(context).padding.bottom,
                                  ),
                                  itemCount: comics.length,
                                  itemBuilder: (context, index) {
                                    final item = comics[index];
                                    return MarkedComicTile(
                                      key: ValueKey(
                                        'marked_${item.type.key}_${item.target}',
                                      ),
                                      item: item,
                                      onOpen: () => _openComic(context, item),
                                    );
                                  },
                                );
                              },
                            ),
                          ),
                        ),
                ),
              ],
            ),
    );
  }

  Widget _buildEmptyAll(BuildContext context) {
    final color = Theme.of(context).colorScheme.outline;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.bookmarks_outlined, size: 48, color: color),
            const SizedBox(height: 12),
            Text(
              "暂无已标记漫画".tl,
              style: TextStyle(fontSize: 16, color: color),
            ),
            const SizedBox(height: 6),
            Text(
              "在漫画详情页或长按漫画即可添加标记".tl,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: color),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEmptyFiltered(BuildContext context, MarkedComicsFilter filter) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            "没有找到".tl,
            style: TextStyle(
              color: Theme.of(context).colorScheme.outline,
            ),
          ),
          if (filter.isActive) ...[
            const SizedBox(height: 8),
            TextButton(
              onPressed: () {
                setState(() {
                  _filter = const MarkedComicsFilter();
                });
              },
              child: Text("重置".tl),
            ),
          ],
        ],
      ),
    );
  }
}

/// Filter bar for [MarkedComicsPage]:
/// - Reading states can be multi-selected (OR logic); empty means all states.
/// - Custom labels can be multi-selected (AND logic).
class MarkedComicsFilterBar extends StatelessWidget {
  const MarkedComicsFilterBar({
    super.key,
    required this.filter,
    required this.onChanged,
    this.matchedCount,
    this.padding = const EdgeInsets.fromLTRB(12, 6, 12, 4),
  });

  final MarkedComicsFilter filter;
  final ValueChanged<MarkedComicsFilter> onChanged;
  final int? matchedCount;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final labels = LocalFavoritesManager().getMarkLabels();
    final theme = Theme.of(context);

    return Padding(
      padding: padding,
      child: Row(
        children: [
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  FilterChip(
                    label: Text("全部".tl),
                    selected: filter.states.isEmpty,
                    showCheckmark: false,
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    onSelected: (_) {
                      if (filter.states.isNotEmpty) {
                        onChanged(
                          filter.copyWith(states: const <ReadingState>{}),
                        );
                      }
                    },
                  ),
                  for (final state in ReadingState.values) ...[
                    const SizedBox(width: 6),
                    FilterChip(
                      label: Text(state.labelKey.tl),
                      selected: filter.states.contains(state),
                      visualDensity: VisualDensity.compact,
                      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      onSelected: (selected) {
                        final next = Set<ReadingState>.from(filter.states);
                        if (selected) {
                          next.add(state);
                        } else {
                          next.remove(state);
                        }
                        onChanged(filter.copyWith(states: next));
                      },
                    ),
                  ],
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
          if (matchedCount != null) ...[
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
                onPressed: () => onChanged(const MarkedComicsFilter()),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class MarkedComicTile extends ComicTile {
  MarkedComicTile({
    super.key,
    required this.item,
    required this.onOpen,
  }) : _favoriteItem = item.toFavoriteItem();

  final MarkedComic item;
  final VoidCallback onOpen;
  final FavoriteItem _favoriteItem;

  bool get _isDownloaded {
    final dm = DownloadManager();
    if (dm.path == null) return false;
    try {
      return dm.isExists(_favoriteItem.toDownloadId());
    } catch (_) {
      return false;
    }
  }

  File? _cachedLocalCoverFile() {
    // Not LocalFavoriteTile.cache: it is keyed by id alone, and ids of
    // different sources collide.
    if (item.coverPath.isEmpty) return null;
    if (item.coverPath.startsWith("file://")) {
      final dm = DownloadManager();
      if (dm.path != null) {
        try {
          final file = dm.getCover(item.coverPath.replaceFirst("file://", ""));
          if (file.existsSync()) return file;
        } catch (_) {}
      }
      return null;
    }
    final dataPath = App.dataPath;
    if (dataPath.isNotEmpty) {
      final hash =
          md5.convert(const Utf8Encoder().convert(item.coverPath)).toString();
      final file = File("$dataPath/favoritesCover/$hash.jpg");
      if (file.existsSync()) {
        return file;
      }
    }
    return null;
  }

  @override
  bool get handlesMarks => true;

  @override
  bool get showFavorite => false;

  @override
  String get title => item.displayName;

  @override
  String get subTitle => item.author;

  @override
  String get description {
    final sourceName = item.displaySource;
    if (item.updatedAt > 0) {
      final timeStr =
          timeToString(DateTime.fromMillisecondsSinceEpoch(item.updatedAt));
      return "$timeStr | $sourceName";
    }
    return sourceName;
  }

  @override
  String? get badge => _isDownloaded ? "已下载".tl : null;

  @override
  Widget? buildSubDescription(BuildContext context) =>
      ComicMarksStrip(comic: _favoriteItem);

  @override
  Widget? buildBriefSubDescription(BuildContext context) =>
      ComicMarksStrip(comic: _favoriteItem, brief: true);

  @override
  Widget get image {
    File? downloadedCover;
    if (_isDownloaded) {
      try {
        downloadedCover =
            DownloadManager().getCover(_favoriteItem.toDownloadId());
        if (!downloadedCover.existsSync()) downloadedCover = null;
      } catch (_) {
        downloadedCover = null;
      }
    }
    if (downloadedCover != null) {
      return Image.file(
        downloadedCover,
        fit: BoxFit.cover,
        height: double.infinity,
        width: double.infinity,
        filterQuality: FilterQuality.medium,
        errorBuilder: (context, _, __) => const Center(
          child: Icon(Icons.menu_book_outlined, size: 28),
        ),
      );
    }
    final localFile = _cachedLocalCoverFile();
    if (localFile != null) {
      return Image.file(
        localFile,
        fit: BoxFit.cover,
        height: double.infinity,
        width: double.infinity,
        filterQuality: FilterQuality.medium,
        errorBuilder: (context, _, __) => const Center(
          child: Icon(Icons.menu_book_outlined, size: 28),
        ),
      );
    }
    // A cover from a download that has been deleted cannot be fetched.
    if (!item.coverPath.startsWith("http")) {
      return Builder(
        builder: (context) => ColoredBox(
          color: Theme.of(context).colorScheme.secondaryContainer,
          child: Center(
            child: Icon(
              Icons.menu_book_outlined,
              size: 28,
              color: Theme.of(context).colorScheme.onSecondaryContainer,
            ),
          ),
        ),
      );
    }
    final sourceKey = thumbnailSourceKey(item.type.comicSourceOrNull?.key);
    final headers = <String, String>{
      if (item.type == FavoriteType.ehentai) "cookie": EhNetwork().cookiesStr,
      if (item.type == FavoriteType.ehentai) "Referer": EhNetwork().ehBaseUrl,
      if (item.type == FavoriteType.ehentai ||
          item.type == FavoriteType.hitomi)
        "User-Agent": webUA,
      if (item.type == FavoriteType.hitomi) "Referer": "https://hitomi.la/",
      if (item.type == FavoriteType.jm) ...getImgHeaders(),
    };
    return AnimatedImage(
      image: CachedImageProvider(
        item.coverPath,
        headers: headers.isEmpty ? null : headers,
        sourceKey: sourceKey,
      ),
      fit: BoxFit.cover,
      width: double.infinity,
      height: double.infinity,
    );
  }

  @override
  void onTap_() => onOpen();

  @override
  void onLongTap_() {
    final dialogContext = App.globalContext;
    if (dialogContext == null) return;
    showDialog(
      context: dialogContext,
      builder: (context) => Dialog(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 400),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                  child: SelectableText(
                    title.replaceAll("\n", ""),
                    style: const TextStyle(fontSize: 22),
                  ),
                ),
                const Divider(),
                ListTile(
                  leading: const Icon(Icons.article),
                  title: Text("查看详情".tl),
                  onTap: () {
                    Navigator.of(context).pop();
                    onOpen();
                  },
                ),
                ListTile(
                  leading: const Icon(Icons.label_outline),
                  title: Text("标记".tl),
                  onTap: () {
                    Navigator.of(context).pop();
                    showComicMarksDialog(_favoriteItem);
                  },
                ),
                if (item.hasInfo)
                  ListTile(
                    leading: const Icon(Icons.search),
                    title: Text("搜索".tl),
                    onTap: () {
                      Navigator.of(context).pop();
                      (App.mainNavigatorKey?.currentContext ?? context).to(
                        () => PreSearchPage(initialValue: title),
                      );
                    },
                  ),
                ListTile(
                  leading: const Icon(Icons.label_off_outlined),
                  title: Text("清除标记".tl),
                  onTap: () {
                    Navigator.of(context).pop();
                    LocalFavoritesManager()
                        .clearComicMarks(item.target, item.type);
                  },
                ),
                const SizedBox(height: 16),
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  void onSecondaryTap_(TapDownDetails details) {
    final menuContext = App.globalContext;
    if (menuContext == null) return;
    showDesktopMenu(
      menuContext,
      Offset(details.globalPosition.dx, details.globalPosition.dy),
      [
        DesktopMenuEntry(
          text: "查看".tl,
          onClick: () => Future.microtask(onOpen),
        ),
        DesktopMenuEntry(
          text: "标记".tl,
          onClick: () =>
              Future.microtask(() => showComicMarksDialog(_favoriteItem)),
        ),
        if (item.hasInfo)
          DesktopMenuEntry(
            text: "搜索".tl,
            onClick: () => Future.microtask(() {
              (App.mainNavigatorKey?.currentContext ?? menuContext).to(
                () => PreSearchPage(initialValue: title),
              );
            }),
          ),
        DesktopMenuEntry(
          text: "清除标记".tl,
          onClick: () => Future.microtask(
            () => LocalFavoritesManager()
                .clearComicMarks(item.target, item.type),
          ),
        ),
      ],
    );
  }
}
