import 'package:html/dom.dart';

/// An answer to a gallery link that is not a gallery page. The site (or a
/// proxy in between) sometimes sends one with status 200.
class UnexpectedEhPage {
  /// What the site said, when the whole answer is one short plain sentence.
  final String? message;

  /// The site refuses because of a ban or a limit; asking again makes it worse.
  final bool isLimited;

  /// For the log. Holds no page content besides the title and [message]:
  /// pages of a signed-in user carry account data.
  final String summary;

  const UnexpectedEhPage._(this.message, this.isLimited, this.summary);

  /// Elements [EhNetwork.getGalleryInfo] cannot do without.
  static const _required = [
    'div#gleft > div#gd1 > div',
    'h1#gn',
    '#gdn',
    '#rating_image',
    '.cs',
    'div#gdd > table > tbody > tr > td.gdt2',
  ];

  static final _limit = RegExp(
      r'temporarily banned|\bban expires|excessive (pageloads|requests)|'
      r'exceeded your|too many requests',
      caseSensitive: false);

  /// Null when [document], parsed from [source], is a gallery page.
  static UnexpectedEhPage? check(Document document, String source) {
    final missing = [
      for (final selector in _required)
        if (document.querySelector(selector) == null) selector,
    ];
    if (missing.isEmpty) return null;

    final text = source.trim();
    final message =
        text.isNotEmpty && text.length <= 200 && !text.contains('<')
            ? text
            : null;
    final title = document.querySelector('title')?.text.trim() ?? '';
    return UnexpectedEhPage._(
      message,
      _limit.hasMatch(document.body?.text ?? text),
      [
        'Not a gallery page',
        'length: ${source.length}',
        'title: ${title.length > 80 ? title.substring(0, 80) : title}',
        if (message != null) 'message: $message',
        'missing: ${missing.join(', ')}',
      ].join('\n'),
    );
  }
}
