import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/comic_source/built_in/ehentai.dart';
import 'package:pica_comic/foundation/log.dart';
import 'package:pica_comic/network/eh_network/eh_main_network.dart';
import 'package:pica_comic/network/eh_network/eh_models.dart';
import 'package:pica_comic/tools/translations.dart';

import 'support/fake_http.dart';

// Fixtures are pages saved from e-hentai.org (see doc/source-tests.md).
void main() {
  final http = useFakeHttp();
  setUpAll(() => AppTranslation.translations = {});
  const galleryLink = 'https://e-hentai.org/g/4331550/a41fff6a79/';

  Future<List<EhGalleryBrief>> list(String mode) async {
    http.file('e-hentai.org/?mode=$mode', 'eh/list_$mode.html');
    final res =
        await EhNetwork().getGalleries('https://e-hentai.org/?mode=$mode');
    expect(res.errorMessage, isNull);
    expect(res.data.next, 'https://e-hentai.org/?f_cats=767&next=4329782');
    return res.data.galleries;
  }

  void expectFirst(EhGalleryBrief g) {
    expect(g.title, 'Sample Gallery 1');
    expect(g.type, 'Non-H');
    expect(g.time, '2026-11-15 15:03');
    expect(g.coverPath, 'https://ehgt.org/w/02/801/87793-l10d8xe5.webp');
    expect(g.stars, 1.5);
    expect(g.link, galleryLink);
  }

  group('gallery list', () {
    test('compact mode', () async {
      final galleries = await list('compact');
      expect(galleries, hasLength(3));
      expectFirst(galleries.first);
      expect(galleries.first.uploader, 'uploader1');
      expect(galleries.first.pages, 26);
      expect(galleries.first.tags, [
        'language:chinese',
        'language:translated',
        'parody:pokemon',
        'character:pikachu',
        'character:totodile',
      ]);
      expect(galleries[2].pages, 577);
      expect(galleries[2].stars, 4.5);
    });

    test('minimal mode', () async {
      final galleries = await list('minimal');
      expect(galleries, hasLength(3));
      expectFirst(galleries.first);
      expect(galleries.first.uploader, 'uploader1');
    });

    test('extended mode', () async {
      final galleries = await list('extended');
      expect(galleries, hasLength(3));
      expectFirst(galleries.first);
      expect(galleries.first.uploader, 'uploader1');
      expect(galleries.first.pages, 26);
      expect(galleries.first.tags, contains('character:pikachu'));
    });

    test('thumbnail mode', () async {
      final galleries = await list('thumbnail');
      expect(galleries, hasLength(3));
      expectFirst(galleries.first);
      expect(galleries.first.pages, 26);
    });

    test('a temporary IP ban is reported instead of an empty list', () async {
      http.text('e-hentai.org/?banned',
          'Your IP address has been temporarily banned for excessive pageloads.');
      final res = await EhNetwork().getGalleries('https://e-hentai.org/?banned');
      expect(res.error, isTrue);
      expect(res.errorMessage, contains('temporarily banned'));
    });

    group('unexpected list pages and IP bans', () {
      const banNotice =
          'This IP address has been temporarily banned due to an excessive '
          'request rate. This probably means you are using automated '
          'mirroring/harvesting software or share the IP address with someone '
          'who does. The ban expires in 6 hours and 48 minutes';

      setUp(() {
        final delay = EhNetwork.galleryRetryDelay;
        EhNetwork.galleryRetryDelay = Duration.zero;
        addTearDown(() => EhNetwork.galleryRetryDelay = delay);
        LogManager.clear();
      });

      String loggedList() => LogManager.logs
          .where((log) => log.title == 'Eh list page')
          .map((log) => log.content)
          .join();

      test('240-char "This IP address..." ban notice is preserved without retry',
          () async {
        var requests = 0;
        http.on('f_search=banned', (_) {
          requests++;
          return FakeResponse(banNotice);
        });
        final res = await EhNetwork().search('banned');
        expect(res.error, isTrue);
        expect(res.errorMessage, contains('当前 IP 已被临时封禁'));
        expect(res.errorMessage, contains('6 hours and 48 minutes'));
        expect(requests, 1);
      });

      test('legitimate empty search and favorites pages are not errors',
          () async {
        http.text(
          'e-hentai.org/?empty',
          '<html><body><div class="ido"><div id="searchbox"></div>'
              '<div class="searchtext">'
              '<p>No unfiltered results in this page range. temporarily banned</p>'
              '</div></div></body></html>',
        );
        final searchRes =
            await EhNetwork().getGalleries('https://e-hentai.org/?empty');
        expect(searchRes.error, isFalse);
        expect(searchRes.data.galleries, isEmpty);

        http.text(
          'e-hentai.org/favorites.php?empty',
          '<html><body><div class="ido"><div class="fp"><div>0</div>'
              '<div></div><div>Favorites 0</div></div></div></body></html>',
        );
        final favRes = await EhNetwork().getGalleries(
            'https://e-hentai.org/favorites.php?empty',
            favoritePage: true);
        expect(favRes.error, isFalse);
        expect(favRes.data.galleries, isEmpty);
      });

      test('a non-ban unexpected list page retries once without leaking body',
          () async {
        var requests = 0;
        http.on('e-hentai.org/?flaky', (_) {
          requests++;
          return FakeResponse(requests == 1
              ? '<html><head><title>Odd</title></head><body>private</body></html>'
              : fixture('eh/list_compact.html'));
        });
        final res =
            await EhNetwork().getGalleries('https://e-hentai.org/?flaky');
        expect(res.error, isFalse);
        expect(res.data.galleries, hasLength(3));
        expect(requests, 2);
        expect(loggedList(), contains('title: Odd'));
        expect(loggedList(), isNot(contains('private')));
      });

      test('a list page that stays unexpected gives a readable error',
          () async {
        var requests = 0;
        http.on('e-hentai.org/?badlist', (_) {
          requests++;
          return FakeResponse('<html><body><p>Something else</p></body></html>');
        });
        final res =
            await EhNetwork().getGalleries('https://e-hentai.org/?badlist');
        expect(res.error, isTrue);
        expect(res.errorMessage, contains('网站返回的不是列表页面'));
        expect(requests, 2);
      });

      test('an HTML-wrapped limit page on getGalleries fails without retry',
          () async {
        var requests = 0;
        http.on('e-hentai.org/?htmllimit', (_) {
          requests++;
          return FakeResponse(
              '<html><body>You have exceeded your viewing limits.</body></html>');
        });
        final res =
            await EhNetwork().getGalleries('https://e-hentai.org/?htmllimit');
        expect(res.error, isTrue);
        expect(res.errorMessage, contains('请求过于频繁或已达网站限制'));
        expect(res.errorMessage, isNot(contains('IP 已被临时封禁')));
        expect(requests, 1);
      });

      test('a plain-text rate limit is distinct from an IP ban', () async {
        var requests = 0;
        http.on('e-hentai.org/?toomany', (_) {
          requests++;
          return FakeResponse('Too many requests.');
        });
        final res =
            await EhNetwork().getGalleries('https://e-hentai.org/?toomany');
        expect(res.error, isTrue);
        expect(res.errorMessage, contains('请求过于频繁或已达网站限制'));
        expect(res.errorMessage, contains('Too many requests.'));
        expect(res.errorMessage, isNot(contains('IP 已被临时封禁')));
        expect(requests, 1);
      });
    });
  });

  group('gallery page', () {
    setUp(() => http.file('/g/4331550/a41fff6a79/', 'eh/gallery.html'));

    test('details', () async {
      final res = await EhNetwork().getGalleryInfo(galleryLink);
      expect(res.errorMessage, isNull);
      final g = res.data;
      expect(g.title, 'Sample Gallery');
      expect(g.subTitle, 'サンプル');
      expect(g.type, 'Non-H');
      expect(g.time, '2026-11-15 15:03');
      expect(g.uploader, 'uploader1');
      expect(g.stars, 1.5);
      expect(g.rating, 'Average: 1.50');
      expect(g.coverPath, 'https://ehgt.org/w/02/801/87793-l10d8xe5.webp');
      expect(g.tags, {
        'language': ['chinese', 'translated'],
        'parody': ['pokemon'],
        'character': ['pikachu', 'totodile'],
      });
      expect(g.favorite, isFalse);
      expect(g.maxPage, '26');
      expect(g.pageSize, 20);
      expect(g.ext, 'webp');
      expect(g.link, galleryLink);
    });

    test('a saved gallery keeps its tags', () async {
      // Downloads store the gallery as JSON and read it back offline.
      final g = (await EhNetwork().getGalleryInfo(galleryLink)).data;
      expect(Gallery.fromJson(g.toJson()).tags, g.tags);
    });

    test('values the reader and the API need', () async {
      final auth = (await EhNetwork().getGalleryInfo(galleryLink)).data.auth!;
      expect(auth['gid'], '4331550');
      expect(auth['token'], 'a41fff6a79');
      expect(auth['apikey'], '0123456789abcdef0123');
      expect(auth['api_url'], 'https://api.e-hentai.org/api.php');
      // Sprite sheet of the first thumbnails, then the number of sheets.
      expect(auth['thumbnailKey'], matches(r'^https://\S+/4331550-0\.webp 2$'));
      expect(auth['archiveDownload'],
          'https://e-hentai.org/archiver.php?gid=4331550&token=a41fff6a79');
    });

    test('comments', () async {
      final comments =
          (await EhNetwork().getGalleryInfo(galleryLink)).data.comments;
      expect(comments, hasLength(1));
      expect(comments.single.name, 'commenter1');
      expect(comments.single.content, 'Sample comment 1');
      expect(comments.single.time, '15 November 2026, 15:03');
      expect(comments.single.score, 0);
      expect(comments.single.voteUP, isNull);
    });

    test('reader links', () async {
      final first = await EhNetwork().getReaderLink(galleryLink, 1);
      expect(first.data, 'https://e-hentai.org/s/c301571671/4331550-1');
      final second = await EhNetwork().getReaderLink(galleryLink, 2);
      expect(second.data, 'https://e-hentai.org/s/5ea288ff22/4331550-2');
    });

    group('when the site answers with something else', () {
      const link = 'https://e-hentai.org/g/2/other/';
      setUp(() {
        final delay = EhNetwork.galleryRetryDelay;
        EhNetwork.galleryRetryDelay = Duration.zero;
        addTearDown(() => EhNetwork.galleryRetryDelay = delay);
        LogManager.clear();
      });

      var requests = 0;

      /// Sends [pages] in order; the last one answers every later request.
      void answer(List<Object> pages) {
        requests = 0;
        http.on('/g/2/other/', (_) {
          requests++;
          return FakeResponse(
              pages[requests <= pages.length ? requests - 1 : pages.length - 1]);
        });
      }

      String logged() => LogManager.logs
          .where((log) => log.title == 'Eh gallery page')
          .map((log) => log.content)
          .join();

      test('it asks once more', () async {
        answer([
          '<html><head><title>Odd</title></head><body>private</body></html>',
          fixture('eh/gallery.html'),
        ]);
        final res = await EhNetwork().getGalleryInfo(link);
        expect(res.errorMessage, isNull);
        expect(res.data.title, 'Sample Gallery');
        expect(requests, 2);
        expect(logged(), allOf(contains('title: Odd'), contains('h1#gn')));
        expect(logged(), isNot(contains('private')));
      });

      test('a page that stays wrong gives a readable error', () async {
        answer(['<html><body><p>Something else</p></body></html>']);
        final res = await EhNetwork().getGalleryInfo(link);
        expect(res.errorMessage, contains('网站返回的不是画廊页面'));
        expect(requests, 2);
      });

      test('a short message is shown as it is', () async {
        answer(['Key missing, or incorrect key provided.']);
        final res = await EhNetwork().getGalleryInfo(link);
        expect(res.errorMessage, 'Key missing, or incorrect key provided.');
      });

      test('reader links are asked for again, not taken from the cache',
          () async {
        answer(['<html><body>Odd</body></html>', fixture('eh/gallery.html')]);
        final first = await EhNetwork().getReaderLink(link, 1);
        expect(first.errorMessage, contains('网站返回的不是画廊页面'));
        final second = await EhNetwork().getReaderLink(link, 1);
        expect(second.data, 'https://e-hentai.org/s/c301571671/4331550-1');
        // A good page is still cached.
        await EhNetwork().getReaderLink(link, 2);
        expect(requests, 2);
      });

      test('a wrong reader page is not kept in the cache', () async {
        const reader = 'https://e-hentai.org/s/0000000000/2-1';
        var asked = 0;
        http.on('/s/0000000000/2-1', (_) => FakeResponse(
            asked++ == 0 ? '<html>Odd</html>' : fixture('eh/reader.html')));
        Future<String> load() async => (await EhNetwork()
                .request(reader, isExpected: EhNetwork.isReaderPage))
            .data;
        expect(await load(), contains('Odd'));
        expect(await load(), contains('showkey'));
        await load();
        expect(asked, 2);
      });

      test('a limit or a ban is not asked again', () async {
        answer(['<html><body>You have exceeded your viewing limits.</body></html>']);
        final res = await EhNetwork().getGalleryInfo(link);
        expect(res.error, isTrue);
        expect(res.errorMessage, contains('请求过于频繁或已达网站限制'));
        expect(res.errorMessage, isNot(contains('IP 已被临时封禁')));
        expect(requests, 1);
      });

      test('240-char "This IP address..." ban notice on gallery is preserved',
          () async {
        const banNotice =
            'This IP address has been temporarily banned due to an excessive '
            'request rate. This probably means you are using automated '
            'mirroring/harvesting software or share the IP address with someone '
            'who does. The ban expires in 6 hours and 48 minutes';
        answer([banNotice]);
        final res = await EhNetwork().getGalleryInfo(link);
        expect(res.error, isTrue);
        expect(res.errorMessage, contains('当前 IP 已被临时封禁'));
        expect(res.errorMessage, contains('6 hours and 48 minutes'));
        expect(requests, 1);
      });

      test('ban response on reader links is not cached', () async {
        const banNotice =
            'This IP address has been temporarily banned due to an excessive '
            'request rate. This probably means you are using automated '
            'mirroring/harvesting software or share the IP address with someone '
            'who does. The ban expires in 6 hours and 48 minutes';
        answer([banNotice, fixture('eh/gallery.html')]);
        final first = await EhNetwork().getReaderLink(link, 1);
        expect(first.error, isTrue);
        expect(first.errorMessage, contains('当前 IP 已被临时封禁'));
        expect(first.errorMessage, contains('6 hours and 48 minutes'));
        final second = await EhNetwork().getReaderLink(link, 1);
        expect(second.data, 'https://e-hentai.org/s/c301571671/4331550-1');
        expect(requests, 2);
      });

      test('a very short response does not throw RangeError', () async {
        answer(['ok']);
        final res = await EhNetwork().getGalleryInfo(link);
        expect(res.errorMessage, 'ok');
      });

      test('a real gallery mentioning "temporarily banned" is not rejected',
          () async {
        final html = fixture('eh/gallery.html')
            .replaceAll('Sample Gallery', 'temporarily banned story');
        answer([html]);
        final res = await EhNetwork().getGalleryInfo(link);
        expect(res.error, isFalse);
        expect(res.data.title, 'temporarily banned story');
      });
    });

    test('content warning page is reported as such', () async {
      http.text('/g/1/warn/',
          '<html><body><h1>Content Warning</h1><a>Never Warn Me Again</a></body></html>');
      final res = await EhNetwork().getGalleryInfo('https://e-hentai.org/g/1/warn/');
      expect(res.errorMessage, 'Content Warning');
    });
  });

  test('reader page gives the image and the reload key', () async {
    http.file('/s/c301571671/4331550-1', 'eh/reader.html');
    final (image, nl) = await EhNetwork()
        .getImageLinkWithNL('4331550', 'c301571671', 1, '25920-498545');
    expect(image, matches(r'^https://\S+\.hath\.network/h/\S+/1\.webp$'));
    expect(nl, '25920-498545');
    expect(http.urls.last,
        'https://e-hentai.org/s/c301571671/4331550-1?nl=25920-498545');
  });

  group('search', () {
    late List<String> history;
    setUp(() {
      history = List.of(appdata.searchHistory);
      http.file('f_search=', 'eh/list_compact.html');
    });
    tearDown(() => appdata.searchHistory = history);

    test('keyword and filters go into the request', () async {
      final res = await EhNetwork().search(r'language:chinese$  "female:glasses$"',
          fCats: 767, startPages: 10, endPages: 200, minStars: 4);
      expect(res.data.galleries, hasLength(3));
      final uri = Uri.parse(http.urls.last);
      expect(uri.queryParameters, {
        'f_search': r'language:chinese$ "female:glasses$"',
        'f_cats': '767',
        'f_spf': '10',
        'f_spt': '200',
        'f_srdd': '4',
      });
      expect(appdata.searchHistory.last, r'language:chinese$  "female:glasses$"');
    });

    test('translated tag alternatives are reduced to the original tag',
        () async {
      await EhNetwork().search('female:"big breasts | 巨乳" touhou');
      expect(Uri.parse(http.urls.last).queryParameters['f_search'],
          r'female:"big breasts$" touhou');
    });
  });

  group('favorites search', () {
    test('ehFavoritesUrl', () {
      const base = 'https://e-hentai.org';
      expect(ehFavoritesUrl(base, '-1'), '$base/favorites.php');
      expect(ehFavoritesUrl(base, null), '$base/favorites.php');
      expect(ehFavoritesUrl(base, '3'), '$base/favorites.php?favcat=3');
      expect(ehFavoritesUrl(base, '3', keyword: '  '),
          '$base/favorites.php?favcat=3');
      var url = Uri.parse(
          ehFavoritesUrl(base, '-1', keyword: ' artist:"a b" & c '));
      expect(url.path, '/favorites.php');
      expect(url.queryParameters, {'f_search': 'artist:"a b" & c'});
      url = Uri.parse(ehFavoritesUrl(base, '0', keyword: '中文'));
      expect(url.queryParameters, {'favcat': '0', 'f_search': '中文'});
    });

    test('searchFavorites asks the site and pages through next links',
        () async {
      http.file('favorites.php', 'eh/list_extended.html');
      http.file('next=4329782', 'eh/list_extended.html');
      final search = ehentai.favoriteData!.searchFavorites!;
      final first = await search('touhou', 1, '2');
      expect(first.errorMessage, isNull);
      expect(first.data, isNotEmpty);
      final asked = Uri.parse(http.urls.last);
      expect(asked.path, '/favorites.php');
      expect(asked.queryParameters, {'favcat': '2', 'f_search': 'touhou'});
      final second = await search('touhou', 2, '2');
      expect(second.errorMessage, isNull);
      expect(http.urls.last, 'https://e-hentai.org/?f_cats=767&next=4329782');
    });
  });
}
