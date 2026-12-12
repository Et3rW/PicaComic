import 'dart:io';

import 'package:flutter/material.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/image_loader/cached_image.dart';
import 'package:pica_comic/foundation/ui_mode.dart';
import 'package:pica_comic/network/download_recovery.dart';
import 'package:pica_comic/network/eh_network/eh_main_network.dart';
import 'package:pica_comic/network/jm_network/headers.dart';
import 'package:pica_comic/tools/translations.dart';

class DownloadRecoveryPage extends StatefulWidget {
  const DownloadRecoveryPage({super.key, this.service});

  final DownloadRecoveryService? service;

  @override
  State<DownloadRecoveryPage> createState() => _DownloadRecoveryPageState();
}

class _DownloadRecoveryPageState extends State<DownloadRecoveryPage> {
  late final DownloadRecoveryService _service =
      widget.service ?? DownloadRecoveryService();

  bool _loading = true;
  bool _recoveredAny = false;
  List<UnlinkedDownloadFolder> _folders = [];

  @override
  void initState() {
    super.initState();
    _scan();
  }

  Future<void> _scan() async {
    setState(() {
      _loading = true;
    });
    try {
      final folders = await _service.scanInBackground();
      if (!mounted) return;
      setState(() {
        _folders = folders;
      });
    } catch (e) {
      if (mounted) {
        showToast(message: e.toString());
      }
    } finally {
      if (mounted) {
        setState(() {
          _loading = false;
        });
      }
    }
  }

  Future<void> _openFolder(int index) async {
    final folder = _folders[index];
    final recovered = await Navigator.of(context).push<bool>(
      MaterialPageRoute(
        builder: (_) => DownloadRecoveryMatchPage(
          folder: folder,
          service: _service,
        ),
      ),
    );
    if (recovered == true && mounted) {
      setState(() {
        _folders.removeWhere((f) => f.directoryName == folder.directoryName);
        _recoveredAny = true;
      });
    }
  }

  String _formatStructure(UnlinkedDownloadFolder folder) {
    final sizeStr = folder.sizeMB.toStringAsFixed(2);
    if (folder.hasChapters) {
      return "@ep 章 · @img 张图片 · @size MB".tlParams({
        "ep": folder.chapterNumbers.length.toString(),
        "img": folder.imageCount.toString(),
        "size": sizeStr,
      });
    }
    return "@img 张图片 · @size MB".tlParams({
      "img": folder.imageCount.toString(),
      "size": sizeStr,
    });
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          Navigator.of(context).pop(_recoveredAny);
        }
      },
      child: Scaffold(
        body: SmoothCustomScrollView(
          slivers: [
            SliverAppbar(
              radius: UiMode.m1(context) ? 0 : 16,
              leading: IconButton(
                onPressed: () => Navigator.of(context).pop(_recoveredAny),
                icon: const Icon(Icons.arrow_back),
              ),
              title: Text("恢复下载记录".tl),
              actions: [
                Tooltip(
                  message: "重新扫描".tl,
                  child: IconButton(
                    icon: const Icon(Icons.refresh),
                    onPressed: _loading ? null : _scan,
                  ),
                ),
              ],
            ),
            if (_loading)
              const SliverFillRemaining(
                child: Center(child: CircularProgressIndicator()),
              )
            else if (_folders.isEmpty)
              SliverFillRemaining(
                child: Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.check_circle_outline,
                          size: 48,
                          color: colorScheme.outline,
                        ),
                        const SizedBox(height: 12),
                        Text(
                          "没有发现未记录的下载文件夹".tl,
                          style: Theme.of(context).textTheme.titleMedium,
                          textAlign: TextAlign.center,
                        ),
                      ],
                    ),
                  ),
                ),
              )
            else ...[
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                  child: Text(
                    "发现 @num 个未记录的文件夹".tlParams({
                      "num": _folders.length.toString(),
                    }),
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                  ),
                ),
              ),
              SliverList(
                delegate: SliverChildBuilderDelegate(
                  (context, index) => _buildFolderTile(context, index),
                  childCount: _folders.length,
                ),
              ),
              const SliverPadding(padding: EdgeInsets.only(bottom: 24)),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildFolderTile(BuildContext context, int index) {
    final folder = _folders[index];
    final colorScheme = Theme.of(context).colorScheme;
    final hasCandidate = folder.candidates.isNotEmpty;
    final firstCandidate = hasCandidate ? folder.candidates.first : null;

    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      elevation: 0,
      color: colorScheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: colorScheme.outlineVariant.withValues(alpha: 0.5),
        ),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => _openFolder(index),
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Row(
            children: [
              _FolderCover(coverFile: folder.coverFile),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      folder.directoryName,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      _formatStructure(folder),
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: colorScheme.onSurfaceVariant,
                          ),
                    ),
                    const SizedBox(height: 6),
                    if (firstCandidate != null)
                      Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 2,
                        ),
                        decoration: BoxDecoration(
                          color: colorScheme.primaryContainer,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          folder.candidates.length > 1
                              ? "${"候选".tl}: [${firstCandidate.sourceName}] ${firstCandidate.title} (+${folder.candidates.length - 1})"
                              : "${"候选".tl}: [${firstCandidate.sourceName}] ${firstCandidate.title}",
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style:
                              Theme.of(context).textTheme.labelSmall?.copyWith(
                                    color: colorScheme.onPrimaryContainer,
                                  ),
                        ),
                      )
                    else
                      Text(
                        "未找到".tl,
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                              color: colorScheme.outline,
                            ),
                      ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Icon(
                Icons.chevron_right,
                color: colorScheme.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class DownloadRecoveryMatchPage extends StatefulWidget {
  const DownloadRecoveryMatchPage({
    super.key,
    required this.folder,
    required this.service,
  });

  final UnlinkedDownloadFolder folder;
  final DownloadRecoveryService service;

  @override
  State<DownloadRecoveryMatchPage> createState() =>
      _DownloadRecoveryMatchPageState();
}

class _DownloadRecoveryMatchPageState extends State<DownloadRecoveryMatchPage> {
  late final TextEditingController _searchController;
  late final List<ComicSource> _sources;
  ComicSource? _selectedSource;

  bool _searching = false;
  bool _loadingMore = false;
  bool _hasSearched = false;
  String? _searchError;
  int _page = 1;
  int? _maxPage;
  int _searchRequestId = 0;
  ComicSource? _lastSearchSource;
  String? _lastSearchKeyword;
  final List<RecoveryCandidate> _searchResults = [];
  /// Hitomi's results of the current search; a new list for each search, so
  /// a late answer to an earlier one cannot fill it.
  List<int> _hitomiIdsCache = [];

  @override
  void initState() {
    super.initState();
    _searchController = TextEditingController(
      text: suggestedSearchKeyword(widget.folder.directoryName),
    );
    _sources = ComicSource.sources.isNotEmpty
        ? List<ComicSource>.from(ComicSource.sources)
        : List<ComicSource>.from(ComicSource.builtIn);
    _selectedSource = _sources.firstWhere(
      isRecoverySearchSupported,
      orElse: () => _sources.first,
    );
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  bool get _canLoadMore {
    if (_searching || _loadingMore || _searchResults.isEmpty) return false;
    if (_lastSearchSource == null || _lastSearchKeyword == null) return false;
    if (_selectedSource?.key != _lastSearchSource?.key) return false;
    if (_maxPage != null && _page >= _maxPage!) return false;
    return true;
  }

  Future<void> _performSearch({bool loadMore = false}) async {
    final ComicSource? source;
    final String keyword;
    if (loadMore) {
      if (_searching || _loadingMore) return;
      source = _lastSearchSource;
      keyword = _lastSearchKeyword ?? '';
      if (source == null || keyword.isEmpty) return;
    } else {
      source = _selectedSource;
      if (source == null) return;
      keyword = _searchController.text.trim();
      if (keyword.isEmpty) {
        showToast(message: "请输入搜索关键词".tl);
        return;
      }
    }

    if (!isRecoverySourceSupported(source.key)) {
      _searchRequestId++;
      setState(() {
        _searching = false;
        _loadingMore = false;
        _hasSearched = true;
        _searchError = "该漫画源暂不支持恢复".tl;
        _searchResults.clear();
        _lastSearchSource = null;
        _lastSearchKeyword = null;
      });
      return;
    }
    if (!isRecoverySearchSupported(source)) {
      _searchRequestId++;
      setState(() {
        _searching = false;
        _loadingMore = false;
        _hasSearched = true;
        _searchError = "该漫画源暂不支持搜索".tl;
        _searchResults.clear();
        _lastSearchSource = null;
        _lastSearchKeyword = null;
      });
      return;
    }

    final requestId = ++_searchRequestId;
    final nextPage = loadMore ? _page + 1 : 1;
    setState(() {
      if (loadMore) {
        _loadingMore = true;
      } else {
        _searching = true;
        _loadingMore = false;
        _hasSearched = true;
        _searchError = null;
        _searchResults.clear();
        _page = 1;
        _maxPage = null;
        _lastSearchSource = source;
        _lastSearchKeyword = keyword;
        _hitomiIdsCache = [];
      }
    });

    try {
      final res = await widget.service.searchSource(
        source,
        keyword,
        page: nextPage,
        hitomiIdsCache: _hitomiIdsCache,
      );
      if (!mounted || requestId != _searchRequestId) return;

      setState(() {
        _searching = false;
        _loadingMore = false;
        if (res.error) {
          if (!loadMore) {
            _searchError = res.errorMessage ?? "搜索失败".tl;
          } else {
            showToast(message: res.errorMessage ?? "搜索失败".tl);
          }
        } else {
          _page = nextPage;
          if (res.subData is int) {
            _maxPage = res.subData as int;
          } else if (res.data.isEmpty) {
            _maxPage = nextPage;
          }
          _searchResults.addAll(res.data);
        }
      });
    } catch (e) {
      if (!mounted || requestId != _searchRequestId) return;
      final message = e.toString();
      setState(() {
        _searching = false;
        _loadingMore = false;
        if (!loadMore) {
          _searchError = message;
        }
      });
      if (loadMore) {
        showToast(message: message);
      }
    }
  }

  /// A record being written: the page stays, and no second one starts.
  bool _recovering = false;

  Future<void> _confirmAndRecover(RecoveryCandidate candidate) async {
    if (_recovering) return;
    if (!candidate.isSupported) {
      showToast(message: "该漫画源暂不支持恢复".tl);
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text("确认恢复".tl),
        content: Text(
          "将文件夹「@folder」关联为 [@source] @title?\n仅写入下载记录，不会移动或修改图片文件。".tlParams({
            "folder": widget.folder.directoryName,
            "source": candidate.sourceName,
            "title": candidate.title,
          }),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text("取消".tl),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text("确认".tl),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted || _recovering) return;

    setState(() => _recovering = true);
    var canceled = false;
    final loading = showLoadingDialog(
      context,
      onCancel: () => canceled = true,
      allowCancel: false,
      barrierDismissible: false,
      message: "正在获取漫画详情".tl,
    );

    RecoveryResult result;
    try {
      result = await widget.service.recoverFolder(widget.folder, candidate);
    } catch (e) {
      result = RecoveryResult(
        status: RecoveryStatus.failed,
        message: e.toString(),
      );
    } finally {
      if (!canceled) {
        loading.close();
      }
      if (mounted) setState(() => _recovering = false);
    }
    if (!mounted) return;

    switch (result.status) {
      case RecoveryStatus.success:
        showToast(message: "恢复成功".tl);
        Navigator.of(context).pop(true);
      case RecoveryStatus.alreadyExists:
        showDialog(
          context: context,
          builder: (dialogContext) => AlertDialog(
            title: Text("记录已存在".tl),
            content: Text(result.message ?? "该漫画已在下载记录中，未覆盖".tl),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: Text("确认".tl),
              ),
            ],
          ),
        );
      case RecoveryStatus.unsupportedSource:
      case RecoveryStatus.failed:
        showToast(message: result.message ?? "恢复失败".tl);
    }
  }

  String _chaptersSummary(UnlinkedDownloadFolder folder) {
    final nums = folder.chapterNumbers;
    if (nums.length <= 12) {
      return nums.join(', ');
    }
    return '${nums.take(10).join(', ')} ... (${nums.length})';
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final folder = widget.folder;
    final source = _selectedSource;
    final sourceSupported =
        source != null && isRecoverySourceSupported(source.key);
    final searchSupported =
        source != null && isRecoverySearchSupported(source);

    // Not left while a record is being written.
    return PopScope(
      canPop: !_recovering,
      child: Scaffold(
      body: SmoothCustomScrollView(
        slivers: [
          SliverAppbar(
            radius: UiMode.m1(context) ? 0 : 16,
            leading: IconButton(
              // Not while a record is being written.
              onPressed: _recovering
                  ? null
                  : () => Navigator.of(context).pop(false),
              icon: const Icon(Icons.arrow_back),
            ),
            title: Text("选择对应漫画".tl),
          ),
          SliverToBoxAdapter(
            child: Card(
              margin: const EdgeInsets.fromLTRB(12, 8, 12, 8),
              elevation: 0,
              color: colorScheme.surfaceContainerLow,
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Row(
                  children: [
                    _FolderCover(coverFile: folder.coverFile),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            folder.directoryName,
                            style: Theme.of(context).textTheme.titleSmall,
                          ),
                          const SizedBox(height: 4),
                          Text(
                            folder.hasChapters
                                ? "@ep 章 · @img 张图片 · @size MB".tlParams({
                                    "ep": folder.chapterNumbers.length
                                        .toString(),
                                    "img": folder.imageCount.toString(),
                                    "size": folder.sizeMB.toStringAsFixed(2),
                                  })
                                : "@img 张图片 · @size MB".tlParams({
                                    "img": folder.imageCount.toString(),
                                    "size": folder.sizeMB.toStringAsFixed(2),
                                  }),
                            style:
                                Theme.of(context).textTheme.bodySmall?.copyWith(
                                      color: colorScheme.onSurfaceVariant,
                                    ),
                          ),
                          if (folder.hasChapters) ...[
                            const SizedBox(height: 4),
                            Text(
                              "${"已识别章节".tl}: ${_chaptersSummary(folder)}",
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context)
                                  .textTheme
                                  .bodySmall
                                  ?.copyWith(
                                    color: colorScheme.onSurfaceVariant,
                                  ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
              child: Text(
                "本地候选".tl,
                style: Theme.of(context).textTheme.titleSmall,
              ),
            ),
          ),
          if (folder.candidates.isEmpty)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                child: Text(
                  "本地收藏与历史记录中未找到匹配项".tl,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: colorScheme.onSurfaceVariant,
                      ),
                ),
              ),
            )
          else
            SliverList(
              delegate: SliverChildBuilderDelegate(
                (context, index) => _buildCandidateTile(
                  context,
                  folder.candidates[index],
                ),
                childCount: folder.candidates.length,
              ),
            ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Text(
                "手动搜索".tl,
                style: Theme.of(context).textTheme.titleSmall,
              ),
            ),
          ),
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  DropdownButtonFormField<String>(
                    initialValue: _selectedSource?.key,
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: "漫画源".tl,
                      border: const OutlineInputBorder(),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 10,
                      ),
                    ),
                    items: _sources.map((s) {
                      final supported = isRecoverySourceSupported(s.key);
                      final label = supported
                          ? s.name
                          : "${s.name} (${"暂不支持".tl})";
                      return DropdownMenuItem<String>(
                        value: s.key,
                        child: Text(
                          label,
                          overflow: TextOverflow.ellipsis,
                        ),
                      );
                    }).toList(),
                    onChanged: (key) {
                      if (key == null) return;
                      final next = _sources.firstWhere((s) => s.key == key);
                      _searchRequestId++;
                      setState(() {
                        _selectedSource = next;
                        _searching = false;
                        _loadingMore = false;
                        _searchResults.clear();
                        _searchError = null;
                        _hasSearched = false;
                        _page = 1;
                        _maxPage = null;
                        _lastSearchSource = null;
                        _lastSearchKeyword = null;
                        _hitomiIdsCache = [];
                      });
                    },
                  ),
                  const SizedBox(height: 10),
                  if (!sourceSupported)
                    Card(
                      elevation: 0,
                      color: colorScheme.errorContainer,
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Text(
                          "该漫画源暂不支持恢复".tl,
                          style: TextStyle(color: colorScheme.onErrorContainer),
                        ),
                      ),
                    )
                  else if (!searchSupported)
                    Card(
                      elevation: 0,
                      color: colorScheme.errorContainer,
                      child: Padding(
                        padding: const EdgeInsets.all(12),
                        child: Text(
                          "该漫画源暂不支持搜索".tl,
                          style: TextStyle(color: colorScheme.onErrorContainer),
                        ),
                      ),
                    )
                  else
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _searchController,
                            textInputAction: TextInputAction.search,
                            decoration: InputDecoration(
                              hintText: "搜索".tl,
                              border: const OutlineInputBorder(),
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 10,
                              ),
                              suffixIcon: IconButton(
                                icon: const Icon(Icons.clear),
                                onPressed: () => _searchController.clear(),
                              ),
                            ),
                            onSubmitted: (_) {
                              if (!_searching) _performSearch();
                            },
                          ),
                        ),
                        const SizedBox(width: 8),
                        FilledButton.icon(
                          onPressed: _searching ? null : () => _performSearch(),
                          icon: const Icon(Icons.search),
                          label: Text("搜索".tl),
                        ),
                      ],
                    ),
                  const SizedBox(height: 8),
                ],
              ),
            ),
          ),
          if (_searching)
            const SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.all(32),
                child: Center(child: CircularProgressIndicator()),
              ),
            )
          else if (_searchError != null)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  children: [
                    Text(
                      _searchError!,
                      style: TextStyle(color: colorScheme.error),
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: 8),
                    OutlinedButton(
                      onPressed: () => _performSearch(),
                      child: Text("重试".tl),
                    ),
                  ],
                ),
              ),
            )
          else if (_hasSearched && _searchResults.isEmpty)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Center(
                  child: Text(
                    "没有找到相关漫画".tl,
                    style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                  ),
                ),
              ),
            )
          else if (_searchResults.isNotEmpty) ...[
            SliverList(
              delegate: SliverChildBuilderDelegate(
                (context, index) => _buildCandidateTile(
                  context,
                  _searchResults[index],
                ),
                childCount: _searchResults.length,
              ),
            ),
            if (_canLoadMore || _loadingMore)
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Center(
                    child: _loadingMore
                        ? const CircularProgressIndicator()
                        : OutlinedButton(
                            onPressed: () => _performSearch(loadMore: true),
                            child: Text("加载更多".tl),
                          ),
                  ),
                ),
              ),
          ],
          const SliverPadding(padding: EdgeInsets.only(bottom: 32)),
        ],
      ),
    ));
  }

  Widget _buildCandidateTile(
    BuildContext context,
    RecoveryCandidate candidate,
  ) {
    final colorScheme = Theme.of(context).colorScheme;
    final originLabel = switch (candidate.origin) {
      RecoveryCandidateOrigin.favorite =>
        candidate.extra != null && candidate.extra!.isNotEmpty
            ? "${"本地收藏".tl} · ${candidate.extra}"
            : "本地收藏".tl,
      RecoveryCandidateOrigin.history => "历史记录".tl,
      RecoveryCandidateOrigin.search => "搜索结果".tl,
    };

    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      elevation: 0,
      color: colorScheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: colorScheme.outlineVariant.withValues(alpha: 0.4),
        ),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: candidate.isSupported
            ? () => _confirmAndRecover(candidate)
            : null,
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Row(
            children: [
              _CandidateCover(candidate: candidate),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      candidate.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(
                            color: candidate.isSupported
                                ? null
                                : colorScheme.outline,
                          ),
                    ),
                    if (candidate.subTitle.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        candidate.subTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: colorScheme.onSurfaceVariant,
                            ),
                      ),
                    ],
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        _TagChip(
                          text: candidate.sourceName,
                          backgroundColor: colorScheme.secondaryContainer,
                          foregroundColor: colorScheme.onSecondaryContainer,
                        ),
                        _TagChip(
                          text: originLabel,
                          backgroundColor: colorScheme.surfaceContainerHighest,
                          foregroundColor: colorScheme.onSurfaceVariant,
                        ),
                        if (!candidate.isSupported)
                          _TagChip(
                            text: "该漫画源暂不支持恢复".tl,
                            backgroundColor: colorScheme.errorContainer,
                            foregroundColor: colorScheme.onErrorContainer,
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              if (candidate.isSupported)
                Icon(
                  Icons.restore,
                  color: colorScheme.primary,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _FolderCover extends StatelessWidget {
  const _FolderCover({required this.coverFile});

  final File? coverFile;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: Container(
        width: 56,
        height: 76,
        color: colorScheme.surfaceContainerHighest,
        child: coverFile != null
            ? Image.file(
                coverFile!,
                fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => Icon(
                  Icons.folder_outlined,
                  color: colorScheme.onSurfaceVariant,
                ),
              )
            : Icon(
                Icons.folder_outlined,
                color: colorScheme.onSurfaceVariant,
              ),
      ),
    );
  }
}

class _CandidateCover extends StatelessWidget {
  const _CandidateCover({required this.candidate});

  final RecoveryCandidate candidate;

  Map<String, String>? _headersFor(String sourceKey) {
    switch (sourceKey) {
      case 'ehentai':
        return {
          'Cookie': EhNetwork().cookiesStr,
          'User-Agent': webUA,
          'Referer': EhNetwork().ehBaseUrl,
        };
      case 'jm':
        return getImgHeaders();
      case 'hitomi':
        return const {'User-Agent': webUA, 'Referer': 'https://hitomi.la/'};
      case 'htmanga':
      case 'nhentai':
        return const {'User-Agent': webUA};
      default:
        // A source of the user's: its loading config is asked by the image
        // loader, which catches what the source's script throws.
        return null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final url = candidate.cover;
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: Container(
        width: 52,
        height: 70,
        color: colorScheme.surfaceContainerHighest,
        child: url.startsWith('http')
            ? Image(
                image: CachedImageProvider(
                  url,
                  headers: _headersFor(candidate.sourceKey),
                  sourceKey: thumbnailSourceKey(candidate.sourceKey),
                ),
                fit: BoxFit.cover,
                errorBuilder: (_, __, ___) => Icon(
                  Icons.menu_book_outlined,
                  color: colorScheme.onSurfaceVariant,
                ),
              )
            : Icon(
                Icons.menu_book_outlined,
                color: colorScheme.onSurfaceVariant,
              ),
      ),
    );
  }
}

class _TagChip extends StatelessWidget {
  const _TagChip({
    required this.text,
    required this.backgroundColor,
    required this.foregroundColor,
  });

  final String text;
  final Color backgroundColor;
  final Color foregroundColor;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: backgroundColor,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        text,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: foregroundColor,
            ),
      ),
    );
  }
}
