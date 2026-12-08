import 'dart:convert';
import 'dart:math';
import 'package:dio/dio.dart';
import 'package:pica_comic/comic_source/built_in/ht_manga.dart';
import 'package:pica_comic/foundation/app.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/network/cache_network.dart';
import 'package:pica_comic/network/cookie_jar.dart';
import 'package:pica_comic/network/htmanga_network/models.dart';
import 'package:pica_comic/network/htmanga_network/web_login.dart';
import 'package:pica_comic/network/app_dio.dart';
import 'package:pica_comic/network/res.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart';
import 'package:pica_comic/pages/pre_search_page.dart';
import 'package:pica_comic/tools/extensions.dart';
import 'package:pica_comic/tools/translations.dart';
import '../../base.dart';

class HtmangaNetwork {
  ///用于获取绅士漫画的网络请求类
  factory HtmangaNetwork() => _cache ?? (_cache = HtmangaNetwork._create());

  static HtmangaNetwork? _cache;

  HtmangaNetwork._create();

  static String get baseUrl => appdata.settings[31];

  void logout() {
    SingleInstanceCookieJar.instance?.deleteUri(Uri.parse(baseUrl));
  }

  ///基本的Get请求
  Future<Res<String>> get(String url,
      {bool cache = true, Map<String, String>? headers}) async {
    var dio = CachedNetwork();
    try {
      var res = await dio.get(
          url,
          BaseOptions(headers: {
            "User-Agent": webUA,
            if (headers != null) ...headers
          }),
          cookieJar: SingleInstanceCookieJar.instance,
          expiredTime: cache ? CacheExpiredTime.short : CacheExpiredTime.no);
      if(res.url.contains("users-login")){
        return Res(null, errorMessage: "未登录或登录到期".tl);
      }
      return Res(res.data);
    } on DioException catch (e) {
      if (e.type == DioExceptionType.connectionTimeout ||
          e.type == DioExceptionType.sendTimeout ||
          e.type == DioExceptionType.receiveTimeout) {
        return const Res(null, errorMessage: "连接超时");
      } else {
        return Res(null, errorMessage: e.toString());
      }
    } catch (e) {
      return Res(null, errorMessage: e.toString());
    }
  }

  ///基本的Post请求
  Future<Res<String>> post(String url, String data) async {
    var dio = logDio(BaseOptions(headers: {
      "User-Agent": webUA,
      "Content-Type": "application/x-www-form-urlencoded; charset=UTF-8"
    }));
    dio.interceptors.add(CookieManagerSql(SingleInstanceCookieJar.instance!));
    try {
      var res = await dio.post(url, data: data);
      return Res(res.data);
    } on DioException catch (e) {
      if (e.type == DioExceptionType.connectionTimeout ||
          e.type == DioExceptionType.sendTimeout ||
          e.type == DioExceptionType.receiveTimeout) {
        return const Res(null, errorMessage: "连接超时");
      } else {
        return Res(null, errorMessage: e.toString());
      }
    } catch (e) {
      return Res(null, errorMessage: e.toString());
    }
  }

  ///登录
  Future<Res<bool>> login(String account, String pwd, [bool saveData = true]) async {
    var res = await post("$baseUrl/users-check_login.html",
        "login_name=${Uri.encodeComponent(account)}&login_pass=${Uri.encodeComponent(pwd)}");
    if (res.error) {
      return Res(null, errorMessage: res.errorMessage);
    }
    try {
      var json = const JsonDecoder().convert(res.data);
      if (json["html"].contains("登錄成功")) {
        return const Res(true);
      }
      return Res(null, errorMessage: json["html"]);
    } catch (e) {
      return Res(null, errorMessage: e.toString());
    }
  }

  /// Whether the saved cookies are a logged-in session: an account page is
  /// served instead of the login page or "需要登錄".
  Future<bool> checkLogin() async {
    var res = await get("$baseUrl/users-users_fav.html", cache: false);
    return !res.error && htLoggedIn(res.data);
  }

  Future<Res<bool>> loginFromAppdata() async {
    var res = await htManga.reLogin();
    return res ? const Res(true) : const Res.error("error");
  }

  Future<Res<HtHomePageData>> getHomePage() async {
    var res = await get(baseUrl, cache: false);
    if (res.error) {
      return Res(null, errorMessage: res.errorMessage);
    }
    try {
      var document = parse(res.data);
      var titles = document.querySelectorAll("div.title_sort");
      var comicBlocks = document.querySelectorAll("div.bodywrap");
      Map<String, String> titleRes = {};
      for (var title in titles) {
        var text = title.querySelector("div.title_h2")!.text;
        text = text.replaceAll("\n", "").removeAllBlank;
        var link = title.querySelector("div.r > a")!.attributes["href"]!;
        link = baseUrl + link;
        titleRes[text] = link;
      }
      var comicsRes = <List<HtComicBrief>>[];
      for (var block in comicBlocks) {
        var cs = block.querySelectorAll("div.gallary_wrap > ul.cc > li");
        var comics = <HtComicBrief>[];
        for (var c in cs) {
          var link = c.querySelector("div.pic_box > a")!.attributes["href"]!;
          var id = RegExp(r"(?<=-aid-)[0-9]+").firstMatch(link)![0]!;
          var image =
              c.querySelector("div.pic_box > a > img")!.attributes["src"]!;
          image = "https:$image";
          var name = c.querySelector("div.info > div.title > a")!.text;
          var infoCol = c.querySelector("div.info > div.info_col")!.text;
          var lr = infoCol.split(",");
          var time = lr[0].trim();
          var pagesStr = "";
          for (int i = 0; i < lr[1].length; i++) {
            if (lr[1][i].isNum) {
              pagesStr += lr[1][i];
            }
          }
          var pages = int.parse(pagesStr);
          try {
            comics.add(HtComicBrief(name, time, image, id, pages));
          } finally {}
        }
        comicsRes.add(comics);
      }
      if (comicsRes.length != titleRes.length) {
        throw Exception("漫画块数量和标题数量不相等");
      }
      return Res(HtHomePageData(comicsRes, titleRes));
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, "Data Analyze", "$e\n$s");
      return Res(null, errorMessage: "解析失败: $e");
    }
  }

  /// 获取给定漫画列表页面的漫画
  Future<Res<List<HtComicBrief>>> getComicList(String url, int page, {bool searchPage = false}) async {
    if (page != 1) {
      if (url.contains("search")) {
        url = "$url&p=$page";
      } else if (url.contains("ranking")) {
        url = url.replaceAll("ranking", "ranking-page-$page");
      } else {
        if (!url.contains("-")) {
          url = url.replaceAll(".html", "-.html");
        }
        url = url.replaceAll("index", "");
        var lr = url.split("albums-");
        lr[1] = "index-page-$page${lr[1]}";
        url = "${lr[0]}albums-${lr[1]}";
      }
    }
    var res = await get(url, cache: false);
    if (res.error) {
      return Res(null, errorMessage: res.errorMessage);
    }
    try {
      var document = parse(res.data);
      var comics = <HtComicBrief>[];
      for (var comic in document
          .querySelectorAll("div.grid div.gallary_wrap > ul.cc > li")) {
        try {
          var link =
              comic.querySelector("div.pic_box > a")!.attributes["href"]!;
          var id = RegExp(r"(?<=-aid-)[0-9]+").firstMatch(link)![0]!;
          var image =
              comic.querySelector("div.pic_box > a > img")!.attributes["src"]!;
          image = "https:$image";
          var name = comic
              .querySelector("div.info > div.title > a")!
              .attributes["title"]
              ?.replaceAll("<em>", "")
              .replaceAll("</em>", "");
          name = name ??
              comic
                  .querySelector("div.info > div.title > a")!
                  .text
                  .replaceAll("<em>", "")
                  .replaceAll("</em>", "");
          var infoCol = comic.querySelector("div.info > div.info_col")!.text;
          var lr = infoCol.split("，");
          // "創建於2026-11-15 16:52:32" on search pages: keep the space
          // between the date and the time of day.
          var time = lr[1].trim().replaceAll(RegExp(r"\s+"), " ");
          var pagesStr = "";
          for (int i = 0; i < lr[0].length; i++) {
            if (lr[0][i].isNum) {
              pagesStr += lr[0][i];
            }
          }
          var pages = pagesStr == "" ? 0 : int.parse(pagesStr);
          comics.add(HtComicBrief(name, time, image, id, pages));
        } catch (e) {
          continue;
        }
      }
      int pages;
      try {
        if(searchPage){
          var result = int.parse(document.querySelectorAll("p.result > b")[0].text.nums);
          var comicsOnePage = document.querySelectorAll("div.grid div.gallary_wrap > ul.cc > li").length;
          pages = result ~/ comicsOnePage + 1;
        }else{
          var pagesLink = document.querySelectorAll("div.f_left.paginator > a");
          pages = int.parse(pagesLink.last.text);
        }
      } catch (e) {
        pages = 1;
      }
      return Res(comics, subData: pages);
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, "Data Analyse", "$e\n$s");
      return Res(null, errorMessage: e.toString());
    }
  }

  Future<Res<List<HtComicBrief>>> search(String keyword, int page) {
    if (keyword != "") {
      appdata.searchHistory.remove(keyword);
      appdata.searchHistory.add(keyword);
      appdata.writeHistory();
    }
    Future.delayed(const Duration(milliseconds: 300),
            () => StateController.find<PreSearchController>().update())
        .onError((error, stackTrace) => null);
    return getComicList(
        "$baseUrl/search/?q=${Uri.encodeComponent(keyword)}&f=_all&s=create_time_DESC&syn=yes",
        page, searchPage: true);
  }

  /// 获取漫画详情, subData为第一页的缩略图
  Future<Res<HtComicInfo>> getComicInfo(String id) async {
    var res =
        await get("$baseUrl/photos-index-page-1-aid-$id.html", cache: false);
    if (res.error) {
      return Res(null, errorMessage: res.errorMessage);
    }
    try {
      var document = parse(res.data);
      var name = document.querySelector("div.userwrap > h2")!.text;
      var coverPath = document
          .querySelector(
              "div.userwrap > div.asTB > div.asTBcell.uwthumb > img")!
          .attributes["src"]!;
      if (!coverPath.startsWith("http")) {
        coverPath = "https://${coverPath.replaceFirst(RegExp(r'^/+'), '')}";
      }
      var labels = document.querySelectorAll("div.asTBcell.uwconn > label");
      var category = labels[0].text.split("：")[1];
      var pages = int.parse(
          RegExp(r"\d+").firstMatch(labels[1].text.split("：")[1])![0]!);
      // Tags live inside div.addtags; on collection pages, chapter links in
      // div.sr_compact also reuse the `a.tagshow` class.
      var tagsDom = document.querySelectorAll("div.addtags a.tagshow");
      if (tagsDom.isEmpty) {
        tagsDom = document
            .querySelectorAll("a.tagshow")
            .where((e) => e.attributes["data-chid"] == null)
            .toList();
      }
      var tags = <String, String>{};
      for (var tag in tagsDom) {
        var link = tag.attributes["href"]!;
        tags[tag.text] = link;
      }
      // There can be an empty paragraph in front of the description.
      var description = document
          .querySelectorAll("div.asTBcell.uwconn > p")
          .map((e) => e.text.trim())
          .firstWhere((text) => text.isNotEmpty, orElse: () => "");
      var uploader =
          document.querySelector("div.asTBcell.uwuinfo > a > p")!.text;
      var avatar = document
          .querySelector("div.asTBcell.uwuinfo > a > img")!
          .attributes["src"]!;
      avatar = "$baseUrl/$avatar";
      var uploadNum = int.parse(
          document.querySelector("div.asTBcell.uwuinfo > p > font")!.text);

      var seriesBar = document.querySelector("#sr_pub");
      var isCollection =
          seriesBar != null || document.querySelector("div.sr_compact") != null;
      if (isCollection) {
        // The cookie `sr_pref` may ask for the newest chapter first. Every
        // page then comes in that order, so the whole list is turned around
        // at the end.
        String? orderOf(dom.Document d) =>
            d.querySelector("#sr_pub")?.attributes["data-order"];
        var order = orderOf(document);
        var chapters = _parseCollectionChapters(document);
        var totalPages = _parseCollectionTotalPages(document, seriesBar);
        var pageUrlTemplate = seriesBar?.attributes["data-pageurl"];
        if (totalPages > 1) {
          const batchSize = 4;
          for (int start = 2; start <= totalPages; start += batchSize) {
            int end = min(start + batchSize - 1, totalPages);
            var batch = <Future<Res<String>>>[
              for (int p = start; p <= end; p++)
                get(_buildCollectionPageUrl(id, p, pageUrlTemplate),
                    cache: false),
            ];
            var responses = await Future.wait(batch);
            for (var pageRes in responses) {
              if (pageRes.error) {
                return Res(null, errorMessage: pageRes.errorMessage);
              }
              var page = parse(pageRes.data);
              var pageOrder = orderOf(page);
              if (pageOrder != null && order != null && pageOrder != order) {
                return Res(null, errorMessage: "章节顺序不一致, 请重试".tl);
              }
              chapters.addAll(_parseCollectionChapters(page));
            }
          }
        }
        if (order == "desc") {
          chapters = Map.fromEntries(chapters.entries.toList().reversed);
        }
        return Res(HtComicInfo(id, coverPath, name, category, pages, tags,
            description, uploader, avatar, uploadNum, const [],
            chapters: chapters));
      }

      var photosDom = document.querySelectorAll("div.pic_box.tb > a > img");
      var photos = List<String>.generate(photosDom.length,
          (index) => "https:${photosDom[index].attributes["src"]!}");
      return Res(
          HtComicInfo(id, coverPath, name, category, pages, tags, description,
              uploader, avatar, uploadNum, photos));
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, "Data Analyse", "$e\n$s");
      return Res(null, errorMessage: e.toString());
    }
  }

  static Map<String, String> _parseCollectionChapters(dom.Document document) {
    var chapters = <String, String>{};
    for (var a in document.querySelectorAll("div.sr_compact > a")) {
      var chId = a.attributes["data-chid"] ??
          RegExp(r"(?<=-aid-)\d+").firstMatch(a.attributes["href"] ?? "")?[0];
      if (chId == null || chId.isEmpty) continue;
      var title = a.text.trim();
      if (title.isEmpty) {
        title = a.attributes["title"]?.trim() ?? "";
      }
      chapters[chId] = title.isEmpty ? chId : title;
    }
    if (chapters.isEmpty) {
      // Grid mode (`?mode=grid` or cookie `sr_pref=...|grid`).
      for (var li in document.querySelectorAll("li[data-chid]")) {
        var chId = li.attributes["data-chid"];
        if (chId == null || chId.isEmpty) continue;
        var epLabel = li.querySelector("span.sr_ep")?.text.trim() ?? "";
        var titleText = li.querySelector("div.title a")?.text.trim() ?? "";
        var title = [epLabel, titleText].where((s) => s.isNotEmpty).join(" ");
        chapters[chId] = title.isEmpty ? chId : title;
      }
    }
    return chapters;
  }

  static int _parseCollectionTotalPages(
      dom.Document document, dom.Element? seriesBar) {
    var total = int.tryParse(seriesBar?.attributes["data-total"] ?? "");
    var per = int.tryParse(seriesBar?.attributes["data-per"] ?? "");
    if (total != null && per != null && per > 0) {
      return max(1, (total / per).ceil());
    }
    var maxPage = 1;
    for (var link in document.querySelectorAll("div.f_left.paginator > a")) {
      var p = int.tryParse(link.text.trim());
      if (p != null && p > maxPage) {
        maxPage = p;
      }
    }
    return maxPage;
  }

  static String _buildCollectionPageUrl(
      String id, int page, String? pageUrlTemplate) {
    if (pageUrlTemplate != null && pageUrlTemplate.isNotEmpty) {
      var url = pageUrlTemplate
          .replaceAll("%5B%23page%23%5D", "$page")
          .replaceAll("[#page#]", "$page");
      return Uri.parse("$baseUrl/").resolve(url).toString();
    }
    return "$baseUrl/photos-index-page-$page-aid-$id.html";
  }

  Future<Res<List<String>>> getThumbnails(String id, int page) async {
    var res = await get("$baseUrl/photos-index-page-$page-aid-$id.html");
    if (res.error) {
      return Res(null, errorMessage: res.errorMessage);
    }
    try {
      var document = parse(res.data);
      var photosDom = document.querySelectorAll("div.pic_box.tb > a > img");
      var photos = List<String>.generate(photosDom.length,
          (index) => "https:${photosDom[index].attributes["src"]!}");
      return Res(photos);
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, "Data Analyse", "$e\n$s");
      return Res(null, errorMessage: e.toString());
    }
  }

  Future<Res<List<String>>> getImages(String id) async {
    var res = await get("$baseUrl/photos-gallery-aid-$id.html");
    if (res.error) {
      return Res(null, errorMessage: res.errorMessage);
    }
    try {
      return Res(parseImageList(res.data));
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, "Data Analyse", "$e\n$s");
      return Res(null, errorMessage: e.toString());
    }
  }

  /// Image URLs from the script that fills the reader's `imglist`.
  ///
  /// The query string has to be kept: the image host answers 403 without
  /// its `verify` token.
  static List<String> parseImageList(String script) {
    var images = <String>[];
    var entries = RegExp(r'''url:[^"]*\\?"(?:https?:)?//([^"\\\s]+)''')
        .allMatches(script);
    for (var entry in entries) {
      images.add("https://${entry[1]!}");
    }
    if (images.isEmpty) {
      // Older form of the script: every "//host/path" in it is an image.
      for (var url in RegExp(r"(?<=//)[\w./\[\]()-]+").allMatches(script)) {
        images.add("https://${url[0]!}");
      }
    }
    return images;
  }

  /// 获取收藏夹
  ///
  /// 返回Map, 值为收藏夹名，键为ID
  Future<Res<Map<String, String>>> getFolders() async {
    var res = await get(
        "$baseUrl/users-addfav-id-210814.html",
        cache: false);
    if (res.error) {
      return Res(null, errorMessage: res.errorMessage);
    }
    try {
      var document = parse(res.data);
      var data = <String, String>{};
      for (var option in document.querySelectorAll("option")) {
        if (option.attributes["value"] == "") continue;
        data[option.attributes["value"]!] = option.text;
      }
      return Res(data);
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, "Data Analyse", "$e\n$s");
      return Res(null, errorMessage: e.toString());
    }
  }

  Future<bool> createFolder(String name) async => !(await post(
          "$baseUrl/users-favc_save-id.html",
          "favc_name=${Uri.encodeComponent(name)}"))
      .error;

  Future<bool> deleteFolder(String id) async => !(await get(
          "$baseUrl/users-favclass_del-id-$id.html"
          "?ajax=true&_t=${Random.secure().nextDouble()}",
          cache: false))
      .error;

  Future<Res<bool>> addFavorite(String comicId, String folderId) async {
    var res = await post(
        "$baseUrl/users-save_fav-id-$comicId.html", "favc_id=$folderId");
    if (res.error) {
      return Res(null, errorMessage: res.errorMessage);
    }
    return const Res(true);
  }

  Future<Res<bool>> delFavorite(String favoriteId) async {
    var res = await get(
      "$baseUrl/users-fav_del-id-$favoriteId.html?"
      "ajax=true&_t=${Random.secure().nextDouble()}",
      cache: false,
    );
    if (res.error) {
      return Res(null, errorMessage: res.errorMessage);
    }
    return const Res(true);
  }

  ///获取收藏夹中的漫画
  Future<Res<List<HtComicBrief>>> getFavoriteFolderComics(
      String folderId, int page) async {
    var res = await get(
      "$baseUrl/users-users_fav-page-$page-c-$folderId.html",
      cache: false,
    );
    if (res.error) {
      return Res(null, errorMessage: res.errorMessage);
    }
    try {
      var document = parse(res.data);
      var comics = <HtComicBrief>[];
      for (var comic in document.querySelectorAll("div.asTB")) {
        var cover = comic
            .querySelector("div.asTBcell.thumb > div > img")!
            .attributes["src"]!;
        cover = "https:$cover";
        var time = comic
            .querySelector("div.box_cel.u_listcon > p.l_catg > span")!
            .text
            .replaceAll("創建時間：", "");
        var name =
            comic.querySelector("div.box_cel.u_listcon > p.l_title > a")!.text;
        var link = comic
            .querySelector("div.box_cel.u_listcon > p.l_title > a")!
            .attributes["href"]!;
        var id = RegExp(r"(?<=-aid-)[0-9]+").firstMatch(link)![0]!;
        var info =
            comic.querySelector("div.box_cel.u_listcon > p.l_detla")!.text;
        var pages = int.parse(RegExp(r"(?<=頁數：)[0-9]+").firstMatch(info)![0]!);
        var delUrl = comic
            .querySelector("div.box_cel.u_listcon > p.alopt > a")!
            .attributes["onclick"]!;
        var favoriteId = RegExp(r"(?<=del-id-)[0-9]+").firstMatch(delUrl)![0];
        comics.add(
            HtComicBrief(name, time, cover, id, pages, favoriteId: favoriteId));
      }
      int pages;
      try {
        var pagesLink = document.querySelectorAll("div.f_left.paginator > a");
        pages = int.parse(pagesLink.last.text);
      } catch (e) {
        pages = page;
      }
      return Res(comics, subData: pages);
    } catch (e, s) {
      LogManager.addLog(LogLevel.error, "Data Analyse", "$e\n$s");
      return Res(null, errorMessage: e.toString());
    }
  }
}
