import 'dart:async';

import 'package:flutter/material.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/ui_mode.dart';
import 'package:pica_comic/network/base_comic.dart';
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
  late final NetworkFavoritesSearcher _searcher;
  late final String _sourceKey;

  final _controller = TextEditingController();
  final _focusNode = FocusNode();
  Timer? _focusTimer;

  String _keyword = "";

  bool get _hasKeyword => _keyword.trim().isNotEmpty;

  @override
  void initState() {
    super.initState();
    _sourceKey = sourceKeyOfFavorites(widget.data);
    _searcher = NetworkFavoritesSearcher(
      loadPage: (page) => widget.data.loadComic(page, widget.folderId),
      pageDelay: widget.pageDelay,
      maxPages: widget.maxPages,
      onChange: _onSearcherChanged,
    );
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
        _searcher.start();
      }
    });
  }

  List<BaseComic> _visibleMatches() {
    if (!_hasKeyword) return const [];
    final matched = _searcher.filter(_keyword);
    if (!appdata.appSettings.fullyHideBlockedWorks) {
      return matched;
    }
    return [
      for (final comic in matched)
        if (isBlocked(comic) == null) comic,
    ];
  }

  @override
  void dispose() {
    _searcher.dispose();
    _focusTimer?.cancel();
    _controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final matches = _visibleMatches();
    final outlineColor = Theme.of(context).colorScheme.outline;

    return Material(
      child: Column(
        children: [
          SizedBox(
            height:
                UiMode.m1(context) ? MediaQuery.of(context).padding.top : null,
          ),
          _buildTopBar(context),
          if (!_searcher.isIdle || _hasKeyword)
            _buildStatusLine(context, matches.length),
          Expanded(
            child: _buildBody(context, matches, outlineColor),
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
              decoration: InputDecoration(
                border: InputBorder.none,
                hintText:
                    "在 @folder 中搜索".tlParams({"folder": widget.folderName}),
              ),
              onSubmitted: _updateKeyword,
              onChanged: _updateKeyword,
            ),
          ),
          if (_keyword.isNotEmpty)
            Tooltip(
              message: "清除".tl,
              child: IconButton(
                icon: const Icon(Icons.clear_rounded),
                onPressed: () {
                  _controller.clear();
                  _updateKeyword("");
                },
              ),
            ),
        ],
      ),
    );
  }

  String _loadedPagesText() {
    if (_searcher.totalPages != null) {
      return "已加载 @loaded 页，共 @total 页".tlParams({
        "loaded": _searcher.loadedPages.toString(),
        "total": _searcher.totalPages.toString(),
      });
    }
    return "已加载 @loaded 页".tlParams({
      "loaded": _searcher.loadedPages.toString(),
    });
  }

  Widget _buildStatusLine(BuildContext context, int matchCount) {
    final outlineColor = Theme.of(context).colorScheme.outline;
    final errorColor = Theme.of(context).colorScheme.error;
    final textStyle = TextStyle(fontSize: 13, color: outlineColor);

    final statusChildren = <Widget>[];
    if (_searcher.isLoading) {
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
          onPressed: _searcher.stop,
          style: TextButton.styleFrom(
            visualDensity: VisualDensity.compact,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            minimumSize: const Size(0, 32),
          ),
          child: Text("停止".tl),
        ),
      );
    } else if (_searcher.hasError) {
      statusChildren.add(Icon(Icons.error_outline, size: 16, color: errorColor));
      statusChildren.add(
        Text(
          _searcher.errorMessage!,
          style: TextStyle(fontSize: 13, color: errorColor),
        ),
      );
      statusChildren.add(
        TextButton(
          onPressed: _searcher.retry,
          style: TextButton.styleFrom(
            visualDensity: VisualDensity.compact,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            minimumSize: const Size(0, 32),
          ),
          child: Text("重试".tl),
        ),
      );
    } else if (_searcher.isStopped) {
      statusChildren.add(Text(_loadedPagesText(), style: textStyle));
      statusChildren.add(
        TextButton(
          onPressed: _searcher.resume,
          style: TextButton.styleFrom(
            visualDensity: VisualDensity.compact,
            padding: const EdgeInsets.symmetric(horizontal: 8),
            minimumSize: const Size(0, 32),
          ),
          child: Text("继续".tl),
        ),
      );
    } else if (_searcher.isDone) {
      final doneText = _searcher.reachedPageLimit
          ? "已达 @pages 页上限，共加载 @num 本".tlParams({
              "pages": _searcher.loadedPages.toString(),
              "num": _searcher.comics.length.toString(),
            })
          : "已加载全部 @num 本".tlParams({
              "num": _searcher.comics.length.toString(),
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

  Widget _buildBody(
    BuildContext context,
    List<BaseComic> matches,
    Color outlineColor,
  ) {
    if (!_hasKeyword) {
      return Center(
        child: Text(
          "输入关键词开始搜索".tl,
          style: TextStyle(color: outlineColor),
        ),
      );
    }
    if (matches.isEmpty) {
      if (_searcher.isDone) {
        return Center(
          child: Text(
            "没有找到".tl,
            style: TextStyle(color: outlineColor),
          ),
        );
      }
      if (_searcher.isLoading) {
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
