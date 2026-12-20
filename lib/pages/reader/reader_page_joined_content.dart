part of '../reader_page.dart';

extension _ReaderJoinedContent on _ReaderPageState {
  bool get _joined =>
      !_paged &&
      _preferences.textLayoutMode == ReaderTextLayoutMode.horizontal &&
      _preferences.scrollChapterMode == ReaderScrollChapterMode.joined;
  double _joinedScrollRemainder(ReaderLayoutSpec spec) {
    final previous = _chapterLayout;
    final position = _joinedKey.currentState?.position;
    if (!_joined || previous?.spec != spec || position?.index != _index) {
      return 0;
    }
    return position!.scroll - previous!.scrollForTextOffset(_textOffset);
  }

  void _scheduleJoinedAiRefresh() {
    if (!_joined) return;
    if (_nativeEpub) {
      _epubPreparedChapters.clear();
      _epubProjectionLayout = null;
      return;
    }
    _joinedAiRefreshTimer?.cancel();
    _joinedAiRefreshTimer = Timer(const Duration(milliseconds: 250), () {
      if (!mounted) return;
      final state = _joinedKey.currentState;
      if (state != null) unawaited(state.refreshChapters());
    });
  }

  void _jumpScroll(double offset) {
    if (_joined && _joinedKey.currentState != null) {
      _joinedKey.currentState!.jumpToChapterOffset(_index, offset);
    } else if (_scrollController.hasClients) {
      final target = offset.clamp(
        0.0,
        _scrollController.position.maxScrollExtent,
      );
      _scrollController.jumpTo(target);
    }
  }

  Future<JoinedReaderChapter> _loadJoinedChapter(
    int index,
    ReaderLayoutSpec spec,
  ) async {
    final chapter = _chapters[index];
    final ideasFuture = _joinedIdeas(chapter);
    final marksFuture = _joinedMarks(chapter);
    final loaded = await _chapterText(chapter);
    final content = ChapterContent.fromCacheText(loaded.text);
    if (!_nativeEpub && content.withoutLeadingTitle(chapter.title).isEmpty) {
      throw ApiException('正文为空');
    }
    await _replacementStore.load();
    final bookConfig = ReaderStyleStore.instance.book(widget.bookId);
    final storedSnapshot = _replacementStore.snapshot;
    final snapshot = bookConfig.flag('useReplaceRule', true)
        ? storedSnapshot
        : TextReplacementSnapshot(
            enabled: false,
            rules: storedSnapshot.rules,
            revision: storedSnapshot.revision,
          );
    final view = await AiReadingController.instance.viewFor(
      bookId: widget.bookId,
      chapterId: chapter.itemId,
      chapterTitle: chapter.title,
      content: content,
      customSnapshot: snapshot,
      temporaryOriginal: _aiTemporaryOriginal,
      previewSourceStart: index == _index ? _aiPreviewSourceStart : null,
      previewSourceEnd: index == _index ? _aiPreviewSourceEnd : null,
      replacementEngine: widget.replacementEngine,
      replacementContext: _replacementContext,
    );
    final replacement = ReaderContentConfig.transformReplacement(
      view.composition.replacement,
      bookConfig,
    );
    final ideas = await ideasFuture;
    final marks = await marksFuture;
    if (!mounted) throw StateError('Reader disposed');
    final layout = ReaderChapterLayout(
      title: chapter.title,
      content: content,
      replacement: replacement,
      spec: spec,
      inlineImages: _readerSceneImages(chapter.itemId),
      inlineImageHeight: _readerSceneHeight,
      illustrationScope: _illustrationScopeFor(chapter),
      paragraphBubbles: _preferences.showParagraphBubbles
          ? ideas.bubbleCounts
          : const {},
      paragraphBubbleVariants: _preferences.showParagraphBubbles
          ? ideas.bubbleVariants
          : const {},
      underlinedParagraphs: marks.ids,
      paragraphUnderlineColors: {
        for (final entry in marks.paragraphColors.entries)
          entry.key: Color(entry.value),
      },
      defaultParagraphUnderlineColor: _effectivePreset.selectionUnderlineColor,
      bubbleBuilder: (paraIndex, count, variant) => ReaderParagraphBubble(
        count: count,
        metrics: ReaderBubbleMetrics.forFontSize(
          spec.textScaler.scale(spec.bodyStyle.fontSize!),
          variant: variant,
        ),
        preset: _effectivePreset,
        textColor: spec.bodyStyle.color,
        onTap: () => unawaited(
          _showIdeas(
            focusParaIndex: paraIndex,
            sourceChapter: chapter,
            sourceIdeas: ideas,
          ),
        ),
      ),
    );
    return JoinedReaderChapter(
      loaded.text,
      content,
      replacement,
      layout,
      ideas: ideas,
      underlines: marks.ids,
      paragraphUnderlineColors: {
        for (final entry in marks.paragraphColors.entries)
          entry.key: Color(entry.value),
      },
      rangeUnderlines: marks.ranges,
      displayRevision: view.composition.displayRevision,
      sceneRevision: _readerSceneRevision,
      aiView: view,
    );
  }

  Future<ChapterIdeas> _joinedIdeas(Chapter chapter) async {
    if (!_paragraphCommentsEnabled) return ChapterIdeas.empty;
    if (widget.localOnly && !widget.ideasInLocalOnly ||
        widget.ideasLoader == null && widget.chapterCache != null) {
      return ChapterIdeas.empty;
    }
    try {
      return await (widget.ideasLoader ?? _defaultIdeas)(chapter.itemId);
    } catch (_) {
      return ChapterIdeas.empty;
    }
  }

  Future<
    ({
      Set<int> ids,
      Map<int, int> paragraphColors,
      List<ReaderRangeUnderline> ranges,
    })
  >
  _joinedMarks(Chapter chapter) async {
    if (widget.underlineStore == null && !ReaderUnderlineStore.hiveReady) {
      return (
        ids: <int>{},
        paragraphColors: <int, int>{},
        ranges: <ReaderRangeUnderline>[],
      );
    }
    final store = widget.underlineStore ?? ReaderUnderlineStore.instance;
    try {
      final saved = await store.load(widget.bookId, chapter.itemId);
      final ranges = await store.loadRanges(widget.bookId, chapter.itemId);
      return (
        ids: {for (final mark in saved.values) mark.id},
        paragraphColors: {
          for (final mark in saved.values)
            if (mark.color != null) mark.id: mark.color!,
        },
        ranges: ranges,
      );
    } catch (_) {
      return (
        ids: <int>{},
        paragraphColors: <int, int>{},
        ranges: <ReaderRangeUnderline>[],
      );
    }
  }

  void _onJoinedPosition(JoinedReaderPosition position, {int? sourceOffset}) {
    if (!mounted || !_joined || !_progressReady || _changingChapter) return;
    final changed = position.index != _index;
    if (position.index != _index) {
      _resetAutoRead();
      _settleReadTime();
      _pauseListenFollow();
      _closeSelectionBar(clearSelection: true);
      _clearLocationHighlight();
      _replacementCancellation?.cancel();
      AiReadingController.instance.cancelPrefetch();
      final chapter = position.chapter;
      _setState(() {
        _index = position.index;
        ++_loadGeneration;
        _progressPreviewActive = false;
        _pendingChapterPreview = null;
        _chapterPreviewFraction = null;
        _pagePreviewIndex = null;
        _pagePreviewStartPage = null;
        _previewLoadGeneration = null;
        _content = chapter.text;
        _chapterContent = chapter.content;
        _replacement = chapter.replacement;
        _aiView = chapter.aiView;
        _aiRevision = chapter.displayRevision;
        _layoutDisplayRevision = chapter.displayRevision;
        _aiPreviewSourceStart = null;
        _aiPreviewSourceEnd = null;
        _keepChapterEndAnchor = false;
        _chapterLayout = chapter.layout;
        _ideas = chapter.ideas;
        _underlines = chapter.underlines;
        _paragraphUnderlineColors = {
          for (final entry in chapter.paragraphUnderlineColors.entries)
            entry.key: entry.value.toARGB32(),
        };
        _rangeUnderlines = chapter.rangeUnderlines;
        _layoutIdeasRevision = ++_ideasRevision;
        _layoutUnderlineRevision = ++_underlineRevision;
        _layoutSceneRevision = chapter.sceneRevision;
        if (chapter.sceneRevision != _readerSceneRevision) {
          final oldOffset = sourceOffset == null
              ? chapter.layout.textOffsetAtScroll(position.scroll)
              : chapter.layout.displayOffsetForSource(sourceOffset);
          _savedPosition = {
            'chapterId': _chapter.itemId,
            'positionVersion': 2,
            'textOffset': chapter.layout.sourceOffsetForDisplay(oldOffset),
          };
          _needsRestore = true;
          _requestedStartAtEnd = false;
          _progressReady = false;
        }
        _narrationRange = null;
      });
      _saveTimer?.cancel();
    }
    _lastPosition = position.scroll;
    _lastMaxScroll = position.chapter.layout.maxScroll;
    if (_settingsPreviewSourceOffset == null) {
      _textOffset = sourceOffset == null
          ? position.chapter.layout.textOffsetAtScroll(position.scroll)
          : position.chapter.layout.displayOffsetForSource(sourceOffset);
    }
    if (changed && sourceOffset == null) unawaited(_persistProgress());
  }

  Widget _buildJoinedContent(
    ReaderChapterLayout layout,
    ReaderSelectionScope scope,
  ) {
    final adjacentScopes = <ReaderChapterLayout, ReaderSelectionScope>{};
    return ReaderJoinedScroll(
      key: _joinedKey,
      controller: _scrollController,
      index: _index,
      chapter: JoinedReaderChapter(
        _content,
        _chapterContent,
        _replacement,
        layout,
        ideas: _ideas,
        underlines: _underlines,
        paragraphUnderlineColors: {
          for (final entry in _paragraphUnderlineColors.entries)
            entry.key: Color(entry.value),
        },
        rangeUnderlines: _rangeUnderlines,
        displayRevision: _aiRevision,
        sceneRevision: _layoutSceneRevision,
        aiView: _currentAiView,
      ),
      chapterCount: _chapters.length,
      showParagraphBubbles: _preferences.showParagraphBubbles,
      loader: _loadJoinedChapter,
      onChapterComments: (index, chapter) => unawaited(
        _showIdeas(
          focusParaIndex: chapter.ideas.paragraphs.last.paraIndex,
          sourceChapter: _chapters[index],
          sourceIdeas: chapter.ideas,
        ),
      ),
      onPosition: _onJoinedPosition,
      onDragStart: () {
        _closeSelectionBar(clearSelection: true);
        _hideControlsOnDrag();
      },
      blockBuilder: (index, chapterLayout, block) {
        final active = index == _index;
        return ReaderBlockContent(
          block: block,
          spec: chapterLayout.spec,
          imageProviderFactory: widget.imageProviderFactory,
          // Adjacent chapters need dialogue marks too, but must not register
          // their paragraph indices in the active chapter's selection map.
          selectionScope: active
              ? scope
              : _preferences.dialogueHighlight
              ? adjacentScopes.putIfAbsent(
                  chapterLayout,
                  () => _marksScopeFor(
                    _effectivePreset,
                    chapterLayout,
                    active: false,
                  ),
                )
              : null,
          selection: active ? _paintedSelection : null,
          rangeUnderlines: active ? _displayRangeUnderlines : const [],
          narrationRange: active ? _narrationRange : null,
          onParagraphLongPress: (block, global) {
            if (!active) {
              final state = _joinedKey.currentState;
              final chapter = state?.chapterAt(index);
              if (state == null || chapter == null) return;
              _onJoinedPosition(
                JoinedReaderPosition(
                  index,
                  chapter,
                  (_scrollController.offset - state.chapterStart(index)).clamp(
                    0,
                    double.infinity,
                  ),
                  state.chapterStart(index),
                ),
              );
              if (_index != index) return;
            }
            unawaited(_onParagraphLongPress(block, global));
          },
          onParagraphLongPressMoveUpdate: active
              ? _onParagraphLongPressMoveUpdate
              : null,
          onParagraphLongPressEnd: active ? _onParagraphLongPressEnd : null,
        );
      },
    );
  }
}
