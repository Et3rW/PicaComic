import 'package:html/dom.dart';
import 'package:pica_comic/tools/translations.dart';

/// An answer to a gallery or list link that is not the expected page. The site
/// (or a proxy in between) sometimes sends one with status 200.
class UnexpectedEhPage {
  /// Localized hint shown for explicit IP ban responses.
  static const ipBanErrorHint = '当前 IP 已被临时封禁，请稍后重试或切换网络/节点';

  /// Localized hint shown for non-ban rate limits or viewing quota limits.
  static const rateLimitErrorHint = '请求过于频繁或已达网站限制，请稍后重试';

  /// Localized fallback hint for unexpected gallery pages.
  static const galleryErrorHint = '网站返回的不是画廊页面，请稍后重试，或检查登录和网络';

  /// Localized fallback hint for unexpected list pages.
  static const listErrorHint = '网站返回的不是列表页面，请稍后重试，或检查登录和网络';

  /// What the site said, when the whole answer is one short plain message.
  final String? message;

  /// The site explicitly banned the current IP address.
  final bool isIpBanned;

  /// The site refuses because of a ban or a limit; asking again makes it worse.
  final bool isLimited;

  /// For the log. Holds no page content besides the title and [message]:
  /// pages of a signed-in user carry account data.
  final String summary;

  const UnexpectedEhPage._(
      this.message, this.isIpBanned, this.isLimited, this.summary);

  /// Plain-text ban notices from E-Hentai are ~240 characters long.
  static const _maxPlainMessageLength = 500;

  /// Elements [EhNetwork.getGalleryInfo] cannot do without.
  static const _required = [
    'div#gleft > div#gd1 > div',
    'h1#gn',
    '#gdn',
    '#rating_image',
    '.cs',
    'div#gdd > table > tbody > tr > td.gdt2',
  ];

  /// Markers present on legitimate E-Hentai list/search/favorites pages,
  /// including empty search results and empty favorite folders.
  static const _listMarkers = [
    'div.ido',
    'div#searchbox',
    'div.searchtext',
    'div.searchnav',
    'table.itg',
    'div.itg',
    'div.gl1t',
    'div.fp',
  ];

  static final _ipBan = RegExp(
      r'temporarily banned|\bban expires|'
      r'ip address has been[^\n]{0,30}banned',
      caseSensitive: false);

  static final _rateLimit = RegExp(
      r'excessive (pageloads|requests|request rate)|'
      r'exceeded your|too many requests',
      caseSensitive: false);

  /// Whether an error string represents an IP ban or rate-limit response.
  static bool isLimitError(String error) =>
      _ipBan.hasMatch(error) ||
      _rateLimit.hasMatch(error) ||
      error.contains(ipBanErrorHint) ||
      error.contains(ipBanErrorHint.tl) ||
      error.contains(rateLimitErrorHint) ||
      error.contains(rateLimitErrorHint.tl);

  static String? _shortPlainMessage(String source) {
    final text = source.trim();
    return text.isNotEmpty &&
            text.length <= _maxPlainMessageLength &&
            !text.contains('<') &&
            !text.contains('\uFFFD') &&
            !text.contains('\x00')
        ? text
        : null;
  }

  /// Formats a user-facing error message for this unexpected response.
  String formatError(String fallback) {
    if (isIpBanned) {
      final hint = ipBanErrorHint.tl;
      return message != null ? '$hint\n$message' : hint;
    }
    if (isLimited) {
      final hint = rateLimitErrorHint.tl;
      return message != null ? '$hint\n$message' : hint;
    }
    return message ?? fallback;
  }

  /// Detects a plain-text IP ban or rate-limit notice without inspecting HTML
  /// bodies (avoiding false positives on real gallery/search pages).
  static UnexpectedEhPage? checkLimit(String source) {
    final message = _shortPlainMessage(source);
    if (message == null) return null;
    final isIpBanned = _ipBan.hasMatch(message);
    final isLimited = isIpBanned || _rateLimit.hasMatch(message);
    if (!isLimited) return null;
    return UnexpectedEhPage._(
      message,
      isIpBanned,
      true,
      [
        isIpBanned ? 'IP banned' : 'Rate-limited',
        'length: ${source.length}',
        'message: $message',
      ].join('\n'),
    );
  }

  /// Null when [document], parsed from [source], is a gallery page.
  static UnexpectedEhPage? check(Document document, String source) {
    final missing = [
      for (final selector in _required)
        if (document.querySelector(selector) == null) selector,
    ];
    if (missing.isEmpty) return null;

    final message = _shortPlainMessage(source);
    final bodyText = document.body?.text ?? source.trim();
    final isIpBanned = _ipBan.hasMatch(bodyText);
    final isLimited = isIpBanned || _rateLimit.hasMatch(bodyText);
    final title = document.querySelector('title')?.text.trim() ?? '';
    return UnexpectedEhPage._(
      message,
      isIpBanned,
      isLimited,
      [
        'Not a gallery page',
        'length: ${source.length}',
        'title: ${title.length > 80 ? title.substring(0, 80) : title}',
        if (message != null) 'message: $message',
        if (isIpBanned) 'ip_banned: true' else if (isLimited) 'limited: true',
        'missing: ${missing.join(', ')}',
      ].join('\n'),
    );
  }

  /// Null when [document], parsed from [source], is a gallery list page
  /// (including empty search results or empty favorite folders).
  static UnexpectedEhPage? checkList(Document document, String source) {
    if (_listMarkers.any((selector) => document.querySelector(selector) != null)) {
      return null;
    }

    final message = _shortPlainMessage(source);
    final bodyText = document.body?.text ?? source.trim();
    final isIpBanned = _ipBan.hasMatch(bodyText);
    final isLimited = isIpBanned || _rateLimit.hasMatch(bodyText);
    final title = document.querySelector('title')?.text.trim() ?? '';
    return UnexpectedEhPage._(
      message,
      isIpBanned,
      isLimited,
      [
        'Not a gallery list page',
        'length: ${source.length}',
        'title: ${title.length > 80 ? title.substring(0, 80) : title}',
        if (message != null) 'message: $message',
        if (isIpBanned) 'ip_banned: true' else if (isLimited) 'limited: true',
      ].join('\n'),
    );
  }
}
