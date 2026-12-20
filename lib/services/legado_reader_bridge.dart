import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/book_comment.dart';
import '../models/chapter_ideas.dart';
import '../models/comment_reply.dart';
import '../models/legado_book_source.dart';
import '../models/chapter_media.dart';
import '../models/media_item.dart';
import '../pages/comic_reader_page.dart';
import '../pages/reader_page.dart';
import 'chapter_text_formatter.dart';
import 'legado_book_service.dart';
import 'legado_http_client.dart';
import 'legado_media_ref.dart';
import '../widgets/legado/legado_image_provider.dart';
import 'legado_fanqie.dart';
import 'legado_source_store.dart';
import 'shelf_store.dart';

/// Persists Legado book metadata and routes Legado books cleanly into the main
/// [ReaderPage], [ShelfStore], [LibraryStore] history, and `ChapterCacheStore`
/// without colliding with Fanqie, Shuqi, or WASM plugin books.
class LegadoReaderBridge {
  LegadoReaderBridge._();

  static const _savedBooksKey = 'fq_legado_saved_books_v1';

  @visibleForTesting
  static Future<SharedPreferences> Function()? preferencesProviderForTest;

  static Future<SharedPreferences> _getPrefs() =>
      (preferencesProviderForTest ?? SharedPreferences.getInstance)();

  static bool isLegadoBookId(String id) => id.startsWith('legado:');

  /// 书源正文是纯文本段落，而阅读器里的段落气泡（段评）靠 `<p idx="N">`
  /// 携带的段落号定位：没有 idx 时每个渲染段落的 `paraIndex` 都是 null，
  /// 段评永远挂不上（症状是「只有本章评论，没有每段段评」）。
  ///
  /// Legado 的 `reviewSummaryUrl` 用的就是「第几段」，所以这里把第 N 段
  /// 包成 `idx="N"`（从 1 起），与规则侧一一对齐；同一本书的段评、段评
  /// 详情、段评回复都按这个号取 `paraData`。
  static String paragraphMarkup(
    List<String> paragraphs, {
    String fallback = '',
    List<int> passageIndexes = const [],
  }) {
    if (paragraphs.isEmpty) return fallback;
    const escape = HtmlEscape(HtmlEscapeMode.element);
    final buffer = StringBuffer();
    for (var i = 0; i < paragraphs.length; i++) {
      buffer
        ..write('<p idx="')
        ..write(
          passageIndexes.length == paragraphs.length ? passageIndexes[i] : i + 1,
        )
        ..write('">')
        ..write(escape.convert(paragraphs[i]))
        ..writeln('</p>');
    }
    return buffer.toString();
  }

  /// 正文 HTML 里的插图要带上书源要求的请求头（很多站只认 Referer）。
  ///
  /// `ChapterImage` 只有一个 `url` 字段，所以把 headers 以 JSON 的形式挂到
  /// URL 的 fragment 上（`#fqH=<base64url>`）——fragment 不参与 HTTP 请求，
  /// 由阅读器的图片 provider 再拆回来。
  static const imageHeadersFragment = '#fqH=';

  /// 图文混排章节：保留原文顺序，把 `<img>` 的地址绝对化并带上请求头。
  static String illustratedMarkup(
    LegadoChapterContent content, {
    required String baseUrl,
  }) {
    final html = content.html;
    final passageIndexes = content.paragraphIndexes;
    if (!_imgTag.hasMatch(html)) {
      return paragraphMarkup(
        content.paragraphs,
        fallback: content.rawText,
        passageIndexes: passageIndexes,
      );
    }
    if (content.htmlLines.isEmpty) {
      // 没有逐行信息（旧正文/手工构造）：退回「解析成块再重编号」，
      // 至少保证图片不占段落号。
      return _numberParagraphsAroundImages(html, baseUrl: baseUrl);
    }
    // 图片同样不能占段落号：书源的段落号是站方自己的（示例源C是
    // `data-passage-index + 1`），插图只是那一行里的一个元素。所以这里按
    // 「原始行」重排，行号直接当 `idx`，图片留在它自己那一行里，不新开段落。
    final lines = content.htmlLines;
    final buffer = StringBuffer();
    for (var i = 0; i < lines.length; i++) {
      final line = _absolutizeImages(lines[i], baseUrl: baseUrl).trim();
      if (line.isEmpty) continue;
      buffer
        ..write('<p idx="')
        ..write(i + 1)
        ..write('">')
        ..write(line)
        ..writeln('</p>');
    }
    if (buffer.isEmpty) {
      return paragraphMarkup(
        content.paragraphs,
        fallback: content.rawText,
        passageIndexes: passageIndexes,
      );
    }
    return buffer.toString();
  }

  /// 把一段 HTML 里所有 `<img>` 的地址绝对化（并挂上请求头 fragment）。
  static String _absolutizeImages(String html, {required String baseUrl}) {
    if (!_imgTag.hasMatch(html)) return html;
    return html.replaceAllMapped(_imgTag, (match) {
      final tag = match.group(0)!;
      final open = _srcAttr.firstMatch(tag);
      if (open == null) return tag;
      final quote = tag[open.end - 1];
      final start = open.end;
      final end = _srcValueEnd(tag, start, quote);
      if (end <= start) return tag;
      final raw = tag.substring(start, end).trim();
      if (raw.isEmpty || raw.startsWith('data:')) return tag;
      // `LegadoMediaRef.parse` 只认 http(s) 开头的地址；相对路径（`/files/a.jpg`）
      // 要自己绝对化，否则整条 `<img>` 会被原样放过。
      final ref = LegadoMediaRef.parse(raw);
      final target = ref.url.isNotEmpty ? ref.url : raw;
      final absolute = LegadoHttpClient.resolveUrl(baseUrl, target);
      if (absolute.isEmpty) return tag;
      final fragment = ref.headers.isEmpty
          ? ''
          : '$imageHeadersFragment'
                '${base64Url.encode(utf8.encode(jsonEncode(ref.headers)))}';
      return '${tag.substring(0, start)}$absolute$fragment'
          '${tag.substring(end)}';
    });
  }

  static const _htmlEscape = HtmlEscape(HtmlEscapeMode.element);

  /// 不懂行号的兜底：解析成块后按渲染顺序重编号，图片不占段落号。
  static String _numberParagraphsAroundImages(
    String html, {
    required String baseUrl,
  }) {
    final parsed = parseChapterContent(
      _absolutizeImages(html, baseUrl: baseUrl),
      baseUrl: baseUrl,
    );
    final buffer = StringBuffer();
    var index = 0;
    for (final block in parsed.blocks) {
      if (block is ChapterParagraph) {
        index++;
        buffer
          ..write('<p idx="')
          ..write(index)
          ..write('">')
          ..write(_htmlEscape.convert(block.text))
          ..writeln('</p>');
      } else if (block is ChapterImage) {
        buffer
          ..write('<img src="')
          ..write(_htmlEscape.convert(block.url))
          ..write('"')
          ..write(
            block.alt.isEmpty
                ? ''
                : ' alt="${_htmlEscape.convert(block.alt)}"',
          )
          ..writeln('>');
      }
    }
    if (buffer.isEmpty) return paragraphMarkup(const [], fallback: html);
    return buffer.toString();
  }

  /// `src` 属性值的结尾位置。
  ///
  /// 书源会把请求头直接拼在地址后面（`src="a.jpg,{"headers":{…}}"`），属性
  /// 值里因此带着引号；只有「逗号 + 对象」这种形状才取到标签内最后一个同类
  /// 引号，普通 `<img src="a.jpg" alt="x">` 取到下一个引号就停，否则 alt 会
  /// 被吃进地址。
  static int _srcValueEnd(String tag, int start, String quote) {
    final first = tag.indexOf(quote, start);
    if (first < 0) return -1;
    final last = tag.lastIndexOf(quote);
    if (last > first) {
      final candidate = tag.substring(start, last);
      if (candidate.contains(',') &&
          LegadoMediaRef.parse(candidate).headers.isNotEmpty) {
        return last;
      }
    }
    return first;
  }

  static final RegExp _imgTag = RegExp('<img[^>]*>', caseSensitive: false);
  static final RegExp _srcAttr = RegExp(
    'src\\s*=\\s*(?:"|\')',
    caseSensitive: false,
  );

  /// 把插图地址还原成「地址 + 请求头」，交给 [LegadoImageProvider]。
  static ImageProvider<Object> imageProviderFor(
    ChapterImage image, {
    required String sourceUrl,
  }) {
    final raw = image.url;
    final at = raw.indexOf(imageHeadersFragment);
    if (at < 0) return LegadoImageProvider(url: raw, sourceUrl: sourceUrl);
    final url = raw.substring(0, at);
    var headers = const <String, String>{};
    try {
      final json = utf8.decode(
        base64Url.decode(raw.substring(at + imageHeadersFragment.length)),
      );
      final decoded = jsonDecode(json);
      if (decoded is Map) {
        headers = {
          for (final entry in decoded.entries)
            '${entry.key}': '${entry.value}',
        };
      }
    } catch (_) {
      // 头信息坏了也不影响看图：退回裸地址。
    }
    return LegadoImageProvider(
      url: url,
      headers: headers,
      sourceUrl: sourceUrl,
    );
  }

  static bool isLegadoItem(MediaItem item) =>
      isLegadoBookId(item.id) || item.source.startsWith('legado_');

  static MediaItem toShelfMediaItem(
    LegadoBookSource source,
    LegadoBookItem book,
  ) {
    return MediaItem(
      id: book.scopedBookId,
      title: book.name,
      cover: book.coverImageUrl,
      author: book.author,
      badge: source.bookSourceName,
      ep: book.lastChapter,
      // 书架条目的 kind 决定「能不能下载、点开进哪个阅读器」：漫画必须是
      // 'manga'，否则漫画下载会报「需要有效的漫画条目」。
      kind: switch (book.kindType) {
        LegadoBookKind.comic => 'manga',
        LegadoBookKind.audio => 'audio',
        LegadoBookKind.video => 'video',
        LegadoBookKind.novel || LegadoBookKind.unknown => 'book',
      },
      source: source.sourceKey,
    );
  }

  /// Persist a Legado book's URL/source mapping so tapping it from Bookshelf or
  /// Reading History after a cold restart restores the full source & TOC.
  ///
  /// Best-effort: returns `false` instead of throwing so an optional cold-start
  /// mapping failure never blocks already-fetched details or opening the reader.
  static Future<bool> rememberBook(
    LegadoBookSource source,
    LegadoBookItem book,
  ) async {
    try {
      final prefs = await _getPrefs();
      final map = _decodeSavedMap(prefs.getString(_savedBooksKey));
      map[book.scopedBookId] = {
        'sourceUrl': source.bookSourceUrl,
        'sourceName': source.bookSourceName,
        'bookUrl': book.bookUrl,
        'name': book.name,
        'author': book.author,
        'intro': book.intro,
        'kind': book.kind,
        'lastChapter': book.lastChapter,
        'coverUrl': book.coverUrl,
        'wordCount': book.wordCount,
        'tocUrl': book.tocUrl,
        'type': book.type,
      };
      return await prefs.setString(_savedBooksKey, jsonEncode(map));
    } catch (_) {
      return false;
    }
  }

  static Future<LegadoBookItem?> loadRememberedBook(String scopedBookId) async {
    final prefs = await _getPrefs();
    final map = _decodeSavedMap(prefs.getString(_savedBooksKey));
    final raw = map[scopedBookId];
    if (raw is! Map) return null;
    final j = raw.cast<String, dynamic>();
    final sourceUrl = (j['sourceUrl'] ?? '').toString();
    final bookUrl = (j['bookUrl'] ?? '').toString();
    final name = (j['name'] ?? '').toString();
    if (sourceUrl.isEmpty || bookUrl.isEmpty || name.isEmpty) return null;
    return LegadoBookItem(
      sourceUrl: sourceUrl,
      sourceName: (j['sourceName'] ?? '').toString(),
      bookUrl: bookUrl,
      name: name,
      author: (j['author'] ?? '').toString(),
      intro: (j['intro'] ?? '').toString(),
      kind: (j['kind'] ?? '').toString(),
      lastChapter: (j['lastChapter'] ?? '').toString(),
      coverUrl: (j['coverUrl'] ?? '').toString(),
      wordCount: (j['wordCount'] ?? '').toString(),
      tocUrl: (j['tocUrl'] ?? '').toString(),
      type: int.tryParse('${j['type'] ?? ''}') ?? 0,
    );
  }

  static Map<String, dynamic> _decodeSavedMap(String? raw) {
    if (raw == null || raw.isEmpty) return <String, dynamic>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) return decoded.cast<String, dynamic>();
    } catch (_) {}
    return <String, dynamic>{};
  }

  /// Open a Legado book directly in the app's main [ReaderPage], wired with
  /// [LegadoBookService] chapter loading, automatic `ChapterCacheStore` disk
  /// caching, `LibraryStore` reading progress, and `ShelfStore` integration.
  static Future<void> openInMainReader(
    BuildContext context, {
    required LegadoBookSource source,
    required LegadoBookItem book,
    required List<LegadoChapterItem> chapters,
    int startIndex = 0,
    LegadoBookService? service,
  }) async {
    await rememberBook(source, book);
    final svc = service ?? LegadoBookService.instance;

    final byId = <String, LegadoChapterItem>{
      for (final c in chapters) c.chapterId: c,
    };
    final readerChapters = chapters
        .map(
          (c) => Chapter(
            itemId: c.chapterId,
            title: c.title,
            volumeName: c.volumeName,
          ),
        )
        .toList(growable: false);

    final shelfItem = toShelfMediaItem(source, book);
    final safeIndex = readerChapters.isEmpty
        ? 0
        : startIndex.clamp(0, readerChapters.length - 1);

    if (!context.mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ReaderPage(
          bookId: book.scopedBookId,
          title: book.name,
          cover: book.coverImageUrl,
          chapters: readerChapters,
          startIndex: safeIndex,
          localOnly: true,
          canRefreshChapter: true,
          ideasInLocalOnly: true,
          shelfItem: shelfItem,
          imageProviderFactory: (image) => LegadoReaderBridge.imageProviderFor(
            image,
            sourceUrl: source.bookSourceUrl,
          ),
          chapterLoader: (Chapter ch) async {
            final target = byId[ch.itemId];
            if (target == null) {
              throw StateError('未找到章节链接：${ch.title}');
            }
            final loaded = await svc.content(source, book, target);
            if (loaded.rawText.trim().isEmpty) {
              throw StateError('该章节正文为空（${ch.title}）');
            }
            // 带上段落号，段评气泡才能逐段挂上（见 paragraphMarkup）；
            // 章节里有插图时改走 HTML，图片才能按原文顺序显示。
            // 阅读器的 chapterLoader 收的是「已解析」的缓存文本形式。
            return parseChapterContent(
              LegadoReaderBridge.illustratedMarkup(
                loaded,
                baseUrl: target.url,
              ),
              baseUrl: target.url,
            ).toCacheText();
          },
          // 段评：书源配了 `ruleReview` 才有气泡，没配时这三个回调也返回空，
          // 阅读器按「无段评」处理（隐藏气泡与入口）。
          ideasLoader: (itemId) async {
            final target = byId[itemId];
            if (target == null) return ChapterIdeas.empty;
            return svc.reviewIdeas(source, book, target);
          },
          commentResolver: (itemId, paragraph, cursor) async {
            final target = byId[itemId];
            if (target == null) return const BookCommentPage();
            return svc.reviewDetails(
              source,
              book,
              target,
              paragraph,
              cursor: cursor,
            );
          },
          replyResolver: (itemId, paragraph, comment, cursor) async {
            final target = byId[itemId];
            if (target == null) return CommentReplyPage.empty;
            return svc.reviewReplies(
              source,
              book,
              target,
              comment,
              paragraph: paragraph,
              cursor: cursor,
            );
          },
        ),
      ),
    );
  }

  /// 漫画：正文按 `<img>` 拆成图片，交给番茄的漫画阅读器。
  static Future<void> openComic(
    BuildContext context, {
    required LegadoBookSource source,
    required LegadoBookItem book,
    required List<LegadoChapterItem> chapters,
    int startIndex = 0,
    LegadoBookService? service,
  }) async {
    await rememberBook(source, book);
    final svc = service ?? LegadoBookService.instance;
    final readerChapters = [
      for (final c in chapters)
        Chapter(itemId: c.chapterId, title: c.title, volumeName: c.volumeName),
    ];
    final byId = {for (final c in chapters) c.chapterId: c};
    if (!context.mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ComicReaderPage(
          bookId: book.scopedBookId,
          title: book.name,
          cover: book.coverImageUrl,
          chapters: readerChapters,
          startIndex: readerChapters.isEmpty
              ? 0
              : startIndex.clamp(0, readerChapters.length - 1),
          offlineOnly: false,
          shelfItem: toShelfMediaItem(source, book),
          chapterLoader: (chapter) async {
            final target = byId[chapter.itemId];
            if (target == null) throw StateError('未找到章节链接：${chapter.title}');
            final loaded = await svc.content(source, book, target);
            return [
              for (final img in loaded.images)
                ComicImage(
                  url: img.url,
                  headers: img.headers,
                  decodeJs: img.decodeJs,
                  sourceUrl: source.bookSourceUrl,
                ),
            ];
          },
        ),
      ),
    );
  }

  /// Open a Legado book tapped from Bookshelf or Reading History.
  static Future<bool> openFromShelfOrHistory(
    BuildContext context,
    MediaItem item,
  ) async {
    if (!isLegadoItem(item)) return false;
    await LegadoSourceStore.instance.init();
    final remembered = await loadRememberedBook(item.id);
    if (!context.mounted) return true;
    if (remembered == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('未找到「${item.title}」的 Legado 书源元数据')),
      );
      return true;
    }
    final source =
        LegadoSourceStore.instance.findByUrl(remembered.sourceUrl) ??
        LegadoSourceStore.instance.findByKey(item.source);
    if (source == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '书源「${remembered.sourceName}」已删除，请重新导入该 Legado 书源后再打开。',
          ),
        ),
      );
      return true;
    }
    await LegadoFanqie.openDetail(context, source: source, book: remembered);
    return true;
  }

  static bool isInShelf(LegadoBookSource source, LegadoBookItem book) =>
      ShelfStore.instance.containsItem(toShelfMediaItem(source, book));

  static Future<bool> toggleShelf(
    LegadoBookSource source,
    LegadoBookItem book,
  ) async {
    await rememberBook(source, book);
    return ShelfStore.instance.toggle(toShelfMediaItem(source, book));
  }
}
