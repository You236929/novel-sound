import 'dart:async';

import 'package:flutter_lucide/flutter_lucide.dart';
import 'package:material_ui/material_ui.dart';

import '../models/legado_book_source.dart';
import '../models/media_item.dart';
import '../services/legado_book_service.dart';
import '../services/legado_explore_cache.dart';
import '../services/legado_fanqie.dart';
import '../services/legado_reader_bridge.dart';
import '../services/legado_source_store.dart';
import '../services/legado_webview_client.dart';
import '../services/aggregated_novel_search.dart';
import '../services/plugin_media_router.dart';
import '../services/shelf_store.dart';
import '../widgets/book_export_dialog.dart';
import '../widgets/book_source_switcher.dart';
import '../widgets/home/home_design.dart';
import '../widgets/home/home_shelf.dart';
import '../widgets/legado/legado_image_provider.dart';
import 'legado_source_manager_page.dart';
import 'plugin_novel_pages.dart';
import 'shuqi_detail_page.dart';

/// 列表卡片的形状：1dp 描边 + 12dp 圆角。
///
/// 不用 Material 阴影（`elevation > 0` 的 Card 每帧都要画一次模糊阴影，
/// 一屏十几张一起滚动就是纯开销）。视觉上只有一圈很淡的边，滚动时省掉
/// 整片模糊绘制。
ShapeBorder legadoListCardShape(BuildContext context) {
  final scheme = Theme.of(context).colorScheme;
  return RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(12),
    side: BorderSide(color: scheme.outlineVariant, width: 1),
  );
}

/// 书源封面：地址来自规则脚本，常带 `,{headers}` 后缀，且 这类站点
/// 必须带 `Referer` 才给图（不带是 403）。所以统一走这里，别裸用 coverUrl。
class LegadoCover extends StatelessWidget {
  const LegadoCover({
    super.key,
    required this.url,
    this.headers = const {},
    this.sourceUrl = '',
    this.width = 56,
    this.height = 76,
    this.radius = 6,
  });

  factory LegadoCover.of(
    LegadoBookItem book, {
    double width = 56,
    double height = 76,
    double radius = 6,
  }) => LegadoCover(
    url: book.coverImageUrl,
    headers: book.coverImageHeaders,
    sourceUrl: book.sourceUrl,
    width: width,
    height: height,
    radius: radius,
  );

  final String url;
  final Map<String, String> headers;

  /// 带 `coverDecodeJs` 的书源要先解密再显示，靠它找回规则。
  final String sourceUrl;
  final double width;
  final double height;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final placeholder = Container(
      width: width,
      height: height,
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: Icon(
        Icons.book_outlined,
        size: width * 0.5,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    );
    if (url.isEmpty) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: placeholder,
      );
    }
    final source = sourceUrl.isEmpty
        ? null
        : LegadoSourceStore.instance.findByUrl(sourceUrl);
    // 按显示尺寸解码：一页上百张封面时，原图解码是最主要的掉帧来源。
    // DPR 乘上去保证高分屏也清晰，多 1 像素冗余留给圆角裁切。
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final cacheWidth = (width * dpr).ceil() + 1;
    final cacheHeight = (height * dpr).ceil() + 1;
    final needsDecode = (source?.coverDecodeJs ?? '').trim().isNotEmpty;
    if (needsDecode) {
      // 封面是密文：下载 → coverDecodeJs → 解码，走 LegadoImageProvider。
      return ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: Image(
          image: LegadoImageProvider(
            url: url,
            headers: headers,
            sourceUrl: sourceUrl,
            isCover: true,
            cacheWidth: cacheWidth,
            cacheHeight: cacheHeight,
          ),
          width: width,
          height: height,
          fit: BoxFit.cover,
          errorBuilder: (_, _, _) => placeholder,
        ),
      );
    }
    // RepaintBoundary：滚动时封面位图不必跟着列表重绘；gaplessPlayback
    // 让列表复用（滑出去又滑回来）时不会闪一下占位色块。
    return RepaintBoundary(
      child: ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: Image.network(
          url,
          width: width,
          height: height,
          fit: BoxFit.cover,
          cacheWidth: cacheWidth,
          cacheHeight: cacheHeight,
          gaplessPlayback: true,
          // 缩略图不需要高质量重采样，低插值省一次大过滤的开销。
          filterQuality: FilterQuality.low,
          headers: headers.isEmpty ? null : headers,
          errorBuilder: (_, _, _) => placeholder,
          loadingBuilder: (ctx, child, progress) =>
              progress == null ? child : placeholder,
        ),
      ),
    );
  }
}

/// Home body displayed when a Legado JSON book source is selected as the active
/// first-class book source. Shows explore channels (`exploreUrl`), quick search,
/// and explicit degradation when explore is unsupported or the source fails.
class LegadoSourceHomeBody extends StatefulWidget {
  const LegadoSourceHomeBody({super.key, required this.source, this.service});

  final LegadoBookSource source;

  /// 测试注入缝；生产走全局单例。
  final LegadoBookService? service;

  @override
  State<LegadoSourceHomeBody> createState() => _LegadoSourceHomeBodyState();
}

class _LegadoSourceHomeBodyState extends State<LegadoSourceHomeBody> {
  List<LegadoExploreChannel> _channels = const [];
  int _selectedChannel = 0;
  List<LegadoBookItem> _books = const [];

  /// 分批上屏的代次：切频道 / 刷新 / 追加都会自增，用旧代次的回调直接作废。
  int _revealToken = 0;
  bool _loading = false;
  String? _error;

  /// 发现频道是分页的：滚到底部继续取下一页，翻不到新书就停。
  int _page = 1;
  bool _hasMore = true;
  bool _loadingMore = false;
  final ScrollController _scroll = ScrollController();

  /// 各频道已解析好的书（按频道 URL 存），切回频道/落缓存都靠它。
  final Map<String, List<LegadoBookItem>> _booksByChannel =
      <String, List<LegadoBookItem>>{};

  /// 当前这批是缓存直出的（先给内容，再静默刷新）。
  bool _fromCache = false;
  bool _cacheStale = false;
  bool _refreshing = false;

  LegadoBookService get _service =>
      widget.service ?? LegadoBookService.instance;

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    _initExplore();
  }

  @override
  void dispose() {
    _scroll.removeListener(_onScroll);
    _scroll.dispose();
    super.dispose();
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    final position = _scroll.position;
    if (position.pixels >= position.maxScrollExtent - 320) {
      unawaited(_loadMoreExplore());
    }
  }

  @override
  void didUpdateWidget(covariant LegadoSourceHomeBody oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.source.bookSourceUrl != widget.source.bookSourceUrl) {
      _channels = const [];
      _selectedChannel = 0;
      _books = const [];
      _booksByChannel.clear();
      _error = null;
      _fromCache = false;
      _cacheStale = false;
      _loading = false;
      _page = 1;
      _hasMore = true;
      _initExplore();
    }
  }

  /// 发现页初始化。
  ///
  /// 有缓存就直接上屏（书源的发现规则解析常常要几百毫秒到几秒），缓存过期
  /// 时再后台静默刷新；[force] 是「刷新发现」按钮：立刻作废缓存重新解析。
  Future<void> _initExplore({bool force = false}) async {
    final src = widget.source;
    if (!src.supportsExplore) {
      setState(() {
        _channels = const [];
        _books = const [];
        _booksByChannel.clear();
        _loading = false;
        _error = null;
        _fromCache = false;
      });
      return;
    }

    if (force) {
      await LegadoExploreCache.instance.invalidate(src);
    } else {
      final cached = await LegadoExploreCache.instance.read(src);
      if (!mounted) return;
      if (cached != null) {
        final index = cached.channelIndex.clamp(0, cached.channels.length - 1);
        setState(() {
          _channels = cached.channels;
          _booksByChannel
            ..clear()
            ..addAll(cached.booksByChannel);
          _selectedChannel = index;
          // 缓存里也是整页上百条，先铺一屏，其余分帧补。
          _books = cached.books.length > _revealChunk
              ? cached.books.sublist(0, _revealChunk)
              : cached.books;
          _page = 1;
          _hasMore = cached.books.isNotEmpty;
          _loading = false;
          _error = null;
          _fromCache = true;
          _cacheStale = LegadoExploreCache.instance.isStale(cached);
        });
        unawaited(_revealBooks(cached.books));
        if (_cacheStale) unawaited(_refreshCachedExplore());
        return;
      }
    }

    setState(() {
      _loading = true;
      _error = null;
      _fromCache = false;
      _cacheStale = false;
    });
    try {
      final ch = await _service.parseExploreChannels(src);
      if (!mounted) return;
      setState(() {
        _channels = ch;
        _booksByChannel.clear();
        _selectedChannel = 0;
        _books = const [];
      });
      if (ch.isEmpty) {
        setState(() => _loading = false);
        return;
      }
      await _loadChannel(0);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  /// 缓存过期后的静默刷新：成功就顶替旧数据，失败保留旧数据不打扰用户。
  Future<void> _refreshCachedExplore() async {
    if (_refreshing) return;
    _refreshing = true;
    try {
      final ch = await _service.parseExploreChannels(widget.source);
      if (!mounted || ch.isEmpty) return;
      final keep = _selectedChannel.clamp(0, ch.length - 1);
      setState(() {
        _channels = ch;
        _selectedChannel = keep;
        _error = null;
        _cacheStale = false;
      });
      await _loadChannel(keep, keepBooks: true);
    } catch (_) {
      if (!mounted) return;
      setState(() => _cacheStale = false);
    } finally {
      _refreshing = false;
    }
  }

  /// 写缓存：频道列表 + 各频道已拿到的书（当前频道一定是最新的）。
  void _saveExploreCache({List<LegadoBookItem>? full}) {
    if (_channels.isEmpty) return;
    // 分批上屏时 `_books` 只是已显示的前缀，缓存要存完整那一份。
    _booksByChannel[_channelUrl(_selectedChannel)] = full ?? _books;
    unawaited(
      LegadoExploreCache.instance.save(
        source: widget.source,
        channels: _channels,
        booksByChannel: _booksByChannel,
        channelIndex: _selectedChannel,
      ),
    );
  }

  /// 一次上屏多少条。
  ///
  /// 书源的发现接口一页常给 100 条，一次 setState 塞进去要让首帧建 100 个
  /// `Card`/`ListTile`（量文字、发 100 个封面请求），帧时间直接超预算，表现
  /// 为「列表出来时明显卡一下」。按帧追加后首帧只做一屏的量，剩下的在后续
  /// 帧里补，滚动也就能立刻响应。
  static const int _revealChunk = 20;

  /// 分帧把 [books] 铺到列表上。切频道/刷新会作废上一轮（[_revealToken]）。
  Future<void> _revealBooks(List<LegadoBookItem> books) async {
    final token = ++_revealToken;
    final total = books.length;
    if (total <= _revealChunk) {
      if (!mounted) return;
      setState(() => _books = books);
      return;
    }
    setState(() => _books = books.sublist(0, _revealChunk));
    for (var shown = _revealChunk; shown < total; shown += _revealChunk) {
      // 等这一帧真正画完再加下一批，避免把同一帧撑爆。
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || token != _revealToken) return;
      final end = shown + _revealChunk < total ? shown + _revealChunk : total;
      setState(() => _books = books.sublist(0, end));
    }
  }

  /// 分帧把 [fresh] 追加到现有列表后面（翻页用）。
  Future<void> _appendBooks(List<LegadoBookItem> merged) async {
    final token = ++_revealToken;
    final start = _books.length;
    if (merged.length - start <= _revealChunk) {
      if (!mounted) return;
      setState(() => _books = merged);
      return;
    }
    for (var shown = start; shown < merged.length; shown += _revealChunk) {
      final end = shown + _revealChunk < merged.length
          ? shown + _revealChunk
          : merged.length;
      setState(() => _books = merged.sublist(0, end));
      if (end >= merged.length) return;
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || token != _revealToken) return;
    }
  }

  String _channelUrl(int index) {
    if (index < 0 || index >= _channels.length) return '';
    return _channels[index].url;
  }

  /// 切换/加载频道。
  ///
  /// 该频道已经有缓存的书时先直接上屏（[keepBooks] 表示保留当前列表，用于
  /// 后台刷新），再去请求第一页覆盖。
  Future<void> _loadChannel(int index, {bool keepBooks = false}) async {
    if (index < 0 || index >= _channels.length) return;
    final cached = _booksByChannel[_channelUrl(index)];
    final preload = !keepBooks && cached != null && cached.isNotEmpty;
    setState(() {
      _selectedChannel = index;
      _page = 1;
      _hasMore = true;
      _error = null;
      if (preload) {
        _books = cached.length > _revealChunk
            ? cached.sublist(0, _revealChunk)
            : cached;
        _loading = false;
      } else {
        _loading = true;
      }
    });
    if (preload) unawaited(_revealBooks(cached));
    try {
      final list = await _service.explore(
        widget.source,
        _channels[index].url,
        page: 1,
      );
      if (!mounted) return;
      setState(() {
        _booksByChannel[_channelUrl(index)] = list;
        _loading = false;
        _fromCache = false;
        // 第一页就没数据说明这个频道是空的，别再去翻页。
        _hasMore = list.isNotEmpty;
        // 结构性的状态先落定，列表内容交给分批上屏。
        _books = list.length > _revealChunk
            ? list.sublist(0, _revealChunk)
            : list;
      });
      _saveExploreCache(full: list);
      unawaited(_revealBooks(list));
      _autoFillExplore();
    } catch (e) {
      if (!mounted) return;
      // 预加载过缓存时，请求失败不该把已有内容清空。
      if (preload) {
        setState(() {
          _loading = false;
          _error = e.toString();
        });
        return;
      }
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  /// 一页内容不够填满屏幕时（`maxScrollExtent == 0`）继续补页，
  /// 否则用户没得滚，也就永远看不到后面的内容。
  void _autoFillExplore() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      if (_scroll.position.maxScrollExtent <= 0 && _hasMore) {
        unawaited(_loadMoreExplore());
      }
    });
  }

  /// 发现频道翻页：追加下一页，没有新书或出错就停止（错误不打断已有列表）。
  Future<void> _loadMoreExplore() async {
    if (_loading || _loadingMore || !_hasMore) return;
    if (_selectedChannel < 0 || _selectedChannel >= _channels.length) return;
    setState(() => _loadingMore = true);
    final next = _page + 1;
    try {
      final list = await _service.explore(
        widget.source,
        _channels[_selectedChannel].url,
        page: next,
      );
      if (!mounted) return;
      final seen = {for (final b in _books) b.bookUrl};
      final fresh = [
        for (final b in list)
          if (seen.add(b.bookUrl)) b,
      ];
      final merged = [..._booksByChannel[_channelUrl(_selectedChannel)] ??
              _books, ...fresh];
      setState(() {
        _page = next;
        _booksByChannel[_channelUrl(_selectedChannel)] = merged;
        // 服务端返回空页、或整页都是重复条目，视为到底。
        _hasMore = fresh.isNotEmpty;
        _loadingMore = false;
      });
      _saveExploreCache(full: merged);
      unawaited(_appendBooks(merged));
      if (_hasMore) _autoFillExplore();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _hasMore = false;
        _loadingMore = false;
        _error = '翻页失败：$e';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final src = widget.source;
    final check = LegadoSourceStore.instance.checkResultOf(src.bookSourceUrl);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: cs.secondaryContainer.withValues(alpha: 0.45),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(Icons.code, size: 18, color: cs.secondary),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        'Legado 书源：${src.bookSourceName}'
                        '${src.bookSourceGroup.isEmpty ? '' : ' · ${src.bookSourceGroup}'}',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    TextButton(
                      onPressed: () => showBookSourceSwitcherSheet(context),
                      child: const Text('切换'),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    ActionChip(
                      avatar: const Icon(Icons.search, size: 16),
                      label: Text(src.supportsSearch ? '搜索本书源' : '搜索(未支持)'),
                      onPressed: () {
                        Navigator.push(
                          context,
                          MaterialPageRoute<void>(
                            builder: (_) =>
                                LegadoSearchPage(initialSource: src),
                          ),
                        );
                      },
                    ),
                    ActionChip(
                      avatar: const Icon(Icons.manage_search, size: 16),
                      label: const Text('聚合搜索'),
                      onPressed: () {
                        Navigator.push(
                          context,
                          MaterialPageRoute<void>(
                            builder: (_) => const LegadoSearchPage(),
                          ),
                        );
                      },
                    ),
                    ActionChip(
                      avatar: const Icon(Icons.public, size: 16),
                      label: const Text('WebView 验证'),
                      onPressed: () async {
                        try {
                          await LegadoWebViewClient.fetch(
                            source: src,
                            url: src.bookSourceUrl,
                            title: '${src.bookSourceName} · 网页验证',
                            interactive: true,
                          );
                          if (!context.mounted) return;
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(
                                '「${src.bookSourceName}」WebView 验证与独立 Cookie 已同步',
                              ),
                            ),
                          );
                          // 登录态变了，缓存的发现数据可能还是「未登录」那一份。
                          if (src.supportsExplore) {
                            _initExplore(force: true);
                          }
                        } catch (e) {
                          if (!context.mounted) return;
                          ScaffoldMessenger.of(
                            context,
                          ).showSnackBar(SnackBar(content: Text('$e')));
                        }
                      },
                    ),
                    ActionChip(
                      avatar: const Icon(Icons.tune, size: 16),
                      label: const Text('书源管理'),
                      onPressed: () {
                        Navigator.push(
                          context,
                          MaterialPageRoute<void>(
                            builder: (_) => const LegadoSourceManagerPage(),
                          ),
                        );
                      },
                    ),
                    // 刷新发现紧跟在书源管理后面：两者都是「对当前书源整体操作」，
                    // 放在同一行的尾部，不额外占一整行也就不用上下找。
                    if (src.supportsExplore)
                      ActionChip(
                        avatar: _refreshing
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.refresh, size: 16),
                        label: const Text('刷新发现'),
                        onPressed: _loading || _refreshing
                            ? null
                            : () => _initExplore(force: true),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
        if (check != null && !check.ok)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
            child: Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: Colors.red.withValues(alpha: 0.1),
                border: Border.all(color: Colors.red.withValues(alpha: 0.4)),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Row(
                children: [
                  const Icon(Icons.warning_amber, color: Colors.red, size: 18),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '该书源最近校验失效（${check.stage}）：${check.message}',
                      style: TextStyle(
                        fontSize: 12,
                        color: Colors.red.shade800,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        if (src.supportsExplore && _fromCache)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 2),
            child: Text(
              _cacheStale ? '缓存（刷新中）' : '缓存',
              style: Theme.of(
                context,
              ).textTheme.labelSmall?.copyWith(color: cs.onSurfaceVariant),
            ),
          ),
        if (_channels.isNotEmpty)
          SizedBox(
            height: 44,
            child: ListView.separated(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              scrollDirection: Axis.horizontal,
              itemCount: _channels.length,
              separatorBuilder: (_, _) => const SizedBox(width: 6),
              itemBuilder: (_, i) => ChoiceChip(
                label: Text(_channels[i].title),
                selected: _selectedChannel == i,
                onSelected: (_) => _loadChannel(i),
              ),
            ),
          ),
        Expanded(child: _buildBody(context, src)),
      ],
    );
  }

  Widget _buildBody(BuildContext context, LegadoBookSource src) {
    final cs = Theme.of(context).colorScheme;
    if (!src.supportsExplore ||
        (_channels.isEmpty && !_loading && _error == null)) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 24, 24, 110),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.explore_off_outlined,
                size: 46,
                color: cs.onSurfaceVariant,
              ),
              const SizedBox(height: 10),
              Text(
                '当前 Legado 书源未配置「发现」频道',
                style: Theme.of(context).textTheme.titleMedium,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 6),
              Text(
                '「${src.bookSourceName}」仅声明了${src.supportsSearch ? '搜索/目录/正文' : '部分'}规则，已明确降级。可直接使用关键词搜索或切换其他书源。',
                style: Theme.of(
                  context,
                ).textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 16),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  if (src.supportsSearch)
                    FilledButton.icon(
                      onPressed: () {
                        Navigator.push(
                          context,
                          MaterialPageRoute<void>(
                            builder: (_) =>
                                LegadoSearchPage(initialSource: src),
                          ),
                        );
                      },
                      icon: const Icon(Icons.search),
                      label: const Text('搜索本书源'),
                    ),
                  OutlinedButton.icon(
                    onPressed: () =>
                        LegadoSourceStore.instance.setActiveSource(null),
                    icon: const Icon(Icons.restore),
                    label: const Text('切回默认书源'),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    }
    if (_loading && _books.isEmpty) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null && _books.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 24, 24, 110),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.cloud_off, size: 44, color: Colors.red.shade400),
              const SizedBox(height: 10),
              Text(
                '书源「${src.bookSourceName}」加载失败（已降级）',
                style: Theme.of(context).textTheme.titleSmall,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 6),
              Text(
                _error!,
                style: Theme.of(context).textTheme.bodySmall,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 10,
                children: [
                  FilledButton.tonal(
                    onPressed: () => _loadChannel(_selectedChannel),
                    child: const Text('重试'),
                  ),
                  OutlinedButton(
                    onPressed: () =>
                        LegadoSourceStore.instance.setActiveSource(null),
                    child: const Text('切回默认书源'),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    }

    return RefreshIndicator(
      onRefresh: () => _loadChannel(_selectedChannel),
      child: ListView.separated(
        controller: _scroll,
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 96),
        // 末尾多一项充当「加载中 / 没有更多」的提示。
        itemCount: _books.length + 1,
        separatorBuilder: (_, _) => const SizedBox(height: 8),
        itemBuilder: (ctx, i) {
          if (i == _books.length) {
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 14),
              child: Center(
                child: _loadingMore
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Text(
                        _hasMore ? '上拉加载更多' : '没有更多了',
                        style: Theme.of(ctx).textTheme.bodySmall,
                      ),
              ),
            );
          }
          final b = _books[i];
          return Card(
            margin: EdgeInsets.zero,
            elevation: 0,
            shape: legadoListCardShape(ctx),
            child: ListTile(
              leading: LegadoCover.of(b, width: 44, height: 60),
              title: Text(b.name, maxLines: 1, overflow: TextOverflow.ellipsis),
              subtitle: Text(
                [
                  if (b.author.isNotEmpty) b.author,
                  if (b.kind.isNotEmpty) b.kind,
                  if (b.lastChapter.isNotEmpty) b.lastChapter,
                ].join(' · '),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: () {
                unawaited(LegadoFanqie.openDetail(ctx, source: src, book: b));
              },
            ),
          );
        },
      ),
    );
  }
}

/// Search page for a specific Legado book source or aggregated search across
/// all enabled Legado sources, displaying explicit degradation notices for any
/// failing/invalid sources.
class LegadoSearchPage extends StatefulWidget {
  const LegadoSearchPage({
    super.key,
    this.initialSource,
    this.initialQuery = '',
    this.searchService,
    this.bookService,
  });

  final LegadoBookSource? initialSource;
  final String initialQuery;
  final AggregatedNovelSearchService? searchService;

  /// 单书源搜索用；测试注入缝，生产走全局单例。
  final LegadoBookService? bookService;

  @override
  State<LegadoSearchPage> createState() => _LegadoSearchPageState();
}

class _LegadoSearchPageState extends State<LegadoSearchPage> {
  late final _ctrl = TextEditingController(text: widget.initialQuery);
  List<AggregatedNovelSearchEntry> _results = const [];
  final List<String> _degradedSources = [];
  AggregatedNovelSearchCancellation? _cancellation;
  int _searchGeneration = 0;
  String _searchedQuery = '';
  bool _exactOnly = false;
  bool _searching = false;
  bool _hasSearched = false;

  /// 单书源搜索是分页的（聚合搜索各自翻页，暂不在这一层做）。
  int _page = 1;
  bool _hasMore = true;
  bool _loadingMore = false;
  final ScrollController _resultsScroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _resultsScroll.addListener(_onResultsScroll);
    if (widget.initialQuery.trim().isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _doSearch());
    }
  }

  @override
  void dispose() {
    _cancellation?.cancel();
    _resultsScroll.removeListener(_onResultsScroll);
    _resultsScroll.dispose();
    _ctrl.dispose();
    super.dispose();
  }

  void _onResultsScroll() {
    if (widget.initialSource == null) return;
    if (!_resultsScroll.hasClients) return;
    final position = _resultsScroll.position;
    if (position.pixels >= position.maxScrollExtent - 320) {
      unawaited(_loadMoreSearch());
    }
  }

  /// 单书源搜索翻页：滚到底部追加下一页。
  Future<void> _loadMoreSearch() async {
    final source = widget.initialSource;
    if (source == null) return;
    if (_searching || _loadingMore || !_hasMore) return;
    if (_searchedQuery.isEmpty) return;
    setState(() => _loadingMore = true);
    final generation = _searchGeneration;
    final next = _page + 1;
    try {
      final books = await (widget.bookService ?? LegadoBookService.instance)
          .search(source, _searchedQuery, page: next)
          .timeout(const Duration(seconds: 15));
      if (!mounted || generation != _searchGeneration) return;
      final seen = {for (final e in _results) e.candidateId};
      final fresh = [
        for (final book in books)
          AggregatedNovelSearchEntry.fromLegado(source: source, book: book),
      ].where((e) => seen.add(e.candidateId)).toList(growable: false);
      setState(() {
        _page = next;
        _results = _sortNovelSearchEntries([
          ..._results,
          ...fresh,
        ], _searchedQuery);
        _hasMore = fresh.isNotEmpty;
        _loadingMore = false;
      });
      if (_hasMore) _autoFillSearch();
    } catch (error) {
      if (!mounted || generation != _searchGeneration) return;
      setState(() {
        _hasMore = false;
        _loadingMore = false;
        _degradedSources.add('翻页失败：$error');
      });
    }
  }

  /// 搜索结果不足一屏时继续补页。
  void _autoFillSearch() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_resultsScroll.hasClients) return;
      if (_resultsScroll.position.maxScrollExtent <= 0 && _hasMore) {
        unawaited(_loadMoreSearch());
      }
    });
  }

  void _onQueryChanged() {
    // Results belong to the committed query, never to the text currently in
    // the field. Invalidate the generation before a provider can complete.
    _cancellation?.cancel();
    _cancellation = null;
    ++_searchGeneration;
    setState(() {
      _searching = false;
      _hasSearched = false;
      _searchedQuery = '';
      _results = const [];
      _degradedSources.clear();
    });
  }

  Future<void> _doSearch() async {
    final kw = _ctrl.text.trim();
    if (kw.isEmpty) return;
    _cancellation?.cancel();
    final cancellation = AggregatedNovelSearchCancellation();
    _cancellation = cancellation;
    final generation = ++_searchGeneration;

    setState(() {
      _searching = true;
      _hasSearched = true;
      _searchedQuery = kw;
      _results = const [];
      _degradedSources.clear();
      _page = 1;
      _hasMore = true;
      _loadingMore = false;
    });

    try {
      final AggregatedNovelSearchResponse response;
      if (widget.initialSource case final source?) {
        if (!source.supportsSearch) {
          throw StateError('未配置搜索规则');
        }
        final books = await (widget.bookService ?? LegadoBookService.instance)
            .search(source, kw)
            .timeout(const Duration(seconds: 15));
        response = AggregatedNovelSearchResponse(
          entries: [
            for (final book in books)
              AggregatedNovelSearchEntry.fromLegado(source: source, book: book),
          ],
          failures: const [],
        );
      } else {
        response =
            await (widget.searchService ?? AggregatedNovelSearchService())
                .search(kw, cancellation: cancellation);
      }

      if (!mounted || generation != _searchGeneration) return;
      setState(() {
        _results = _sortNovelSearchEntries(response.entries, kw);
        _degradedSources.addAll(response.failures.map((failure) => '$failure'));
        _searching = false;
        // 只有单书源搜索支持继续翻页；聚合搜索的结果不是按页来的。
        _hasMore = widget.initialSource != null && response.entries.isNotEmpty;
      });
      if (_hasMore) _autoFillSearch();
    } catch (error) {
      if (!mounted || generation != _searchGeneration) return;
      setState(() {
        _degradedSources.add(
          '${widget.initialSource?.bookSourceName ?? '搜索'}：$error',
        );
        _searching = false;
      });
    }
  }

  void _cancelSearch() {
    if (!_searching) return;
    _cancellation?.cancel();
    ++_searchGeneration;
    setState(() {
      _searching = false;
      _degradedSources.add('已取消当前搜索；已完成的来源结果不会覆盖后续搜索。');
    });
  }

  void _openResult(BuildContext context, AggregatedNovelSearchEntry entry) {
    switch (entry.kind) {
      case AggregatedNovelSourceKind.officialPlugin:
      case AggregatedNovelSourceKind.thirdPartyPlugin:
        final plugin = entry.plugin!;
        final book = entry.pluginBook!;
        Navigator.push(
          context,
          MaterialPageRoute<void>(
            builder: (_) => PluginNovelDetailPage(
              plugin: plugin,
              bookId: book.bookId,
              initialTitle: book.title,
              initialItem: book,
            ),
          ),
        );
        break;
      case AggregatedNovelSourceKind.shuqi:
        final item = entry.mediaItem!;
        Navigator.push(
          context,
          MaterialPageRoute<void>(
            builder: (_) => ShuqiDetailPage(
              bookId: item.id,
              initialTitle: item.title,
              initialCover: item.cover,
            ),
          ),
        );
        break;
      case AggregatedNovelSourceKind.legado:
        unawaited(
          LegadoFanqie.openDetail(
            context,
            source: entry.legadoSource!,
            book: entry.legadoBook!,
          ),
        );
        break;
    }
  }

  MediaItem _shelfItemFor(AggregatedNovelSearchEntry entry) =>
      switch (entry.kind) {
        AggregatedNovelSourceKind.officialPlugin ||
        AggregatedNovelSourceKind.thirdPartyPlugin =>
          entry.pluginBook!.toMediaItem(
            kind: pluginChannelToKind('novel'),
            source: entry.plugin!.id,
          ),
        AggregatedNovelSourceKind.shuqi => entry.mediaItem!,
        AggregatedNovelSourceKind.legado => LegadoReaderBridge.toShelfMediaItem(
          entry.legadoSource!,
          entry.legadoBook!,
        ),
      };

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final visibleResults = _exactOnly
        ? _results
              .where((entry) => entry.exactMatchField(_searchedQuery) != null)
              .toList(growable: false)
        : _results;
    final candidateGroups = groupNovelSearchCandidates(visibleResults);

    return Scaffold(
      backgroundColor: palette.canvas,
      appBar: AppBar(
        backgroundColor: palette.canvas,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
        elevation: 0,
        toolbarHeight: 56,
        leadingWidth: 48,
        leading: IconButton(
          tooltip: '返回',
          onPressed: () => Navigator.maybePop(context),
          icon: Icon(LucideIcons.chevron_left, size: 22, color: palette.ink),
        ),
        titleSpacing: 0,
        title: Container(
          constraints: const BoxConstraints(minHeight: 40),
          margin: const EdgeInsets.only(right: homeGutter),
          decoration: BoxDecoration(
            color: palette.searchBar,
            borderRadius: BorderRadius.circular(20),
          ),
          child: TextField(
            key: const Key('search-input'),
            controller: _ctrl,
            autofocus: widget.initialQuery.trim().isEmpty,
            textInputAction: TextInputAction.search,
            onChanged: (_) => _onQueryChanged(),
            onSubmitted: (_) => _doSearch(),
            style: TextStyle(fontSize: 14, color: palette.ink),
            decoration: InputDecoration(
              isDense: true,
              hintText: widget.initialSource != null
                  ? '在「${widget.initialSource!.bookSourceName}」中搜索'
                  : '多源聚合搜索：书名或作者',
              hintStyle: TextStyle(fontSize: 13.5, color: palette.muted),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 16,
                vertical: 10,
              ),
              border: InputBorder.none,
              enabledBorder: InputBorder.none,
              focusedBorder: InputBorder.none,
              suffixIconConstraints: const BoxConstraints(minWidth: 48),
              suffixIcon: ValueListenableBuilder<TextEditingValue>(
                valueListenable: _ctrl,
                builder: (context, value, _) => Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (value.text.isNotEmpty)
                      IconButton(
                        tooltip: '清空',
                        onPressed: () {
                          _ctrl.clear();
                          _onQueryChanged();
                        },
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints.tightFor(
                          width: 36,
                          height: 36,
                        ),
                        icon: Icon(
                          LucideIcons.x,
                          size: 16,
                          color: palette.muted,
                        ),
                      ),
                    TextButton(
                      onPressed: _searching ? _cancelSearch : _doSearch,
                      style: TextButton.styleFrom(
                        foregroundColor: palette.accentText,
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        minimumSize: const Size(48, 40),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      child: Text(
                        _searching ? '取消' : '搜索',
                        style: const TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
      body: Column(
        children: [
          SwitchListTile.adaptive(
            key: const Key('novel-search-exact-only-mode'),
            contentPadding: const EdgeInsets.symmetric(horizontal: 12),
            dense: true,
            title: const Text('精确模式：仅标题或作者完全匹配'),
            subtitle: const Text('只显示书名或作者与搜索词完全一致的结果'),
            value: _exactOnly,
            onChanged: (enabled) => setState(() => _exactOnly = enabled),
          ),
          if (_searching) const LinearProgressIndicator(),
          if (_degradedSources.isNotEmpty)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.fromLTRB(12, 4, 12, 4),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: Colors.amber.withValues(alpha: 0.15),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: Colors.amber.shade700),
              ),
              child: Text(
                '部分书源失效或不可达（已跳过降级）：\n${_degradedSources.join('\n')}',
                style: const TextStyle(fontSize: 12),
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          Expanded(
            child: candidateGroups.isEmpty
                ? Center(
                    child: Text(
                      !_hasSearched
                          ? (_ctrl.text.trim().isEmpty
                                ? '输入关键词开始搜索多个小说书源'
                                : '搜索词已变化，请重新搜索')
                          : (_searching
                                ? '正在搜索多个书源…'
                                : (_exactOnly
                                      ? '没有标题或作者与搜索词完全一致的结果'
                                      : '未搜索到匹配书籍')),
                    ),
                  )
                : ValueListenableBuilder<int>(
                    valueListenable: ShelfStore.instance.listenable,
                    builder: (context, _, _) => ListView.separated(
                      controller: _resultsScroll,
                      padding: const EdgeInsets.all(12),
                      // 单书源搜索末尾多一项：加载中 / 没有更多。
                      itemCount:
                          candidateGroups.length +
                          (widget.initialSource == null ? 0 : 1),
                      separatorBuilder: (_, _) => const SizedBox(height: 8),
                      itemBuilder: (ctx, i) {
                        if (i == candidateGroups.length) {
                          return Padding(
                            padding: const EdgeInsets.symmetric(vertical: 14),
                            child: Center(
                              child: _loadingMore
                                  ? const SizedBox(
                                      width: 18,
                                      height: 18,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                      ),
                                    )
                                  : Text(
                                      _hasMore ? '上拉加载更多' : '没有更多了',
                                      style: Theme.of(ctx).textTheme.bodySmall,
                                    ),
                            ),
                          );
                        }
                        final group = candidateGroups[i];
                        return Card(
                          margin: EdgeInsets.zero,
                          elevation: 0,
                          shape: legadoListCardShape(context),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  16,
                                  14,
                                  16,
                                  8,
                                ),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      group.title,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: Theme.of(
                                        context,
                                      ).textTheme.titleMedium,
                                    ),
                                    if (group.author.isNotEmpty) ...[
                                      const SizedBox(height: 2),
                                      Text(
                                        group.author,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: Theme.of(
                                          context,
                                        ).textTheme.bodySmall,
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                              for (final entry in group.candidates)
                                _NovelSearchCandidateRow(
                                  entry: entry,
                                  exactField: entry.exactMatchField(
                                    _searchedQuery,
                                  ),
                                  inShelf: ShelfStore.instance.containsItem(
                                    _shelfItemFor(entry),
                                  ),
                                  onTap: () => _openResult(ctx, entry),
                                ),
                            ],
                          ),
                        );
                      },
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

class _NovelSearchCandidateRow extends StatelessWidget {
  const _NovelSearchCandidateRow({
    required this.entry,
    required this.exactField,
    required this.inShelf,
    required this.onTap,
  });

  final AggregatedNovelSearchEntry entry;
  final AggregatedNovelExactMatchField? exactField;
  final bool inShelf;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) => InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (entry.legadoBook case final book?) ...[
              LegadoCover.of(book, width: 44, height: 60),
              const SizedBox(width: 10),
            ],
            Expanded(child: _buildBody(context, constraints)),
          ],
        ),
      ),
    ),
  );

  Widget _buildBody(BuildContext context, BoxConstraints constraints) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Wrap(
        spacing: 6,
        runSpacing: 4,
        children: [
          _NovelSearchSourceBadge(
            text: entry.sourceLabel,
            maxWidth: (constraints.maxWidth - 32) * 0.66,
          ),
          if (exactField case final field?)
            _NovelSearchExactBadge(field: field),
          if (inShelf) const _NovelSearchShelfBadge(),
        ],
      ),
      const SizedBox(height: 4),
      if (entry.category.isNotEmpty || entry.latestChapter.isNotEmpty)
        Text(
          [
            if (entry.category.isNotEmpty) entry.category,
            if (entry.latestChapter.isNotEmpty) entry.latestChapter,
          ].join(' · '),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Theme.of(context).textTheme.bodySmall,
        ),
      Text(
        '来源 ID：${entry.sourceId}  ·  条目 ID：${entry.candidateId}',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: Theme.of(context).textTheme.bodySmall,
      ),
    ],
  );
}

List<AggregatedNovelSearchEntry> _sortNovelSearchEntries(
  List<AggregatedNovelSearchEntry> entries,
  String query,
) {
  final indexed = <(int, AggregatedNovelSearchEntry)>[
    for (var i = 0; i < entries.length; i++) (i, entries[i]),
  ];
  indexed.sort((a, b) {
    final matchRank = a.$2
        .exactMatchRank(query)
        .compareTo(b.$2.exactMatchRank(query));
    if (matchRank != 0) return matchRank;
    return a.$1.compareTo(b.$1);
  });
  return List.unmodifiable(indexed.map((entry) => entry.$2));
}

class _NovelSearchSourceBadge extends StatelessWidget {
  const _NovelSearchSourceBadge({required this.text, required this.maxWidth});

  final String text;
  final double maxWidth;

  @override
  Widget build(BuildContext context) => ConstrainedBox(
    constraints: BoxConstraints(maxWidth: maxWidth),
    child: DecoratedBox(
      key: ValueKey('novel-search-source-${text.hashCode}'),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.secondaryContainer,
        borderRadius: BorderRadius.circular(5),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
        child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
    ),
  );
}

class _NovelSearchExactBadge extends StatelessWidget {
  const _NovelSearchExactBadge({required this.field});

  final AggregatedNovelExactMatchField field;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    key: const ValueKey('novel-search-exact-badge'),
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.primaryContainer,
      borderRadius: BorderRadius.circular(5),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
      child: Text(field.label, style: const TextStyle(fontSize: 10)),
    ),
  );
}

class _NovelSearchShelfBadge extends StatelessWidget {
  const _NovelSearchShelfBadge();

  @override
  Widget build(BuildContext context) => DecoratedBox(
    key: const ValueKey('novel-search-in-shelf-badge'),
    decoration: BoxDecoration(
      color: Theme.of(context).colorScheme.tertiaryContainer,
      borderRadius: BorderRadius.circular(5),
    ),
    child: const Padding(
      padding: EdgeInsets.symmetric(horizontal: 5, vertical: 2),
      child: Text('已在书架', style: TextStyle(fontSize: 10)),
    ),
  );
}

/// Book detail & paginated TOC page for a Legado book, wired directly into
/// main `ReaderPage`, `ShelfStore`, `LibraryStore` history, and chapter cache.
class LegadoBookDetailPage extends StatefulWidget {
  const LegadoBookDetailPage({
    super.key,
    required this.source,
    required this.book,
  });

  final LegadoBookSource source;
  final LegadoBookItem book;

  @override
  State<LegadoBookDetailPage> createState() => _LegadoBookDetailPageState();
}

class _LegadoBookDetailPageState extends State<LegadoBookDetailPage> {
  late LegadoBookItem _book;
  List<LegadoChapterItem> _chapters = const [];
  bool _loading = true;
  bool _inShelf = false;
  bool _openingExport = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _book = widget.book;
    _inShelf = LegadoReaderBridge.isInShelf(widget.source, _book);
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final info = await LegadoBookService.instance.bookInfo(
        widget.source,
        _book,
      );
      final ch = await LegadoBookService.instance.toc(widget.source, info);
      await LegadoReaderBridge.rememberBook(widget.source, info);
      if (!mounted) return;
      setState(() {
        _book = info;
        _chapters = ch;
        _inShelf = LegadoReaderBridge.isInShelf(widget.source, info);
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  Future<void> _toggleShelf() async {
    final added = await LegadoReaderBridge.toggleShelf(widget.source, _book);
    if (!mounted) return;
    setState(() => _inShelf = added);
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(added ? '已加入书架（支持离线重开）' : '已移出书架')));
  }

  Future<void> _openChapter(int index) async {
    await LegadoReaderBridge.openInMainReader(
      context,
      source: widget.source,
      book: _book,
      chapters: _chapters,
      startIndex: index,
    );
    if (mounted) {
      setState(() {
        _inShelf = LegadoReaderBridge.isInShelf(widget.source, _book);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(_book.name)),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null && _chapters.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text('加载详情与目录失败：$_error', textAlign: TextAlign.center),
                    const SizedBox(height: 12),
                    FilledButton.tonal(
                      onPressed: _load,
                      child: const Text('重试'),
                    ),
                  ],
                ),
              ),
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _book.name,
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                      const SizedBox(height: 4),
                      Text(
                        [
                          '书源：${widget.source.bookSourceName}',
                          if (_book.author.isNotEmpty) '作者：${_book.author}',
                          if (_book.kind.isNotEmpty) _book.kind,
                          '共 ${_chapters.length} 章',
                        ].join(' · '),
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                      if (_book.intro.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        Text(
                          _book.intro,
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                      const SizedBox(height: 12),
                      Wrap(
                        spacing: 10,
                        children: [
                          if (_chapters.isNotEmpty)
                            FilledButton.icon(
                              onPressed: () => _openChapter(0),
                              icon: const Icon(Icons.menu_book),
                              label: const Text('开始阅读'),
                            ),
                          OutlinedButton.icon(
                            onPressed: _toggleShelf,
                            icon: Icon(
                              _inShelf ? Icons.bookmark : Icons.bookmark_border,
                            ),
                            label: Text(_inShelf ? '已在书架' : '加入书架'),
                          ),
                          if (_chapters.isNotEmpty)
                            OutlinedButton.icon(
                              key: const Key('detail_action_export'),
                              onPressed: _openingExport
                                  ? null
                                  : () async {
                                      setState(() => _openingExport = true);
                                      try {
                                        await LegadoReaderBridge.rememberBook(
                                          widget.source,
                                          _book,
                                        );
                                        if (!context.mounted) return;
                                        await showBookExportFlow(
                                          context,
                                          item:
                                              LegadoReaderBridge.toShelfMediaItem(
                                                widget.source,
                                                _book,
                                              ),
                                          authorOverride: _book.author,
                                          coverOverride: _book.coverUrl,
                                          initialChapters: [
                                            for (final ch in _chapters)
                                              Chapter(
                                                itemId: ch.chapterId,
                                                title: ch.title,
                                                volumeName: '',
                                              ),
                                          ],
                                        );
                                      } finally {
                                        if (mounted) {
                                          setState(
                                            () => _openingExport = false,
                                          );
                                        }
                                      }
                                    },
                              icon: const Icon(
                                LucideIcons.hard_drive_download,
                                size: 16,
                              ),
                              label: const Text('导出'),
                            ),
                        ],
                      ),
                    ],
                  ),
                ),
                const Divider(height: 1),
                Expanded(
                  child: ListView.builder(
                    itemCount: _chapters.length,
                    itemBuilder: (_, i) {
                      final ch = _chapters[i];
                      return ListTile(
                        dense: true,
                        title: Text(
                          ch.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        onTap: () => _openChapter(i),
                      );
                    },
                  ),
                ),
              ],
            ),
    );
  }
}
