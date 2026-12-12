import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/base.dart';
import 'package:pica_comic/network/htmanga_network/ht_download_model.dart';
import 'package:pica_comic/network/htmanga_network/htmanga_main_network.dart';
import 'package:pica_comic/network/htmanga_network/models.dart';
import 'package:pica_comic/pages/reader/comic_reading_page.dart';

import 'support/fake_http.dart';

// Fixtures are pages saved from www.wnacg.com (see doc/source-tests.md).
void main() {
  final http = useFakeHttp();
  final network = HtmangaNetwork();

  test('home page sections', () async {
    http.file(RegExp(r'^https://www\.wnacg\.com/?$'), 'htmanga/home.html');
    final res = await network.getHomePage();
    expect(res.errorMessage, isNull);
    final home = res.data;
    expect(home.links, hasLength(5));
    expect(home.links.values.first, startsWith('https://www.wnacg.com/albums'));
    expect(home.comics, hasLength(5));
    for (final section in home.comics) {
      expect(section, hasLength(2));
    }
    final first = home.comics.first.first;
    expect(first.name, '样本标题1');
    expect(first.id, '404929');
    expect(first.pages, 44);
    expect(first.time, '2026-11-16');
    expect(first.image,
        'https://t4.qy0.ru/data/t/4049/29/17947585252412827.jpg');
  });

  group('gallery list', () {
    test('page 2 of a category', () async {
      http.file('albums-index-page-2-cate-5.html', 'htmanga/list.html');
      final res = await network.getComicList(
          'https://www.wnacg.com/albums-index-cate-5.html', 2);
      expect(res.errorMessage, isNull);
      expect(http.urls.last,
          'https://www.wnacg.com/albums-index-page-2-cate-5.html');
      expect(res.subData, 15242);
      expect(res.data, hasLength(3));
      final first = res.data.first;
      expect(first.name, '样本标题1');
      expect(first.id, '404929');
      expect(first.pages, 44);
      expect(first.time, '創建於2026-11-16');
      expect(first.image,
          'https://t4.qy0.ru/data/t/4049/29/17947585252412827.jpg');
    });

    test('page 2 of the unfiltered list and of a ranking', () async {
      http.file('albums-index-page-2.html', 'htmanga/list.html');
      await network.getComicList('https://www.wnacg.com/albums.html', 2);
      expect(http.urls.last, 'https://www.wnacg.com/albums-index-page-2.html');

      http.file('albums-favorite_ranking-page-3-type-day', 'htmanga/list.html');
      await network.getComicList(
          'https://www.wnacg.com/albums-favorite_ranking-type-day.html', 3);
      expect(http.urls.last,
          'https://www.wnacg.com/albums-favorite_ranking-page-3-type-day.html');
    });
  });

  group('search', () {
    late List<String> history;
    setUp(() => history = List.of(appdata.searchHistory));
    tearDown(() => appdata.searchHistory = history);

    test('results and request', () async {
      http.file('/search/', 'htmanga/search.html');
      final res = await network.search('touhou project', 2);
      expect(res.errorMessage, isNull);
      expect(http.urls.last,
          'https://www.wnacg.com/search/?q=touhou%20project&f=_all&s=create_time_DESC&syn=yes&p=2');
      expect(res.data, hasLength(3));
      expect(res.data.first.name, '样本标题1');
      expect(res.data.first.id, '404844');
      expect(res.data.first.pages, 22);
      // The date and the time of day used to be glued together.
      expect(res.data.first.time, '創建於2026-11-15 16:52:32');
      // 8,887 results, three per page in this trimmed fixture.
      expect(res.subData, 8887 ~/ 3 + 1);
    });
  });

  test('gallery details', () async {
    http.file('photos-index-page-1-aid-404929', 'htmanga/info.html');
    final res = await network.getComicInfo('404929');
    expect(res.errorMessage, isNull);
    final info = res.data;
    expect(info.id, '404929');
    expect(info.name, '样本标题');
    expect(info.category, '同人誌／漢化');
    expect(info.pages, 44);
    expect(info.coverPath,
        'https://t4.qy0.ru/data/t/4049/29/17947585252412827.jpg');
    expect(info.tags.keys, ['标签1', '标签2', '标签3', '标签4', '标签5', '标签6', '标签7', '标签8']);
    expect(info.tags['标签1'], '/albums-index-tag-标签1.html');
    // The site now puts an empty paragraph in front of the description.
    expect(info.description, '簡介：样本简介');
    expect(info.uploader, 'uploader1');
    expect(info.avatar, startsWith('https://www.wnacg.com/'));
    expect(info.uploadNum, 252);
    expect(info.thumbnails, hasLength(3));
    expect(info.thumbnails.first,
        'https://t4.qy0.ru/data/t/4049/29/17947585252412827.jpg');
    expect(info.isCollection, isFalse);
    expect(info.hasChapters, isFalse);
    expect(info.chapters, isNull);
  });

  group('collection details', () {
    test('single-page collection in list mode', () async {
      http.file('photos-index-page-1-aid-410957', 'htmanga/collection.html');
      final before = http.urls.length;
      final res = await network.getComicInfo('410957');
      expect(res.errorMessage, isNull);
      final info = res.data;
      expect(info.id, '410957');
      expect(info.name, '样本合集');
      expect(info.category, '同人誌／漢化／合集');
      expect(info.pages, 5);
      expect(info.coverPath,
          'https://t4.qy0.ru/data/t/1582/36/16554037844482.jpg');
      // Chapter links also carry class `tagshow`, so tags must stay scoped to
      // `div.addtags`.
      expect(info.tags.keys, ['标签1', '标签2', '标签3']);
      expect(info.description, '簡介：样本简介');
      expect(info.uploader, 'uploader1');
      expect(info.uploadNum, 1);
      expect(info.thumbnails, isEmpty);
      expect(info.isCollection, isTrue);
      expect(info.hasChapters, isTrue);
      expect(info.chapters, {
        '158236': '第1話 样本章节1',
        '206594': '第2話 样本章节2',
        '297489': '第3話 样本章节3',
        '297547': '第4話 样本章节4',
        '302704': '第5話 样本章节5',
      });
      expect(http.urls.sublist(before), [
        'https://www.wnacg.com/photos-index-page-1-aid-410957.html',
      ]);
    });

    test('a collection listed newest first is read oldest first', () async {
      // As served when the cookie asks for descending order.
      var html = File('test/fixtures/htmanga/collection.html').readAsStringSync();
      final links = RegExp(r'<a class="tagshow" data-chid=[^\n]*</a>\n')
          .allMatches(html)
          .map((m) => m[0]!)
          .toList();
      expect(links, hasLength(5));
      html = html.replaceFirst(links.join(), links.reversed.join());
      html = html.replaceFirst(
          RegExp(r'data-order="asc"(?=[^>]*id="sr_pub")'), 'data-order="desc"');
      http.text('photos-index-page-1-aid-410957', html);

      final before = http.urls.length;
      final res = await network.getComicInfo('410957');
      expect(res.errorMessage, isNull);
      expect(res.data.chapters!.keys,
          ['158236', '206594', '297489', '297547', '302704']);
      expect(http.urls.sublist(before), [
        'https://www.wnacg.com/photos-index-page-1-aid-410957.html',
      ]);
    });

    test('single-page collection in grid mode', () async {
      http.file(
          'photos-index-page-1-aid-410957', 'htmanga/collection_grid.html');
      final res = await network.getComicInfo('410957');
      expect(res.errorMessage, isNull);
      final info = res.data;
      expect(info.isCollection, isTrue);
      expect(info.thumbnails, isEmpty);
      expect(info.chapters, {
        '158236': '第1話 样本章节1',
        '206594': '第2話 样本章节2',
        '297489': '第3話 样本章节3',
        '297547': '第4話 样本章节4',
        '302704': '第5話 样本章节5',
      });
    });

    test('multi-page collection fetches every page in order', () async {
      http.file(
          'photos-index-page-1-aid-411018', 'htmanga/collection_p1.html');
      http.file(
          'photos-index-aid-411018-page-2', 'htmanga/collection_p2.html');
      http.file(
          'photos-index-aid-411018-page-3', 'htmanga/collection_p3.html');

      final before = http.urls.length;
      final res = await network.getComicInfo('411018');
      expect(res.errorMessage, isNull);
      final info = res.data;
      expect(info.id, '411018');
      expect(info.name, '样本合集');
      expect(info.category, '同人誌／漢化／合集');
      expect(info.pages, 25);
      expect(info.tags.keys, ['标签1', '标签2', '标签3']);
      expect(info.thumbnails, isEmpty);
      expect(info.isCollection, isTrue);
      expect(info.hasChapters, isTrue);
      expect(info.chapters, hasLength(25));
      expect(info.chapters!.entries.first.key, '169408');
      expect(info.chapters!.entries.first.value, '第1話 样本章节1');
      expect(info.chapters!.entries.elementAt(12).key, '111539');
      expect(info.chapters!.entries.elementAt(12).value, '第13話 样本章节13');
      expect(info.chapters!.entries.last.key, '9349');
      expect(info.chapters!.entries.last.value, '第25話 样本章节25');
      expect(http.urls.sublist(before), [
        'https://www.wnacg.com/photos-index-page-1-aid-411018.html',
        'https://www.wnacg.com/photos-index-aid-411018-page-2.html',
        'https://www.wnacg.com/photos-index-aid-411018-page-3.html',
      ]);
    });
  });

  test('image list keeps the verify token', () async {
    http.file('photos-gallery-aid-404929', 'htmanga/gallery.js');
    final res = await network.getImages('404929');
    expect(res.data, [
      'https://img5.qy0.ru/data/4049/29/01.jpg?verify=1794744000-y5FxH-151CyuYKVrlF6seBfxBJIoxZwAKS1D6B2IaEo',
      'https://img5.qy0.ru/data/4049/29/02.jpg?verify=1794744000-Z2VuUa8sl6OasohWlk8gH3jAo4vdJFsrSOAS-zQAylw',
      'https://img5.qy0.ru/data/4049/29/03.jpg?verify=1794744000-YKIKlHkHETnq-TT36BM6faqOUPMQH7tOpht4JpMOLAQ',
    ]);
  });

  test('image list in the older script form', () {
    expect(
      HtmangaNetwork.parseImageList(
          'var imglist = [{url: "//img.example/data/1/01.jpg"},'
          '{url: "//img.example/data/1/[02](a).png"}];'),
      [
        'https://img.example/data/1/01.jpg',
        'https://img.example/data/1/[02](a).png',
      ],
    );
    expect(HtmangaNetwork.parseImageList('//img.example/a/01.jpg //img.example/a/02.jpg'),
        ['https://img.example/a/01.jpg', 'https://img.example/a/02.jpg']);
  });

  group('reading data and download models', () {
    test('HtReadingData loads chapter aid for collections and comic id for normal galleries',
        () async {
      http.file('photos-gallery-aid-404929', 'htmanga/gallery.js');
      http.file('photos-gallery-aid-206594', 'htmanga/gallery.js');

      final normal = HtReadingData('样本标题', '404929');
      expect(normal.hasEp, isFalse);
      expect(normal.chapterName(1), isNull);
      final normalRes = await normal.loadEpNetwork(1);
      expect(normalRes.data, hasLength(3));
      expect(http.urls.last,
          'https://www.wnacg.com/photos-gallery-aid-404929.html');

      final collection = HtReadingData(
        '样本合集',
        '410957',
        eps: const {'158236': '第1話 样本章节1', '206594': '第2話 样本章节2'},
      );
      expect(collection.hasEp, isTrue);
      expect(collection.chapterName(2), '第2話 样本章节2');
      final epRes = await collection.loadEpNetwork(2);
      expect(epRes.data, hasLength(3));
      expect(http.urls.last,
          'https://www.wnacg.com/photos-gallery-aid-206594.html');
    });

    test('DownloadedHtComic keeps legacy ordinary comic format intact', () {
      final legacyJson = {
        'comic': {
          'id': '404929',
          'coverPath': 'https://t4.qy0.ru/cover.jpg',
          'name': '样本标题',
          'category': '同人誌／漢化',
          'pages': 44,
          'tags': {'标签1': '/albums-index-tag-标签1.html'},
          'description': '簡介：样本简介',
          'uploader': 'uploader1',
          'avatar': 'https://www.wnacg.com/a.jpg',
          'uploadNum': 1,
        },
        'size': 12.5,
      };
      final item = DownloadedHtComic.fromJson(legacyJson);
      expect(item.comic.chapters, isNull);
      expect(item.comic.hasChapters, isFalse);
      expect(item.eps, ['EP 1']);
      expect(item.downloadedEps, [0]);
      expect(item.id, 'Ht404929');
    });

    test('DownloadingHtComic fetches selected chapters for collections and key 0 for normal comics',
        () async {
      http.file('photos-gallery-aid-404929', 'htmanga/gallery.js');
      http.file('photos-gallery-aid-158236', 'htmanga/gallery.js');
      http.file('photos-gallery-aid-297489', 'htmanga/gallery.js');

      const normalComic = HtComicInfo(
        '404929',
        'https://t4.qy0.ru/cover.jpg',
        '样本标题',
        '同人誌／漢化',
        44,
        {'标签1': '/tag1'},
        '',
        'uploader1',
        'https://www.wnacg.com/a.jpg',
        1,
        [],
      );
      final normalTask = DownloadingHtComic(
          normalComic, () {}, () {}, () async {}, 'Ht404929');
      expect(normalTask.haveEps, isFalse);
      final normalLinks = await normalTask.getLinks();
      expect(normalLinks.keys, [0]);
      expect(normalLinks[0], hasLength(3));

      const collectionComic = HtComicInfo(
        '410957',
        'https://t4.qy0.ru/cover.jpg',
        '样本合集',
        '同人誌／漢化／合集',
        3,
        {'标签1': '/tag1'},
        '',
        'uploader1',
        'https://www.wnacg.com/a.jpg',
        1,
        [],
        chapters: {
          '158236': '第1話 样本章节1',
          '206594': '第2話 样本章节2',
          '297489': '第3話 样本章节3',
        },
      );
      final beforeCol = http.urls.length;
      final colTask = DownloadingHtComic(
          collectionComic, () {}, () {}, () async {}, 'Ht410957',
          downloadEps: [0, 2]);
      expect(colTask.haveEps, isTrue);
      final colLinks = await colTask.getLinks();
      expect(colLinks.keys.toList()..sort(), [1, 3]);
      expect(colLinks[1], hasLength(3));
      expect(colLinks[3], hasLength(3));
      expect(http.urls.sublist(beforeCol), isNot(contains(contains('206594'))));

      // Serialization round-trip for in-progress and finished collection downloads.
      final restoredTask = DownloadingHtComic.fromMap(
          colTask.toMap(), () {}, () {}, () async {}, 'Ht410957');
      expect(restoredTask.haveEps, isTrue);
      expect(restoredTask.comic.chapters, collectionComic.chapters);

      final downloaded = DownloadedHtComic(collectionComic, 8.0, [0, 2]);
      final restoredDownloaded = DownloadedHtComic.fromJson(downloaded.toJson());
      expect(restoredDownloaded.comic.chapters, collectionComic.chapters);
      expect(restoredDownloaded.eps, ['第1話 样本章节1', '第2話 样本章节2', '第3話 样本章节3']);
      expect(restoredDownloaded.downloadedEps, [0, 2]);
    });
  });
}
