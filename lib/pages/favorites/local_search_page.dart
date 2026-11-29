import 'dart:async';

import 'package:flutter/material.dart';
import 'package:pica_comic/foundation/pair.dart';
import 'package:pica_comic/foundation/ui_mode.dart';
import 'package:pica_comic/tools/translations.dart';
import 'package:pica_comic/components/components.dart';
import '../../foundation/app.dart';
import '../../foundation/local_favorites.dart';
import 'local_favorites.dart';
import 'local_favorites_marks.dart';
import 'main_favorites_page.dart';

class LocalSearchPage extends StatefulWidget {
  /// Search page for local favorites
  const LocalSearchPage({super.key, this.folder});

  final String? folder;

  @override
  State<LocalSearchPage> createState() => _LocalSearchPageState();
}

class _LocalSearchPageState extends StateWithController<LocalSearchPage> {
  var comics = <FavoriteItemWithFolderInfo>[];

  String keyword = "";

  MarkFilter filter = const MarkFilter();

  late bool searchInCurrentFolder;

  final controller = TextEditingController();

  final _focusNode = FocusNode();

  Timer? _focusTimer;

  String? get _activeFolder => searchInCurrentFolder ? widget.folder : null;

  bool get _searchingAllFolders => _activeFolder == null;

  bool get _hasKeyword => keyword.trim().isNotEmpty;

  bool get _hasQuery => _hasKeyword || filter.isActive;

  void _sanitizeFilter() {
    final validLabelIds =
        LocalFavoritesManager().getMarkLabels().map((e) => e.id).toSet();
    filter = filter.sanitize(validLabelIds);
  }

  void search() {
    _sanitizeFilter();
    if (!_hasQuery) {
      comics = [];
    } else {
      comics = LocalFavoritesManager().search(
        keyword,
        folder: _activeFolder,
        state: filter.state,
        labelIds: filter.labelIds,
      );
    }
  }

  void _onMarksChanged() {
    if (!mounted) return;
    setState(() {
      search();
    });
  }

  @override
  void initState() {
    searchInCurrentFolder = widget.folder != null;
    super.initState();
    LocalFavoritesManager().marksVersion.addListener(_onMarksChanged);
    // Re-run search when external actions (e.g. editing tags) trigger update().
    StateController.findOrNull(tag: tag)
        ?.stateUpdaters
        .insert(0, Pair(null, search));
    _focusTimer = Timer(const Duration(milliseconds: 200), () {
      if (mounted) {
        _focusNode.requestFocus();
      }
    });
  }

  @override
  void dispose() {
    LocalFavoritesManager().marksVersion.removeListener(_onMarksChanged);
    _focusTimer?.cancel();
    controller.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Material(
      child: Column(
        children: [
          SizedBox(
            height:
                UiMode.m1(context) ? MediaQuery.of(context).padding.top : null,
          ),
          Container(
            height: 56,
            width: double.infinity,
            decoration: BoxDecoration(
                border: Border(
                    bottom: BorderSide(
                        color: Theme.of(context).colorScheme.outline,
                        width: 0.8))),
            child: Row(
              children: [
                Tooltip(
                  message: "Back",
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
                    controller: controller,
                    decoration: InputDecoration(
                      border: InputBorder.none,
                      hintText: _activeFolder != null
                          ? "在 @folder 中搜索".tlParams({"folder": _activeFolder!})
                          : "搜索".tl,
                    ),
                    onSubmitted: (s) => setState(() {
                      keyword = s;
                      search();
                    }),
                    onChanged: (s) => setState(() {
                      keyword = s;
                      search();
                    }),
                  ),
                ),
                if (keyword.isNotEmpty)
                  Tooltip(
                    message: "clear",
                    child: IconButton(
                      icon: const Icon(Icons.clear_rounded),
                      onPressed: () {
                        controller.clear();
                        setState(() {
                          keyword = "";
                          search();
                        });
                      },
                    ),
                  ),
                if (comics.isNotEmpty)
                  Tooltip(
                    message: "create folder",
                    child: IconButton(
                      icon: const Icon(Icons.create_new_folder_outlined),
                      onPressed: () {
                        showConfirmDialog(
                          App.globalContext!,
                          "创建收藏夹".tl,
                          "从当前的搜索结果创建新的收藏夹".tl,
                          () {
                            var name = LocalFavoritesManager()
                                .createFolder("search result", true);
                            for (var comic in comics) {
                              LocalFavoritesManager()
                                  .addComic(name, comic.comic);
                            }
                            StateController.findOrNull<
                                    FavoritesPageController>()
                                ?.update();
                          },
                        );
                      },
                    ),
                  ),
              ],
            ),
          ),
          if (widget.folder != null || _hasQuery)
            SizedBox(
              width: double.infinity,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  alignment: WrapAlignment.spaceBetween,
                  children: [
                    if (widget.folder != null)
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        children: [
                          ChoiceChip(
                            label: Text("当前收藏夹".tl),
                            selected: searchInCurrentFolder,
                            onSelected: (_) {
                              if (!searchInCurrentFolder) {
                                setState(() {
                                  searchInCurrentFolder = true;
                                  search();
                                });
                              }
                            },
                          ),
                          ChoiceChip(
                            label: Text("全部收藏夹".tl),
                            selected: !searchInCurrentFolder,
                            onSelected: (_) {
                              if (searchInCurrentFolder) {
                                setState(() {
                                  searchInCurrentFolder = false;
                                  search();
                                });
                              }
                            },
                          ),
                        ],
                      ),
                    if (_hasQuery)
                      Text(
                        "@num 个结果".tlParams({"num": comics.length.toString()}),
                        style: TextStyle(
                          fontSize: 13,
                          color: Theme.of(context).colorScheme.outline,
                        ),
                      ),
                  ],
                ),
              ),
            ),
          MarkFilterBar(
            filter: filter,
            showCount: false,
            onChanged: (next) {
              setState(() {
                filter = next;
                search();
              });
            },
          ),
          Expanded(
            child: _hasQuery && comics.isEmpty
                ? Center(
                    child: Text(
                      "没有找到".tl,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.outline,
                      ),
                    ),
                  )
                : GridView.builder(
                    primary: false,
                    gridDelegate: SliverGridDelegateWithComics(),
                    itemCount: comics.length,
                    padding: EdgeInsets.zero,
                    itemBuilder: (BuildContext context, int index) {
                      return LocalFavoriteTile(
                        comics[index].comic,
                        comics[index].folder,
                        () => setState(() {
                          search();
                        }),
                        true,
                        showFolderInfo: _searchingAllFolders,
                      );
                    },
                  ),
          )
        ],
      ),
    );
  }

  @override
  Object? get tag => "local_search_page";
}
