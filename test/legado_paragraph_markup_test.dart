import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/book_comment.dart';
import 'package:fqapp/models/chapter_ideas.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/pages/reader_page.dart';
import 'package:fqapp/services/chapter_text_formatter.dart';
import 'package:fqapp/services/legado_reader_bridge.dart';
import 'package:fqapp/widgets/reader/reader_bubble.dart';

import 'support/fakes.dart';

/// 书源正文是纯文本；段评靠 `<p idx="N">` 的段落号定位。没有段落号时
/// 阅读器里只剩「本章评论」入口，正文里一个气泡都没有。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('paragraphMarkup', () {
    test('numbers paragraphs from 1 so they line up with ruleReview', () {
      final markup = LegadoReaderBridge.paragraphMarkup(
        const ['第一段。', '第二段。', '第三段。'],
      );
      expect(markup, contains('<p idx="1">第一段。</p>'));
      expect(markup, contains('<p idx="3">第三段。</p>'));
    });

    test('keeps stray angle brackets as text instead of markup', () {
      final markup = LegadoReaderBridge.paragraphMarkup(
        const ['a < b & c > d'],
      );
      expect(markup, contains('a &lt; b &amp; c &gt; d'));
      final blocks = parseChapterContent(markup).blocks;
      expect(blocks, hasLength(1));
      expect((blocks.single as ChapterParagraph).paraIndex, 1);
      expect(blocks.single.readerText, 'a < b & c > d');
    });

    test('falls back to raw text when the source gives no paragraphs', () {
      expect(
        LegadoReaderBridge.paragraphMarkup(const [], fallback: '原文'),
        '原文',
      );
    });
  });

  group('withParagraphOrdinals', () {
    test('numbers plain-text paragraphs from 1', () {
      final ordered = withParagraphOrdinals(
        parseChapterContent('第一段。\n\n第二段。'),
      );
      final paragraphs = ordered.blocks.whereType<ChapterParagraph>().toList();
      expect(paragraphs.map((p) => p.paraIndex), [1, 2]);
    });

    test('keeps upstream ids when the markup already has them', () {
      final ordered = withParagraphOrdinals(
        parseChapterContent('<p idx="0">第一段。</p><p idx="7">第二段。</p>'),
      );
      final paragraphs = ordered.blocks.whereType<ChapterParagraph>().toList();
      expect(paragraphs.map((p) => p.paraIndex), [0, 7]);
    });
  });

  testWidgets('draws a paragraph bubble for every paragraph with ideas', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      'reader_show_paragraph_bubbles': true,
    });
    await tester.binding.setSurfaceSize(const Size(400, 1600));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    // 书源正文就是这种纯文本：没有任何段落号，靠阅读器补段序对齐段评。
    const plainText = '第一段话。\n\n第二段话。\n\n第三段话。';
    final ideas = ChapterIdeas(
      paragraphs: const [
        ParagraphIdeas(paraIndex: 1, count: 12),
        ParagraphIdeas(paraIndex: 3, count: 4),
      ],
    );

    await pumpReaderWidget(
      tester,
      MaterialApp(
        home: ReaderPage(
          bookId: 'legado:book',
          title: '书源书',
          chapters: [
            Chapter(itemId: 'c1', title: '第一章', volumeName: '正文'),
          ],
          startIndex: 0,
          localOnly: true,
          ideasInLocalOnly: true,
          readerStore: MemoryReaderStore(),
          chapterLoader: (_) async => plainText,
          ideasLoader: (_) async => ideas,
          commentResolver: (_, _, _) async => const BookCommentPage(),
        ),
      ),
    );
    await pumpReaderAndSettle(tester);

    expect(find.byType(ReaderParagraphBubble), findsNWidgets(2));
    expect(find.text('12'), findsOneWidget);
    expect(find.text('4'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}