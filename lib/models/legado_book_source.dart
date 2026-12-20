import 'dart:convert';

import 'package:crypto/crypto.dart';

/// Standard Legado 3.0 JSON book source model, implemented strictly from the
/// public Legado JSON format specification.
///
/// Unknown extra top-level JSON fields are preserved in [extraFields] so
/// community book sources round-trip without losing author metadata.
class LegadoBookSource {
  const LegadoBookSource({
    required this.bookSourceUrl,
    required this.bookSourceName,
    this.bookSourceGroup = '',
    this.bookSourceType = 0,
    this.bookSourceComment = '',
    this.bookUrlPattern = '',
    this.customOrder = 0,
    this.enabled = true,
    this.enabledExplore = true,
    this.enabledCookieJar = true,
    this.header = '',
    this.loginUrl = '',
    this.loginUi = '',
    this.loginCheckJs = '',
    this.coverDecodeJs = '',
    this.concurrentRate = '',
    this.jsLib = '',
    this.variableComment = '',
    this.exploreUrl = '',
    this.searchUrl = '',
    this.lastUpdateTime = 0,
    this.respondTime = 180000,
    this.weight = 0,
    this.ruleExplore,
    this.ruleSearch,
    this.ruleBookInfo,
    this.ruleToc,
    this.ruleContent,
    this.ruleReview,
    this.extraFields = const {},
  });

  final String bookSourceUrl;
  final String bookSourceName;
  final String bookSourceGroup;

  /// `0` = text novel, `1` = audio, `2` = image/comic, `3` = file.
  final int bookSourceType;
  final String bookSourceComment;
  final String bookUrlPattern;
  final int customOrder;
  final bool enabled;
  final bool enabledExplore;
  final bool enabledCookieJar;
  final String header;
  final String loginUrl;
  final String loginUi;
  final String loginCheckJs;

  /// 封面解密 JS：`result` 是原始字节，脚本返回解密后的字节。
  final String coverDecodeJs;
  final String concurrentRate;
  final String jsLib;
  final String variableComment;
  final String exploreUrl;
  final String searchUrl;
  final int lastUpdateTime;
  final int respondTime;
  final int weight;

  final LegadoExploreRule? ruleExplore;
  final LegadoSearchRule? ruleSearch;
  final LegadoBookInfoRule? ruleBookInfo;
  final LegadoTocRule? ruleToc;
  final LegadoContentRule? ruleContent;

  /// 段评规则（Legado 原生 `ruleReview`）。
  final LegadoReviewRule? ruleReview;

  /// Preserves any non-standard fields present in imported community JSON.
  final Map<String, dynamic> extraFields;

  /// Stable collision-resistant ID derived from [bookSourceUrl] for isolated
  /// cookie/session/variable storage and scoped book/shelf IDs.
  String get sourceKey {
    final digest = sha256.convert(utf8.encode(bookSourceUrl.trim())).toString();
    return 'legado_${digest.substring(0, 16)}';
  }

  /// 规则指纹：jsLib 与全部规则做一次哈希。
  ///
  /// 社区里同一个 `bookSourceUrl` 常有多个版本（例如某社区合集的的
  /// 新旧两版同时装进 App），它们 jsLib、规则完全不同，但 [sourceKey] 相同。
  /// JS 解释器会话和跨阶段变量如果只按 [sourceKey] 复用，后跑的那个版本会把
  /// 另一个版本的 jsLib 顶掉，表现为「加了新源之后旧源目录加载失败」。
  /// 会话/变量改按 [sessionKey]（sourceKey + 指纹）隔离；持久化的 cookie、
  /// 阅读进度仍按 [sourceKey]（站点维度）走，不做迁移。
  /// 规则指纹要 hash 整个 jsLib（常见 100KB 上下），发现页/目录页每次求值都会
  /// 读 [sessionKey]，不缓存就是每条规则多算一次 sha256（实测 3ms）。类上有
  /// const 构造，只能借 Expando 挂在实例上。
  static final Expando<String> _fingerprintMemo = Expando<String>('fingerprint');

  String get rulesFingerprint {
    final cached = _fingerprintMemo[this];
    if (cached != null) return cached;
    final buffer = StringBuffer()
      ..write(searchUrl)
      ..write('\u0001')
      ..write(exploreUrl)
      ..write('\u0001')
      ..write(jsLib)
      ..write('\u0001')
      ..write(jsonEncode(ruleExplore))
      ..write('\u0001')
      ..write(jsonEncode(ruleSearch))
      ..write('\u0001')
      ..write(jsonEncode(ruleBookInfo))
      ..write('\u0001')
      ..write(jsonEncode(ruleToc))
      ..write('\u0001')
      ..write(jsonEncode(ruleContent))
      ..write('\u0001')
      ..write(jsonEncode(ruleReview));
    final digest = sha256
        .convert(utf8.encode(buffer.toString()))
        .toString()
        .substring(0, 8);
    _fingerprintMemo[this] = digest;
    return digest;
  }

  /// JS 会话与源级变量的隔离键：同 URL 的不同版本互不干扰。
  String get sessionKey => '${sourceKey}_$rulesFingerprint';

  /// Parsed group tags split by `,` / `，` / `;` / `；`.
  List<String> get groups {
    final raw = bookSourceGroup.trim();
    if (raw.isEmpty) return const [];
    return raw
        .split(RegExp(r'[,，;；\s]+'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toSet()
        .toList(growable: false);
  }

  bool get supportsSearch =>
      searchUrl.trim().isNotEmpty &&
      (ruleSearch?.bookList.trim().isNotEmpty ?? false);

  bool get supportsExplore =>
      enabledExplore &&
      exploreUrl.trim().isNotEmpty &&
      // 发现列表规则可以写在 `ruleExplore`，也可以只写在 `ruleSearch` 里
      // （很多源 `ruleExplore` 是空对象 `{}`，靠搜索规则复用）。空对象不算
      // 命中，必须用 `||` 而不是 `??`，否则这类源整块发现被判成「不支持」。
      ((ruleExplore?.bookList.trim().isNotEmpty ?? false) ||
          (ruleSearch?.bookList.trim().isNotEmpty ?? false));

  String get typeLabel => switch (bookSourceType) {
    1 => '音频',
    2 => '漫画',
    3 => '文件',
    _ => '文本',
  };

  LegadoBookSource copyWith({
    String? bookSourceUrl,
    String? bookSourceName,
    String? bookSourceGroup,
    int? bookSourceType,
    String? bookSourceComment,
    String? bookUrlPattern,
    int? customOrder,
    bool? enabled,
    bool? enabledExplore,
    bool? enabledCookieJar,
    String? header,
    String? loginUrl,
    String? loginUi,
    String? loginCheckJs,
    String? coverDecodeJs,
    String? concurrentRate,
    String? jsLib,
    String? variableComment,
    String? exploreUrl,
    String? searchUrl,
    int? lastUpdateTime,
    int? respondTime,
    int? weight,
    LegadoExploreRule? ruleExplore,
    LegadoSearchRule? ruleSearch,
    LegadoBookInfoRule? ruleBookInfo,
    LegadoTocRule? ruleToc,
    LegadoContentRule? ruleContent,
    LegadoReviewRule? ruleReview,
    Map<String, dynamic>? extraFields,
  }) {
    return LegadoBookSource(
      bookSourceUrl: bookSourceUrl ?? this.bookSourceUrl,
      bookSourceName: bookSourceName ?? this.bookSourceName,
      bookSourceGroup: bookSourceGroup ?? this.bookSourceGroup,
      bookSourceType: bookSourceType ?? this.bookSourceType,
      bookSourceComment: bookSourceComment ?? this.bookSourceComment,
      bookUrlPattern: bookUrlPattern ?? this.bookUrlPattern,
      customOrder: customOrder ?? this.customOrder,
      enabled: enabled ?? this.enabled,
      enabledExplore: enabledExplore ?? this.enabledExplore,
      enabledCookieJar: enabledCookieJar ?? this.enabledCookieJar,
      header: header ?? this.header,
      loginUrl: loginUrl ?? this.loginUrl,
      loginUi: loginUi ?? this.loginUi,
      loginCheckJs: loginCheckJs ?? this.loginCheckJs,
      coverDecodeJs: coverDecodeJs ?? this.coverDecodeJs,
      concurrentRate: concurrentRate ?? this.concurrentRate,
      jsLib: jsLib ?? this.jsLib,
      variableComment: variableComment ?? this.variableComment,
      exploreUrl: exploreUrl ?? this.exploreUrl,
      searchUrl: searchUrl ?? this.searchUrl,
      lastUpdateTime: lastUpdateTime ?? this.lastUpdateTime,
      respondTime: respondTime ?? this.respondTime,
      weight: weight ?? this.weight,
      ruleExplore: ruleExplore ?? this.ruleExplore,
      ruleSearch: ruleSearch ?? this.ruleSearch,
      ruleBookInfo: ruleBookInfo ?? this.ruleBookInfo,
      ruleToc: ruleToc ?? this.ruleToc,
      ruleContent: ruleContent ?? this.ruleContent,
      ruleReview: ruleReview ?? this.ruleReview,
      extraFields: extraFields ?? this.extraFields,
    );
  }

  static const _knownKeys = <String>{
    'bookSourceUrl',
    'bookSourceName',
    'bookSourceGroup',
    'bookSourceType',
    'bookSourceComment',
    'bookUrlPattern',
    'customOrder',
    'enabled',
    'enabledExplore',
    'enabledCookieJar',
    'header',
    'loginUrl',
    'loginUi',
    'loginCheckJs',
    'concurrentRate',
    'jsLib',
    'variableComment',
    'exploreUrl',
    'searchUrl',
    'lastUpdateTime',
    'respondTime',
    'weight',
    'ruleExplore',
    'ruleSearch',
    'ruleBookInfo',
    'ruleToc',
    'ruleContent',
    'ruleReview',
  };

  static String _asStr(dynamic v) => v == null ? '' : v.toString();

  static int _asInt(dynamic v, [int fallback = 0]) {
    if (v is int) return v;
    if (v is num) return v.toInt();
    if (v is String) return int.tryParse(v.trim()) ?? fallback;
    return fallback;
  }

  static bool _asBool(dynamic v, [bool fallback = true]) {
    if (v is bool) return v;
    if (v is num) return v != 0;
    if (v is String) {
      final low = v.trim().toLowerCase();
      if (low == 'true' || low == '1') return true;
      if (low == 'false' || low == '0') return false;
    }
    return fallback;
  }

  static Map<String, dynamic>? _asMap(dynamic v) {
    if (v is Map) return v.cast<String, dynamic>();
    return null;
  }

  static LegadoBookSource? tryFromJson(Map<String, dynamic> j) {
    final url = _asStr(j['bookSourceUrl']).trim();
    final name = _asStr(j['bookSourceName']).trim();
    if (url.isEmpty || name.isEmpty) return null;

    final extras = <String, dynamic>{};
    for (final entry in j.entries) {
      if (!_knownKeys.contains(entry.key)) {
        extras[entry.key] = entry.value;
      }
    }

    final re = _asMap(j['ruleExplore']);
    final rs = _asMap(j['ruleSearch']);
    final bi = _asMap(j['ruleBookInfo']);
    final rt = _asMap(j['ruleToc']);
    final rc = _asMap(j['ruleContent']);
    final rr = _asMap(j['ruleReview']);

    return LegadoBookSource(
      bookSourceUrl: url,
      bookSourceName: name,
      bookSourceGroup: _asStr(j['bookSourceGroup']),
      bookSourceType: _asInt(j['bookSourceType'], 0),
      bookSourceComment: _asStr(j['bookSourceComment']),
      bookUrlPattern: _asStr(j['bookUrlPattern']),
      customOrder: _asInt(j['customOrder'], 0),
      enabled: _asBool(j['enabled'], true),
      enabledExplore: _asBool(j['enabledExplore'], true),
      enabledCookieJar: _asBool(j['enabledCookieJar'], true),
      header: _asStr(j['header']),
      loginUrl: _asStr(j['loginUrl']),
      loginUi: _asStr(j['loginUi']),
      loginCheckJs: _asStr(j['loginCheckJs']),
      coverDecodeJs: _asStr(j['coverDecodeJs']),
      concurrentRate: _asStr(j['concurrentRate']),
      jsLib: _asStr(j['jsLib']),
      variableComment: _asStr(j['variableComment']),
      exploreUrl: _asStr(j['exploreUrl']),
      searchUrl: _asStr(j['searchUrl']),
      lastUpdateTime: _asInt(j['lastUpdateTime'], 0),
      respondTime: _asInt(j['respondTime'], 180000),
      weight: _asInt(j['weight'], 0),
      ruleExplore: re == null ? null : LegadoExploreRule.fromJson(re),
      ruleSearch: rs == null ? null : LegadoSearchRule.fromJson(rs),
      ruleBookInfo: bi == null ? null : LegadoBookInfoRule.fromJson(bi),
      ruleToc: rt == null ? null : LegadoTocRule.fromJson(rt),
      ruleContent: rc == null ? null : LegadoContentRule.fromJson(rc),
      ruleReview: rr == null ? null : LegadoReviewRule.fromJson(rr),
      extraFields: extras,
    );
  }

  Map<String, dynamic> toJson() {
    final map = <String, dynamic>{
      ...extraFields,
      'bookSourceUrl': bookSourceUrl,
      'bookSourceName': bookSourceName,
      if (bookSourceGroup.isNotEmpty) 'bookSourceGroup': bookSourceGroup,
      'bookSourceType': bookSourceType,
      if (bookSourceComment.isNotEmpty) 'bookSourceComment': bookSourceComment,
      if (bookUrlPattern.isNotEmpty) 'bookUrlPattern': bookUrlPattern,
      'customOrder': customOrder,
      'enabled': enabled,
      'enabledExplore': enabledExplore,
      'enabledCookieJar': enabledCookieJar,
      if (header.isNotEmpty) 'header': header,
      if (loginUrl.isNotEmpty) 'loginUrl': loginUrl,
      if (loginUi.isNotEmpty) 'loginUi': loginUi,
      if (loginCheckJs.isNotEmpty) 'loginCheckJs': loginCheckJs,
      if (coverDecodeJs.isNotEmpty) 'coverDecodeJs': coverDecodeJs,
      if (concurrentRate.isNotEmpty) 'concurrentRate': concurrentRate,
      if (jsLib.isNotEmpty) 'jsLib': jsLib,
      if (variableComment.isNotEmpty) 'variableComment': variableComment,
      if (exploreUrl.isNotEmpty) 'exploreUrl': exploreUrl,
      if (searchUrl.isNotEmpty) 'searchUrl': searchUrl,
      'lastUpdateTime': lastUpdateTime,
      'respondTime': respondTime,
      'weight': weight,
      if (ruleExplore != null) 'ruleExplore': ruleExplore!.toJson(),
      if (ruleSearch != null) 'ruleSearch': ruleSearch!.toJson(),
      if (ruleBookInfo != null) 'ruleBookInfo': ruleBookInfo!.toJson(),
      if (ruleToc != null) 'ruleToc': ruleToc!.toJson(),
      if (ruleContent != null) 'ruleContent': ruleContent!.toJson(),
      if (ruleReview != null) 'ruleReview': ruleReview!.toJson(),
    };
    return map;
  }

  /// Parse either a single JSON object or a JSON array of Legado book sources.
  static List<LegadoBookSource> parseJsonText(String rawJson) {
    final trimmed = rawJson.trim();
    if (trimmed.isEmpty) return const [];
    final decoded = jsonDecode(trimmed);
    final out = <LegadoBookSource>[];
    if (decoded is Map) {
      final parsed = tryFromJson(decoded.cast<String, dynamic>());
      if (parsed != null) out.add(parsed);
    } else if (decoded is List) {
      for (final item in decoded) {
        if (item is Map) {
          final parsed = tryFromJson(item.cast<String, dynamic>());
          if (parsed != null) out.add(parsed);
        }
      }
    }
    return out;
  }
}

class LegadoExploreRule {
  const LegadoExploreRule({
    this.bookList = '',
    this.name = '',
    this.author = '',
    this.intro = '',
    this.kind = '',
    this.lastChapter = '',
    this.updateTime = '',
    this.bookUrl = '',
    this.coverUrl = '',
    this.wordCount = '',
  });

  final String bookList;
  final String name;
  final String author;
  final String intro;
  final String kind;
  final String lastChapter;
  final String updateTime;
  final String bookUrl;
  final String coverUrl;
  final String wordCount;

  static String _s(dynamic v) => v == null ? '' : v.toString();

  factory LegadoExploreRule.fromJson(Map<String, dynamic> j) =>
      LegadoExploreRule(
        bookList: _s(j['bookList']),
        name: _s(j['name']),
        author: _s(j['author']),
        intro: _s(j['intro']),
        kind: _s(j['kind']),
        lastChapter: _s(j['lastChapter']),
        updateTime: _s(j['updateTime']),
        bookUrl: _s(j['bookUrl']),
        coverUrl: _s(j['coverUrl']),
        wordCount: _s(j['wordCount']),
      );

  Map<String, dynamic> toJson() => {
    if (bookList.isNotEmpty) 'bookList': bookList,
    if (name.isNotEmpty) 'name': name,
    if (author.isNotEmpty) 'author': author,
    if (intro.isNotEmpty) 'intro': intro,
    if (kind.isNotEmpty) 'kind': kind,
    if (lastChapter.isNotEmpty) 'lastChapter': lastChapter,
    if (updateTime.isNotEmpty) 'updateTime': updateTime,
    if (bookUrl.isNotEmpty) 'bookUrl': bookUrl,
    if (coverUrl.isNotEmpty) 'coverUrl': coverUrl,
    if (wordCount.isNotEmpty) 'wordCount': wordCount,
  };
}

class LegadoSearchRule {
  const LegadoSearchRule({
    this.checkKeyWord = '',
    this.bookList = '',
    this.name = '',
    this.author = '',
    this.intro = '',
    this.kind = '',
    this.lastChapter = '',
    this.updateTime = '',
    this.bookUrl = '',
    this.coverUrl = '',
    this.wordCount = '',
  });

  final String checkKeyWord;
  final String bookList;
  final String name;
  final String author;
  final String intro;
  final String kind;
  final String lastChapter;
  final String updateTime;
  final String bookUrl;
  final String coverUrl;
  final String wordCount;

  static String _s(dynamic v) => v == null ? '' : v.toString();

  factory LegadoSearchRule.fromJson(Map<String, dynamic> j) => LegadoSearchRule(
    checkKeyWord: _s(j['checkKeyWord']),
    bookList: _s(j['bookList']),
    name: _s(j['name']),
    author: _s(j['author']),
    intro: _s(j['intro']),
    kind: _s(j['kind']),
    lastChapter: _s(j['lastChapter']),
    updateTime: _s(j['updateTime']),
    bookUrl: _s(j['bookUrl']),
    coverUrl: _s(j['coverUrl']),
    wordCount: _s(j['wordCount']),
  );

  Map<String, dynamic> toJson() => {
    if (checkKeyWord.isNotEmpty) 'checkKeyWord': checkKeyWord,
    if (bookList.isNotEmpty) 'bookList': bookList,
    if (name.isNotEmpty) 'name': name,
    if (author.isNotEmpty) 'author': author,
    if (intro.isNotEmpty) 'intro': intro,
    if (kind.isNotEmpty) 'kind': kind,
    if (lastChapter.isNotEmpty) 'lastChapter': lastChapter,
    if (updateTime.isNotEmpty) 'updateTime': updateTime,
    if (bookUrl.isNotEmpty) 'bookUrl': bookUrl,
    if (coverUrl.isNotEmpty) 'coverUrl': coverUrl,
    if (wordCount.isNotEmpty) 'wordCount': wordCount,
  };
}

class LegadoBookInfoRule {
  const LegadoBookInfoRule({
    this.init = '',
    this.name = '',
    this.author = '',
    this.intro = '',
    this.kind = '',
    this.lastChapter = '',
    this.updateTime = '',
    this.coverUrl = '',
    this.tocUrl = '',
    this.wordCount = '',
    this.canReName = '',
  });

  final String init;
  final String name;
  final String author;
  final String intro;
  final String kind;
  final String lastChapter;
  final String updateTime;
  final String coverUrl;
  final String tocUrl;
  final String wordCount;
  final String canReName;

  static String _s(dynamic v) => v == null ? '' : v.toString();

  factory LegadoBookInfoRule.fromJson(Map<String, dynamic> j) =>
      LegadoBookInfoRule(
        init: _s(j['init']),
        name: _s(j['name']),
        author: _s(j['author']),
        intro: _s(j['intro']),
        kind: _s(j['kind']),
        lastChapter: _s(j['lastChapter']),
        updateTime: _s(j['updateTime']),
        coverUrl: _s(j['coverUrl']),
        tocUrl: _s(j['tocUrl']),
        wordCount: _s(j['wordCount']),
        canReName: _s(j['canReName']),
      );

  Map<String, dynamic> toJson() => {
    if (init.isNotEmpty) 'init': init,
    if (name.isNotEmpty) 'name': name,
    if (author.isNotEmpty) 'author': author,
    if (intro.isNotEmpty) 'intro': intro,
    if (kind.isNotEmpty) 'kind': kind,
    if (lastChapter.isNotEmpty) 'lastChapter': lastChapter,
    if (updateTime.isNotEmpty) 'updateTime': updateTime,
    if (coverUrl.isNotEmpty) 'coverUrl': coverUrl,
    if (tocUrl.isNotEmpty) 'tocUrl': tocUrl,
    if (wordCount.isNotEmpty) 'wordCount': wordCount,
    if (canReName.isNotEmpty) 'canReName': canReName,
  };
}

class LegadoTocRule {
  const LegadoTocRule({
    this.preUpdateJs = '',
    this.chapterList = '',
    this.chapterName = '',
    this.chapterUrl = '',
    this.formatJs = '',
    this.isVolume = '',
    this.isVip = '',
    this.isPay = '',
    this.updateTime = '',
    this.nextTocUrl = '',
  });

  final String preUpdateJs;
  final String chapterList;
  final String chapterName;
  final String chapterUrl;
  final String formatJs;
  final String isVolume;
  final String isVip;
  final String isPay;
  final String updateTime;
  final String nextTocUrl;

  static String _s(dynamic v) => v == null ? '' : v.toString();

  factory LegadoTocRule.fromJson(Map<String, dynamic> j) => LegadoTocRule(
    preUpdateJs: _s(j['preUpdateJs']),
    chapterList: _s(j['chapterList']),
    chapterName: _s(j['chapterName']),
    chapterUrl: _s(j['chapterUrl']),
    formatJs: _s(j['formatJs']),
    isVolume: _s(j['isVolume']),
    isVip: _s(j['isVip']),
    isPay: _s(j['isPay']),
    updateTime: _s(j['updateTime']),
    nextTocUrl: _s(j['nextTocUrl']),
  );

  Map<String, dynamic> toJson() => {
    if (preUpdateJs.isNotEmpty) 'preUpdateJs': preUpdateJs,
    if (chapterList.isNotEmpty) 'chapterList': chapterList,
    if (chapterName.isNotEmpty) 'chapterName': chapterName,
    if (chapterUrl.isNotEmpty) 'chapterUrl': chapterUrl,
    if (formatJs.isNotEmpty) 'formatJs': formatJs,
    if (isVolume.isNotEmpty) 'isVolume': isVolume,
    if (isVip.isNotEmpty) 'isVip': isVip,
    if (isPay.isNotEmpty) 'isPay': isPay,
    if (updateTime.isNotEmpty) 'updateTime': updateTime,
    if (nextTocUrl.isNotEmpty) 'nextTocUrl': nextTocUrl,
  };
}

class LegadoContentRule {
  const LegadoContentRule({
    this.content = '',
    this.title = '',
    this.nextContentUrl = '',
    this.webJs = '',
    this.sourceRegex = '',
    this.replaceRegex = '',
    this.imageStyle = '',
    this.imageDecode = '',
    this.payAction = '',
  });

  final String content;
  final String title;
  final String nextContentUrl;
  final String webJs;
  final String sourceRegex;
  final String replaceRegex;
  final String imageStyle;

  /// 正文图片解密 JS：`result` 是原始字节，`src` 是图片地址。
  final String imageDecode;
  final String payAction;

  static String _s(dynamic v) => v == null ? '' : v.toString();

  factory LegadoContentRule.fromJson(Map<String, dynamic> j) =>
      LegadoContentRule(
        content: _s(j['content']),
        title: _s(j['title']),
        nextContentUrl: _s(j['nextContentUrl']),
        webJs: _s(j['webJs']),
        sourceRegex: _s(j['sourceRegex']),
        replaceRegex: _s(j['replaceRegex']),
        imageStyle: _s(j['imageStyle']),
        imageDecode: _s(j['imageDecode']),
        payAction: _s(j['payAction']),
      );

  Map<String, dynamic> toJson() => {
    if (content.isNotEmpty) 'content': content,
    if (title.isNotEmpty) 'title': title,
    if (nextContentUrl.isNotEmpty) 'nextContentUrl': nextContentUrl,
    if (webJs.isNotEmpty) 'webJs': webJs,
    if (sourceRegex.isNotEmpty) 'sourceRegex': sourceRegex,
    if (replaceRegex.isNotEmpty) 'replaceRegex': replaceRegex,
    if (imageStyle.isNotEmpty) 'imageStyle': imageStyle,
    if (imageDecode.isNotEmpty) 'imageDecode': imageDecode,
    if (payAction.isNotEmpty) 'payAction': payAction,
  };
}

/// 段评规则：Legado 原生的 `ruleReview`。
///
/// 协议分三层，和 Legado 的 `ReviewRuleParser` 一一对应：
///
/// 1. **摘要**：`reviewSummaryUrl` 请求回来一份「每段评论数」的列表，
///    `summaryListRule` 取出条目，`summaryParagraphIndexRule` 给段落序号
///    （1 开始，缺省按条目顺序），`summaryCountRule` 给该段评论数，
///    `summaryParagraphDataRule` 给该段的附加数据（透传给详情 URL 用）。
///    只有「序号非 0 且评论数 > 0」的段落才会出气泡。
/// 2. **详情**：点某一段时用 `reviewDetailUrl` 拉这一段的评论列表，
///    `detailListRule` 取条目，其余 `detail*Rule` 取字段；
///    `reviewDetailNextPageUrl` 给下一页。
/// 3. **回复**：`reviewQuoteUrl` 拉某条评论的回复，`replyListRule` 取条目。
///
/// 段评内容是 JSON 字符串（`{"text","img","time","likeCount","replyCount"}`）
/// 时按 Legado 的 `parseContentProtocol` 拆开，否则整串当正文。
class LegadoReviewRule {
  const LegadoReviewRule({
    this.enabled = false,
    this.reviewSummaryUrl = '',
    this.summaryListRule = '',
    this.summaryParagraphIndexRule = '',
    this.summaryParagraphDataRule = '',
    this.summaryCountRule = '',
    this.reviewDetailUrl = '',
    this.reviewDetailNextPageUrl = '',
    this.detailListRule = '',
    this.detailIdRule = '',
    this.detailAvatarRule = '',
    this.detailNameRule = '',
    this.detailBadgeRule = '',
    this.detailContentRule = '',
    this.reviewQuoteUrl = '',
    this.replyListRule = '',
    this.replyIdRule = '',
    this.replyAvatarRule = '',
    this.replyNameRule = '',
    this.replyBadgeRule = '',
    this.replyContentRule = '',
  });

  final bool enabled;
  final String reviewSummaryUrl;
  final String summaryListRule;
  final String summaryParagraphIndexRule;
  final String summaryParagraphDataRule;
  final String summaryCountRule;
  final String reviewDetailUrl;
  final String reviewDetailNextPageUrl;
  final String detailListRule;
  final String detailIdRule;
  final String detailAvatarRule;
  final String detailNameRule;
  final String detailBadgeRule;
  final String detailContentRule;
  final String reviewQuoteUrl;
  final String replyListRule;
  final String replyIdRule;
  final String replyAvatarRule;
  final String replyNameRule;
  final String replyBadgeRule;
  final String replyContentRule;

  /// 和 Legado 的 `configuredSummaryUrl()` 同一套门槛：没开、或摘要三条
  /// 核心规则缺一条，就等于「这个源没配段评」，气泡整块不出现。
  bool get hasSummary =>
      enabled &&
      reviewSummaryUrl.trim().isNotEmpty &&
      summaryListRule.trim().isNotEmpty &&
      summaryParagraphIndexRule.trim().isNotEmpty &&
      summaryCountRule.trim().isNotEmpty;

  bool get hasDetail => detailListRule.trim().isNotEmpty;

  bool get hasReplies => replyListRule.trim().isNotEmpty;

  static String _s(dynamic v) => v == null ? '' : v.toString();

  factory LegadoReviewRule.fromJson(Map<String, dynamic> j) => LegadoReviewRule(
    enabled: j['enabled'] is bool
        ? j['enabled'] as bool
        : _s(j['enabled']).trim().toLowerCase() == 'true',
    reviewSummaryUrl: _s(j['reviewSummaryUrl']),
    summaryListRule: _s(j['summaryListRule']),
    summaryParagraphIndexRule: _s(j['summaryParagraphIndexRule']),
    summaryParagraphDataRule: _s(j['summaryParagraphDataRule']),
    summaryCountRule: _s(j['summaryCountRule']),
    reviewDetailUrl: _s(j['reviewDetailUrl']),
    reviewDetailNextPageUrl: _s(j['reviewDetailNextPageUrl']),
    detailListRule: _s(j['detailListRule']),
    detailIdRule: _s(j['detailIdRule']),
    detailAvatarRule: _s(j['detailAvatarRule']),
    detailNameRule: _s(j['detailNameRule']),
    detailBadgeRule: _s(j['detailBadgeRule']),
    detailContentRule: _s(j['detailContentRule']),
    reviewQuoteUrl: _s(j['reviewQuoteUrl']),
    replyListRule: _s(j['replyListRule']),
    replyIdRule: _s(j['replyIdRule']),
    replyAvatarRule: _s(j['replyAvatarRule']),
    replyNameRule: _s(j['replyNameRule']),
    replyBadgeRule: _s(j['replyBadgeRule']),
    replyContentRule: _s(j['replyContentRule']),
  );

  Map<String, dynamic> toJson() => {
    'enabled': enabled,
    if (reviewSummaryUrl.isNotEmpty) 'reviewSummaryUrl': reviewSummaryUrl,
    if (summaryListRule.isNotEmpty) 'summaryListRule': summaryListRule,
    if (summaryParagraphIndexRule.isNotEmpty)
      'summaryParagraphIndexRule': summaryParagraphIndexRule,
    if (summaryParagraphDataRule.isNotEmpty)
      'summaryParagraphDataRule': summaryParagraphDataRule,
    if (summaryCountRule.isNotEmpty) 'summaryCountRule': summaryCountRule,
    if (reviewDetailUrl.isNotEmpty) 'reviewDetailUrl': reviewDetailUrl,
    if (reviewDetailNextPageUrl.isNotEmpty)
      'reviewDetailNextPageUrl': reviewDetailNextPageUrl,
    if (detailListRule.isNotEmpty) 'detailListRule': detailListRule,
    if (detailIdRule.isNotEmpty) 'detailIdRule': detailIdRule,
    if (detailAvatarRule.isNotEmpty) 'detailAvatarRule': detailAvatarRule,
    if (detailNameRule.isNotEmpty) 'detailNameRule': detailNameRule,
    if (detailBadgeRule.isNotEmpty) 'detailBadgeRule': detailBadgeRule,
    if (detailContentRule.isNotEmpty) 'detailContentRule': detailContentRule,
    if (reviewQuoteUrl.isNotEmpty) 'reviewQuoteUrl': reviewQuoteUrl,
    if (replyListRule.isNotEmpty) 'replyListRule': replyListRule,
    if (replyIdRule.isNotEmpty) 'replyIdRule': replyIdRule,
    if (replyAvatarRule.isNotEmpty) 'replyAvatarRule': replyAvatarRule,
    if (replyNameRule.isNotEmpty) 'replyNameRule': replyNameRule,
    if (replyBadgeRule.isNotEmpty) 'replyBadgeRule': replyBadgeRule,
    if (replyContentRule.isNotEmpty) 'replyContentRule': replyContentRule,
  };
}

/// Result of checking whether a Legado book source is reachable and healthy.
class LegadoSourceCheckResult {
  const LegadoSourceCheckResult({
    required this.sourceUrl,
    required this.ok,
    required this.elapsedMs,
    this.stage = '',
    this.message = '',
    this.checkedAtMs = 0,
  });

  final String sourceUrl;
  final bool ok;
  final int elapsedMs;
  final String stage;
  final String message;
  final int checkedAtMs;
}
