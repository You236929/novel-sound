import '../models/chapter_media.dart';
import '../models/legado_book_source.dart';
import '../models/media_item.dart';

import 'legado_book_service.dart';
import 'legado_reader_bridge.dart';
import 'legado_source_store.dart';

/// 漫画下载队列取图的 Legado 分支。
///
/// 下载队列（`ComicDownloads`）默认的取图实现是打**自家后端**的
/// `/comic/...`：`api.comicImages(chapter.itemId, bookId: item.id)`。Legado
/// 书的 `chapter.itemId` 是书源章节 url 的 sha256 前 20 位、`item.id` 是
/// `legado:...`，后端不认识这组 id，直接回 `full chapter content missing`，
/// 于是下载一条都走不通。
///
/// 这里把「书源章节 → 图片列表」补上：按 `item.id` 取回记住的书源与书，
/// 再按 `chapter.itemId` 在目录里找回原章节，跑 `ruleContent` 拿图。
class LegadoComicImages {
  LegadoComicImages._();

  /// 目录缓存：一次下载会连续取多章，每章都重跑 `ruleToc` 既慢又费额度。
  /// 只在内存里，书源更新后重进应用即失效。
  static final Map<String, List<LegadoChapterItem>> _tocCache = {};

  /// 是不是书源的书（书架/下载队列只拿到 [MediaItem]）。
  static bool handles(MediaItem item) => LegadoReaderBridge.isLegadoItem(item);

  /// 取一章的图片；找不到书源/章节时抛出可读的错误，而不是让后端的
  /// `full chapter content missing` 溢到界面上。
  static Future<List<ComicImage>> load(MediaItem item, Chapter chapter) async {
    final book = await LegadoReaderBridge.loadRememberedBook(item.id);
    if (book == null) {
      throw StateError('未找到「${item.title}」的书源元数据，请重新从书源打开该书');
    }
    await LegadoSourceStore.instance.init();
    final source =
        LegadoSourceStore.instance.findByUrl(book.sourceUrl) ??
        LegadoSourceStore.instance.findByKey(item.source);
    if (source == null) {
      throw StateError('书源「${book.sourceName}」已删除，无法下载');
    }
    final chapters = await _chapters(source, book);
    LegadoChapterItem? target;
    for (final candidate in chapters) {
      if (candidate.chapterId == chapter.itemId) {
        target = candidate;
        break;
      }
    }
    if (target == null) {
      throw StateError('目录里找不到「${chapter.title}」，请刷新目录后重试');
    }
    final loaded = await LegadoBookService.instance.content(
      source,
      book,
      target,
    );
    if (loaded.images.isEmpty) {
      throw StateError('「${chapter.title}」没有解析出图片');
    }
    return [
      for (final image in loaded.images)
        ComicImage(
          url: image.url,
          headers: image.headers,
          decodeJs: image.decodeJs,
          sourceUrl: source.bookSourceUrl,
        ),
    ];
  }

  static Future<List<LegadoChapterItem>> _chapters(
    LegadoBookSource source,
    LegadoBookItem book,
  ) async {
    final key = book.scopedBookId;
    final cached = _tocCache[key];
    if (cached != null) return cached;
    final chapters = await LegadoBookService.instance.toc(source, book);
    // 分卷条目不是可读章节，缓存里直接剔除，避免选到空 url。
    final readable = [
      for (final chapter in chapters)
        if (!chapter.isVolume) chapter,
    ];
    _tocCache[key] = readable;
    return readable;
  }

  /// 书源更新后目录会变，显式清一次。
  static void forget(String scopedBookId) => _tocCache.remove(scopedBookId);
}
