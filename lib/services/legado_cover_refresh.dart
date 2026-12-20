import '../models/media_item.dart';
import 'legado_book_service.dart';
import 'legado_media_ref.dart';
import 'legado_reader_bridge.dart';
import 'legado_source_store.dart';
import 'shelf_store.dart';

/// 番茄这类书源的封面是**带签名的临时地址**：
///
/// ```text
/// https://p9-novel-sign.byteimg.com/novel-pic/p2o…~tplv-resize:225:300.image
///     ?lk3s=…&x-expires=1797753989&x-signature=FGU6…%3D
/// ```
///
/// 签名一过服务端就回 403（实测：改小 `x-expires` 立刻 403，去掉 query 也
/// 403）。架上的书存的是「加入书架那一刻」的快照地址，所以过一两天封面就
/// 只剩占位图；而详情页每次都重新取规则，看不出问题。
///
/// 这里负责在书架加载时把这种过期封面换掉：用书源规则重新求一次详情拿新
/// 签名，写回书架与 remembered book。
class LegadoCoverRefresh {
  LegadoCoverRefresh({LegadoBookService? service})
    : _service = service ?? LegadoBookService.instance;

  final LegadoBookService _service;

  static final LegadoCoverRefresh instance = LegadoCoverRefresh();

  /// 签名地址里的过期时间。不是带 `x-expires` 的地址时返回 `null`。
  static DateTime? expiryOf(String url) {
    final text = url.trim();
    if (text.isEmpty) return null;
    Uri uri;
    try {
      uri = Uri.parse(text);
    } catch (_) {
      return null;
    }
    for (final key in const ['x-expires', 'expires', 'Expires']) {
      final raw = uri.queryParameters[key];
      if (raw == null || raw.isEmpty) continue;
      final seconds = int.tryParse(raw);
      if (seconds == null || seconds <= 0) continue;
      return DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
    }
    return null;
  }

  /// 签名地址是否已过期。留一分钟余量，避免刚好在下载瞬间失效。
  static bool isExpired(String url, {DateTime? now}) {
    final expiry = expiryOf(url);
    if (expiry == null) return false;
    final current = now ?? DateTime.now();
    return current.isAfter(expiry.subtract(const Duration(minutes: 1)));
  }

  /// 把 `地址,{"headers":{…}}` 洗成纯地址（不发请求）。
  ///
  /// 书源里封面常这么写，书架如果照抄整串，`Uri.parse` 会在花括号与空格上
  /// 抛异常，封面就再也加载不出来。返回 `null` 表示不用改。
  static String? cleanUrlOf(String cover) {
    final raw = cover.trim();
    if (!raw.contains(',{')) return null;
    final url = LegadoMediaRef.parse(raw).url;
    if (url.isEmpty || url == raw) return null;
    return url;
  }

  /// 空封面或签名已过期：值得重新取一次。
  static bool needsRefresh(String url, {DateTime? now}) {
    final text = url.trim();
    if (text.isEmpty) return true;
    return isExpired(text, now: now);
  }

  /// 用书源规则重新取封面并写回书架；失败返回 `null`（不影响书架渲染）。
  Future<String?> refresh(MediaItem item) async {
    if (!LegadoReaderBridge.isLegadoItem(item)) return null;
    final saved = await LegadoReaderBridge.loadRememberedBook(item.id);
    if (saved == null) return null;
    final source = LegadoSourceStore.instance.findByUrl(saved.sourceUrl);
    if (source == null) return null;
    final LegadoBookItem refreshed;
    try {
      refreshed = await _service.bookInfo(
        source,
        LegadoBookItem(
          sourceUrl: saved.sourceUrl,
          sourceName: saved.sourceName.isEmpty
              ? source.bookSourceName
              : saved.sourceName,
          bookUrl: saved.bookUrl,
          name: saved.name,
        ),
      );
    } catch (_) {
      return null;
    }
    final cover = refreshed.coverImageUrl;
    if (cover.isEmpty) return null;
    if (cover == item.cover) return null;
    await LegadoReaderBridge.rememberBook(source, refreshed);
    await ShelfStore.instance.replaceCover(item, cover);
    return cover;
  }
}