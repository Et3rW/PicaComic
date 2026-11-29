import 'dart:collection';

import 'package:pica_comic/comic_source/comic_source.dart';
import 'package:pica_comic/network/nhentai_network/login.dart';
import 'package:pica_comic/network/nhentai_network/login_flow.dart';
import 'package:pica_comic/network/nhentai_network/nhentai_main_network.dart';
import 'package:pica_comic/network/nhentai_network/page_parser.dart';
import 'package:pica_comic/network/nhentai_network/tag_settings.dart';
import 'package:pica_comic/pages/nhentai/tag_stack_page.dart';
import 'package:pica_comic/network/nhentai_network/tags.dart';
import 'package:flutter/material.dart';
import 'package:pica_comic/components/components.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/image_loader/cached_image.dart';
import 'package:pica_comic/foundation/local_favorites.dart';
import 'package:pica_comic/network/res.dart';
import 'package:pica_comic/pages/comic_page.dart';
import 'package:pica_comic/pages/nhentai/comic_page.dart';
import 'package:pica_comic/tools/tags_translation.dart';
import '../../base.dart';
import '../../foundation/history.dart';
import '../../pages/reader/comic_reading_page.dart';

final nhentai = ComicSource.named(
  name: 'nhentai',
  key: 'nhentai',
  filePath: 'built-in',
  favoriteData: FavoriteData(
    key: "nhentai",
    title: "nhentai",
    multiFolder: false,
    loadComic: (i, [folder]) => NhentaiNetwork().getFavorites(i),
    searchFavorites: (keyword, page, [folder]) =>
        NhentaiNetwork().getFavorites(page, query: keyword),
    loadFolders: null,
  ),
  categoryData: CategoryData(
    title: "nhentai",
    key: "nhentai",
    categories: [
      // Every gallery: no tag, not even a language.
      const FixedCategoryPart("默认", ["全部"], "category", ["/all/all"]),
      const FixedCategoryPart("language", ["中文", "日本語", "english"], "category",
          ["/language/chinese", "/language/japanese", "/language/english"]),
      RandomCategoryPartWithRuntimeData(
          "Tags", () => nhentaiTags.values.toList(), 50, "search"),
    ],
    enableRankingPage: false,
    buttons: [
      CategoryButtonData(
        label: "推荐",
        onTap: () => App.mainNavigatorKey?.currentContext?.to(
          () => const ComicPage(sourceKey: "nhentai", id: ""),
        ),
      ),
    ],
  ),
  categoryComicsData: CategoryComicsData.named(
    load: (category, param, options, page) async {
      var [_, type, name] = param!.split('/');
      var sort = NhentaiSort.fromValue(options[0]);
      if (type == 'all') {
        // Nothing picked, so not the search's language either; the tags the
        // user always excludes still are.
        return NhentaiNetwork().getAllComics(page, sort,
            excludes: NhentaiTagSettings.applyDefaultExcludes(''));
      }
      var lang = int.tryParse(appdata.settings[69]) ?? 0;
      if (type == 'combo') {
        // Several stacked tags, see nhentaiStackParam.
        var query = Uri.decodeComponent(name);
        if (lang != 0 && !RegExp(r'(^|\s)language:').hasMatch(query)) {
          query += " language:${["chinese", "english", "japanese"][lang-1]}";
        }
        return NhentaiNetwork().searchQuery(
            NhentaiTagSettings.applyDefaultExcludes(query), page, sort);
      }
      if (lang != 0) {
        var keyword =
            "$type:$name language:${["chinese", "english", "japanese"][lang-1]}";
        NhentaiNetwork().addSearchHistory(keyword);
        return NhentaiNetwork().searchQuery(
            NhentaiTagSettings.applyDefaultExcludes(keyword), page, sort);
      }
      String? categoryQuery;
      if (NhentaiTagSettings.defaultExcludes.terms.isNotEmpty) {
        try {
          categoryQuery = nhentaiCategoryQuery("/$type/$name");
        } on FormatException {
          // Not a namespace route; keep loading it as before.
        }
      }
      if (categoryQuery != null) {
        // Category routes cannot exclude tags; search the same namespace.
        return NhentaiNetwork().searchQuery(
          NhentaiTagSettings.applyDefaultExcludes(categoryQuery),
          page,
          sort,
        );
      }
      return NhentaiNetwork().getCategoryComics("/$type/$name", page, sort);
    },
    options: [
      CategoryComicsOptions.named(
        options: LinkedHashMap.of({
          "": "最近",
          "&sort=popular-today": "热门 | 今天",
          "&sort=popular-week": "热门 | 一周",
          "&sort=popular-month": "热门 | 本月",
          "&sort=popular": "热门 | 所有时间",
        }),
        notShowWhen: ["random", "latest"],
      ),
    ],
  ),
  account: AccountConfig.named(
    onLogin: (context) async {
      if (await nhLogin()) {
        var source = ComicSource.find('nhentai')!;
        source.data["account"] = 'ok';
        // 备份登录 cookies 到源数据(防 cookies.db 丢失/未持久化导致每次启动掉登录)
        // 同时保留刷新凭据;先清旧备份,避免混入上一账号的数据。
        final authCookies = NhentaiNetwork()
            .cookieJar!
            .loadForRequest(Uri.parse(NhentaiNetwork().baseUrl))
            .where((c) => nhentaiAuthCookieNames.contains(c.name))
            .toList();
        for (final name in nhentaiAuthCookieNames) {
          source.data[name] = null;
        }
        for (final cookie in authCookies) {
          source.data[cookie.name] = cookie.value;
        }
        await source.saveData();
      }
    },
    logout: () {
      NhentaiNetwork().logged = false;
      NhentaiNetwork().logout();
      var source = ComicSource.find('nhentai')!;
      source.data["account"] = null;
      source.data["sessionid"] = null;
      source.data["access_token"] = null;
      source.data["refresh_token"] = null;
      source.saveData();
    },
    allowReLogin: false,
  ),
  comicTileBuilderOverride: (context, comic, options) {
    return _NhentaiComicTile(
      comic as NhentaiComicBrief,
      addonMenuOptions: options,
    );
  },
  explorePages: [
    ExplorePageData.named(
      title: "nhentai",
      type: ExplorePageType.mixed,
      loadMixed: (index) async {
        var res = await NhentaiNetwork().getHomePage(index);
        if (res.error) {
          return Res.fromErrorRes(res);
        }
        if (index == 1) {
          return Res(<Object>[
            ExplorePagePart(
              "Popular",
              res.data.popular,
              null,
            ),
            res.data.latest,
          ], subData: 20000);
        } else {
          return Res([res.data.latest], subData: 20000);
        }
      },
    ),
  ],
  idMatcher: RegExp(r"^(\d+|nh\d+|nhentai\d+)$"),
  searchPageData: SearchPageData.named(
    loadPage: (keyword, page, options) {
      NhentaiNetwork().addSearchHistory(keyword);
      return NhentaiNetwork().searchQuery(
        NhentaiTagSettings.applyDefaultExcludes(keyword),
        page,
        NhentaiSort.fromValue(options[0]),
      );
    },
    enableLanguageFilter: true,
    enableTagsSuggestions: true,
    searchOptions: [
      SearchOptions(
        LinkedHashMap.of({
          "": "最近",
          "&sort=popular-today": "热门 | 今天",
          "&sort=popular-week": "热门 | 一周",
          "&sort=popular-month": "热门 | 本月",
          "&sort=popular": "热门 | 所有时间",
        }),
        '排序',
      )
    ],
  ),
  comicPageBuilder: (context, id, cover) {
    return NhentaiComicPage(
      id,
      comicCover: cover,
    );
  },
);

class _NhentaiComicTile extends ComicTile {
  final NhentaiComicBrief comic;

  const _NhentaiComicTile(this.comic, {this.addonMenuOptions});

  @override
  String get description => comic.lang;

  @override
  Widget get image => AnimatedImage(
        image: CachedImageProvider(
          comic.cover,
          headers: {
            "User-Agent": webUA,
          },
        ),
        fit: BoxFit.cover,
        height: double.infinity,
        width: double.infinity,
        filterQuality: FilterQuality.medium,
      );

  @override
  void onTap_() {
    NhentaiTagStackContext.onComicOpened(comic.id);
    App.mainNavigatorKey!.currentContext!.to(
      () => ComicPage(
        sourceKey: 'nhentai',
        id: comic.id,
        cover: comic.cover,
      ),
    );
  }

  @override
  String get subTitle => "ID: ${comic.id}";

  @override
  String get title => comic.title;

  List<String> _generateTags(List<String> tags) {
    if (App.locale.languageCode != "zh") {
      return tags;
    }
    var res = <String>[];
    for (var tag in tags) {
      res.add(tag.translateTagsToCN);
    }
    return res;
  }

  @override
  List<String>? get tags => _generateTags(comic.tags);

  @override
  ActionFunc? get read => () async {
        bool cancel = false;
        var dialog = showLoadingDialog(
          App.globalContext!,
          onCancel: () => cancel = true,
        );
        var res = await NhentaiNetwork().getComicInfo(comic.id);
        if (cancel) {
          return;
        }
        dialog.close();
        if (res.error) {
          showToast(message: res.errorMessage ?? "Error");
        } else {
          var history = await History.findOrCreate(res.data);
          App.globalTo(
            () => ComicReadingPage.nhentai(
              res.data.id,
              res.data.title,
              initialPage: history.page,
            ),
          );
        }
      };

  @override
  FavoriteItem? get favoriteItem => FavoriteItem.fromNhentai(comic);

  @override
  String get comicID => comic.id;

  @override
  final List<ComicTileMenuOption>? addonMenuOptions;
}
