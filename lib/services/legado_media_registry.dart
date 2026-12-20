import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../models/chapter_media.dart';
import '../models/legado_book_source.dart';
import '../models/media_item.dart';
import 'episode_source_cache.dart';
import 'legado_book_service.dart';
import 'legado_media_proxy.dart';
import 'legado_media_ref.dart';
import 'legado_reader_bridge.dart';
import 'legado_source_store.dart';

/// 从书源正文里挑媒体直链。
///
/// 听书 / 视频书源的 `ruleContent` 回包可能是纯文本、JSON 或一整段 HTML，
/// 真正的地址埋在里层。优先认带音视频后缀的链接，找不到再退到任意 http
/// 地址（有些站点把地址放在无后缀的解析接口上）。
LegadoMediaRef? legadoPickMediaRef(String text) {
  if (text.trim().isEmpty) return null;
  final media = RegExp(
    r'''https?://[^\s"'<>]+\.(?:m3u8|mp4|mp3|m4a|aac|flac|wav|ogg)(?:\?[^\s"'<>]*)?[^\s"'<>]*''',
    caseSensitive: false,
  ).firstMatch(text);
  if (media != null) return LegadoMediaRef.parse(media.group(0)!);
  final any = RegExp(
    r'''https?://[^\s"'<>]+''',
    caseSensitive: false,
  ).firstMatch(text);
  if (any == null) return null;
  final parsed = LegadoMediaRef.parse(any.group(0)!);
  return parsed.isEmpty ? null : parsed;
}

/// 一条「书源章节 → 播放地址」的索引记录。
///
/// 下载器只拿到 `itemId`（章节 id）和 `bookId`，脱离了打开详情页那一次的
/// 内存上下文；所以这里按章节 id 记住「哪本书的哪一章」，冷启动后仍能把
/// 章节换回播放地址，离线缓存才可能续传。
class LegadoMediaEntry {
  const LegadoMediaEntry({
    required this.bookId,
    required this.chapterUrl,
    required this.chapterTitle,
    required this.index,
  });

  /// `LegadoBookItem.scopedBookId`（`legado:<源hash>:<书hash>`）。
  final String bookId;
  final String chapterUrl;
  final String chapterTitle;
  final int index;

  Map<String, dynamic> toJson() => {
    'book': bookId,
    'url': chapterUrl,
    'title': chapterTitle,
    'index': index,
  };

  static LegadoMediaEntry? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final book = '${raw['book'] ?? ''}'.trim();
    final url = '${raw['url'] ?? ''}'.trim();
    if (book.isEmpty || url.isEmpty) return null;
    return LegadoMediaEntry(
      bookId: book,
      chapterUrl: url,
      chapterTitle: '${raw['title'] ?? ''}',
      index: int.tryParse('${raw['index'] ?? ''}') ?? 0,
    );
  }
}

/// 书源音视频章节的统一解析入口：播放页与下载器共用一份实现。
///
/// 之前听书 / 视频各有一份「正文 → 直链 → 本地代理」的代码（播放页一份、
/// 下载器没有），于是同一章能在线播、加入下载队列却报错。现在两边都问这里，
/// 地址口径必然一致。
class LegadoMediaRegistry {
  LegadoMediaRegistry._();

  static final LegadoMediaRegistry instance = LegadoMediaRegistry._();

  static const _prefsKey = 'fq_legado_media_chapters_v1';

  final Map<String, LegadoMediaEntry> _memory = {};
  Map<String, dynamic>? _persisted;

  /// 本次会话打开过的书与源：播放路径直接用它们，不必再读一遍持久化索引。
  final Map<String, LegadoBookItem> _books = {};
  final Map<String, LegadoBookSource> _sources = {};

  /// 测试注入：跳过「正文规则 + 真实网络」，直接给出一章的内容。
  Future<LegadoChapterContent> Function(
    LegadoBookSource source,
    LegadoBookItem book,
    LegadoChapterItem chapter,
  )?
  debugContentLoader;

  /// 记住一批章节的归属（打开详情 / 目录时调用）。幂等，按章节覆盖写。
  Future<void> remember({
    required List<LegadoChapterItem> chapters,
    required String bookId,
    LegadoBookItem? book,
    LegadoBookSource? source,
    bool persist = true,
  }) async {
    if (book != null) _books[bookId] = book;
    if (source != null) _sources[bookId] = source;
    if (chapters.isEmpty) return;
    for (final chapter in chapters) {
      _memory[chapter.chapterId] = LegadoMediaEntry(
        bookId: bookId,
        chapterUrl: chapter.url,
        chapterTitle: chapter.title,
        index: chapter.index,
      );
    }
    if (!persist) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      final map = _persisted ?? _decode(prefs.getString(_prefsKey));
      for (final chapter in chapters) {
        map[chapter.chapterId] = _memory[chapter.chapterId]!.toJson();
      }
      // 索引只需要覆盖最近打开过的书：超过 4000 章说明这份表已经很少有人
      // 会用到，按插入顺序裁掉最早的一批，避免 prefs 无限膨胀。
      if (map.length > 4000) {
        final keep = map.keys.skip(map.length - 4000).toList(growable: false);
        final trimmed = {for (final key in keep) key: map[key]};
        map
          ..clear()
          ..addAll(trimmed);
      }
      _persisted = map;
      await prefs.setString(_prefsKey, jsonEncode(map));
    } catch (_) {
      // 索引写不进去不该影响播放，内存里那份仍然有效。
    }
  }

  Future<LegadoMediaEntry?> entryOf(String itemId) async {
    final cached = _memory[itemId];
    if (cached != null) return cached;
    final prefs = await SharedPreferences.getInstance();
    final map = _persisted ?? _decode(prefs.getString(_prefsKey));
    _persisted = map;
    final entry = LegadoMediaEntry.fromJson(map[itemId]);
    if (entry != null) _memory[itemId] = entry;
    return entry;
  }

  /// 章节 → 可直接交给播放器 / 下载器的地址（需要请求头时走本地代理）。
  ///
  /// 返回 null 表示「这不是书源媒体章节」；书源确实解析不到地址时抛错，
  /// 让上层能把「缺少播放地址」和「不是我的章节」分开处理。
  Future<String?> playableUrl(String itemId) async {
    final ref = await mediaRef(itemId);
    if (ref == null) return null;
    if (!ref.needsHeaders) return ref.url;
    return (await LegadoMediaProxy.instance.expose(ref)).toString();
  }

  Future<LegadoMediaRef?> mediaRef(String itemId) async {
    final entry = await entryOf(itemId);
    if (entry == null) return null;
    final book =
        _books[entry.bookId] ??
        await LegadoReaderBridge.loadRememberedBook(entry.bookId);
    if (book == null) throw StateError('书源条目已失效，请重新打开这本书');
    var source = _sources[entry.bookId];
    if (source == null) {
      await LegadoSourceStore.instance.init();
      source = LegadoSourceStore.instance.findByUrl(book.sourceUrl);
    }
    if (source == null) throw StateError('书源已被移除，无法解析播放地址');
    final chapter = LegadoChapterItem(
      index: entry.index,
      title: entry.chapterTitle,
      url: entry.chapterUrl,
    );
    final loader = debugContentLoader;
    final loaded = loader != null
        ? await loader(source, book, chapter)
        : await LegadoBookService.instance.content(source, book, chapter);
    final ref =
        legadoPickMediaRef(loaded.rawText) ??
        legadoPickMediaRef(loaded.paragraphs.join('\n'));
    if (ref == null) throw StateError('该章节没有可播放的媒体地址');
    return ref;
  }

  /// 听书页 / 音频下载器的取流口。
  Future<AudioSource?> audioSource(String itemId) async {
    final url = await playableUrl(itemId);
    if (url == null) return null;
    return AudioSource(itemId: itemId, url: url);
  }

  /// 短剧播放页 / 视频下载器的取流口。
  Future<EpisodeSource?> videoSource(Chapter episode) async {
    final url = await playableUrl(episode.itemId);
    if (url == null) return null;
    return EpisodeSource(url);
  }

  /// 章节属于书源（不联网也能判断，下载器据此决定要不要走这里）。
  bool knows(String itemId) => _memory.containsKey(itemId);

  /// 测试用：清掉内存与持久化索引。
  Future<void> resetForTest() async {
    _memory.clear();
    _persisted = null;
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_prefsKey);
  }

  static Map<String, dynamic> _decode(String? raw) {
    if (raw == null || raw.isEmpty) return {};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {}
    return {};
  }
}
