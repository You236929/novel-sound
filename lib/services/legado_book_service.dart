import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import '../models/book_comment.dart';
import '../models/chapter_ideas.dart';
import '../models/comment_reply.dart';
import '../models/legado_book_source.dart';
import 'legado_http_client.dart';
import 'legado_media_ref.dart';
import 'legado_image_decode.dart';
import 'legado_js_engine.dart';
import 'legado_js_worker.dart';
import 'legado_rule_engine.dart';
import 'legado_source_store.dart';
import 'reader_content_config.dart';
import 'app_log.dart';

/// 书源接口的统一错误响应：`{"code":403,"msg":"error","error":"no token provided"}`。
///
/// 这类响应本身不是书源规则能处理的，直接把 `error` 抛出来，比让规则脚本因为
/// `result.menus` 为 null 抛 `TypeError` 有用得多（用户能看懂该重新登录）。
String? legadoApiError(String body) {
  final text = body.trim();
  if (!text.startsWith('{')) return null;
  try {
    final decoded = jsonDecode(text);
    if (decoded is! Map) return null;
    final code = decoded['code'];
    final ret = decoded['ret'];
    final message =
        _firstText(decoded['error']) ??
        _firstText(decoded['message']) ??
        _firstText(decoded['msg']) ??
        _firstText(decoded['msgStr']);
    if (message == null) return null;
    final status = switch (code ?? ret) {
      final num n => n.toInt(),
      _ => null,
    };
    // 两种失败约定：HTTP 风格的 `code >= 400`，以及 TAF/QQ 阅读那种
    // `ret`/`code` 为负（`-99` 之类）且带 `message` 的业务错误。
    if (status == null) return null;
    if (status >= 400 || status < 0) {
      return '书源接口返回 code $status: $message';
    }
    // 业务失败但 HTTP 200：起点系的 `{"code":1,"msg":"失败"}`、部分站的
    // `{"code":500,"msg":...}`。判据是「非 0/200 + 有提示文案 + 没有数据」，
    // 带 data 的 code=1 仍按成功处理，避免把正常回包误判成错误。
    final hasData = decoded['data'];
    final dataEmpty = hasData == null || (hasData is Map && hasData.isEmpty);
    if (status != 0 && status != 200 && dataEmpty) {
      return '书源接口返回 code $status: $message';
    }
  } catch (_) {}
  return null;
}

/// 把响应体压成一行短摘要，用于错误提示（不打印整本 HTML）。
String _snippet(String body, {int max = 140}) {
  final flat = body.replaceAll(RegExp(r'\s+'), ' ').trim();
  if (flat.isEmpty) return '（空响应）';
  return flat.length <= max ? flat : '${flat.substring(0, max)}…';
}

String? _firstText(Object? value) {
  if (value is String) {
    final t = value.trim();
    return t.isEmpty ? null : t;
  }
  if (value is Map) {
    // `{"data":"..."}`／嵌套用法下常见一层包装。
    for (final key in const ['error', 'message', 'msg']) {
      final nested = _firstText(value[key]);
      if (nested != null) return nested;
    }
  }
  return null;
}

/// 书源脚本可写的 `book.type`，与 Legado 里的约定一致：
/// `8` 小说、`64` 漫画、`32` 听书、`4` 视频（`0` 表示书源没声明）。
enum LegadoBookKind { novel, comic, audio, video, unknown }

extension LegadoBookKindLabel on LegadoBookKind {
  String get label => switch (this) {
    LegadoBookKind.novel => '小说',
    LegadoBookKind.comic => '漫画',
    LegadoBookKind.audio => '听书',
    LegadoBookKind.video => '视频',
    LegadoBookKind.unknown => '未知',
  };
}

/// `book.type` → [LegadoBookKind]。
///
/// Legado 的 `BookType` 是**按位**的标志位（一本书可以同时是多个类型）：
/// `4` 视频、`8` 文本、`32` 音频、`64` 图片（漫画）、`128` 只提供下载、
/// `256` 本地……所以这里按位判断，`8|64 = 72` 这类组合也能认对；都不命中
/// （含 `0`）时按小说处理，避免把老书源判成「未知类型」打不开。
LegadoBookKind legadoBookKindOf(int type) {
  // Legado 认识的位：4 视频 / 8 文本 / 16 更新失败 / 32 音频 / 64 图片 /
  // 128 下载 / 256 本地 / 512 压缩包 / 1024 临时阅读。带未知高位时按普通
  // 文本处理，免得随机数字被当成漫画或视频。
  const known = 4 | 8 | 16 | 32 | 64 | 128 | 256 | 512 | 1024;
  if (type & ~known != 0) return LegadoBookKind.novel;
  if (type & 4 != 0) return LegadoBookKind.video;
  if (type & 32 != 0) return LegadoBookKind.audio;
  if (type & 64 != 0) return LegadoBookKind.comic;
  return LegadoBookKind.novel;
}

/// `bookSourceType` → 书籍的默认 [LegadoBookItem.type]。
///
/// Legado 在把书源条目变成书时，先按书源类型给 `book.type` 一个初值
/// （`BookSource.getBookType()`：`0` 文本→`8`、`1` 音频→`32`、`2` 图片→`64`、
/// `3` 下载站→`8|128`、`4` 视频→`4`），此后规则脚本里的 `book.type = ...`
/// 再覆盖它。所以纯视频/音频书源即使目录脚本不写 `book.type`，也应当按
/// 视频/音频打开。
int legadoBookTypeOfSource(int bookSourceType) => switch (bookSourceType) {
  1 => 32,
  2 => 64,
  3 => 8 | 128,
  4 => 4,
  _ => 8,
};

/// 一本书该按哪种类型打开：`book.type` 优先，书源声明的类型兜底。
///
/// 只靠 `book.type` 会踩到一个很常见的书源写法：书源本身就是**听书源**
/// （`bookSourceType = 1`）或**视频源**（`4`），但详情脚本里把 `book.type`
/// 显式写成了 `8`（纯文本），或者干脆没写。这时 `book.type` 判定成「小说」，
/// 书就被塞进文字阅读器 —— 用户看到的是「听书打不开 / 打开是小说」。
/// 规则：`book.type` 给出了非文本类型就听书的；只落在文本位（或 0）时，以
/// 书源自己的类型为准。
LegadoBookKind legadoKindOfBook(LegadoBookSource source, LegadoBookItem book) {
  final fromBook = legadoBookKindOf(book.type);
  if (fromBook != LegadoBookKind.novel) return fromBook;
  return switch (source.bookSourceType) {
    1 => LegadoBookKind.audio,
    2 => LegadoBookKind.comic,
    4 => LegadoBookKind.video,
    _ => LegadoBookKind.novel,
  };
}

/// Explore channel parsed from `LegadoBookSource.exploreUrl`.
class LegadoExploreChannel {
  const LegadoExploreChannel({required this.title, required this.url});

  final String title;
  final String url;
}

/// Book metadata parsed from Legado search / explore / bookInfo rules.
class LegadoBookItem {
  const LegadoBookItem({
    required this.sourceUrl,
    required this.sourceName,
    required this.bookUrl,
    required this.name,
    this.author = '',
    this.intro = '',
    this.kind = '',
    this.lastChapter = '',
    this.coverUrl = '',
    this.wordCount = '',
    this.tocUrl = '',
    this.type = 0,
  });

  final String sourceUrl;
  final String sourceName;
  final String bookUrl;
  final String name;
  final String author;
  final String intro;
  final String kind;
  final String lastChapter;
  final String coverUrl;
  final String wordCount;
  final String tocUrl;

  /// 书源脚本里的 `book.type`（`8` 小说 / `64` 漫画 / `32` 听书 / `4` 视频）。
  /// 由详情或目录脚本写入，决定打开哪种阅读器。
  final int type;

  LegadoBookKind get kindType => legadoBookKindOf(type);

  /// 封面地址（已拆掉书源脚本拼出来的 `,{headers}` 后缀）。
  /// 不少站点（这类）封面要求 `Referer`，所以请求头单独给出来。
  String get coverImageUrl => LegadoMediaRef.parse(coverUrl).url;

  Map<String, String> get coverImageHeaders =>
      LegadoMediaRef.parse(coverUrl).headers;

  /// Deterministic scoped book ID (`legado:<sourceHash12>:<bookUrlHash16>`)
  /// used to wire Legado books into `ShelfStore`, `LibraryStore`,
  /// `ChapterCacheStore`, and `ReaderPage` without colliding with Fanqie/Shuqi
  /// or WASM plugin books.
  String get scopedBookId {
    final sHash = sha256
        .convert(utf8.encode(sourceUrl.trim()))
        .toString()
        .substring(0, 12);
    final bHash = sha256
        .convert(utf8.encode(bookUrl.trim()))
        .toString()
        .substring(0, 16);
    return 'legado:$sHash:$bHash';
  }

  LegadoBookItem copyWith({
    String? name,
    String? author,
    String? intro,
    String? kind,
    String? lastChapter,
    String? coverUrl,
    String? wordCount,
    String? tocUrl,
    int? type,
  }) => LegadoBookItem(
    sourceUrl: sourceUrl,
    sourceName: sourceName,
    bookUrl: bookUrl,
    name: (name != null && name.isNotEmpty) ? name : this.name,
    author: (author != null && author.isNotEmpty) ? author : this.author,
    intro: (intro != null && intro.isNotEmpty) ? intro : this.intro,
    kind: (kind != null && kind.isNotEmpty) ? kind : this.kind,
    lastChapter: (lastChapter != null && lastChapter.isNotEmpty)
        ? lastChapter
        : this.lastChapter,
    coverUrl: (coverUrl != null && coverUrl.isNotEmpty)
        ? coverUrl
        : this.coverUrl,
    wordCount: (wordCount != null && wordCount.isNotEmpty)
        ? wordCount
        : this.wordCount,
    tocUrl: (tocUrl != null && tocUrl.isNotEmpty) ? tocUrl : this.tocUrl,
    type: type ?? this.type,
  );
}

/// Chapter entry parsed from `ruleToc`.
class LegadoChapterItem {
  const LegadoChapterItem({
    required this.index,
    required this.title,
    required this.url,
    this.isVolume = false,
    this.isVip = false,
    this.volumeName = '',
  });

  final int index;
  final String title;
  final String url;
  final bool isVolume;
  final bool isVip;

  /// 所属分卷名（书源 `ruleToc.isVolume` 规则命中的卷标题）。空串表示无分卷，
  /// 详情页目录会把连续的同一卷名归到一组。
  final String volumeName;

  String get chapterId =>
      sha256.convert(utf8.encode(url.trim())).toString().substring(0, 20);
}

/// 一条段落摘要：`摘要` 接口里「第几段有几条评论」。
class LegadoReviewSummary {
  const LegadoReviewSummary({required this.counts, required this.paraData});

  /// 段落序号（1 开始）→ 评论数。
  final Map<int, int> counts;

  /// 段落序号 → 摘要条目里的附加数据，透传给详情 URL 用（Legado 的
  /// `summaryParagraphDataRule`，很多源就是评论楼层的 id）。
  final Map<int, String> paraData;
}

/// 段评（Legado 原生 `ruleReview`）的三段式解析：
/// 摘要列表 → 某一段的评论列表 → 某条评论的回复。
/// Decoded chapter content returned by `ruleContent` (including pagination).
class LegadoChapterContent {
  const LegadoChapterContent({
    required this.title,
    required this.paragraphs,
    required this.rawText,
    this.images = const [],
    this.html = '',
    this.htmlLines = const [],
    this.paragraphIndexes = const [],
  });

  final String title;
  final List<String> paragraphs;
  final String rawText;

  /// 分页拼接后的正文 HTML（未转纯文本）。
  ///
  /// 纯文本会丢掉 `<img>` 的位置，文本阅读器就只能退化成「一整段文字」；
  /// 有了这份 HTML，图文混排的章节可以按原顺序解析成「段落 + 插图」。
  final String html;

  /// 正文 HTML 按行拆开（一条 = 源里的一段，空行也占位）。
  ///
  /// 段评的段落号来自书源（示例源C用的是站方 `data-passage-index`），**空行和
  /// 纯图行也要算进去**：过滤掉一行，后面所有段评就整体前移一位。
  final List<String> htmlLines;

  /// [paragraphs] 里每一项在原始行里的序号（1 开始）。
  ///
  /// 与 [htmlLines] 同一套编号；两者都为空时退回「按段落顺序 1..N」。
  final List<int> paragraphIndexes;

  /// 漫画 / 图文章节里 `<img>` 的地址（已拆出 `,{headers}` 元信息）。
  final List<LegadoChapterImage> images;
}

/// 漫画章节的一张图：地址 + 书源要求的请求头（`getFileUrl` 的 Referer/UA）。
class LegadoChapterImage {
  const LegadoChapterImage({
    required this.url,
    this.headers = const {},
    this.decodeJs = '',
  });

  final String url;
  final Map<String, String> headers;

  /// 书源的 `ruleContent.imageDecode`。非空时取回的字节要先过这段 JS。
  final String decodeJs;
}

/// Full-chain Legado book source execution service:
/// explore, search, book info, paginated TOC, paginated chapter content,
/// and real end-to-end invalid-source validation.
class LegadoBookService {
  /// 正文脚本是否放到后台 isolate 里求值。
  ///
  /// **已停用，默认关闭，仅作兜底保留**：这个开关是为了解决「正文脚本跑在 UI
  /// isolate 上掉帧」——解释器（`js_interpreter`）时代番茄一条正文规则要
  /// 700~1300ms（签名 + 解密 + 段评），而 isolate 那层能把这段挪出主线程。
  ///
  /// 切到 QuickJS（`flutter_qjs_next`）后前提消失了：同一章 `runOnce` 从
  /// 565ms 降到 19ms、整章正文从 777ms 降到 184ms，isolate 能省下的已经不足
  /// 一帧，却还要付出「书源变量进出序列化」和「宿主通道在后台 isolate 不可用」
  /// 的代价，所以默认不启用。实网 5 章 × 2 轮 md5 与解释器逐字节一致。
  ///
  /// 保留原因：给「纯 JS 仍然很重」的源留一条退路（例如 jsLib 里做了大循环、
  /// 或走了 `java.net` 阻塞同步请求的源）。这类源打开后正文脚本交给
  /// [LegadoJsWorker]，主线程该帧照常渲染；但 isolate 里没有平台通道，书源
  /// 变量是「进去再带回来」的，依赖实时共享变量的源必须先验证再开。
  static bool useIsolateForContent = false;

  LegadoBookService({http.Client? client, LegadoSourceStore? store})
    : _store = store ?? LegadoSourceStore.instance,
      _http = LegadoHttpClient(client: client, store: store) {
    _js = LegadoJsEngine(httpClient: _http, store: store);
    _rules = LegadoRuleEngine(jsEngine: _js);
    _wireChineseConverter();
  }

  static LegadoJsWorker? _worker;
  static Future<LegadoJsWorker> _ensureWorker() async =>
      _worker ??= await LegadoJsWorker.spawn();

  /// 用后台 isolate 跑正文脚本，等价于 [_rules.evalString] 的脚本分支。
  Future<String?> _evalContentInWorker(
    LegadoBookSource source,
    LegadoJsContext ctx,
    String rule,
  ) async {
    final worker = await _ensureWorker();
    // 规则带着 `@js:` / `<js>` 外壳，worker 里跑的是纯脚本，先剥掉。
    var code = rule.trim();
    if (code.startsWith('@js:')) code = code.substring(4);
    final js = RegExp(r'^<js>([\s\S]*)</js>$').firstMatch(code);
    if (js != null) code = js.group(1) ?? '';
    final out = await worker.eval(
      sourceJson: jsonEncode(source.toJson()),
      sourceKey: source.sourceKey,
      code: code,
      baseUrl: ctx.baseUrl,
      book: ctx.book,
      chapter: ctx.chapter,
      sourceValues: _store.getSourceValuesSync(source.sourceKey),
    );
    if (out.baseUrl.isNotEmpty) ctx.baseUrl = out.baseUrl;
    // 脚本里的 `source.put(...)` 在 worker 里只落在内存，带回来这里落盘。
    out.sourceValues.forEach((k, v) {
      _store.putSourceValueSync(source.sourceKey, k, v);
    });
    final value = out.result;
    if (value == null) return null;
    return value is String ? value : value.toString();
  }

  /// `java.t2s` / `java.s2t` reuse the bundled reader dictionaries. The first
  /// call triggers the asset load and returns the input unchanged; later calls
  /// convert for real.
  static void _wireChineseConverter() {
    LegadoJsEngine.chineseConverter = (channel, text) {
      if (!ReaderChineseConverter.isLoaded) {
        unawaited(
          ReaderChineseConverter.load().catchError((Object error) {
            AppLog.w('legado', '繁简词典加载失败，t2s/s2t 退化为原样输出', error: error);
          }),
        );
        return text;
      }
      return ReaderChineseConverter.convert(text, channel == 't2s' ? 1 : 2);
    };
  }

  static final LegadoBookService instance = LegadoBookService();

  final LegadoSourceStore _store;

  static const int maxPaginationPages = 20;

  /// 「详情 → 目录」之间的短命页面缓存（按最终 URL）。
  ///
  /// 两个真实场景：①书源的 `tocUrl` 空着或就等于 `bookUrl`——目录规则在详情
  /// 页 HTML 上跑，详情刚请求过的页面再请求一次纯属浪费一个 RTT；②详情页
  /// 已经把目录地址解析出来了，可以顺手把目录页抓在手里，用户点「目录」时
  /// 直接命中。存的是 Future，并发调用能合并成一次请求。
  final Map<String, ({Future<LegadoHttpResponse> future, int atMs})>
  _pageCache = <String, ({Future<LegadoHttpResponse> future, int atMs})>{};
  static const Duration _pageCacheTtl = Duration(minutes: 2);

  Future<LegadoHttpResponse> _sendCached(
    LegadoRequestSpec spec, {
    required LegadoBookSource source,
  }) {
    final url = spec.url;
    final now = DateTime.now().millisecondsSinceEpoch;
    final hit = _pageCache[url];
    if (hit != null && now - hit.atMs < _pageCacheTtl.inMilliseconds) {
      return hit.future;
    }
    _pageCache.removeWhere(
      (_, entry) => now - entry.atMs > _pageCacheTtl.inMilliseconds,
    );
    final future = () async {
      try {
        return await _http.send(spec, source: source);
      } catch (_) {
        // 失败的 Future 不能留在缓存里，否则重试也只会拿到同一个异常。
        _pageCache.remove(url);
        rethrow;
      }
    }();
    _pageCache[url] = (future: future, atMs: now);
    return future;
  }

  /// 测试用：清掉页面缓存，避免用例之间互相命中。
  void clearPageCache() => _pageCache.clear();

  final LegadoHttpClient _http;
  late final LegadoJsEngine _js;
  late final LegadoRuleEngine _rules;

  LegadoRuleEngine get ruleEngine => _rules;
  LegadoJsEngine get jsEngine => _js;

  void close() => _http.close();

  /// Parse `source.exploreUrl` supporting plain `Name::URL` lines, JSON array
  /// `[{"title":"...","url":"..."}]`, and dynamic `@js:` / `<js>` scripts.
  Future<List<LegadoExploreChannel>> parseExploreChannels(
    LegadoBookSource source,
  ) async {
    var raw = source.exploreUrl.trim();
    if (raw.isEmpty) return const [];

    if (raw.startsWith('@js:') || raw.startsWith('<js>')) {
      final ctx = LegadoJsContext(
        source: source,
        baseUrl: source.bookSourceUrl,
      );
      var jsCode = raw.startsWith('@js:')
          ? raw.substring(4)
          : raw.replaceAll(RegExp(r'^<js>|</js>$', caseSensitive: false), '');
      // 这里**不做** `{{...}}` 预替换：Legado 的替换只发生在拼请求地址
      // （AnalyzeUrl）时，发现脚本是当普通 JS 跑的。
      //
      // 书源会借这个差别输出模板：脚本里拼出 `"{{qmTag(1,123,page)}}"` 当作
      // 频道 url 放进 JSON，等用户点栏目时再求值。要是现在预替换，正则会把
      // `"{{qmSpecial('\''" + t[1] + "'\''," + ch[2] + ',page)}}"` 这类拼接串
      // 从第一个 `{{` 一路吃到最近的 `}}`，脚本直接语法错误。
      // 只有「纯占位符」（`{{source.key}}` / `{{source.url}}` 这种没有引号、
      // 括号、运算符的 token）需要预替换——发现脚本里它们通常直接拼在模板串里。
      // 带 `(`/`'`/`+` 的 `{{…}}` 是脚本自己要输出的模板，必须原样留着。
      jsCode = jsCode.replaceAllMapped(
        RegExp(r'\{\{\s*source\.(key|name|bookSourceUrl)\s*\}\}'),
        (m) => switch (m.group(1)) {
          'name' => source.bookSourceName,
          'bookSourceUrl' => source.bookSourceUrl,
          _ => '',
        },
      );
      final evaluated = await _js.eval(jsCode, ctx);
      raw = evaluated?.toString().trim() ?? '';
      // 脚本跑完却什么都没返回：书源通常是在 `catch` 里 `java.longToast(...)`
      // 告诉用户「请升级定制版阅读器」。直接把这条提示抛出去，比界面上只留
      // 一句「发现加载错误」有用得多。
      if (raw.isEmpty) {
        final hint = ctx.logs
            .where((l) => l.startsWith('[toast]'))
            .map((l) => l.substring(7).trim())
            .where((l) => l.isNotEmpty)
            .lastOrNull;
        if (hint != null) {
          throw LegadoJsRuleException('发现规则无法生成频道：$hint');
        }
      }
    }
    if (raw.isEmpty) return const [];

    // 有的书源 `exploreUrl` 的 JS 用 `JSON.stringify(url)` 返回，结果带引号；
    // 这里按 JSON 字符串解一次，避免把引号带进 URL。
    if (raw.length >= 2 &&
        ((raw.startsWith('"') && raw.endsWith('"')) ||
            (raw.startsWith("'") && raw.endsWith("'")))) {
      try {
        final decoded = jsonDecode(
          raw.replaceFirst(RegExp(r"^'"), '"').replaceAll(RegExp(r"'$"), '"'),
        );
        if (decoded is String) raw = decoded.trim();
      } catch (_) {
        raw = raw.substring(1, raw.length - 1).trim();
      }
    }

    final out = <LegadoExploreChannel>[];
    if (raw.startsWith('[')) {
      try {
        final list = jsonDecode(raw);
        if (list is List) {
          for (final item in list) {
            if (item is Map) {
              final title = (item['title'] ?? '').toString().trim();
              final url = (item['url'] ?? '').toString().trim();
              if (title.isNotEmpty && url.isNotEmpty) {
                out.add(LegadoExploreChannel(title: title, url: url));
              }
            }
          }
          return out;
        }
      } catch (_) {}
    }

    for (final line in raw.split(RegExp(r'[\r\n&&]+'))) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      final sep = trimmed.indexOf('::');
      if (sep <= 0) {
        // Legado 兼容写法：「只有地址」的频道，标题与地址同值。
        if (trimmed.startsWith('http')) {
          out.add(LegadoExploreChannel(title: trimmed, url: trimmed));
        }
        continue;
      }
      final title = trimmed.substring(0, sep).trim();
      final url = trimmed.substring(sep + 2).trim();
      if (title.isNotEmpty && url.isNotEmpty) {
        out.add(LegadoExploreChannel(title: title, url: url));
      }
    }
    return out;
  }

  Future<LegadoRequestSpec> _prepareRequestSpec(
    String rawTemplate, {
    required LegadoBookSource source,
    required LegadoJsContext ctx,
    String key = '',
    int page = 1,
  }) async {
    final template = await _evalTemplateRule(
      rawTemplate,
      ctx: ctx,
      key: key,
      page: page,
    );

    final srcHeaders = await _resolveSourceHeaders(source, ctx);
    return LegadoHttpClient.buildRequestSpec(
      template,
      baseUrl: ctx.baseUrl,
      key: key,
      page: page,
      variables: ctx.variables,
      sourceHeaders: srcHeaders,
    );
  }

  /// 求值一条「模板型规则」：URL、`body`、以及书源的 `header` 字段共用。
  ///
  /// [keepUrlPlaceholders] 由调用方语义决定，见下面分支里的注释。
  Future<String> _evalTemplateRule(
    String rawTemplate, {
    required LegadoJsContext ctx,
    String key = '',
    int page = 1,
  }) async {
    var template = rawTemplate.trim();
    // Legado 的 URL 规则是「先解析 `{{...}}`，再判 `@js:`」。很多源因此在
    // `@js:` / `<js>` 块里直接写 `` `${source.key}/discover.php` `` 或
    // `body: "key={{key}}"`：不先替换的话 JS 拿到的是字面量 "{{source.key}}"，
    // 拼出来的地址请求必然失败（表现为 JSON.parse 报 Unexpected end of input）。
    final isJsTemplate =
        template.startsWith('@js:') ||
        RegExp(r'<js>[\s\S]*?</js>', caseSensitive: false).hasMatch(template);
    if (isJsTemplate && template.contains('{{') && template.contains('}}')) {
      template = await _resolveBraces(
        template,
        ctx: ctx,
        key: key,
        page: page,
        keepUrlPlaceholders: false,
      );
    }

    if (template.startsWith('@js:')) {
      final res = await _js.eval(template.substring(4), ctx);
      template = res?.toString().trim() ?? '';
    } else if (RegExp(
      r'<js>[\s\S]*?</js>',
      caseSensitive: false,
    ).hasMatch(template)) {
      // Support `<js>...</js>/search/?keyword={{key}}` prefix blocks
      // (used by community sources such as hetushu for startBrowserAwait).
      final matches = RegExp(
        r'<js>([\s\S]*?)</js>',
        caseSensitive: false,
      ).allMatches(template).toList();
      final sb = StringBuffer();
      var cursor = 0;
      for (final m in matches) {
        sb.write(template.substring(cursor, m.start));
        final jsBody = (m.group(1) ?? '').trim();
        if (jsBody.isNotEmpty) {
          final res = await _js.eval(jsBody, ctx);
          final trailing = template.substring(m.end).trim();
          if (res != null &&
              res.toString().trim().isNotEmpty &&
              trailing.isEmpty) {
            sb.write(res.toString().trim());
          }
        }
        cursor = m.end;
      }
      sb.write(template.substring(cursor));
      template = sb.toString().trim();
    } else if (template.contains('{{') && template.contains('}}')) {
      // 保留 `{{key}}` / `{{page}}`，让 buildRequestSpec 统一做 URL 编码。
      template = await _resolveBraces(
        template,
        ctx: ctx,
        key: key,
        page: page,
        keepUrlPlaceholders: true,
      );
    }

    return template;
  }

  /// 书源的 `header` 字段本身也是一条规则。
  ///
  /// 社区 API 类书源普遍写成 `@js: ... || jmHdr()`：签名（Token/timestamp）
  /// 是算出来的，不是常量。以前这里直接拿原文去 [LegadoHttpClient.parseHeaderString]，
  /// 解析失败就当没有请求头，于是发现页/搜索拿到的全是网关的 403 HTML，
  /// 表现为「发现、搜索都没有数据」。现在按普通规则求值后再解析。
  Future<Map<String, String>> _resolveSourceHeaders(
    LegadoBookSource source,
    LegadoJsContext ctx,
  ) async {
    final raw = source.header.trim();
    if (raw.isEmpty) return const {};
    final text = await _evalTemplateRule(
      raw,
      ctx: ctx,
      key: ctx.key,
      page: ctx.page,
    );
    if (text.trim().isEmpty) return const {};
    return LegadoHttpClient.parseHeaderString(text);
  }

  /// 解析模板里的 `{{...}}`。
  ///
  /// [keepUrlPlaceholders] 为 true 时 `{{key}}` / `{{page}}` / `{{baseUrl}}`
  /// 原样保留（交给 [LegadoHttpClient.buildRequestSpec] 做编码）；为 false 时
  /// 替换成真实值，供 `@js:` / `<js>` 块使用。
  Future<String> _resolveBraces(
    String template, {
    required LegadoJsContext ctx,
    required String key,
    required int page,
    required bool keepUrlPlaceholders,
  }) async {
    final matches = RegExp(r'\{\{([\s\S]*?)\}\}').allMatches(template).toList();
    if (matches.isEmpty) return template;
    final sb = StringBuffer();
    var last = 0;
    for (final m in matches) {
      sb.write(template.substring(last, m.start));
      final inner = (m.group(1) ?? '').trim();
      if (inner.contains('(')) {
        // `{{cookie.getKey("https://…","_csrfToken")}}` 这类「函数调用 + 字符串
        // 参数」必须求值：之前一刀切「有引号就原样保留」，结果整个表达式被
        // URL 编码后发出去（发现频道请求带着 `%7B%7Bcookie.getKey…` 必然没数据）。
        final v = await _js.eval(inner, ctx);
        sb.write(v?.toString() ?? '');
      } else if (inner.contains('"') || inner.contains("'")) {
        // 书源会把 `{{page}}` 拆成 `{{` + `"page"` + `}}` 阻止模板替换（频道
        // 地址要留到翻页时再换）。`{{}}` 里出现引号就是 JS 字符串片段，原样保留。
        sb.write(m.group(0));
      } else if (inner == 'key' || inner == 'page' || inner == 'baseUrl') {
        if (keepUrlPlaceholders) {
          sb.write(m.group(0));
        } else if (inner == 'key') {
          sb.write(key);
        } else if (inner == 'page') {
          sb.write('$page');
        } else {
          sb.write(ctx.baseUrl);
        }
      } else if (inner.startsWith('@get:')) {
        final k = inner
            .substring(5)
            .trim()
            .replaceAll('{', '')
            .replaceAll('}', '');
        sb.write(ctx.variables[k] ?? '');
      } else if (inner.startsWith('@@')) {
        final v = await _rules.evalString(
          inner.substring(2),
          content: ctx.content,
          ctx: ctx,
        );
        sb.write(v);
      } else {
        final v = await _js.eval(inner, ctx);
        sb.write(v?.toString() ?? '');
      }
      last = m.end;
    }
    sb.write(template.substring(last));
    return sb.toString();
  }

  // ── 段评（Legado 原生 `ruleReview`） ──────────────────────────────────

  /// 段落序号 → 摘要条目附加数据。详情 URL 常把它当楼层 id 用，而
  /// [ParagraphIdeas] 里没有这个字段，只能在这里按「源 + 章节 + 段落」暂存。
  final Map<String, String> _reviewParaDataCache = <String, String>{};

  String _reviewCacheKey(
    LegadoBookSource source,
    LegadoChapterItem chapter,
    int paraIndex,
  ) => '${source.sessionKey}\u0000${chapter.url}\u0000$paraIndex';

  LegadoJsContext _reviewCtx(
    LegadoBookSource source,
    LegadoBookItem book,
    LegadoChapterItem chapter,
  ) => LegadoJsContext(
    source: source,
    baseUrl: chapter.url,
    book: {'name': book.name, 'author': book.author, 'bookUrl': book.bookUrl},
    chapter: {
      'title': chapter.title,
      'url': chapter.url,
      'index': chapter.index,
    },
  );

  /// 段评摘要：每段几条评论（Legado `ReviewRuleParser.parseSummary`）。
  ///
  /// 序号规则给不出数字时按条目顺序兜底；序号 0 或评论数 0 的段落直接丢掉
  /// —— Legado 也是这么过滤的，否则整章每段都会挂一个「0」气泡。
  Future<LegadoReviewSummary> reviewSummary(
    LegadoBookSource source,
    LegadoBookItem book,
    LegadoChapterItem chapter,
  ) async {
    const none = LegadoReviewSummary(counts: {}, paraData: {});
    final rule = source.ruleReview;
    if (rule == null || !rule.hasSummary) return none;
    final ctx = _reviewCtx(source, book, chapter);
    String url;
    try {
      url = await _rules.evalString(
        rule.reviewSummaryUrl,
        content: ctx.content,
        ctx: ctx,
        isUrl: true,
      );
    } catch (error) {
      AppLog.w('legado', '段评摘要地址求值失败：$error');
      return none;
    }
    if (url.trim().isEmpty) return none;
    final spec = await _prepareRequestSpec(url, source: source, ctx: ctx);
    final resp = await _http.send(spec, source: source);
    return parseReviewSummary(rule, resp.body, ctx);
  }

  /// 摘要解析（拆出来方便单测，不需要真发请求）。
  Future<LegadoReviewSummary> parseReviewSummary(
    LegadoReviewRule rule,
    String body,
    LegadoJsContext ctx,
  ) async {
    if (body.trim().isEmpty) {
      return const LegadoReviewSummary(counts: {}, paraData: {});
    }
    final List<String> items;
    try {
      items = await _rules.evalElements(
        rule.summaryListRule,
        content: body,
        ctx: ctx,
      );
    } catch (error) {
      AppLog.w('legado', '段评摘要列表解析失败：$error');
      return const LegadoReviewSummary(counts: {}, paraData: {});
    }
    final counts = <int, int>{};
    final paraData = <int, String>{};
    // 摘要条目的字段规则几乎都是「取 JSON.parse(result) 的某个顶层字段」。
    // 这种规则在 Dart 里直接读已解码的 JSON，比为 84 个条目、每个字段各起
    // 一次 JS 会话便宜两个数量级（单次会话约 2ms，其中求值本身 0.13ms）。
    final indexField = LegadoRuleEngine.jsonFieldName(
      rule.summaryParagraphIndexRule,
    );
    final countField = LegadoRuleEngine.jsonFieldName(rule.summaryCountRule);
    final dataField = rule.summaryParagraphDataRule.trim().isEmpty
        ? null
        : LegadoRuleEngine.jsonFieldName(rule.summaryParagraphDataRule);
    for (var i = 0; i < items.length; i++) {
      final item = items[i];
      Object? decoded;
      if (indexField != null || countField != null || dataField != null) {
        try {
          decoded = jsonDecode(item);
        } catch (_) {
          decoded = null;
        }
      }
      final indexText = indexField != null && decoded is Map
          ? _fieldText(decoded, indexField)
          : await _evalRuleOn(rule.summaryParagraphIndexRule, item, ctx);
      final countText = countField != null && decoded is Map
          ? _fieldText(decoded, countField)
          : await _evalRuleOn(rule.summaryCountRule, item, ctx);
      final paraIndex =
          int.tryParse(indexText.trim()) ??
          int.tryParse(_digits(indexText)) ??
          (i + 1);
      final count = int.tryParse(_digits(countText)) ?? 0;
      if (paraIndex == 0 || count <= 0) continue;
      counts[paraIndex] = count;
      final data = dataField != null && decoded is Map
          ? _fieldText(decoded, dataField)
          : rule.summaryParagraphDataRule.trim().isEmpty
          ? ''
          : await _evalRuleOn(rule.summaryParagraphDataRule, item, ctx);
      paraData[paraIndex] = data.trim().isEmpty ? '$paraIndex' : data.trim();
    }
    return LegadoReviewSummary(counts: counts, paraData: paraData);
  }

  /// 已解码的 JSON 条目里取一个字段，语义对齐 `String(JSON.parse(result).f)`：
  /// 缺失/`null` 给空串，数字去掉多余的 `.0`。
  String _fieldText(Map<dynamic, dynamic> item, String field) {
    final value = item[field];
    if (value == null) return '';
    if (value is double && value == value.truncateToDouble()) {
      return '${value.toInt()}';
    }
    return '$value';
  }

  /// 摘要 → 阅读器认的 [ChapterIdeas]（气泡只认段落序号和条数）。
  ///
  /// 段落序号与正文段落一一对应：书源给的是「第几段」，我们正文也是按段落
  /// 切的，所以能直接对上；对不上号的段落在阅读器里自然没有气泡。
  Future<ChapterIdeas> reviewIdeas(
    LegadoBookSource source,
    LegadoBookItem book,
    LegadoChapterItem chapter,
  ) async {
    final summary = await reviewSummary(source, book, chapter);
    if (summary.counts.isEmpty) return ChapterIdeas.empty;
    summary.paraData.forEach((paraIndex, value) {
      _reviewParaDataCache[_reviewCacheKey(source, chapter, paraIndex)] = value;
    });
    final paragraphs = <ParagraphIdeas>[
      for (final entry in summary.counts.entries)
        ParagraphIdeas(paraIndex: entry.key, count: entry.value),
    ]..sort((a, b) => a.paraIndex.compareTo(b.paraIndex));
    return ChapterIdeas(paragraphs: List.unmodifiable(paragraphs));
  }

  /// 某一段的评论列表（Legado 的 `reviewDetailUrl` + `detail*Rule`）。
  Future<BookCommentPage> reviewDetails(
    LegadoBookSource source,
    LegadoBookItem book,
    LegadoChapterItem chapter,
    ParagraphIdeas paragraph, {
    String? cursor,
  }) async {
    final rule = source.ruleReview;
    if (rule == null || !rule.hasDetail) {
      return const BookCommentPage();
    }
    final page = int.tryParse((cursor ?? '').trim()) ?? 1;
    final paraData =
        _reviewParaDataCache[_reviewCacheKey(
          source,
          chapter,
          paragraph.paraIndex,
        )] ??
        '${paragraph.paraIndex}';
    // `page` 在 JS 里是被保留的全局名（对应 Legado 的 `out.page`），
    // `ctx.variables['page']` 不会覆盖它；这里必须同时写 ctx.page，
    // 否则第二页地址还是 page=1，翻页拿回来的全是第一页的评论。
    final ctx = _reviewCtx(source, book, chapter)
      ..page = page
      ..variables['paraIndex'] = '${paragraph.paraIndex}'
      ..variables['paraData'] = paraData
      ..variables['page'] = '$page';
    String url;
    try {
      url = await _rules.evalString(
        rule.reviewDetailUrl,
        content: '',
        ctx: ctx,
        isUrl: true,
      );
    } catch (error) {
      AppLog.w('legado', '段评详情地址求值失败：$error');
      return const BookCommentPage();
    }
    if (url.trim().isEmpty) return const BookCommentPage();
    final spec = await _prepareRequestSpec(
      url,
      source: source,
      ctx: ctx,
      page: page,
    );
    final resp = await _http.send(spec, source: source);
    final comments = await _parseReviewItems(
      rule,
      resp.body,
      ctx,
      isReply: false,
    );
    // 没有「下一页」规则时就是单页：直接 hasMore = false。
    final hasMore =
        rule.reviewDetailNextPageUrl.trim().isNotEmpty &&
        comments.length >= _reviewPageSize;
    // 总数来自摘要（「第几段有几条评论」），不是这一页的条数：翻到第二页
    // 只有 10 条时，弹窗标题不能从 20 变成 10。
    final total = paragraph.count > comments.length
        ? paragraph.count
        : comments.length;
    return BookCommentPage(
      comments: comments,
      totalCount: total,
      hasMore: hasMore,
      nextOffset: page + 1,
    );
  }

  /// 某条段评的回复（Legado 的 `reviewQuoteUrl` + `reply*Rule`）。
  Future<CommentReplyPage> reviewReplies(
    LegadoBookSource source,
    LegadoBookItem book,
    LegadoChapterItem chapter,
    BookComment comment, {
    ParagraphIdeas? paragraph,
    String? cursor,
  }) async {
    final rule = source.ruleReview;
    if (rule == null || !rule.hasReplies) return CommentReplyPage.empty;
    final page = int.tryParse((cursor ?? '').trim()) ?? 1;
    final paraIndex = paragraph?.paraIndex ?? 0;
    final paraData =
        _reviewParaDataCache[_reviewCacheKey(source, chapter, paraIndex)] ??
        '$paraIndex';
    final ctx = _reviewCtx(source, book, chapter)
      ..page = page
      ..variables['paraIndex'] = '$paraIndex'
      ..variables['paraData'] = paraData
      ..variables['reviewId'] = comment.id
      ..variables['page'] = '$page';
    String url;
    try {
      url = await _rules.evalString(
        rule.reviewQuoteUrl,
        content: '',
        ctx: ctx,
        isUrl: true,
      );
    } catch (error) {
      AppLog.w('legado', '段评回复地址求值失败：$error');
      return CommentReplyPage.empty;
    }
    if (url.trim().isEmpty) return CommentReplyPage.empty;
    final spec = await _prepareRequestSpec(
      url,
      source: source,
      ctx: ctx,
      page: page,
    );
    final resp = await _http.send(spec, source: source);
    final replies = <CommentReply>[];
    final items = await _safeElements(rule.replyListRule, resp.body, ctx);
    for (final item in items) {
      final id = (await _evalRuleOn(rule.replyIdRule, item, ctx)).trim();
      final name = (await _evalRuleOn(rule.replyNameRule, item, ctx)).trim();
      final avatar = (await _evalRuleOn(
        rule.replyAvatarRule,
        item,
        ctx,
        isUrl: true,
      )).trim();
      final raw = await _evalRuleOn(rule.replyContentRule, item, ctx);
      final content = _parseReviewContent(raw);
      replies.add(
        CommentReply(
          id: id.isEmpty ? '${comment.id}_${replies.length}' : id,
          text: content.text,
          imageUrls: content.images,
          userName: name,
          userAvatar: avatar,
          diggCount: content.likeCount,
          replyToUserName: content.replyTo,
        ),
      );
    }
    return CommentReplyPage(
      replies: replies,
      totalCount: replies.length,
      hasMore: replies.length >= _reviewPageSize,
      cursor: '${page + 1}',
    );
  }

  static const int _reviewPageSize = 20;

  Future<List<String>> _safeElements(
    String rule,
    String body,
    LegadoJsContext ctx,
  ) async {
    if (rule.trim().isEmpty || body.trim().isEmpty) return const [];
    try {
      return await _rules.evalElements(
        rule,
        content: body,
        ctx: ctx,
        tolerant: true,
      );
    } catch (error) {
      AppLog.w('legado', '段评列表解析失败：$error');
      return const [];
    }
  }

  Future<List<BookComment>> _parseReviewItems(
    LegadoReviewRule rule,
    String body,
    LegadoJsContext ctx, {
    required bool isReply,
  }) async {
    final items = await _safeElements(
      isReply ? rule.replyListRule : rule.detailListRule,
      body,
      ctx,
    );
    final idRule = isReply ? rule.replyIdRule : rule.detailIdRule;
    final nameRule = isReply ? rule.replyNameRule : rule.detailNameRule;
    final avatarRule = isReply ? rule.replyAvatarRule : rule.detailAvatarRule;
    final badgeRule = isReply ? rule.replyBadgeRule : rule.detailBadgeRule;
    final contentRule = isReply
        ? rule.replyContentRule
        : rule.detailContentRule;
    // 5 个字段 × 20 条 = 100 次会话准备（约 2.2ms/次），字段本身只花 0.2ms。
    // 能一次性算完就一次性算完，算不了（形状不认识 / 脚本抛错）返回 null，
    // 下面照旧逐条求值，行为不变。
    final batched = await _rules.evalFieldsOnElements(
      [idRule, nameRule, avatarRule, badgeRule, contentRule],
      items,
      ctx,
    );
    final out = <BookComment>[];
    for (var index = 0; index < items.length; index++) {
      final item = items[index];
      final row = batched?[index];
      String field(String rule, {bool isUrl = false}) {
        final hit = row?[rule];
        if (hit == null) return '';
        final value = hit.trim();
        if (!isUrl || value.isEmpty) return value;
        return LegadoHttpClient.resolveUrl(ctx.baseUrl, value);
      }

      Future<String> read(String rule, {bool isUrl = false}) async {
        if (row != null) return field(rule, isUrl: isUrl);
        return (await _evalRuleOn(rule, item, ctx, isUrl: isUrl)).trim();
      }

      final id = await read(idRule);
      final name = await read(nameRule);
      final avatar = await read(avatarRule, isUrl: true);
      final badge = await read(badgeRule);
      final raw = row != null ? field(contentRule) : await read(contentRule);
      final content = _parseReviewContent(raw);
      out.add(
        BookComment(
          id: id.isEmpty ? '${out.length}' : id,
          text: content.text,
          imageUrls: content.images,
          diggCount: content.likeCount,
          replyCount: content.replyCount,
          userName: name,
          userAvatar: avatar,
          dateSuffixText: content.time,
          // 徽章（`❤ 12`）在 Legado 里是纯展示文案，这里并进正文前缀，
          // 免得为了一个标签再给 BookComment 加字段。
          groupId: badge,
        ),
      );
    }
    return out;
  }

  /// 段评正文的「内容协议」：JSON 串里带 text/img/time/likeCount 时拆开，
  /// 否则整串当正文（Legado `ReviewRuleParser.parseContentProtocol`）。
  ({
    String text,
    List<String> images,
    String time,
    int likeCount,
    int replyCount,
    String replyTo,
  })
  _parseReviewContent(String raw) {
    final text = raw.trim();
    if (!text.startsWith('{')) {
      return (
        text: raw,
        images: const <String>[],
        time: '',
        likeCount: 0,
        replyCount: 0,
        replyTo: '',
      );
    }
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map) throw const FormatException('not a map');
      final img = (decoded['img'] ?? '').toString().trim();
      return (
        text: (decoded['text'] ?? '').toString(),
        images: img.isEmpty ? const <String>[] : <String>[img],
        time: (decoded['time'] ?? '').toString(),
        likeCount: int.tryParse('${decoded['likeCount'] ?? 0}') ?? 0,
        replyCount: int.tryParse('${decoded['replyCount'] ?? 0}') ?? 0,
        replyTo: (decoded['replyToName'] ?? '').toString(),
      );
    } catch (_) {
      return (
        text: raw,
        images: const <String>[],
        time: '',
        likeCount: 0,
        replyCount: 0,
        replyTo: '',
      );
    }
  }

  /// 从「3.2万」「1,024」这类文案里抠出数字。
  String _digits(String raw) {
    final match = RegExp(r'\d+').firstMatch(raw.replaceAll(',', ''));
    return match?.group(0) ?? '';
  }

  /// Search books on a single Legado [source].
  Future<List<LegadoBookItem>> search(
    LegadoBookSource source,
    String keyword, {
    int page = 1,
  }) async {
    final rule = source.ruleSearch;
    if (!source.supportsSearch || rule == null) {
      throw StateError('书源「${source.bookSourceName}」未配置搜索规则');
    }
    final ctx = LegadoJsContext(
      source: source,
      baseUrl: source.bookSourceUrl,
      key: keyword,
      page: page,
    );
    final spec = await _prepareRequestSpec(
      source.searchUrl,
      source: source,
      ctx: ctx,
      key: keyword,
      page: page,
    );
    final resp = await _http.send(spec, source: source);
    ctx.baseUrl = resp.url;
    ctx.content = resp.body;

    // 接口报错（Token 失效 / 限流）时不能静默返回空列表，否则用户只看到
    // 「没搜到」，不知道要去重新登录。
    final apiError = legadoApiError(resp.body);
    if (apiError != null) throw LegadoJsRuleException(apiError);

    var elements = await _rules.evalElements(
      rule.bookList,
      content: resp.body,
      ctx: ctx,
      tolerant: true,
    );
    if (elements.isEmpty && resp.body.trim().isNotEmpty) {
      // 有响应却一条都没解析出来，多半是首次求值时 jsLib/宿主通道还没热
      // （`tolerant` 把这类错误吞成了空列表）。同一份响应再求一次值，不
      // 重新发请求，就能把这种一次性空结果救回来。
      elements = await _rules.evalElements(
        rule.bookList,
        content: resp.body,
        ctx: ctx,
        tolerant: true,
      );
    }
    final rules = <String>[
      rule.name,
      rule.bookUrl,
      rule.author,
      rule.intro,
      rule.kind,
      rule.lastChapter,
      rule.coverUrl,
      rule.wordCount,
    ];
    final rows = await _evalListRows(
      rules,
      elements,
      ctx,
      urlFields: const {1, 6},
    );
    final items = <LegadoBookItem>[];
    for (final row in rows) {
      final name = row[0];
      final bookUrl = row[1];
      if (name.isEmpty || bookUrl.isEmpty) continue;
      items.add(
        LegadoBookItem(
          sourceUrl: source.bookSourceUrl,
          sourceName: source.bookSourceName,
          bookUrl: bookUrl,
          name: name,
          type: legadoBookTypeOfSource(source.bookSourceType),
          author: row[2],
          intro: row[3],
          kind: row[4],
          lastChapter: row[5],
          coverUrl: row[6],
          wordCount: row[7],
        ),
      );
    }
    return items;
  }

  /// Fetch books from a single explore channel URL.
  Future<List<LegadoBookItem>> explore(
    LegadoBookSource source,
    String channelUrl, {
    int page = 1,
  }) async {
    final re = source.ruleExplore;
    final rs = source.ruleSearch;
    final bookListRule = (re?.bookList.isNotEmpty ?? false)
        ? re!.bookList
        : (rs?.bookList ?? '');
    if (bookListRule.isEmpty) {
      throw StateError('书源「${source.bookSourceName}」未配置发现解析规则');
    }
    final ctx = LegadoJsContext(
      source: source,
      baseUrl: source.bookSourceUrl,
      page: page,
    );
    final spec = await _prepareRequestSpec(
      channelUrl,
      source: source,
      ctx: ctx,
      page: page,
    );
    final scriptOnlyList = _skipsBaseRequest(bookListRule) &&
        _jsonPathOnly(<String>[
          re?.name ?? rs?.name ?? '',
          re?.bookUrl ?? rs?.bookUrl ?? '',
          re?.author ?? rs?.author ?? '',
          re?.intro ?? rs?.intro ?? '',
          re?.kind ?? rs?.kind ?? '',
          re?.lastChapter ?? rs?.lastChapter ?? '',
          re?.coverUrl ?? rs?.coverUrl ?? '',
          re?.wordCount ?? rs?.wordCount ?? '',
        ]);
    final resp = scriptOnlyList
        ? _skippedResponse(spec.url)
        : await _http.send(spec, source: source);
    ctx.baseUrl = resp.url;
    ctx.content = resp.body;

    final apiError = legadoApiError(resp.body);
    if (apiError != null) throw LegadoJsRuleException(apiError);

    String pick(String? a, String? b) =>
        (a != null && a.isNotEmpty) ? a : (b ?? '');

    var elements = await _rules.evalElements(
      bookListRule,
      content: resp.body,
      ctx: ctx,
      tolerant: true,
    );
    if (elements.isEmpty && resp.body.trim().isNotEmpty) {
      // 同 search：首次求值偶发为空时再求一次，避免用户看到空白的发现页。
      elements = await _rules.evalElements(
        bookListRule,
        content: resp.body,
        ctx: ctx,
        tolerant: true,
      );
    }
    final rules = <String>[
      pick(re?.name, rs?.name),
      pick(re?.bookUrl, rs?.bookUrl),
      pick(re?.author, rs?.author),
      pick(re?.intro, rs?.intro),
      pick(re?.kind, rs?.kind),
      pick(re?.lastChapter, rs?.lastChapter),
      pick(re?.coverUrl, rs?.coverUrl),
      pick(re?.wordCount, rs?.wordCount),
    ];
    final rows = await _evalListRows(
      rules,
      elements,
      ctx,
      urlFields: const {1, 6},
    );
    final items = <LegadoBookItem>[];
    for (final row in rows) {
      final name = row[0];
      final bookUrl = row[1];
      if (name.isEmpty || bookUrl.isEmpty) continue;
      items.add(
        LegadoBookItem(
          sourceUrl: source.bookSourceUrl,
          sourceName: source.bookSourceName,
          bookUrl: bookUrl,
          name: name,
          type: legadoBookTypeOfSource(source.bookSourceType),
          author: row[2],
          intro: row[3],
          kind: row[4],
          lastChapter: row[5],
          coverUrl: row[6],
          wordCount: row[7],
        ),
      );
    }
    return items;
  }

  /// Fetch and enrich book details (`ruleBookInfo`), including optional `tocUrl`.
  Future<LegadoBookItem> bookInfo(
    LegadoBookSource source,
    LegadoBookItem book,
  ) async {
    final rule = source.ruleBookInfo;
    if (rule == null) return _withSourceType(source, book);
    book = _withSourceType(source, book);

    final ctx = LegadoJsContext(
      source: source,
      baseUrl: book.bookUrl,
      book: {
        'name': book.name,
        'author': book.author,
        'bookUrl': book.bookUrl,
        'tocUrl': book.tocUrl,
        'type': book.type,
      },
    );
    final spec = await _prepareRequestSpec(
      book.bookUrl,
      source: source,
      ctx: ctx,
    );
    final scriptOnlyInfo = _skipsBaseRequest(rule.init) &&
        _jsonPathOnly(<String>[
          rule.name,
          rule.author,
          rule.intro,
          rule.kind,
          rule.lastChapter,
          rule.coverUrl,
          rule.wordCount,
          rule.tocUrl,
        ]);
    final resp = scriptOnlyInfo
        ? _skippedResponse(spec.url)
        : await _sendCached(spec, source: source);
    ctx.baseUrl = resp.url;
    ctx.content = resp.body;

    // 详情接口直接返回 `{code:403, error:"no token provided"}` 时，规则只会
    // 解析出空字段，页面显示一本没有书名/作者的书；这里先抛出可读错误。
    final apiError = legadoApiError(resp.body);
    if (apiError != null) throw LegadoJsRuleException(apiError);

    dynamic body = resp.body;
    if (rule.init.trim().isNotEmpty) {
      // Legado 的 `init` 是「把规则作用域缩到这个元素」，后面所有字段规则都在
      // 它的**HTML** 里再选择一次。规则里不写终止符时，取值默认是 `@text`，
      // 拿到的是纯文本（`class.col-md-12` → "作品一 作者：作者甲 …"），
      // 之后 `class.tag-block.3@tag.a@text` 之类全部落空——详情页只剩书名。
      // 所以没写 `@` 的 init 一律补一个 `@html`。
      // 只有 HTML 详情页才需要补 `@html`。接口型书源的 `init` 是 JSONPath
      // （`data.book`），补上 `@html` 会在 JSON 上取到空串，于是 `init` 白做、
      // 后续所有 `$.xxx`（书名之外的 id / 字数 / 最新章节 / 目录地址里的
      // `{{$.id}}`）全部落空——表现就是目录 id 为空、详情只剩书名。
      final initRule =
          rule.init.contains('@') || _looksLikeJsonDocument(body)
          ? rule.init.trim()
          : '${rule.init.trim()}@html';
      final inited = await _rules.evalString(initRule, content: body, ctx: ctx);
      if (inited.isNotEmpty) body = inited;
    }

    Future<String> safeEval(String r, {bool isUrl = false}) async {
      if (r.trim().isEmpty) return '';
      try {
        return await _rules.evalString(
          r,
          content: body,
          ctx: ctx,
          isUrl: isUrl,
        );
      } catch (_) {
        return '';
      }
    }

    /// `tocUrl` 这类地址规则里的 `{{$.xxx}}` 通常指向**接口整页**的字段
    /// （QQ 阅读的 `{{$.resourceID}}` 就是这样），而 `init` 会把 `body`
    /// 缩到子对象上，让这些路径取到空串——URL 会变成 `?bookId=`，接口
    /// 返回空目录，用户只看到「无法获取章节」。所以先按 `init` 后的内容
    /// 求，出现空替换时再用原始整页内容兜一次，取空替换更少的那个。
    Future<String> evalUrlRule(String r) async {
      if (r.trim().isEmpty) return '';
      final viaInit = await safeEval(r, isUrl: true);
      if (identical(body, resp.body) || '$body' == resp.body) return viaInit;
      final viaRaw = await _evalRuleOn(r, resp.body, ctx, isUrl: true);
      if (viaRaw.isEmpty) return viaInit;
      final initHoles = await _templateEmptyHits(r, body, ctx);
      final rawHoles = await _templateEmptyHits(r, resp.body, ctx);
      return rawHoles <= initHoles ? viaRaw : viaInit;
    }

    // 目录地址先算（它是「目录请求能不能提前发」的前提），再并行做两件事：
    // 字段规则解析（本地，几十毫秒）和目录页请求（网络，几百毫秒）。
    // 目录请求与详情请求是同一个地址时（`tocUrl` 空着或等于 `bookUrl`），
    // 上面的 `_sendCached` 直接把详情页那份响应交回来，一个 RTT 都不多花。
    final tocUrl = await evalUrlRule(rule.tocUrl);
    final tocScriptOnly =
        source.ruleToc != null && _skipsBaseRequest(source.ruleToc!.chapterList);
    if (tocUrl.isNotEmpty && tocUrl != book.bookUrl && !tocScriptOnly) {
      // 结果不 await：这次请求的结果留给后面 `tocWithBook` 命中缓存。
      unawaited(_warmTocPage(source: source, tocUrl: tocUrl, book: book));
    }

    // 7 个字段互相独立：一次求值算完，省掉 6 次会话准备（每条规则约 4ms）。
    // 纯选择器规则仍在 Dart 侧处理，纯 `<js>` 规则合并成一次引擎调用；
    // 合并失败时下面的 `field()` 会逐条回退，行为与以前完全一致。
    var fields = const <String, String>{};
    try {
      fields = await _rules.evalStringBatch(
        {
          'name': rule.name,
          'author': rule.author,
          'intro': rule.intro,
          'kind': rule.kind,
          'lastChapter': rule.lastChapter,
          'coverUrl': rule.coverUrl,
          'wordCount': rule.wordCount,
        },
        content: body,
        ctx: ctx,
        urlKeys: const {'coverUrl'},
      );
    } catch (_) {
      fields = const {};
    }

    Future<String> field(
      String key,
      String ruleText, {
      bool isUrl = false,
    }) async {
      final hit = fields[key];
      if (hit != null) return hit;
      return safeEval(ruleText, isUrl: isUrl);
    }

    final cleanWordCount = _cleanWordCount(
      await field('wordCount', rule.wordCount),
    );
    final intro = await field('intro', rule.intro);
    return book.copyWith(
      name: await field('name', rule.name),
      author: await field('author', rule.author),
      intro: intro,
      kind: await field('kind', rule.kind),
      lastChapter: await field('lastChapter', rule.lastChapter),
      coverUrl: await field('coverUrl', rule.coverUrl, isUrl: true),
      wordCount: cleanWordCount.isNotEmpty
          ? cleanWordCount
          : _wordCountFromIntro(intro),
      tocUrl: tocUrl,
      type: _bookTypeOf(ctx, fallback: book.type),
    );
  }

  /// 内容是不是一个 JSON 文档（接口型书源的判据）。
  static bool _looksLikeJsonDocument(String text) {
    final t = text.trimLeft();
    if (!t.startsWith('{') && !t.startsWith('[')) return false;
    try {
      jsonDecode(t);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// 详情阶段顺手抓一次目录页（只发网络，结果进 [_pageCache]）。
  ///
  /// 必须在字段批量求值**之前**把 spec 建好：`_prepareRequestSpec` 可能会跑
  /// 书源的 header/URL 脚本，和字段规则共用同一个解释器，只能串行。
  /// 请求本身不 await，交给后面那次 `tocWithBook` 去命中缓存。
  Future<void> _warmTocPage({
    required LegadoBookSource source,
    required String tocUrl,
    required LegadoBookItem book,
  }) async {
    try {
      final ctx = LegadoJsContext(
        source: source,
        baseUrl: tocUrl,
        book: {
          'name': book.name,
          'author': book.author,
          'bookUrl': book.bookUrl,
          'tocUrl': tocUrl,
          'type': book.type,
        },
      );
      final spec = await _prepareRequestSpec(tocUrl, source: source, ctx: ctx);
      _sendCached(spec, source: source).ignore();
    } catch (_) {
      // 预热只是加速，失败了照旧由 tocWithBook 走完整流程。
    }
  }

  /// 书源的 `wordCount` 规则经常连带抓进分类、状态等标签——起点详情页
  /// `.detail__header-detail__line@text` 就会得到「都市·都市异能连载」。
  /// 抓不到「xx万字 / 纯数字」就当没有字数，别把脏值显示到详情页。
  static String _cleanWordCount(String raw) {
    final text = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (text.isEmpty) return '';
    final withUnit = RegExp(r'\d+(?:\.\d+)?\s*(?:亿|万)?\s*字').firstMatch(text);
    if (withUnit != null) {
      return withUnit.group(0)!.replaceAll(' ', '');
    }
    if (RegExp(r'^\d+(?:\.\d+)?\s*(?:亿|万)?$').hasMatch(text)) return text;
    return '';
  }

  /// `wordCount` 规则抓空时，从简介模板里的「总字数:76.09万字」兜底。
  static String _wordCountFromIntro(String intro) {
    if (intro.isEmpty) return '';
    final m = RegExp(r'字数[:：]\s*([\d.]+\s*(?:亿|万)?\s*字?)').firstMatch(intro);
    return m?.group(1)?.replaceAll(' ', '') ?? '';
  }

  /// Fetch full chapter directory (`ruleToc`), following `nextTocUrl`
  /// pagination with cycle and max-page protection.
  /// 目录 + 脚本可能改过的书信息（`book.type`、`book.bookUrl` 等）。
  ///
  /// Legado 的目录脚本会写 `book.type = 64` 来声明「这本是漫画」，只返回章节
  /// 列表会把这个信息丢掉，详情页就永远打开小说阅读器。
  Future<({List<LegadoChapterItem> chapters, LegadoBookItem book})> tocWithBook(
    LegadoBookSource source,
    LegadoBookItem book, {

    /// 每解析完一页就回调一次（目录动辄上千章，先让界面拿到前 N 章）。
    void Function(List<LegadoChapterItem> chapters)? onPartial,
  }) async {
    final rule = source.ruleToc;
    if (rule == null || rule.chapterList.trim().isEmpty) {
      throw StateError('书源「${source.bookSourceName}」未配置目录规则');
    }

    var updatedBook = _withSourceType(source, book);
    final startUrl = book.tocUrl.isNotEmpty ? book.tocUrl : book.bookUrl;
    final chapters = <LegadoChapterItem>[];
    final visited = <String>{};
    final queue = <String>[startUrl];
    var lastUrl = '';
    var lastBody = '';
    // 书源的 `isVolume` 条目是卷分隔行，之后一直到下一个分隔行都属于这一卷。
    var currentVolume = '';

    while (queue.isNotEmpty && visited.length < maxPaginationPages) {
      final currentUrl = queue.removeAt(0);
      if (currentUrl.isEmpty || !visited.add(currentUrl)) continue;

      final ctx = LegadoJsContext(
        source: source,
        baseUrl: currentUrl,
        book: {
          'name': updatedBook.name,
          'author': updatedBook.author,
          'bookUrl': updatedBook.bookUrl,
          'tocUrl': startUrl,
          'type': updatedBook.type,
        },
      );
      final spec = await _prepareRequestSpec(
        currentUrl,
        source: source,
        ctx: ctx,
      );
      // tocUrl 规则拼出来的地址可能是畸形的（书源里 `##` 正则替换后残留
      // 片段、data URI 里塞的是 URL 文本等）。Legado 允许请求失败后继续
      // 执行 chapterList（脚本常常自己再 ajax 一次目录接口），所以这里
      // 不再让一次网络错误直接终止整条目录流程。
      LegadoHttpResponse resp;
      try {
        resp = _tocSkipsBaseRequest(rule)
            ? _skippedResponse(spec.url)
            : await _sendCached(spec, source: source);
      } catch (e) {
        ctx.logs.add('[toc] 请求失败 $currentUrl：$e');
        resp = LegadoHttpResponse(
          url: currentUrl,
          statusCode: 0,
          body: '',
          bodyBytes: Uint8List(0),
          headers: const {},
        );
      }
      ctx.baseUrl = resp.url;
      ctx.content = resp.body;

      final apiError = legadoApiError(resp.body);
      if (apiError != null) throw LegadoJsRuleException(apiError);

      dynamic body = resp.body;
      if (rule.preUpdateJs.trim().isNotEmpty) {
        ctx.result = body;
        final updated = await _js.eval(rule.preUpdateJs, ctx);
        if (updated != null && updated.toString().isNotEmpty) {
          body = updated.toString();
        }
      }

      final elements = await _rules.evalElementsTyped(
        rule.chapterList,
        content: body,
        ctx: ctx,
      );
      // 目录地址自身解析不出章节时，退回详情页再跑一次（详情页脚本里
      // 自带 ajax 的源，例如起点，就是靠这一步拿到目录的）。
      // 只在目录地址**请求本身没用**（网络异常 / 空响应，典型是书源拼出了
      // 畸形 data URI）时才退回详情页，避免把正常的「接口返回空」错误信息
      // 换成另一个地址的，掩盖真实原因。
      final tocUsable =
          resp.statusCode >= 200 &&
          resp.statusCode < 400 &&
          resp.body.trim().isNotEmpty;
      if (elements.isEmpty &&
          !tocUsable &&
          chapters.isEmpty &&
          queue.isEmpty &&
          visited.length < 2 &&
          updatedBook.bookUrl.isNotEmpty &&
          startUrl != updatedBook.bookUrl) {
        queue.add(updatedBook.bookUrl);
        continue;
      }
      // 章节列表脚本里的 `book.type = ...` 要带回去（可能第一页就写了）。
      final declaredType = _bookTypeOf(ctx, fallback: updatedBook.type);
      if (declaredType != updatedBook.type) {
        updatedBook = updatedBook.copyWith(type: declaredType);
      }
      // 几千章的目录里，章节名字段就是 `$.name` 这种「取顶层字段」：直接用
      // 已解码的 Map 读，省掉每章一次 `jsonEncode` + 一次 `jsonDecode` +
      // jsonpath 解析（3077 章实测约 290ms）。规则不是这个形状就照旧求值。
      final nameField = LegadoRuleEngine.jsonFieldPath(rule.chapterName);
      final urlField = LegadoRuleEngine.jsonFieldPath(rule.chapterUrl);
      final volumeField = rule.isVolume.trim().isEmpty
          ? null
          : LegadoRuleEngine.jsonFieldPath(rule.isVolume);
      for (final el in elements) {
        final elMap = _elementJsonMap(el);
        final String title;
        if (nameField != null && elMap != null) {
          title = LegadoRuleEngine.fieldOf(elMap, nameField);
        } else {
          title = await _rules.evalString(
            rule.chapterName,
            content: _elemText(el),
            ctx: ctx,
          );
        }
        final String url;
        if (urlField != null && elMap != null) {
          final raw = LegadoRuleEngine.fieldOf(elMap, urlField);
          url = raw.isEmpty
              ? ''
              : LegadoHttpClient.resolveUrl(ctx.baseUrl, raw);
        } else {
          url = await _rules.evalString(
            rule.chapterUrl,
            content: _elemText(el),
            ctx: ctx,
            isUrl: true,
          );
        }
        if (title.isEmpty) continue;
        // 分卷标题：`isVolume` 规则命中时是卷分隔条目，没有正文地址。
        final bool volumeFlag;
        if (rule.isVolume.trim().isEmpty) {
          volumeFlag = false;
        } else if (volumeField != null && elMap != null) {
          volumeFlag = _isTruthy(LegadoRuleEngine.fieldOf(elMap, volumeField));
        } else {
          volumeFlag = _isTruthy(
            await _rules.evalString(
              rule.isVolume,
              content: _elemText(el),
              ctx: ctx,
            ),
          );
        }
        if (volumeFlag) {
          currentVolume = title.trim();
          chapters.add(
            LegadoChapterItem(
              index: chapters.length,
              title: title,
              url: '',
              isVolume: true,
              volumeName: currentVolume,
            ),
          );
          continue;
        }
        if (rule.chapterUrl.trim().isNotEmpty && url.isEmpty) {
          continue;
        }
        final resolvedUrl = url.isNotEmpty ? url : resp.url;
        chapters.add(
          LegadoChapterItem(
            index: chapters.length,
            title: title,
            url: resolvedUrl,
            volumeName: currentVolume,
          ),
        );
      }

      if (rule.nextTocUrl.trim().isNotEmpty) {
        final nextUrls = await _rules.evalStringList(
          rule.nextTocUrl,
          content: body,
          ctx: ctx,
          isUrl: true,
        );
        for (final nu in nextUrls) {
          if (nu.isNotEmpty && !visited.contains(nu) && !queue.contains(nu)) {
            queue.add(nu);
          }
        }
      }
      lastUrl = resp.url;
      lastBody = resp.body;
      // 一页解析完就交出去一批：调用方可以先渲染，再等下一页补全。
      if (chapters.isNotEmpty && (queue.isNotEmpty || onPartial != null)) {
        onPartial?.call(List<LegadoChapterItem>.unmodifiable(chapters));
      }
    }

    // 空目录不再静默返回：详情页只会显示「暂无章节」，用户无从判断是源坏了
    // 还是书真没章节。这里把最后一次请求的地址和响应片段带出去。
    if (chapters.isEmpty && lastUrl.isNotEmpty) {
      throw LegadoJsRuleException('目录为空：$lastUrl 返回 ${_snippet(lastBody)}');
    }

    return (chapters: chapters, book: updatedBook);
  }

  Future<List<LegadoChapterItem>> toc(
    LegadoBookSource source,
    LegadoBookItem book,
  ) async {
    try {
      final result = await tocWithBook(source, book);
      if (result.chapters.isNotEmpty) return result.chapters;
      // 目录空了先怀疑是上一次安装留下的脏会话：客户端加密类书源会把
      // device_id 池、章节 item 缓存在书源变量里，覆盖安装会原样带过来，
      // 而服务端那边这些值可能已经作废。全新安装没有这些旧值，所以才会
      // 出现「覆盖安装目录失败、卸载重装正常」。清一次会话再重试，让源
      // 重新注册设备、重新解析章节。
      if (!await _resetStaleSession(source)) return result.chapters;
      return (await tocWithBook(source, book)).chapters;
    } catch (error) {
      if (!_isStaleSessionError(error)) rethrow;
      if (!await _resetStaleSession(source)) rethrow;
      return (await tocWithBook(source, book)).chapters;
    }
  }

  /// 清掉该书的书源会话（cookie / 登录头 / 自定义变量）。返回是否执行了
  /// 清理，调用方据此决定要不要重试一次。
  Future<bool> _resetStaleSession(LegadoBookSource source) async {
    try {
      await _store.clearSourceSession(source.sourceKey);
      return true;
    } catch (error) {
      AppLog.w('legado', '清理旧会话失败：$error');
      return false;
    }
  }

  /// 这些错误基本都指向「本地存的凭证/设备已经不可用」，值得清会话重来。
  bool _isStaleSessionError(Object error) {
    final text = '$error';
    const hints = [
      '设备池',
      'device_id',
      'deviceId',
      '登录',
      '未授权',
      'Unauthorized',
      'UnAuth',
      'cookie',
      'Cookie',
      '凭证',
      'token',
      // 目录为空同样可能是旧会话里的设备/章节缓存在服务端已失效，
      // 清一次让它重新注册、重新解析。
      '目录为空',
    ];
    return hints.any(text.contains);
  }

  /// 书类型为空（`0`）时用书源声明的 `bookSourceType` 兜底：纯视频/音频
  /// 书源的目录脚本不一定写 `book.type`，类型只能从书源本身推断。
  LegadoBookItem _withSourceType(
    LegadoBookSource source,
    LegadoBookItem book,
  ) => book.type != 0
      ? book
      : book.copyWith(type: legadoBookTypeOfSource(source.bookSourceType));

  /// 单条规则在指定内容上的容错求值。
  /// 在单条内容上求一条字段规则。
  ///
  /// [isUrl] 只对「本身就是地址」的字段打开（评论头像）。评论 id、昵称、
  /// 徽章、段落序号这类文本字段一律按原文取值：打开 `isUrl` 会走
  /// `resolveUrl(baseUrl, ...)`，把 `c1` 这种短 id 拼成
  /// `https://host/ch/c1`，后面再拿它去拼详情/回复地址就整条错位。
  /// 目录条目可能是 JSON 对象（脚本直接返回对象数组），也可能是 JSON 字符串
  /// （Legado 源的常见写法：`JSON.stringify({name,url})` 之后塞进数组）。
  /// 字符串只解析一次，`chapterName`/`chapterUrl`/`isVolume` 共用这份 Map，
  /// 省掉每章两三次重复的 jsonpath 解析。
  /// 列表页（搜索 / 发现）的字段批量求值。
  ///
  /// 一页 20 本书 × 8 个字段，原来是 160 次 `evalString`：每次都要重走一遍
  /// 会话准备（hydrate、通道绑定、全局注入、jsLib 检查）。接口型书源的字段
  /// 又几乎全是 `$.xxx`，元素本身就是已解码的 JSON——连 JS 都不用跑。
  /// 按代价从低到高三档：
  ///
  /// 1. 字段全是 `$.xxx` 且元素都能解成 Map：直接读字段，零次求值；
  /// 2. 字段全是自包含 `@js:` 表达式：N×M 编进一个脚本，整页求值一次；
  /// 3. 其余（选择器、`##正则`、`@put`、`java.ajax`）：退回逐条逐字段，
  ///    和以前完全一致。
  ///
  /// 返回值与 [elements] 等长、与 [rules] 等宽（`row[i]` 对应 `rules[i]`）。
  /// 空规则给空串；[urlFields] 里的下标按 URL 规则处理（解析相对地址）。
  Future<List<List<String>>> _evalListRows(
    List<String> rules,
    List<dynamic> elements,
    LegadoJsContext ctx, {
    Set<int> urlFields = const {},
  }) async {
    final rows = <List<String>>[
      for (var i = 0; i < elements.length; i++)
        List<String>.filled(rules.length, ''),
    ];
    final active = <int>[
      for (var i = 0; i < rules.length; i++)
        if (rules[i].trim().isNotEmpty) i,
    ];
    if (active.isEmpty || elements.isEmpty) return rows;

    String fixUrl(int index, String value) {
      if (value.isEmpty || !urlFields.contains(index)) return value;
      return LegadoHttpClient.resolveUrl(ctx.baseUrl, value);
    }

    // 1) 全 `$.field` + 元素是 JSON 对象
    final paths = <int, String>{};
    var jsonOnly = true;
    for (final i in active) {
      final path = LegadoRuleEngine.jsonFieldPath(rules[i]);
      if (path == null) {
        jsonOnly = false;
        break;
      }
      paths[i] = path;
    }
    if (jsonOnly) {
      final maps = <Map<dynamic, dynamic>>[];
      for (final element in elements) {
        final map = _elementJsonMap(element);
        if (map == null) break;
        maps.add(map);
      }
      if (maps.length == elements.length) {
        for (var r = 0; r < elements.length; r++) {
          for (final entry in paths.entries) {
            rows[r][entry.key] = fixUrl(
              entry.key,
              LegadoRuleEngine.fieldOf(maps[r], entry.value),
            );
          }
        }
        return rows;
      }
    }

    // 2) 全自包含脚本：整页只求值一次。元素是已解码对象时补回 JSON 文本，
    // 否则脚本里的 `JSON.parse(result)` 拿到的是 `[object Object]`。
    final batched = await _rules.evalFieldsOnElements(
      [for (final i in active) rules[i]],
      [for (final el in elements) _elemText(el)],
      ctx,
    );
    if (batched != null) {
      for (var r = 0; r < elements.length; r++) {
        for (var j = 0; j < active.length; j++) {
          rows[r][active[j]] = fixUrl(
            active[j],
            batched[r][rules[active[j]]] ?? '',
          );
        }
      }
      return rows;
    }

    // 3) 逐条逐字段
    for (var r = 0; r < elements.length; r++) {
      for (final i in active) {
        rows[r][i] = fixUrl(
          i,
          await _rules.evalString(
            rules[i],
            content: elements[r],
            ctx: ctx,
            isUrl: urlFields.contains(i),
          ),
        );
      }
    }
    return rows;
  }

  /// 元素 → 求值内容。
  ///
  /// 段落链里的元素对象带方法（`_JSFunction`），`jsonEncode` 会抛
  /// 「Converting object to an encodable object failed」；元素对象的
  /// `toString()` 就是它自己的 HTML，退回它。
  static String _elemText(Object? el) {
    if (el is String) return el;
    try {
      return jsonEncode(el);
    } catch (_) {
      return el?.toString() ?? '';
    }
  }

  Map<dynamic, dynamic>? _elementJsonMap(Object? element) {
    if (element is Map) return element;
    if (element is! String) return null;
    final text = element.trim();
    if (text.length < 2 || !text.startsWith('{') || !text.endsWith('}')) {
      return null;
    }
    try {
      final decoded = jsonDecode(text);
      return decoded is Map ? decoded : null;
    } catch (_) {
      return null;
    }
  }

  Future<String> _evalRuleOn(
    String rule,
    dynamic content,
    LegadoJsContext ctx, {
    bool isUrl = false,
  }) async {
    try {
      return await _rules.evalString(
        rule,
        content: content,
        ctx: ctx,
        isUrl: isUrl,
      );
    } catch (_) {
      return '';
    }
  }

  /// 模板里有多少个 `{{...}}` 段在该内容上求成了空串（含 `{{}}` 内
  /// JSONPath 取不到值的情况）。用来判断「这段内容是不是少了字段」。
  Future<int> _templateEmptyHits(
    String template,
    dynamic content,
    LegadoJsContext ctx,
  ) async {
    final matches = RegExp(r'\{\{([\s\S]*?)\}\}').allMatches(template);
    var holes = 0;
    for (final m in matches) {
      final inner = (m.group(1) ?? '').trim();
      if (inner.isEmpty) continue;
      String value;
      try {
        value = await _rules.evalString(inner, content: content, ctx: ctx);
      } catch (_) {
        value = '';
      }
      if (value.trim().isEmpty) holes++;
    }
    return holes;
  }

  /// `book.type` 在 JS 里是脚本可写的，读回 Dart 侧；非法值沿用 [fallback]。
  int _bookTypeOf(LegadoJsContext ctx, {int fallback = 0}) {
    final raw = ctx.book['type'];
    final parsed = raw is num
        ? raw.toInt()
        : int.tryParse((raw ?? '').toString().trim());
    // 脚本没写（或写了 0）时保留书源给出的默认类型。
    return (parsed == null || parsed <= 0) ? fallback : parsed;
  }

  /// Legado 的布尔判定：`true` / 非空非 `false`/`0` 视为真。
  bool _isTruthy(String raw) {
    final v = raw.trim().toLowerCase();
    return v.isNotEmpty && v != 'false' && v != '0' && v != 'null';
  }

  /// Fetch chapter text (`ruleContent`), following `nextContentUrl` pagination
  /// and applying `replaceRegex` cleanup into clean reader paragraphs.
  Future<LegadoChapterContent> content(
    LegadoBookSource source,
    LegadoBookItem book,
    LegadoChapterItem chapter,
  ) async {
    try {
      final result = await _contentOnce(source, book, chapter);
      if (result.rawText.trim().isNotEmpty || result.images.isNotEmpty) {
        return result;
      }
      // 正文拿空同样可能是旧会话作废（见 toc 的说明），清一次再取。
      if (!await _resetStaleSession(source)) return result;
      return await _contentOnce(source, book, chapter);
    } catch (error) {
      if (!_isStaleSessionError(error)) rethrow;
      if (!await _resetStaleSession(source)) rethrow;
      return await _contentOnce(source, book, chapter);
    }
  }

  Future<LegadoChapterContent> _contentOnce(
    LegadoBookSource source,
    LegadoBookItem book,
    LegadoChapterItem chapter,
  ) async {
    final rule = source.ruleContent;
    if (rule == null || rule.content.trim().isEmpty) {
      throw StateError('书源「${source.bookSourceName}」未配置正文规则');
    }
    book = _withSourceType(source, book);

    final visited = <String>{};
    final parts = <String>[];
    final htmlParts = <String>[];
    final images = <LegadoChapterImage>[];
    // 漫画书源的正文就是一堆 `<img>`，`_htmlToPlainText` 会把图片全删掉；这里
    // 先把图片地址挑出来，剩下的文字仍按普通正文处理。
    final wantImages =
        book.kindType == LegadoBookKind.comic ||
        rule.imageStyle.trim().isNotEmpty;
    // 正文分页有两种书源写法：
    //  * 链式：`nextContentUrl` 每页只给一个地址（`text.下一页@href`）；
    //  * 一次性给全：脚本直接返回这一章所有分页（示例源A `/${cid}-1..4.html`）。
    // 取 `first` 会让第二种只拿到第一页，后面几页永远读不到；所以这里用队列，
    // 列表里有几个就排几个，两种写法都能走通。
    final queue = <String>[chapter.url];
    var resolvedTitle = chapter.title;

    while (queue.isNotEmpty && visited.length < maxPaginationPages) {
      final nextUrl = queue.removeAt(0);
      if (nextUrl.isEmpty || !visited.add(nextUrl)) continue;
      final ctx = LegadoJsContext(
        source: source,
        baseUrl: nextUrl,
        book: {
          'name': book.name,
          'author': book.author,
          'bookUrl': book.bookUrl,
        },
        chapter: {
          'title': chapter.title,
          'url': chapter.url,
          'index': chapter.index,
        },
      );
      var spec = await _prepareRequestSpec(nextUrl, source: source, ctx: ctx);
      if (!spec.useWebView &&
          (rule.webJs.trim().isNotEmpty ||
              rule.sourceRegex.trim().isNotEmpty)) {
        spec = LegadoRequestSpec(
          url: spec.url,
          method: spec.method,
          body: spec.body,
          headers: spec.headers,
          charsetName: spec.charsetName,
          useWebView: true,
          webJs: rule.webJs.trim(),
          sourceRegex: rule.sourceRegex.trim(),
        );
      }
      // 正文规则整条是脚本、而且脚本自己发请求（不读 `result`）时，
      // 先把 `chapter.url` GET 一遍纯属浪费：番茄这类源的正文地址就是
      // 详情页，一次白拉 50~60 KB。脚本拿的是 `baseUrl`，不需要响应体。
      final scriptOnly =
          _skipsBaseRequest(rule.content) &&
          (rule.title.trim().isEmpty ||
              !RegExp(r'\bresult\b').hasMatch(rule.title));
      final resp = scriptOnly
          ? _skippedResponse(spec.url)
          : await _http.send(spec, source: source);
      ctx.baseUrl = resp.url;
      ctx.content = resp.body;

      if (visited.length == 1 && rule.title.trim().isNotEmpty) {
        final t = await _rules.evalString(
          rule.title,
          content: resp.body,
          ctx: ctx,
        );
        if (t.isNotEmpty) resolvedTitle = t;
      }

      final contentRule = rule.content;
      final isolateEligible = useIsolateForContent &&
          _isScriptOnlyRule(contentRule) &&
          contentRule.trim().startsWith('@js:');
      var chunk = isolateEligible
          ? (await _evalContentInWorker(source, ctx, contentRule)) ?? ''
          : await _rules.evalString(
              contentRule,
              content: resp.body,
              ctx: ctx,
            );
      if (wantImages) {
        images.addAll(_extractImages(chunk, imageDecode: rule.imageDecode));
      }
      if (chunk.trim().isNotEmpty) htmlParts.add(chunk);
      chunk = _htmlToPlainText(chunk);
      if (chunk.isNotEmpty) parts.add(chunk);

      if (rule.nextContentUrl.trim().isNotEmpty) {
        final nextList = await _rules.evalStringList(
          rule.nextContentUrl,
          content: resp.body,
          ctx: ctx,
          isUrl: true,
        );
        for (final u in nextList) {
          if (u.isEmpty || visited.contains(u) || queue.contains(u)) continue;
          queue.add(u);
        }
      }
    }

    var fullText = parts.join('\n');
    if (rule.replaceRegex.trim().isNotEmpty) {
      fullText = _applyReplaceRegex(fullText, rule.replaceRegex);
    }

    // 段落号必须按「原始行」算：书源的段评段落号是站方给的（示例源C是
    // `data-passage-index + 1`），纯图行、空行都占号。这里不过滤，只记录
    // 每个非空段落对应的原始行号，交给阅读器挂气泡。
    final rawLines = fullText.split('\n');
    final paragraphs = <String>[];
    final indexes = <int>[];
    for (var i = 0; i < rawLines.length; i++) {
      final line = rawLines[i].trim();
      if (line.isEmpty) continue;
      paragraphs.add(line);
      indexes.add(i + 1);
    }

    return LegadoChapterContent(
      title: resolvedTitle,
      paragraphs: paragraphs,
      rawText: paragraphs.join('\n\n'),
      images: images,
      html: htmlParts.join('\n'),
      htmlLines: [
        for (final part in htmlParts) ...part.split('\n'),
      ],
      paragraphIndexes: indexes,
    );
  }

  /// 这条规则要不要宿主先把基地址请求一遍。
  ///
  /// 规则整条是脚本、而且脚本里没读 `result` 时，脚本会用自己的
  /// `java.ajax` 直接打接口，宿主再 GET 一次基地址就是白拉：番茄的详情页、
  /// 目录页各是 50~60KB 的 HTML，一条都用不上。返回 true 表示这次请求可以省。
  static bool _skipsBaseRequest(String rule) {
    if (rule.trim().isEmpty) return false;
    if (!_isScriptOnlyRule(rule)) return false;
    return !RegExp(r'\bresult\b').hasMatch(rule);
  }

  /// 这一组字段规则是不是全都在脚本产物上取 JSONPath（`$.xxx`）。
  ///
  /// 只要有一条是选择器 / `##正则`，它就吃宿主那份正文，此时基地址必须请求。
  static bool _jsonPathOnly(Iterable<String> rules) {
    for (final rule in rules) {
      final t = rule.trim();
      if (t.isEmpty) continue;
      if (!t.startsWith(r'$.')) return false;
    }
    return true;
  }

  /// 目录页能不能不请求：`chapterList` 脚本自己发请求、不读 `result`，
  /// 且后面所有字段（含分页地址）都在脚本产物上取 JSONPath。
  static bool _tocSkipsBaseRequest(LegadoTocRule rule) {
    if (!_skipsBaseRequest(rule.chapterList)) return false;
    if (rule.preUpdateJs.trim().isNotEmpty) return false;
    return _jsonPathOnly(<String>[
      rule.chapterName,
      rule.chapterUrl,
      rule.isVolume,
      rule.nextTocUrl,
    ]);
  }

  /// 省掉请求时给规则一份空响应：`url` 仍等于基地址，脚本靠它取 `baseUrl`。
  static LegadoHttpResponse _skippedResponse(String url) => LegadoHttpResponse(
    url: url,
    statusCode: 200,
    body: '',
    bodyBytes: Uint8List(0),
    headers: const <String, String>{},
  );

  /// 规则整条就是一段脚本（`@js:` 或 `<js>…</js>`），不含选择器部分。
  static bool _isScriptOnlyRule(String rule) {
    final t = rule.trim();
    if (t.startsWith('@js:')) return true;
    return RegExp(r'^<js>[\s\S]*</js>$').hasMatch(t);
  }

  /// 按书源的 `imageDecode` / `coverDecodeJs` 解密一张图片的字节。
  ///
  /// 没有规则、规则失败、解密结果不是图片时都回退原始字节（见
  /// [LegadoImageDecode.decode]），因此调用方可以无条件走这里。
  Future<Uint8List> decodeImageBytes(
    LegadoBookSource source, {
    required Uint8List bytes,
    required String src,
    bool isCover = false,
    Map<String, dynamic> book = const {},
  }) => LegadoImageDecode.decode(
    source: source,
    bytes: bytes,
    src: src,
    isCover: isCover,
    book: book,
  );

  /// Real end-to-end source validation: Search/Explore → Detail → TOC → Content.
  Future<LegadoSourceCheckResult> validateSource(
    LegadoBookSource source, {
    String defaultKeyword = '我的',
  }) async {
    final sw = Stopwatch()..start();
    final now = DateTime.now().millisecondsSinceEpoch;
    try {
      List<LegadoBookItem> books = const [];
      if (source.supportsSearch) {
        final kw = (source.ruleSearch?.checkKeyWord.trim().isNotEmpty ?? false)
            ? source.ruleSearch!.checkKeyWord.trim()
            : defaultKeyword;
        books = await search(source, kw);
      } else if (source.supportsExplore) {
        final channels = await parseExploreChannels(source);
        if (channels.isNotEmpty) {
          books = await explore(source, channels.first.url);
        }
      } else {
        return LegadoSourceCheckResult(
          sourceUrl: source.bookSourceUrl,
          ok: false,
          elapsedMs: sw.elapsedMilliseconds,
          stage: '规则校验',
          message: '未配置搜索或发现规则',
          checkedAtMs: now,
        );
      }

      if (books.isEmpty) {
        return LegadoSourceCheckResult(
          sourceUrl: source.bookSourceUrl,
          ok: false,
          elapsedMs: sw.elapsedMilliseconds,
          stage: '搜索/发现',
          message: '返回 0 条书籍结果',
          checkedAtMs: now,
        );
      }

      final detail = await bookInfo(source, books.first);
      final chapters = await toc(source, detail);
      if (chapters.isEmpty) {
        return LegadoSourceCheckResult(
          sourceUrl: source.bookSourceUrl,
          ok: false,
          elapsedMs: sw.elapsedMilliseconds,
          stage: '目录解析',
          message: '未解析到章节目录',
          checkedAtMs: now,
        );
      }

      final chContent = await content(source, detail, chapters.first);
      if (chContent.paragraphs.isEmpty) {
        return LegadoSourceCheckResult(
          sourceUrl: source.bookSourceUrl,
          ok: false,
          elapsedMs: sw.elapsedMilliseconds,
          stage: '正文解析',
          message: '首章正文为空',
          checkedAtMs: now,
        );
      }

      sw.stop();
      return LegadoSourceCheckResult(
        sourceUrl: source.bookSourceUrl,
        ok: true,
        elapsedMs: sw.elapsedMilliseconds,
        stage: '全链通过',
        message:
            '搜索 ${books.length} 本 · 目录 ${chapters.length} 章 · 正文 ${chContent.paragraphs.length} 段',
        checkedAtMs: now,
      );
    } catch (e) {
      sw.stop();
      return LegadoSourceCheckResult(
        sourceUrl: source.bookSourceUrl,
        ok: false,
        elapsedMs: sw.elapsedMilliseconds,
        stage: '链路异常',
        message: e.toString(),
        checkedAtMs: now,
      );
    }
  }

  /// 从正文 HTML 里挑 `<img src>`。
  ///
  /// 书源会写 `src="https://host/a.jpg,{"headers":{"Referer":"..."}}"` —— 属性值
  /// 里带引号（不是合法 HTML），所以不能按「到第一个引号为止」截取，否则后面的
  /// 请求头 JSON 会被切掉；这里取到标签内最后一个同类引号。
  static List<LegadoChapterImage> _extractImages(
    String html, {
    String imageDecode = '',
  }) {
    final out = <LegadoChapterImage>[];
    final tagRe = RegExp('<img[^>]*>', caseSensitive: false);
    final srcRe = RegExp('src\\s*=\\s*(?:"|\')', caseSensitive: false);
    for (final tag in tagRe.allMatches(html)) {
      final text = tag.group(0)!;
      final open = srcRe.firstMatch(text);
      if (open == null) continue;
      final quote = text[open.end - 1];
      final start = open.end;
      final end = _srcValueEnd(text, start, quote);
      if (end <= start) continue;
      final raw = text.substring(start, end).trim();
      if (raw.isEmpty || raw.startsWith('data:image/')) continue;
      final split = _splitInlineHeaders(raw);
      if (split.url.isEmpty) continue;
      out.add(
        LegadoChapterImage(
          url: split.url,
          headers: split.headers,
          decodeJs: imageDecode,
        ),
      );
    }
    return out;
  }

  /// `src` 属性值的结尾位置：只有「逗号 + JSON 对象」的写法才取到标签内最后
  /// 一个同类引号（那种写法本身带了引号），否则取到下一个引号就停，免得把
  /// `alt="…"` 吃进地址。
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

  /// `https://host/a.jpg,{"headers":{"Referer":"..."}}` → 地址 + 请求头。
  /// 只在这种后缀确实是 JSON 对象时拆分，避免误伤带逗号的图片地址。
  static ({String url, Map<String, String> headers}) _splitInlineHeaders(
    String raw,
  ) {
    final ref = LegadoMediaRef.parse(raw);
    return (url: ref.url, headers: ref.headers);
  }

  static String _htmlToPlainText(String raw) {
    return raw
        .replaceAll(
          RegExp(r'<script[\s\S]*?</script>', caseSensitive: false),
          '',
        )
        .replaceAll(RegExp(r'<style[\s\S]*?</style>', caseSensitive: false), '')
        .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'</p\s*>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'</div\s*>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'<[^>]+>'), '')
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('\u3000', ' ');
  }

  static String _applyReplaceRegex(String text, String replaceRule) {
    var out = text;
    for (final line in replaceRule.split('\n')) {
      final trimmed = line.trim();
      if (trimmed.isEmpty) continue;
      if (trimmed.startsWith('##')) {
        final rest = trimmed.substring(2);
        final sep = rest.indexOf('##');
        final pat = sep < 0 ? rest : rest.substring(0, sep);
        final rep = sep < 0 ? '' : rest.substring(sep + 2);
        if (pat.isNotEmpty) {
          try {
            out = out.replaceAll(RegExp(pat, multiLine: true), rep);
          } catch (_) {}
        }
      }
    }
    return out;
  }
}
