import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/legado_book_source.dart';
import 'legado_book_service.dart';

/// 一次「发现」页的完整快照：频道列表 + 当前频道已经解析好的书。
///
/// 书源的发现规则（尤其是 `exploreUrl` 里的 `<js>`）解析一次要几百毫秒到几秒，
/// 而用户回到书源首页看到的往往是同一批书。Legado 原版就是缓存解析好的发现
/// 数据、由用户手动「刷新」才重新拉取，这里照同样的语义做。
class LegadoExploreSnapshot {
  const LegadoExploreSnapshot({
    required this.channels,
    required this.booksByChannel,
    required this.channelIndex,
    required this.savedAtMs,
    required this.fingerprint,
  });

  final List<LegadoExploreChannel> channels;

  /// 每个频道单独存一份，切频道回来不用再请求（键是频道 URL）。
  final Map<String, List<LegadoBookItem>> booksByChannel;

  final int channelIndex;
  final int savedAtMs;
  final String fingerprint;

  List<LegadoBookItem> get books {
    if (channels.isEmpty) return const [];
    final index = channelIndex.clamp(0, channels.length - 1);
    return booksByChannel[channels[index].url] ?? const [];
  }

  Map<String, dynamic> toJson() => {
    'v': LegadoExploreCache.version,
    'channels': [
      for (final channel in channels)
        {'title': channel.title, 'url': channel.url},
    ],
    'books': {
      for (final entry in booksByChannel.entries)
        entry.key: [
          for (final book in entry.value) _bookToJson(book),
        ],
    },
    'index': channelIndex,
    'savedAt': savedAtMs,
    'fingerprint': fingerprint,
  };

  static LegadoExploreSnapshot? fromJson(Map<String, dynamic> json) {
    if (json['v'] != LegadoExploreCache.version) return null;
    final rawChannels = json['channels'];
    if (rawChannels is! List || rawChannels.isEmpty) return null;
    final channels = <LegadoExploreChannel>[];
    for (final raw in rawChannels) {
      if (raw is! Map) continue;
      final title = raw['title']?.toString() ?? '';
      final url = raw['url']?.toString() ?? '';
      if (url.isEmpty) continue;
      channels.add(LegadoExploreChannel(title: title, url: url));
    }
    if (channels.isEmpty) return null;
    final booksByChannel = <String, List<LegadoBookItem>>{};
    final rawBooks = json['books'];
    if (rawBooks is Map) {
      for (final entry in rawBooks.entries) {
        final list = entry.value;
        if (list is! List) continue;
        booksByChannel[entry.key.toString()] = [
          for (final item in list)
            if (item is Map) _bookFromJson(item.cast<String, dynamic>()),
        ];
      }
    }
    return LegadoExploreSnapshot(
      channels: channels,
      booksByChannel: booksByChannel,
      channelIndex: (json['index'] as num?)?.toInt() ?? 0,
      savedAtMs: (json['savedAt'] as num?)?.toInt() ?? 0,
      fingerprint: json['fingerprint']?.toString() ?? '',
    );
  }

  static Map<String, dynamic> _bookToJson(LegadoBookItem book) => {
    'sourceUrl': book.sourceUrl,
    'sourceName': book.sourceName,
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

  static LegadoBookItem _bookFromJson(Map<String, dynamic> json) =>
      LegadoBookItem(
        sourceUrl: json['sourceUrl']?.toString() ?? '',
        sourceName: json['sourceName']?.toString() ?? '',
        bookUrl: json['bookUrl']?.toString() ?? '',
        name: json['name']?.toString() ?? '',
        author: json['author']?.toString() ?? '',
        intro: json['intro']?.toString() ?? '',
        kind: json['kind']?.toString() ?? '',
        lastChapter: json['lastChapter']?.toString() ?? '',
        coverUrl: json['coverUrl']?.toString() ?? '',
        wordCount: json['wordCount']?.toString() ?? '',
        tocUrl: json['tocUrl']?.toString() ?? '',
        type: (json['type'] as num?)?.toInt() ?? 0,
      );
}

/// 发现页缓存（按书源隔离，落 SharedPreferences）。
///
/// 失效规则和 Legado 一致：
/// - 用户点「刷新发现」→ 立即失效并重新解析；
/// - 书源规则变了（`rulesFingerprint` 不同）→ 旧缓存作废，不能拿旧规则的
///   结果冒充新规则；
/// - 超过 [ttl] 视为过期：**先展示**旧数据，同时后台静默刷新，界面不闪白。
class LegadoExploreCache {
  LegadoExploreCache._();

  static final LegadoExploreCache instance = LegadoExploreCache._();

  static const int version = 1;
  static const String _prefix = 'fq_legado_explore_v1_';
  static const Duration ttl = Duration(hours: 6);

  /// 每个书源最多存几个频道的书：书源动辄十几个频道，全存会把偏好文件撑大。
  static const int maxCachedChannels = 6;

  int _nowMs() => DateTime.now().millisecondsSinceEpoch;

  String _key(LegadoBookSource source) {
    final digest = md5
        .convert(utf8.encode(source.bookSourceUrl.trim()))
        .toString();
    return '$_prefix$digest';
  }

  bool isStale(LegadoExploreSnapshot snapshot) =>
      _nowMs() - snapshot.savedAtMs > ttl.inMilliseconds;

  Future<LegadoExploreSnapshot?> read(LegadoBookSource source) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_key(source));
      if (raw == null || raw.isEmpty) return null;
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final snapshot = LegadoExploreSnapshot.fromJson(
        decoded.cast<String, dynamic>(),
      );
      if (snapshot == null) return null;
      // 规则改过就作废：旧缓存是用旧规则解析出来的，频道地址可能已经变了。
      if (snapshot.fingerprint != source.rulesFingerprint) {
        await prefs.remove(_key(source));
        return null;
      }
      return snapshot;
    } catch (_) {
      return null;
    }
  }

  Future<void> save({
    required LegadoBookSource source,
    required List<LegadoExploreChannel> channels,
    required Map<String, List<LegadoBookItem>> booksByChannel,
    int channelIndex = 0,
  }) async {
    if (channels.isEmpty) return;
    try {
      // 只保留有书的频道，且不超过上限（按频道顺序裁剪，保证当前频道一定在）。
      final kept = <String, List<LegadoBookItem>>{};
      for (final channel in channels) {
        if (kept.length >= maxCachedChannels) break;
        final books = booksByChannel[channel.url];
        if (books == null || books.isEmpty) continue;
        kept[channel.url] = books;
      }
      final snapshot = LegadoExploreSnapshot(
        channels: channels,
        booksByChannel: kept,
        channelIndex: channelIndex,
        savedAtMs: _nowMs(),
        fingerprint: source.rulesFingerprint,
      );
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_key(source), jsonEncode(snapshot.toJson()));
    } catch (_) {
      // 缓存失败不影响正常浏览。
    }
  }

  /// 失效：用户点「刷新发现」、书源被重新导入、书源被停用/删除时调用。
  Future<void> invalidate(LegadoBookSource source) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_key(source));
    } catch (_) {}
  }

  Future<void> clear() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      for (final key in prefs.getKeys().toList()) {
        if (key.startsWith(_prefix)) await prefs.remove(key);
      }
    } catch (_) {}
  }
}