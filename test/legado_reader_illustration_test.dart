import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/chapter_text_formatter.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_reader_bridge.dart';
import 'package:fqapp/widgets/legado/legado_image_provider.dart';

LegadoChapterContent _content(
  String html, {
  List<String> paragraphs = const ['第一段', '第二段'],
  List<String> htmlLines = const [],
  List<int> paragraphIndexes = const [],
}) => LegadoChapterContent(
  title: '第1章',
  paragraphs: paragraphs,
  rawText: paragraphs.join('\n\n'),
  html: html,
  htmlLines: htmlLines,
  paragraphIndexes: paragraphIndexes,
);

void main() {
  const base = 'https://www.src-a.example/222/100.html';

  test('图文混排按原文顺序解析成段落 + 插图', () {
    final markup = LegadoReaderBridge.illustratedMarkup(
      _content('<p>第一段</p><img src="/files/a.jpg" alt="图"><p>第二段</p>'),
      baseUrl: base,
    );
    final parsed = parseChapterContent(markup, baseUrl: base);
    final kinds = parsed.blocks.map((b) => b.runtimeType.toString()).toList();
    expect(kinds, ['ChapterParagraph', 'ChapterImage', 'ChapterParagraph']);
    expect(
      (parsed.blocks[1] as ChapterImage).url,
      'https://www.src-a.example/files/a.jpg',
    );
    expect((parsed.blocks[1] as ChapterImage).alt, '图');
  });

  test('纯文本章节仍走段落号标记（段评不丢）', () {
    final markup = LegadoReaderBridge.illustratedMarkup(
      _content('<div>第一段</div><div>第二段</div>'),
      baseUrl: base,
    );
    expect(markup.contains('idx="1"'), isTrue);
    final parsed = parseChapterContent(markup, baseUrl: base);
    expect(parsed.blocks.whereType<ChapterImage>(), isEmpty);
    expect((parsed.blocks.first as ChapterParagraph).paraIndex, 1);
  });

  test('图片不占段评段落号，文字段 1..N 连续', () {
    final markup = LegadoReaderBridge.illustratedMarkup(
      _content('<p>第一段</p><img src="/files/a.jpg"><p>第二段</p><p>第三段</p>'),
      baseUrl: base,
    );
    expect(RegExp('idx="').allMatches(markup).length, 3);
    expect(markup.indexOf('idx="1"') < markup.indexOf('<img'), isTrue);
    expect(markup.indexOf('<img') < markup.indexOf('idx="2"'), isTrue);

    final parsed = parseChapterContent(markup, baseUrl: base);
    final paragraphs = parsed.blocks.whereType<ChapterParagraph>().toList();
    expect(paragraphs.map((p) => p.paraIndex), [1, 2, 3]);
    expect(paragraphs.map((p) => p.text), ['第一段', '第二段', '第三段']);
    expect(parsed.blocks.whereType<ChapterImage>().length, 1);
  });

  test('段落号按书源原始行算：空行、纯图行都占号', () {
    // 第 1 行文字、第 2 行纯图、第 3 行空段（零宽空格占位）、第 4 行文字。
    // 站方 data-passage-index 是 0/1/2/3，段评会是第 1/2/4 段；过滤掉第 2、3
    // 行就会让第 4 段变成第 2 段，段评整体错位。
    final markup = LegadoReaderBridge.illustratedMarkup(
      _content(
        '第一段\n<img src="/files/a.jpg">\n\u200b\n第二段',
        paragraphs: const ['第一段', '<img src="/files/a.jpg">', '\u200b', '第二段'],
        htmlLines: const ['第一段', '<img src="/files/a.jpg">', '\u200b', '第二段'],
        paragraphIndexes: const [1, 2, 3, 4],
      ),
      baseUrl: base,
    );
    final parsed = parseChapterContent(markup, baseUrl: base);
    final paragraphs = parsed.blocks.whereType<ChapterParagraph>().toList();
    // 纯图行解析成 ChapterImage、零宽空格行渲染为空段，它们的行号照样占掉，
    // 文字段不能顺延补位，否则后面所有段评整体前移。
    expect(paragraphs.map((p) => p.paraIndex), [1, 4]);
    expect(paragraphs.first.text, '第一段');
    expect(paragraphs.last.text, '第二段');
    expect(parsed.blocks.whereType<ChapterImage>().length, 1);
  });

  test('独占一行的图片继承该行段落号，可与图片段的段评对上', () {
    final markup = LegadoReaderBridge.illustratedMarkup(
      _content(
        '文字段\n<img src="/files/a.jpg">\n尾段',
        paragraphs: const ['文字段', '<img src="/files/a.jpg">', '尾段'],
        htmlLines: const ['文字段', '<img src="/files/a.jpg">', '尾段'],
        paragraphIndexes: const [1, 2, 3],
      ),
      baseUrl: base,
    );
    final parsed = parseChapterContent(markup, baseUrl: base);
    final image = parsed.blocks.whereType<ChapterImage>().single;
    expect(image.paraIndex, 2);
  });

  test('图片与文字同一行时段落号归文字，不重复挂两处', () {
    final parsed = parseChapterContent(
      '<p idx="7">看图<img src="https://x.com/a.jpg">好图</p>',
      baseUrl: base,
    );
    expect(parsed.blocks.whereType<ChapterImage>().single.paraIndex, isNull);
    // 图片把同一行的文字切成两段，段落号只落在靠前那一段，绝不重复挂。
    final paragraphs = parsed.blocks.whereType<ChapterParagraph>().toList();
    expect(paragraphs.first.paraIndex, 7);
    expect(paragraphs.skip(1).every((p) => p.paraIndex == null), isTrue);
  });

  test('图片自带的请求头经 fragment 透传给 LegadoImageProvider', () {
    const raw = 'https://cdn.x.com/a.jpg,{"headers":{"Referer":"example.test"}}';
    final markup = LegadoReaderBridge.illustratedMarkup(
      _content('<img src=\'$raw\'>'),
      baseUrl: base,
    );
    final parsed = parseChapterContent(markup, baseUrl: base);
    final image = parsed.blocks.whereType<ChapterImage>().single;
    expect(image.url.startsWith('https://cdn.x.com/a.jpg#fqH='), isTrue);

    final provider = LegadoReaderBridge.imageProviderFor(
      image,
      sourceUrl: 'https://www.src-a-old.example##V2',
    ) as LegadoImageProvider;
    expect(provider.url, 'https://cdn.x.com/a.jpg');
    expect(provider.headers['Referer'], 'example.test');
    expect(
      base64Url.encode(utf8.encode(jsonEncode({'Referer': 'example.test'}))),
      image.url.split('#fqH=').last,
    );
  });

  test('data: 图片与坏地址不生成图片块', () {
    final markup = LegadoReaderBridge.illustratedMarkup(
      _content('<p>正文</p><img src="data:image/png;base64,AAA">'),
      baseUrl: base,
    );
    final parsed = parseChapterContent(markup, baseUrl: base);
    expect(parsed.blocks.whereType<ChapterImage>(), isEmpty);
    expect(parsed.blocks.whereType<ChapterParagraph>().length, 1);
  });
}
