import 'dart:async';
import 'package:material_ui/material_ui.dart';

import '../models/legado_book_source.dart';
import '../models/media_item.dart';
import '../models/series_detail.dart';
import '../pages/audio_page.dart';
import '../pages/detail_page.dart';
import '../pages/player_page.dart';
import 'drama_downloader.dart';
import 'native_player.dart';
import 'legado_book_service.dart';
import 'legado_media_registry.dart';
import 'legado_reader_bridge.dart';

/// 把 Legado 书源的书接进**番茄同类型界面**。
///
/// 书源书以前走自己写的 `LegadoBookDetailPage`（一套界面套四类书）。现在按
/// 图书类型分别复用番茄页面，界面本身一行都不重画（`LegadoBookDetailPage`
/// 仍留在 `legado_book_pages.dart` 里，作为不依赖番茄后端的后备入口）：
///
/// * 小说 / 漫画 / 听书 → `DetailPage`，`item.kind` 分别是 `book` / `manga` /
///   `audio`，页面内部本来就按 kind 走各自的分支（章节单位「章 / 话 / 集」、
///   进 `ReaderPage` / `ComicReaderPage` / `AudioPage`）；
/// * 视频 → `SeriesDetailPage`（番茄短剧详情页），选集格子、剧评、原著书卡
///   都是短剧那一套。
///
/// 这里只做数据适配：`bookInfo` / `ruleToc` / `ruleContent` 翻译成番茄页面
/// 已经在用的形状。
class LegadoFanqie {
  LegadoFanqie._();

  /// 详情页要的 payload。键名跟着 [BookDetail.fromPayload] 走，不用另写解析。
  ///
  /// 书源的 `kind` 是一整串「分类 + 状态 + 标签」（`玄幻,连载中,热血`），番茄的
  /// 详情页把它们分三处显示：分类跟在作者后面、状态进字数格、标签单独一行。
  /// 整串塞给 `category` 会让状态和标签都挤在作者那一行，所以这里先拆开。
  /// 字数规则给的一般是 `132.8万字` 这种展示串，也要还原成 `word_number`。
  static Map<String, dynamic> detailPayload(LegadoBookItem book) {
    // 不少源（起点系）把简介规则写成整块模板：
    //   📖 书名：… / 👤 作者：… / 📜 状态：… / ✏ 分类：… / 🔖 标签：…
    //   🕰 最新：… / 🗿 更新时间：… / 👁 榜单信息：… / 🏷 简介：正文
    // 直接塞进 `abstract` 会让详情页的「简介」显示整段模板文本，书名、标签、
    // 字数、评价人数这些本该分列显示的字段全成了正文。
    final template = parseIntroTemplate(book.intro);
    final kindMeta = parseKind(
      book.kind.isNotEmpty ? book.kind : template.category,
    );
    final mergedKind = kindMeta.tags.isEmpty
        ? parseKind(template.tags.join(','))
        : kindMeta;
    final status = mergedKind.status >= 0 ? mergedKind.status : template.status;
    final extra = bookMeta(book);

    final name = book.name.trim().isNotEmpty ? book.name : template.name;
    final author = book.author.trim().isNotEmpty
        ? book.author
        : template.author;

    final declaredWords = parseWordCount(book.wordCount);
    final words = declaredWords > 0
        ? declaredWords
        : (extra.words > 0 ? extra.words : template.words);
    final lastChapter = _cleanLastChapter(
      book.lastChapter.trim().isNotEmpty
          ? book.lastChapter
          : (extra.lastChapter.isNotEmpty
                ? extra.lastChapter
                : template.lastChapter),
    );
    final score = extra.score;
    final reads = extra.reads > 0 ? extra.reads : template.reads;
    final category = mergedKind.category.isNotEmpty
        ? mergedKind.category
        : template.category;
    // kind 里的标签和模板「🔖 标签」都要，去重后一起给详情页。
    final tags = <String>{
      for (final t in [...mergedKind.tags, ...template.tags])
        if (!_isMetaFragment(t)) t,
    }.toList(growable: false);

    return {
      'book_id': book.scopedBookId,
      'book_name': name,
      'author_info': {'user_name': author, 'name': author},
      'abstract': template.intro.isNotEmpty ? template.intro : book.intro,
      'thumb_url': book.coverUrl,
      'detail_page_thumb_url': book.coverUrl,
      if (category.isNotEmpty) 'category': category,
      if (tags.isNotEmpty) 'tags': tags,
      if (status >= 0) 'creation_status': status,
      if (words > 0) 'word_number': words,
      if (score != null) 'score': score.toStringAsFixed(2),
      if (reads > 0) 'read_count': '$reads',
      if (lastChapter.isNotEmpty) 'last_chapter_title': lastChapter,
      if (template.rankInfo.isNotEmpty)
        'book_rank_info': [
          for (final line in template.rankInfo.split('\n'))
            if (line.trim().isNotEmpty) {'text': line.trim()},
        ],
      'source': book.sourceName,
      if (book.wordCount.isNotEmpty) 'word_count_text': book.wordCount,
    };
  }

  /// 简介模板解析结果。空字符串表示模板里没有这一项。
  static ({
    String name,
    String author,
    int status,
    String category,
    List<String> tags,
    String lastChapter,
    String updateTime,
    String rankInfo,
    int words,
    int reads,
    String intro,
  })
  parseIntroTemplate(String raw) {
    const none = (
      name: '',
      author: '',
      status: -1,
      category: '',
      tags: <String>[],
      lastChapter: '',
      updateTime: '',
      rankInfo: '',
      words: 0,
      reads: 0,
      intro: '',
    );
    final text = raw.trim();
    if (text.isEmpty) return none;

    // `🏷 简介：` 之后才是真正的简介正文；之前是「标签：值」形式的字段区。
    final introAt = RegExp(r'简介\s*[:：]').firstMatch(text);
    final head = introAt == null ? '' : text.substring(0, introAt.start);
    final body = introAt == null ? '' : text.substring(introAt.end).trim();
    // 没有模板字段（既没有「书名：」也没有「简介：」）时按普通简介处理。
    if (introAt == null && !RegExp(r'书名\s*[:：]').hasMatch(text)) {
      return (
        name: '',
        author: '',
        status: -1,
        category: '',
        tags: const <String>[],
        lastChapter: '',
        updateTime: '',
        rankInfo: '',
        words: 0,
        reads: 0,
        intro: text,
      );
    }

    final fields = <String, String>{};
    final rankLines = <String>[];
    var inRank = false;
    final labelRe = RegExp(
      r'^[^\p{L}\p{N}]*\s*(书名|作者|状态|分类|标签|最新|更新时间|榜单信息)\s*[:：]\s*(.*)$',
      unicode: true,
    );
    for (final rawLine in head.split(RegExp(r'\r?\n'))) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      // `🏷 简介：` 被切走后可能剩下一行光秃秃的 emoji，别当榜单行。
      if (!RegExp(r'[\p{L}\p{N}]', unicode: true).hasMatch(line)) continue;
      final m = labelRe.firstMatch(line);
      if (m != null) {
        final key = m.group(1)!;
        final value = (m.group(2) ?? '').trim();
        inRank = key == '榜单信息';
        if (value.isNotEmpty) fields[key] = value;
        continue;
      }
      if (inRank) rankLines.add(line);
    }

    final rankText = [
      if (fields['榜单信息'] != null) fields['榜单信息']!,
      ...rankLines,
    ].join('\n');
    final rankString = rankText;
    final tagText = fields['标签'] ?? '';
    final tags = tagText
        .split(RegExp(r'[#＃,，、|]+'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList(growable: false);
    final categoryText = (fields['分类'] ?? '').trim();
    // 分类写成「都市·都市异能」时，主分类取第一段，细分进标签。
    final categoryParts = categoryText
        .split(RegExp(r'[·・/｜|]+'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList(growable: false);
    final categoryTags = <String>[
      ...tags,
      if (categoryParts.length > 1) ...categoryParts.skip(1),
    ];

    return (
      name: fields['书名'] ?? '',
      author: fields['作者'] ?? '',
      status: statusOf(fields['状态'] ?? ''),
      category: categoryParts.isEmpty ? '' : categoryParts.first,
      tags: categoryTags,
      lastChapter: (fields['最新'] ?? '').trim(),
      updateTime: (fields['更新时间'] ?? '').trim(),
      rankInfo: rankString,
      words: _parseWords(rankString),
      reads: _parseReads(rankString),
      intro: body,
    );
  }

  /// 从 `kind` 和简介里补出详情页要显示、但书源不一定有独立字段的元信息。
  ///
  /// 不少源把「评分 / 在读 / 更新」写进分类串或简介正文：
  /// * 分类：`玄幻,连载中,8.62 分,34.7K 在读`
  /// * 简介：`🥇 评分：8.73`、`📈 观看：34.7K`、`🕘 更新：第135章 来迟了（上）（47分钟前）`
  ///
  /// 这些在详情页分别落在评分、在读人数、更新行三处，所以这里一次性抽出来。
  static ({double? score, int reads, String lastChapter, int words}) bookMeta(
    LegadoBookItem book,
  ) {
    double? score;
    var reads = 0;
    var words = 0;
    for (final text in [book.kind, book.intro]) {
      if (text.trim().isEmpty) continue;
      score ??= _parseScore(text);
      if (reads == 0) reads = _parseReads(text);
      if (words == 0) words = _parseWords(text);
    }
    return (
      score: score,
      reads: reads,
      lastChapter: _parseUpdateLine(book.intro),
      words: words,
    );
  }

  /// `8.62 分`、`8.62 评分`、`评分：8.73` → 8.62 / 8.73（只认 0~10 之间的数）。
  static double? _parseScore(String text) {
    for (final pattern in const [
      r'(?:评分|得分|score)\s*[:：]?\s*([0-9]+(?:\.[0-9]+)?)',
      r'([0-9]+(?:\.[0-9]+)?)\s*分(?![钟秒章字级])',
      r'([0-9]+(?:\.[0-9]+)?)\s*(?:评分|分)$',
    ]) {
      final match = RegExp(pattern, caseSensitive: false).firstMatch(text);
      final value = double.tryParse(match?.group(1) ?? '');
      if (value != null && value > 0 && value <= 10) return value;
    }
    return null;
  }

  /// `34.7K 在读`、`34.7万人 在读`、`34.7万人观看`、`观看：34.7K` → 人数。
  static int _parseReads(String text) {
    for (final pattern in const [
      r'(?:在读|阅读|观看|浏览|人气|追更|书友|粉丝|收藏|追读)\s*[:：]?\s*([0-9]+(?:\.[0-9]+)?)\s*(亿|万|[KkMmWw])?',
      r'([0-9]+(?:\.[0-9]+)?)\s*(亿|万|[KkMmWw])?\s*人?\s*(?:在读|观看|阅读|收藏)',
    ]) {
      final match = RegExp(pattern).firstMatch(text);
      if (match == null) continue;
      final value = double.tryParse(match.group(1) ?? '') ?? 0;
      final count = _applyUnit(value, match.group(2) ?? '');
      if (count > 0) return count;
    }
    return 0;
  }

  /// 简介里的 `字数：114万字`，作为 `wordCount` 规则空着时的兜底。
  static int _parseWords(String text) {
    final match = RegExp(
      r'(?:字数|篇幅|全文)\s*[:：]?\s*([0-9]+(?:\.[0-9]+)?)\s*(亿|万)?\s*字?',
    ).firstMatch(text);
    if (match == null) return 0;
    return _applyUnit(
      double.tryParse(match.group(1) ?? '') ?? 0,
      match.group(2) ?? '',
    );
  }

  /// 简介里的 `🕘 更新：第135章 来迟了（上）（47分钟前）` → `第135章 来迟了（上）`。
  static String _parseUpdateLine(String intro) {
    if (intro.trim().isEmpty) return '';
    for (final line in intro.split(RegExp(r'\r?\n'))) {
      final match = RegExp(
        r'(?:更新至|更新|最新章节|最新)\s*[:：]\s*(.+)',
      ).firstMatch(line);
      if (match == null) continue;
      final title = _stripRelativeTime(match.group(1)!.trim());
      if (title.isNotEmpty) return title;
    }
    return '';
  }

  /// 去掉标题尾巴上的相对时间（`（47分钟前）`、`(3小时前)`、`· 昨天`）。
  static String _stripRelativeTime(String text) {
    var out = text.trim();
    out = out.replaceAll(
      RegExp(r'\s*[（(][^（()）]*(?:前|刚刚|昨天|今天)[^（()）]*[）)]\s*$'),
      '',
    );
    out = out.replaceAll(
      RegExp(r'\s*[·•]\s*(?:\d+\s*(?:秒|分钟|小时|天)前|刚刚|昨天)\s*$'),
      '',
    );
    return out.trim();
  }

  /// 数字 + 单位（`亿` / `万` / `K` / `M`）换算成整数。
  static int _applyUnit(double value, String unit) {
    switch (unit) {
      case '亿':
        return (value * 100000000).round();
      case '万':
      case 'W':
      case 'w':
        return (value * 10000).round();
      case 'K':
      case 'k':
        return (value * 1000).round();
      case 'M':
      case 'm':
        return (value * 1000000).round();
      default:
        return value.round();
    }
  }

  /// 把分类串里的「评分 / 在读」整段删掉，剩下的才是分类和标签。
  ///
  /// 先删整段再拆分，否则 `8.62 分` 会被空白拆成 `8.62` 和 `分` 两个假标签。
  static String _stripMetaFragments(String raw) {
    var out = raw;
    for (final pattern in const [
      r'[0-9]+(?:\.[0-9]+)?\s*(?:亿|万|[KkMmWw])?\s*人?\s*(?:在读|观看|阅读|追更)',
      r'(?:在读|观看|阅读|人气|追更)\s*[:：]?\s*[0-9]+(?:\.[0-9]+)?\s*(?:亿|万|[KkMmWw])?',
      r'(?:评分|得分)\s*[:：]?\s*[0-9]+(?:\.[0-9]+)?',
      r'[0-9]+(?:\.[0-9]+)?\s*分(?![钟秒章字级])',
    ]) {
      out = out.replaceAll(RegExp(pattern), ' ');
    }
    return out;
  }

  /// 分类串里的「评分 / 在读」片段不是标签，别混进标签行。
  static bool _isMetaFragment(String part) {
    if (RegExp(r'(?:评分|在读|观看|阅读|人气|追更)').hasMatch(part)) return true;
    if (RegExp(r'^[0-9]+(?:\.[0-9]+)?\s*分$').hasMatch(part)) return true;
    if (RegExp(
      r'^[0-9]+(?:\.[0-9]+)?\s*(?:亿|万|[KkMmWw])?\s*人?$',
    ).hasMatch(part)) {
      return true;
    }
    return false;
  }

  /// 把书源的 `kind` 拆成「分类 / 标签 / 连载状态」。
  ///
  /// `creationStatus` 与番茄一致：`0` 完结、`1` 连载、`4` 停更、`-1` 未知。
  static ({String category, List<String> tags, int status}) parseKind(
    String raw,
  ) {
    final parts = _stripMetaFragments(raw)
        .split(RegExp(r'[,，／/|、·;；\s]+'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty);
    var status = -1;
    final tags = <String>[];
    for (final part in parts) {
      final s = statusOf(part);
      if (s >= 0) {
        if (status < 0) status = s;
        continue;
      }
      if (_isMetaFragment(part)) continue;
      if (!tags.contains(part)) tags.add(part);
    }
    return (
      category: tags.isEmpty ? '' : tags.first,
      tags: tags,
      status: status,
    );
  }

  /// 状态词识别。先判「完结」再判「连载」，否则 `已完结` 会被漏掉。
  static int statusOf(String text) {
    final t = text.trim();
    if (t.isEmpty) return -1;
    if (t.contains('完结') || t.contains('完本') || t == '全本') return 0;
    if (t.contains('连载') || t.contains('更新中')) return 1;
    if (t.contains('停更') || t.contains('断更') || t.contains('太监')) return 4;
    return -1;
  }

  /// `1328318` / `132.8万字` / `132万字` → 字符数。
  static int parseWordCount(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return 0;
    final match = RegExp(r'([0-9]+(?:\.[0-9]+)?)\s*(亿|万)?').firstMatch(text);
    if (match == null) return 0;
    return _applyUnit(
      double.tryParse(match.group(1)!) ?? 0,
      match.group(2) ?? '',
    );
  }

  /// 书源常把「最新章节：」这类前缀写进字段，番茄的更新行自己会加标题。
  static String _cleanLastChapter(String raw) {
    var text = raw.trim();
    for (final prefix in const ['最新章节：', '最新章节:', '最新：', '最新:']) {
      if (text.startsWith(prefix)) {
        text = text.substring(prefix.length).trim();
      }
    }
    return _stripRelativeTime(text);
  }

  /// 目录：书源没有分卷概念，整体作为一卷。
  static Future<List<List<Chapter>>> directory(
    LegadoBookSource source,
    LegadoBookItem book, {
    LegadoBookService? service,
  }) async {
    final chapters = await LegadoFanqie.chapters(
      source,
      book,
      service: service,
    );
    if (chapters.isEmpty) return const [];
    // 书源有分卷（`ruleToc.isVolume`）时按卷分组，详情页目录会照番茄的样子
    // 折叠成「卷名 + 该卷章节」；没有分卷就是单卷。
    final volumes = <List<Chapter>>[];
    var bucket = <Chapter>[];
    var current = chapters.first.volumeName;
    for (final chapter in chapters) {
      if (chapter.volumeName != current) {
        if (bucket.isNotEmpty) volumes.add(bucket);
        bucket = <Chapter>[];
        current = chapter.volumeName;
      }
      bucket.add(
        Chapter(
          itemId: chapter.chapterId,
          title: chapter.title,
          volumeName: chapter.volumeName,
        ),
      );
    }
    if (bucket.isNotEmpty) volumes.add(bucket);
    return volumes;
  }

  /// 目录（书源原始模型），详情页和阅读器共用同一份顺序。
  static Future<List<LegadoChapterItem>> chapters(
    LegadoBookSource source,
    LegadoBookItem book, {
    LegadoBookService? service,
    void Function(List<LegadoChapterItem> chapters)? onPartial,
  }) async {
    final result = await (service ?? LegadoBookService.instance).tocWithBook(
      source,
      book,
      onPartial: onPartial,
    );
    return [
      for (final chapter in result.chapters)
        if (!chapter.isVolume) chapter,
    ];
  }

  /// 详情页底栏「开始阅读」：按图书类型进对应阅读器。
  static Future<void> openChapter(
    BuildContext context, {
    required LegadoBookSource source,
    required LegadoBookItem book,
    required List<LegadoChapterItem> chapters,
    required int index,
    LegadoBookService? service,
  }) async {
    if (chapters.isEmpty) return;
    final safe = index.clamp(0, chapters.length - 1);
    switch (book.kindType) {
      case LegadoBookKind.comic:
        await LegadoReaderBridge.openComic(
          context,
          source: source,
          book: book,
          chapters: chapters,
          startIndex: safe,
          service: service,
        );
      case LegadoBookKind.audio:
        // 文本类听书：书源标成听书源、`book.type` 也带音频位，但正文规则
        // 实际给的是文字（不少站点把「有声」和「原文」混在一个源里）。
        // 直接进听书页只会得到「没有可播放的音频地址」，所以先探一次。
        final hasAudio = await hasMedia(
          source,
          book,
          chapters[safe],
          service: service,
        );
        if (!context.mounted) return;
        if (hasAudio) {
          await openAudio(
            context,
            source: source,
            book: book,
            chapters: chapters,
            startIndex: safe,
          );
        } else {
          ScaffoldMessenger.maybeOf(
            context,
          )?.showSnackBar(const SnackBar(content: Text('该听书源没有音频流，已按文字阅读打开')));
          await LegadoReaderBridge.openInMainReader(
            context,
            source: source,
            book: book,
            chapters: chapters,
            startIndex: safe,
            service: service,
          );
        }
      case LegadoBookKind.video:
        await openVideo(
          context,
          source: source,
          book: book,
          chapters: chapters,
          startIndex: safe,
        );
      case LegadoBookKind.novel:
      case LegadoBookKind.unknown:
        await LegadoReaderBridge.openInMainReader(
          context,
          source: source,
          book: book,
          chapters: chapters,
          startIndex: safe,
          service: service,
        );
    }
  }

  /// 听书：番茄**听书播放页**（`AudioPage`），一行界面都不用重画。
  ///
  /// 书源给的是一章一个音频直链，和番茄的「一章一集」对得上，所以只把
  /// 取流口换成书源解析（[LegadoMediaRegistry]）。下载器认的是同一个口，
  /// 页面里的「离线下载」因此对书源书同样有效。
  static Future<void> openAudio(
    BuildContext context, {
    required LegadoBookSource source,
    required LegadoBookItem book,
    required List<LegadoChapterItem> chapters,
    int startIndex = 0,
    LegadoBookService? service,
    NativePlayer Function()? playerFactory,
  }) async {
    if (chapters.isEmpty) return;
    final safe = startIndex.clamp(0, chapters.length - 1);
    final readerChapters = _mediaChapters(chapters);
    await LegadoMediaRegistry.instance.remember(
      chapters: chapters,
      bookId: book.scopedBookId,
      book: book,
      source: source,
    );
    if (!context.mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => AudioPage(
          bookId: book.scopedBookId,
          title: book.name,
          cover: book.coverImageUrl,
          chapters: readerChapters,
          startIndex: safe,
          playerFactory: playerFactory,
          // 书源的「音色」只有一个：目录里每章一段音频，没有多音色可选。
          sourceLoader: (itemId, {String? toneId}) async {
            final loaded = await LegadoMediaRegistry.instance.audioSource(
              itemId,
            );
            if (loaded == null) throw StateError('该章节没有可播放的音频地址');
            return loaded;
          },
          extrasLoader: (_) async => const AudioExtras(),
        ),
      ),
    );
  }

  /// 视频：番茄**短剧播放页**（`PlayerPage`），选集、倍速、下载缓存全都复用。
  static Future<void> openVideo(
    BuildContext context, {
    required LegadoBookSource source,
    required LegadoBookItem book,
    required List<LegadoChapterItem> chapters,
    int startIndex = 0,
    LegadoBookService? service,
    NativePlayer Function()? playerFactory,
  }) async {
    if (chapters.isEmpty) return;
    final safe = startIndex.clamp(0, chapters.length - 1);
    final eps = _mediaChapters(chapters);
    await LegadoMediaRegistry.instance.remember(
      chapters: chapters,
      bookId: book.scopedBookId,
      book: book,
      source: source,
    );
    if (!context.mounted) return;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => PlayerPage(
          bookId: book.scopedBookId,
          kind: 'video',
          title: book.name,
          cover: book.coverImageUrl,
          eps: eps,
          startIndex: safe,
          playerFactory: playerFactory,
          shortSeries: true,
          // 播放地址是书源正文规则当场解析出来的：`video_url` 走本地代理
          // 时已经带上了 Referer，播放器不用再管请求头。
          contentLoader: (episode) async {
            final url = await LegadoMediaRegistry.instance.playableUrl(
              episode.itemId,
            );
            if (url == null) throw StateError('该集没有可播放的视频地址');
            return {
              'data': {'video_url': url},
            };
          },
          seriesLoader: (_) async => SeriesDetail(
            seriesId: book.scopedBookId,
            title: book.name,
            intro: book.intro,
            cover: book.coverImageUrl,
            episodeCount: chapters.length,
            episodeLabel: chapters.isEmpty ? '' : '共${chapters.length}集',
          ),
          downloader: DramaDownloader.instance,
        ),
      ),
    );
  }

  /// 这一章的正文规则能不能解析出媒体直链。失败（网络/规则）一律当作
  /// 「没有音频」，让调用方降级到文字阅读，而不是卡在播放页的报错上。
  static Future<bool> hasMedia(
    LegadoBookSource source,
    LegadoBookItem book,
    LegadoChapterItem chapter, {
    LegadoBookService? service,
  }) async {
    try {
      final loaded = await (service ?? LegadoBookService.instance).content(
        source,
        book,
        chapter,
      );
      return legadoPickMediaRef(loaded.rawText) != null ||
          legadoPickMediaRef(loaded.paragraphs.join('\n')) != null;
    } catch (_) {
      return false;
    }
  }

  /// 书源章节 → 番茄播放页认的 `Chapter`（id 与目录、下载队列一致）。
  static List<Chapter> _mediaChapters(List<LegadoChapterItem> chapters) => [
    for (final chapter in chapters)
      Chapter(
        itemId: chapter.chapterId,
        title: chapter.title,
        volumeName: chapter.volumeName,
      ),
  ];

  /// 打开番茄**同类型**详情页（书源数据填充）。
  static Future<void> openDetail(
    BuildContext context, {
    required LegadoBookSource source,
    required LegadoBookItem book,
    LegadoBookService? service,
  }) async {
    final svc = service ?? LegadoBookService.instance;
    await LegadoReaderBridge.rememberBook(source, book);

    var chapters = const <LegadoChapterItem>[];
    List<Chapter> readerChapters = const [];
    // 目录渐进：每解析完一页就推一批给详情页，先看到前 N 章再补全。
    final progress = StreamController<List<List<Chapter>>>.broadcast();
    var current = book;
    var infoLoaded = false;

    /// 详情（`ruleBookInfo`）必须先跑：目录地址 `tocUrl` 是详情阶段才解析出来
    /// 的（`{{$.bookId}}` 之类要拿详情回包的字段）。少了这一步，
    /// `tocWithBook` 会退回去请求 `bookUrl`（详情接口本身），目录规则在详情
    /// JSON 上一条也匹配不到 → 详情页「有界面、没章节」。
    Future<LegadoBookItem> loadInfo() async {
      if (infoLoaded) return current;
      current = await svc.bookInfo(source, book);
      infoLoaded = true;
      return current;
    }

    Future<List<LegadoChapterItem>> loadChapters() async {
      if (chapters.isNotEmpty) return chapters;
      final info = await loadInfo();
      final result = await svc.tocWithBook(
        source,
        info,
        onPartial: (partial) {
          if (progress.isClosed) return;
          final visible = [
            for (final chapter in partial)
              if (!chapter.isVolume) chapter,
          ];
          if (visible.isEmpty) return;
          progress.add([
            <Chapter>[
              for (final chapter in visible)
                Chapter(
                  itemId: chapter.chapterId,
                  title: chapter.title,
                  volumeName: chapter.volumeName,
                ),
            ],
          ]);
        },
      );
      current = result.book;
      chapters = [
        for (final chapter in result.chapters)
          if (!chapter.isVolume) chapter,
      ];
      readerChapters = [
        for (final chapter in chapters)
          Chapter(
            itemId: chapter.chapterId,
            title: chapter.title,
            volumeName: chapter.volumeName,
          ),
      ];
      // 详情页上的「离线缓存」走 DramaDownloader → LegadoMediaRegistry
      // 解析每集地址，所以打开页面时就先把章节与书源登记进去。
      await LegadoMediaRegistry.instance.remember(
        chapters: chapters,
        bookId: current.scopedBookId,
        book: current,
        source: source,
      );
      if (!progress.isClosed) await progress.close();
      return chapters;
    }

    Future<List<List<Chapter>>> loadDirectory() async {
      await loadChapters();
      return readerChapters.isEmpty
          ? const <List<Chapter>>[]
          : <List<Chapter>>[readerChapters];
    }

    // 进详情页不再等详情请求。
    //
    // 以前是「先 await loadInfo() 再 push」，用户点下去到页面出现之间有近 1
    // 秒完全没反应（详情 HTTP + 规则求值），而官方番茄是立即进页面、骨架屏
    // 加载。现在先把页面推出去，详情/目录在页面内各自并发加载。
    //
    // `book.type` 的分流改用列表带过来的类型（书源 `bookSourceType` 兜底）；
    // 详情脚本确实改了 type 的源（四合一那类），在 detailLoader 里发现类型
    // 变化后用同一套参数把页面替换成正确类型。
    var pushedKind = legadoKindOfBook(source, current);

    Future<void> pushDetailPage(
      BuildContext ctx,
      LegadoBookItem detailBook, {
      bool replace = false,
    }) {
      final kindNow = legadoKindOfBook(source, detailBook);
      pushedKind = kindNow;
      Widget buildPage(BuildContext routeContext) {
        final item = LegadoReaderBridge.toShelfMediaItem(source, detailBook);
        return DetailPage(
          item: item,
          // 视频详情页会顺带拉一次「剧集资料」（演员表/原著书卡）。书源没有
          // series 接口，直接把手上的信息交回去，省掉一次必然失败的请求。
          seriesLoader: kindNow == LegadoBookKind.video
              ? (_) async => SeriesDetail(
                  seriesId: item.seriesId ?? item.id,
                  title: detailBook.name,
                  intro: detailBook.intro,
                  cover: detailBook.coverImageUrl,
                  episodeCount: chapters.length,
                  episodeLabel: chapters.isEmpty ? '' : '共${chapters.length}集',
                )
              : null,
          detailLoader: (_, {String tab = '小说'}) async {
            await loadInfo();
            // 详情脚本可能写 `book.type`（漫画/听书/视频）：类型和当前页面
            // 不一致就换成对应类型的番茄界面。
            final actualKind = legadoKindOfBook(source, current);
            if (actualKind != pushedKind) {
              // 修正后的类型要落盘：书架重新打开时靠它决定图标与播放器。
              await LegadoReaderBridge.rememberBook(source, current);
              if (routeContext.mounted) {
                await pushDetailPage(routeContext, current, replace: true);
              }
            }
            return detailPayload(current);
          },
          directoryLoader: (_, {String tab = '小说'}) => loadDirectory(),
          directoryUpdates: progress.stream,
          chapterLoader: (chapter) async {
            await loadChapters();
            LegadoChapterItem? target;
            for (final candidate in chapters) {
              if (candidate.chapterId == chapter.itemId) {
                target = candidate;
                break;
              }
            }
            if (target == null) throw StateError('目录里找不到「${chapter.title}」');
            final loaded = await svc.content(source, current, target);
            return loaded.rawText;
          },
          openChapter: (index) async {
            await loadChapters();
            if (!routeContext.mounted) return;
            await openChapter(
              routeContext,
              source: source,
              book: current,
              chapters: chapters,
              index: index,
              service: svc,
            );
          },
          extrasLoader: (_) async => const DetailExtras(),
        );
      }

      final route = MaterialPageRoute<void>(builder: buildPage);
      return replace
          ? Navigator.of(ctx).pushReplacement(route)
          : Navigator.of(ctx).push(route);
    }

    // `book.type` 兜底：书源声明了音/图/视频但列表类型是纯文本时，按书源
    // 类型补齐——否则听书源、视频源会被塞进文字阅读器。
    if (legadoBookKindOf(current.type) != legadoKindOfBook(source, current)) {
      current = current.copyWith(
        type: legadoBookTypeOfSource(source.bookSourceType),
      );
    }

    if (!context.mounted) return;
    await pushDetailPage(context, current);
  }
}
