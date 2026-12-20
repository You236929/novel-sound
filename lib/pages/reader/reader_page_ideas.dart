part of '../reader_page.dart';

/// Per-reader-page first-page cache for a paragraph's comments.
final Expando<Map<String, BookCommentPage>> _readerParagraphPages =
    Expando<Map<String, BookCommentPage>>('readerParagraphPages');

/// Paragraph ideas (段评) loading and the ideas sheet.
extension _ReaderPageIdeas on _ReaderPageState {
  /// The 段评 switch reuses [ReaderPreferences.showParagraphBubbles]. When it is
  /// off the reader skips everything 段评 feeds: loading, neighbour prefetch,
  /// the ideas-driven re-measure and the 段评 sheet itself.
  bool get _paragraphCommentsEnabled => _preferences.showParagraphBubbles;

  /// Whether this book can load paragraph ideas at all (the same guards as
  /// [_loadIdeas]). Used to keep the toolbar toggle reachable while it is off.
  bool get _paragraphCommentsAvailable {
    // 书源（Legado）书走 `localOnly: true`（不碰番茄后端），段评由调用方
    // 用书源规则提供并显式开 `ideasInLocalOnly`：这类书要显示开关，
    // 否则书源书永远拿不到段评的开关入口。
    if (widget.localOnly && !widget.ideasInLocalOnly) return false;
    final loader = widget.ideasLoader;
    if (loader == null) {
      if (widget.localOnly) return false;
      if (!_usesCore) return false;
      if (widget.chapterCache != null) return false;
    }
    return true;
  }

  /// Upstream per-book comment switch (`comment/user_config/get`).
  ///
  /// The official client hides the 段评 entry when `show` is false; core
  /// exposes the same call as `/api/v1/comments/config`. Cached once per book
  /// so chapter turns do not re-ask; failures fall back to visible.
  Future<bool> _commentsAllowedByServer() async {
    if (!_usesCore) return true;
    final bookId = widget.bookId;
    if (_commentConfigBookId == bookId) return _commentConfigShow;
    final config = await ApiClient.instance.commentUserConfig(bookId);
    if (!mounted) return config.show;
    _commentConfigBookId = bookId;
    _commentConfigShow = config.show;
    return config.show;
  }

  /// Loads the chapter's paragraph ideas. Decoration only: a failure leaves the
  /// reader fully usable with the段评 action hidden.
  Future<void> _loadIdeas(Chapter chapter, int generation) async {
    if (!_paragraphCommentsEnabled) return;
    // 书源书同样走 `localOnly: true`（不碰番茄的联网动作），但段评数据由
    // 调用方从书源规则取（Legado 的 `ruleReview`）：这类调用方显式开
    // `ideasInLocalOnly`，其余 localOnly 入口仍旧一条请求都不发。
    if (widget.localOnly && !widget.ideasInLocalOnly) return;
    final loader = widget.ideasLoader;
    if (loader == null && !_usesCore) {
      return;
    }
    if (loader == null && widget.chapterCache != null) {
      // An injected cache means the caller drives its own data; do not reach
      // for the network behind its back.
      return;
    }
    // Only the production path asks the server for the switch; an injected
    // loader is authoritative and must not pay an extra round trip.
    if (loader == null && !await _commentsAllowedByServer()) return;
    if (!mounted || generation != _loadGeneration) return;
    try {
      final ideas = await (loader ?? _defaultIdeas)(chapter.itemId);
      if (!mounted || generation != _loadGeneration) return;
      if (!_paragraphCommentsEnabled) return;
      if (chapter.itemId != _chapters[_index].itemId) return;
      final cacheKey = '${widget.bookId}\u0000${chapter.itemId}';
      final previous = _ideasCache[cacheKey];
      final unchanged =
          previous?.version == chapter.version &&
          _sameChapterIdeas(previous!.ideas, ideas);
      if (unchanged) return;
      _ideasCache[cacheKey] = (version: chapter.version, ideas: ideas);
      while (_ideasCache.length > 12) {
        _ideasCache.remove(_ideasCache.keys.first);
      }
      if (_chapterTurnRequest != null) {
        // A boundary animation is mid-flight. Re-measuring the layout now
        // would swallow it; the result is applied when the turn completes.
        _pendingTurnIdeas = ideas;
        return;
      }
      _setState(() {
        _ideas = ideas;
        ++_ideasRevision;
      });
      // Note: Old image-aware caches can still lack paragraph ids. Refresh
      // only when ideas need them; never fabricate ids from display order.
      // .agents/notes/implemented/feature/2026-09-11-reader-paragraph-bubble.md
      if (!_chapterContent.paragraphIdsChecked &&
          ideas.paragraphs.any((paragraph) => paragraph.showsBubble)) {
        unawaited(_refreshCachedChapter(chapter));
      }
    } catch (_) {
      // Keep the section hidden rather than surfacing a failure. Catches Error
      // as well as Exception: ideas are decoration, not a page-level failure.
    }
  }

  /// Flips the 段评 switch from the toolbar. Turning it off drops the loaded
  /// ideas (and their cache) so nothing 段评-driven stays on screen; turning it
  /// back on fetches the current chapter's ideas again.
  void _toggleParagraphComments() {
    _previewPreferences(
      _preferences.copyWith(
        showParagraphBubbles: !_preferences.showParagraphBubbles,
      ),
    );
    unawaited(_savePreferences());
  }

  /// The in-text paragraph-comment bubble, built during layout so it can be
  /// measured as a placeholder at the end of the paragraph.
  ///
  /// Note: 气泡的门槛与几何规格取自官方客户端 — 见
  /// .agents/notes/implemented/feature/2026-09-11-reader-paragraph-bubble.md
  Widget _buildParagraphBubble(
    int paraIndex,
    int count,
    ParagraphBubbleVariant variant, {
    Chapter? sourceChapter,
    ChapterIdeas? sourceIdeas,
  }) => ReaderParagraphBubble(
    count: count,
    metrics: ReaderBubbleMetrics.forFontSize(
      MediaQuery.textScalerOf(context).scale(_preferences.fontSize),
      variant: variant,
    ),
    preset: _effectivePreset,
    textColor: _displayPreferences.effectiveTextColor,
    onTap: () => unawaited(
      _showIdeas(
        focusParaIndex: paraIndex,
        sourceChapter: sourceChapter,
        sourceIdeas: sourceIdeas,
      ),
    ),
  );

  /// Resting height for the 段评 panel, as a fraction of the space it is given.
  ///
  /// Mirrors 官方 `ParaCommentDialogConfig.init_view_height_percent` together
  /// with `above_comment_px`: when the opening touch point is known, the panel
  /// tops out just below that paragraph's rect so the text being discussed
  /// stays on screen. Without an anchor the screenshot-measured 0.69 stands.
  double _ideasPanelFactor(Offset? anchor) {
    const fallback = 0.69;
    if (anchor == null) return fallback;
    // 段落矩形来自选区几何注册表：同一份 box/painter，paged 模式下只算本页可见的那段。
    final rect = _marksScope?.geometry.blockRectAt(anchor);
    if (rect == null) return fallback;
    final viewport = MediaQuery.sizeOf(context).height;
    if (viewport <= 0) return fallback;
    return (1 - (rect.bottom + 8) / viewport).clamp(0.45, 0.94);
  }

  /// Whether [paraIndex] carries any ideas at all.
  ///
  /// Deliberately looser than [ParagraphIdeas.showsBubble]: the long-press
  /// entry exists precisely for paragraphs whose in-text bubble the reader is
  /// not drawing (gated channel, lite mode, title) but which still have
  /// comments to read.
  bool _paragraphHasIdeas(int paraIndex) {
    if (!_paragraphCommentsEnabled) return false;
    for (final paragraph in _ideas.paragraphs) {
      if (paragraph.paraIndex == paraIndex) return paragraph.hasIdeas;
    }
    return false;
  }

  Future<void> _showIdeas({
    int? focusParaIndex,
    Chapter? sourceChapter,
    ChapterIdeas? sourceIdeas,
    Offset? anchor,
  }) async {
    final ideaSnapshot = sourceIdeas ?? _ideas;
    if (!_paragraphCommentsEnabled || ideaSnapshot.isEmpty) return;
    // 官方 `above_comment_px`: keep the paragraph under discussion visible above
    // the list. Only the long-press entry knows where it pressed; the bubble
    // entry keeps the screenshot-matched resting height.
    final initialFactor = _ideasPanelFactor(anchor);
    _setControlsVisible(false);
    final chapter = sourceChapter ?? _chapters[_index];
    final ideaVersion = chapter.version.isEmpty
        ? ideaSnapshot.itemVersion
        : chapter.version;
    final replyLoader = _ideasReplyLoader(
      chapter,
      paraIndex: focusParaIndex,
      itemVersion: ideaVersion,
    );
    // First-page cache per reader page. Reopening the sheet (or folding a
    // bubble again) used to refetch the same first page every time; keeping it
    // here makes reopen instant while pagination still hits the network.
    final paragraphPages = _readerParagraphPages[this] ??=
        <String, BookCommentPage>{};
    // Keep immersive on while the sheet is open (#57): the sheet pushes a
    // route, which would otherwise release the system bars. The flag is
    // read by [_syncSystemBars] when the route change lands.
    _ideasSheetOpen = true;
    try {
      await showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        showDragHandle: false,
        // 官方 bottombar/t.java 把面板根 View 设为 readerConfig.getBackgroundColor()：
        // 段评面板与阅读页同色，羊皮纸/护眼绿/雾蓝/墨水屏下都成立。
        backgroundColor: _effectivePreset.sheetColor,
        // E-ink (#57): a dimmed scrim forces a full-screen gray wash and
        // ghosts on e-ink. Transparent keeps the page readable behind the
        // sheet; tapping outside still dismisses it.
        barrierColor: einkModeNotifier.value
            ? Colors.transparent
            : Colors.black.withValues(alpha: 0.4),
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(12)),
        ),
        clipBehavior: Clip.antiAlias,
        builder: (context) {
          final route = ModalRoute.of(context);
          if (route != null) _trackAutoReadPanelRoute(route);
          return RawSystemInsets(
            child: ReaderIdeasPanel(
              // Match the supplied official screenshot, keeping the paragraph visible
              // above the comments (`init_view_height_percent` / `enable_expand`).
              // Note: 2026-09-11-reader-paragraph-bubble.md,
              // E:\aaa\fq\段评_反编译\README.md §2.
              initialFactor: initialFactor,
              handleColor: _effectivePreset.isDark
                  ? _effectivePreset.mutedTextColor.withValues(alpha: 0.5)
                  : Colors.black.withValues(alpha: 0.18),
              child: ReaderIdeasSheet(
                ideas: ideaSnapshot,
                preset: _effectivePreset,
                // Each bubble opens only that paragraph's comments.
                initialParaIndex: focusParaIndex,
                hideImages: _preferences.hideParagraphCommentImagesFor(
                  _effectivePreset,
                ),
                onHideImagesChanged: (hide) {
                  _previewPreferences(
                    _preferences.copyWith(
                      paragraphCommentImageMode: hide
                          ? ReaderParagraphCommentImageMode.hide
                          : ReaderParagraphCommentImageMode.show,
                    ),
                  );
                  unawaited(_savePreferences());
                },
                loadComments: (paragraph, cursor) async {
                  final firstPage = cursor == null || cursor.isEmpty;
                  final key =
                      '${_shelfEntry.id}\u0000${chapter.itemId}\u0000$ideaVersion'
                      '\u0000${paragraph.paraIndex}\u0000'
                      '${_preferences.paragraphCommentCount}';
                  if (firstPage) {
                    final cached = paragraphPages[key];
                    if (cached != null) return cached;
                  }
                  final resolver = widget.commentResolver;
                  final page = resolver != null
                      ? await resolver(chapter.itemId, paragraph, cursor)
                      : await _defaultComments(
                          chapter,
                          paragraph,
                          ideaSnapshot.itemVersion,
                          cursor,
                        );
                  // Never cache an empty first page: an upstream hiccup must not
                  // masquerade as "this paragraph has no comments" on reopen.
                  if (firstPage && page.comments.isNotEmpty) {
                    paragraphPages[key] = page;
                    while (paragraphPages.length > 48) {
                      paragraphPages.remove(paragraphPages.keys.first);
                    }
                  }
                  return page;
                },
                // 回复按需展开（issue #95）。与段评正文同一套「注入即离线」
                // 约定：调用方自己提供数据时不接网络，也就不给可点的回复入口。
                pagedReplyLoader: replyLoader,
                authorId: widget.bookDetail?.author.id ?? '',
                loadAuthorId: replyLoader == null
                    ? null
                    : () async => (await _loadReaderBookDetail()).author.id,
              ),
            ),
          );
        },
      );
    } finally {
      // The sheet is gone. Release the immersive hold here only if this
      // route is already current again; otherwise didChangeDependencies
      // releases it once the route regains current status (#57). The
      // sheet route stays present until its close animation ends, so an
      // unconditional release here would sync "not immersive" before
      // that notification lands and flash the status bar for a frame.
      // Guard mounted: if the reader was disposed while the sheet was
      // open, dispose already closed the device session and no stale
      // call may follow it.
      if (mounted && _routeCurrent) {
        _ideasSheetOpen = false;
        _syncSystemBars();
      }
      // 墨水屏：段评面板关闭后刷一次，清掉面板残影。
      _maybeEinkRefresh();
    }
  }

  /// Default idea fetch and comment resolution; see [ReaderPage.ideasLoader].
  Future<ChapterIdeas> _defaultIdeas(String itemId) =>
      ApiClient.instance.chapterIdeas(itemId);

  /// Loads one paragraph's comments.
  ///
  /// Note: the upstream wants `server_channel=38` here, not the 43 the official
  /// presenter assigns, and it needs the chapter version — see
  /// .agents/notes/implemented/feature/2026-09-11-reader-paragraph-bubble.md
  Future<BookCommentPage> _defaultComments(
    Chapter chapter,
    ParagraphIdeas paragraph,
    String ideaVersion,
    String? cursor,
  ) async {
    final version = chapter.version.isNotEmpty ? chapter.version : ideaVersion;
    return ApiClient.instance.paragraphComments(
      _shelfEntry.id,
      chapter.itemId,
      itemVersion: version,
      paraIndex: paragraph.paraIndex,
      count: _preferences.paragraphCommentCount,
      cursor: cursor,
    );
  }

  /// Loads one comment's replies for the paragraph sheet.
  ///
  /// Null when the caller injected its own comment data or when a chapter
  /// cache was injected (both mark an offline caller), which keeps the reply
  /// counter a plain read-only number for them.
  Future<CommentReplyPage> Function(BookComment, String?)? _ideasReplyLoader(
    Chapter chapter, {
    required int? paraIndex,
    required String itemVersion,
  }) {
    final injectedReplies = widget.replyResolver;
    if (injectedReplies != null) {
      final paragraph = paraIndex == null
          ? null
          : _ideas.forParagraph(paraIndex);
      return (comment, cursor) => injectedReplies(
        chapter.itemId,
        paragraph,
        comment,
        cursor,
      );
    }
    if (widget.commentResolver != null ||
        widget.ideasLoader != null ||
        widget.chapterCache != null) {
      return null;
    }
    if (!_usesCore || _shelfEntry.id.isEmpty) return null;
    return (comment, cursor) => ApiClient.instance.paragraphCommentReplies(
      _shelfEntry.id,
      chapter.itemId,
      comment,
      count: _preferences.commentReplyBatchCount,
      cursor: cursor,
      paraIndex: paraIndex,
      itemVersion: itemVersion,
    );
  }
}

/// Full data comparison, not just bubble counts. The same number of comments
/// can move to a different paragraph (or change ids/content) while the bubble
/// decoration stays identical; that still has to refresh the sheet data.
bool _sameChapterIdeas(ChapterIdeas a, ChapterIdeas b) {
  if (identical(a, b)) return true;
  if (a.itemVersion != b.itemVersion ||
      a.paragraphs.length != b.paragraphs.length) {
    return false;
  }
  for (var i = 0; i < a.paragraphs.length; i++) {
    final left = a.paragraphs[i];
    final right = b.paragraphs[i];
    if (left.paraIndex != right.paraIndex ||
        left.count != right.count ||
        left.userCount != right.userCount ||
        left.isAuthor != right.isAuthor ||
        !listEquals(left.commentIds, right.commentIds) ||
        !mapEquals(left.channelCounts, right.channelCounts)) {
      return false;
    }
  }
  return true;
}
