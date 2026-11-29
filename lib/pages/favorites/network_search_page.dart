import 'dart:async';

import 'package:flutter/material.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/ui_mode.dart';
import 'package:pica_comic/network/base_comic.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/tools/translations.dart';

import 'network_favorites_searcher.dart';
import 'random_favorite.dart';

class NetworkFavoriteSearchPage extends StatefulWidget {
  /// Search page for online (network) favorites of a comic source or folder.
  const NetworkFavoriteSearchPage({
    super.key,
    required this.data,
    this.folderId,
    required this.folderName,
    this.pageDelay = NetworkFavoritesSearcher.defaultPageDelay,
    this.maxPages = NetworkFavoritesSearcher.defaultMaxPages,
  });

  final FavoriteData data;
  final String? folderId;
  final String folderName;
  final Duration pageDelay;
  final int maxPages;

  @override
  State<NetworkFavoriteSearchPage> createState() =>
      _NetworkFavoriteSearchPageState();
}

class _NetworkFavoriteSearchPageState extends State<NetworkFavoriteSearchPage> {
  NetworkFavoritesSearcher? _searcher;
  late final String _sourceKey;

  final _controller = TextEditingController();
  final _focusNode = FocusNode();
  Timer? _focusTimer;

  String _keyword = "";

  // Site search mode state (used when widget.data.searchFavorites != null).
  int _siteSearchGen = 0;
  String? _siteSubmittedQuery;
  final List<BaseComic> _siteComics = [];
  int _siteNextPage = 1;
  int? _siteTotalPages;
  bool _siteLoading = false;
  bool _siteHasMore = false;
  String? _siteError;

  bool get _isSiteSearch => widget.data.searchFavorites != null;

  bool get _hasKeyword => _keyword.trim().isNotEmpty;

  @override
  void initState() {
    super.initState();
    _sourceKey = sourceKeyOfFavorites(widget.data);
    if (!_isSiteSearch) {
      _searcher = NetworkFavoritesSearcher(
        loadPage: (page) => widget.data.loadComic(page, widget.folderId),
        pageDelay: widget.pageDelay,
        maxPages: widget.maxPages,
        onChange: _onSearcherChanged,
      );
    }
    _focusTimer = Timer(const Duration(milliseconds: 200), () {
      if (mounted) {
        _focusNode.requestFocus();
      }
    });
  }

  void _onSearcherChanged() {
    if (!mounted) return;
    setState(() {});
  }

  void _updateKeyword(String value) {
    setState(() {
      _keyword = value;
      if (_hasKeyword) {
        _searcher!.start();
      }
    });
  }

  void _resetSiteSearch() {
    _siteSearchGen++;
    _siteSubmittedQuery = null;
    _siteComics.clear();
    _siteNextPage = 1;
    _siteTotalPages = null;
    _siteLoading = false;
    _siteHasMore = false;
    _siteError = null;
  }

  void _onSiteChanged(String value) {
    setState(() {
      _keyword = value;
    });
  }

  void _submitSiteSearch(String value) {
    final trimmed = value.trim();
    _keyword = value;
    if (trimmed.isEmpty) {
      setState(() {
        _resetSiteSearch();
      });
      return;
    }
    if (trimmed == _siteSubmittedQuery) {
      if (_siteError != null && !_siteLoading) {
        _loadNextSitePage();
      }
      return;
    }
    setState(() {
      _siteSearchGen++;
      _siteSubmittedQuery = trimmed;
      _siteComics.clear();
      _siteNextPage = 1;
      _siteTotalPages = null;
      _siteHasMore = true;
      _siteError = null;
      _siteLoading = false;
    });
    _loadNextSitePage();
  }

  Future<void> _loadNextSitePage() async {
    final query = _siteSubmittedQuery;
    if (query == null || _siteLoading || !_siteHasMore) return;
    final gen = _siteSearchGen;
    final page = _siteNextPage;
    setState(() {
      _siteLoading = true;
      _siteError = null;
    });

    Res<List<BaseComic>> res;
    try {
      res = await widget.data.searchFavorites!(query, page, widget.folderId);
    } catch (e) {
      res = Res.error(e.toString());
    }

    if (!mounted || gen != _siteSearchGen) return;

    if (res.error) {
      setState(() {
        _siteLoading = false;
        _siteError = res.errorMessage ?? 'Error';
      });
      return;
    }

    final pageCount = res.subData is int && (res.subData as int) > 0
        ? res.subData as int
        : _siteTotalPages;
    final reachedEnd =
        res.data.isEmpty || (pageCount != null && page >= pageCount);

    setState(() {
      _siteLoading = false;
      _siteTotalPages = pageCount;
      _siteComics.addAll(res.data);
      _siteNextPage = page + 1;
      _siteHasMore = !reachedEnd;
    });
  }

  List<BaseComic> _filterBlocked(List<BaseComic> comics) {
    if (!appdata.appSettings.fullyHideBlockedWorks) {
      return comics;
    }
    return [
      for (final comic in comics)
        if (isBlocked(comic) == null) comic,
    ];
  }

  List<BaseComic> _visibleMatches() {
    if (!_hasKeyword) return const [];
    return _filterBlocked(_searcher!.filter(_keyword));
  }

  @override
  void dispose() {
    _siteSearchGen++;
    _searcher?.dispose();
    _focusTimer?.cancel();
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final outlineColor = Theme.of(context).colorScheme.outline;
    final localMatches = _isSiteSearch ? const <BaseComic>[] : _visibleMatches();

    return Material(
      child: Column(
        children: [
          SizedBox(
            height:
                UiMode.m1(context) ? MediaQuery.of(context).padding.top : null,
          ),
          _buildTopBar(context),
          if (!_isSiteSearch && (!_searcher!.isIdle || _hasKeyword))
            _buildStatusLine(context, localMatches.length),
          Expanded(
            child: ComicMarksScope(
              child: _isSiteSearch
                  ? _buildSiteBody(context, outlineColor)
                  : _buildBody(context, localMatches, outlineColor),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTopBar(BuildContext context) {
    return Container(
      height: 56,
      width: double.infinity,
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(
            color: Theme.of(context).colorScheme.outline,
            width: 0.8,
          ),
        ),
      ),
      child: Row(
        children: [
          Tooltip(
            message: "返回".tl,
            child: IconButton(
              icon: const Icon(Icons.arrow_back_sharp),
              onPressed: () {
                App.back(context);
              },
            ),
          ),
          Expanded(
            child: TextField(
              focusNode: _focusNode,
              controller: _controller,
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                border: InputBorder.none,
                hintText:
                    "在 @folder 中搜索".tlParams({"folder": widget.folderName}),
              ),
              onSubmitted: _isSiteSearch ? _submitSiteSearch : _updateKeyword,
              onChanged: _isSiteSearch ? _onSiteChanged : _updateKeyword,
            ),
          ),
          if (_keyword.isNotEmpty)
            Tooltip(
              message: "清除".tl,
              child: IconButton(
                icon: const Icon(Icons.clear_rounded),
                onPressed: () {
                  _controller.clear();
                  if (_isSiteSearch) {
                    setState(() {
                      _keyword = "";
                      _resetSiteSearch();
                    });
                  } else {
                    _updateKeyword("");
                  }
                },
              ),
            ),
        ],
      ),
    );
  }

  String _loadedPagesText() {
    final searcher = _searcher!;
    if (searcher.totalPages != null) {
      return "已加载 @loaded 页，共 @total 页".tlParams({
        "loaded": searcher.loadedPages.toString(),
        "total": searcher.totalPages.toString(),
      });
    }
    return "已加载 @loaded 页".tlParams({
      "loaded": searcher.loadedPages.toString(),
    });
  }

  Widget _buildStatusLine(BuildContext context, int matchCount) {
    final searcher = _searcher!;
    final outlineColor = Theme.of(context).colorScheme.outline;
    final errorColor = Theme.of(context).colorScheme.error;
    final textStyle = TextStyle(fontSize: 13, color: outlineColor);

    final statusChildren = <Widget>[];
    if (searcher.isLoading) {
      statusChildren.add(
        const SizedBox(
          width: 14,
          height: 14,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
      statusChildren.add(Text(_loadedPagesText(), style: textStyle));
      statusChildren.add(
        TextButton(
          onPressed: searcher.stop,
          style: TextButton.styleFrom(
            visualDensity: VisualDensity.compact,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            minimumSize: const Size(0, 32),
          ),
          child: Text("停止".tl),
        ),
      );
    } else if (searcher.hasError) {
      statusChildren.add(Icon(Icons.error_outline, size: 16, color: errorColor));
      statusChildren.add(
        Text(
          searcher.errorMessage!,
          style: TextStyle(fontSize: 13, color: errorColor),
        ),
      );
      statusChildren.add(
        TextButton(
          onPressed: searcher.retry,
          style: TextButton.styleFrom(
            visualDensity: VisualDensity.compact,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            minimumSize: const Size(0, 32),
          ),
          child: Text("重试".tl),
        ),
      );
    } else if (searcher.isStopped) {
      statusChildren.add(Text(_loadedPagesText(), style: textStyle));
      statusChildren.add(
        TextButton(
          onPressed: searcher.resume,
          style: TextButton.styleFrom(
            visualDensity: VisualDensity.compact,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            minimumSize: const Size(0, 32),
          ),
          child: Text("继续".tl),
        ),
      );
    } else if (searcher.isDone) {
      final doneText = searcher.reachedPageLimit
          ? "已达 @pages 页上限，共加载 @num 本".tlParams({
              "pages": searcher.loadedPages.toString(),
              "num": searcher.comics.length.toString(),
            })
          : "已加载全部 @num 本".tlParams({
              "num": searcher.comics.length.toString(),
            });
      statusChildren.add(Text(doneText, style: textStyle));
    }

    return SizedBox(
      width: double.infinity,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
        child: Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          alignment: WrapAlignment.spaceBetween,
          children: [
            Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: statusChildren,
            ),
            if (_hasKeyword)
              Text(
                "@num 个结果".tlParams({"num": matchCount.toString()}),
                style: textStyle,
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildSiteErrorContent(BuildContext context) {
    final errorColor = Theme.of(context).colorScheme.error;
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.error_outline, color: errorColor),
          const SizedBox(height: 8),
          Text(
            _siteError!,
            textAlign: TextAlign.center,
            style: TextStyle(color: errorColor),
          ),
          const SizedBox(height: 8),
          TextButton(
            onPressed: _loadNextSitePage,
            child: Text("重试".tl),
          ),
        ],
      ),
    );
  }

  Widget _buildSiteBody(BuildContext context, Color outlineColor) {
    if (_siteSubmittedQuery == null) {
      return Center(
        child: Text(
          "输入关键词后按回车搜索".tl,
          style: TextStyle(color: outlineColor),
        ),
      );
    }
    final visibleComics = _filterBlocked(_siteComics);
    if (visibleComics.isEmpty) {
      if (_siteLoading) {
        return const Center(
          child: CircularProgressIndicator(),
        );
      }
      if (_siteError != null) {
        return Center(
          child: _buildSiteErrorContent(context),
        );
      }
      if (!_siteHasMore) {
        return Center(
          child: Text(
            "没有找到".tl,
            style: TextStyle(color: outlineColor),
          ),
        );
      }
    }

    return NotificationListener<ScrollNotification>(
      onNotification: (notification) {
        if (!_siteHasMore || _siteLoading || _siteError != null) {
          return false;
        }
        final scrollingDown = (notification is ScrollUpdateNotification &&
                (notification.scrollDelta ?? 0) > 0) ||
            (notification is OverscrollNotification &&
                notification.overscroll > 0);
        if (scrollingDown && notification.metrics.extentAfter <= 200) {
          _loadNextSitePage();
        }
        return false;
      },
      child: CustomScrollView(
        key: ValueKey('site_search_$_siteSearchGen'),
        primary: false,
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          SliverGrid(
            delegate: SliverChildBuilderDelegate(
              (context, index) {
                return buildComicTile(
                    context, visibleComics[index], _sourceKey);
              },
              childCount: visibleComics.length,
            ),
            gridDelegate: SliverGridDelegateWithComics(),
          ),
          if (_siteLoading)
            const SliverToBoxAdapter(
              child: ListLoadingIndicator(),
            )
          else if (_siteError != null)
            SliverToBoxAdapter(
              child: Center(
                child: _buildSiteErrorContent(context),
              ),
            )
          else
            const SliverToBoxAdapter(
              child: SizedBox(height: 24),
            ),
        ],
      ),
    );
  }

  Widget _buildBody(
    BuildContext context,
    List<BaseComic> matches,
    Color outlineColor,
  ) {
    final searcher = _searcher!;
    if (!_hasKeyword) {
      return Center(
        child: Text(
          "输入关键词开始搜索".tl,
          style: TextStyle(color: outlineColor),
        ),
      );
    }
    if (matches.isEmpty) {
      if (searcher.isDone) {
        return Center(
          child: Text(
            "没有找到".tl,
            style: TextStyle(color: outlineColor),
          ),
        );
      }
      if (searcher.isLoading) {
        return const Center(
          child: CircularProgressIndicator(),
        );
      }
      return const SizedBox.shrink();
    }
    return GridView.builder(
      primary: false,
      gridDelegate: SliverGridDelegateWithComics(),
      itemCount: matches.length,
      padding: EdgeInsets.zero,
      itemBuilder: (BuildContext context, int index) {
        return buildComicTile(context, matches[index], _sourceKey);
      },
    );
  }
}
