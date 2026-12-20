import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 段评（Legado 原生 `ruleReview`）：
/// 摘要 → `reviewSummaryUrl` + `summaryListRule`/`summaryParagraphIndexRule`/
/// `summaryCountRule`/`summaryParagraphDataRule`；
/// 详情 → `reviewDetailUrl` + `detail*Rule`；
/// 回复 → `reviewQuoteUrl` + `reply*Rule`。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const reviewRule = LegadoReviewRule(
    enabled: true,
    reviewSummaryUrl: '@js:"https://dp.example.test/summary/" + chapter.index',
    summaryListRule: r'$.items[*]',
    summaryParagraphIndexRule: r'$.i',
    summaryCountRule: r'$.c',
    summaryParagraphDataRule: r'$.d',
    reviewDetailUrl: 'https://dp.example.test/detail/{{paraData}}',
    reviewDetailNextPageUrl: r'$.next',
    detailListRule: r'$.list[*]',
    detailIdRule: r'$.id',
    detailNameRule: r'$.name',
    detailAvatarRule: r'$.avatar',
    detailBadgeRule: r'$.badge',
    detailContentRule: r'$.content',
    reviewQuoteUrl: 'https://dp.example.test/reply/{{reviewId}}/{{page}}',
    replyListRule: r'$.list[*]',
    replyIdRule: r'$.id',
    replyNameRule: r'$.name',
    replyAvatarRule: r'$.avatar',
    replyBadgeRule: r'$.badge',
    replyContentRule: r'$.content',
  );

  const source = LegadoBookSource(
    bookSourceUrl: 'https://dp.example.test',
    bookSourceName: '段评源',
    enabledCookieJar: false,
    ruleContent: LegadoContentRule(content: '#body@html'),
    ruleReview: reviewRule,
  );

  const noSummarySource = LegadoBookSource(
    bookSourceUrl: 'https://dp-none.example.test',
    bookSourceName: '没配段评的源',
    enabledCookieJar: false,
    ruleReview: LegadoReviewRule(enabled: true),
  );

  const book = LegadoBookItem(
    sourceUrl: 'https://dp.example.test',
    sourceName: '段评源',
    bookUrl: 'https://dp.example.test/book/1',
    name: '示例书',
  );

  const chapter = LegadoChapterItem(
    index: 0,
    title: '第一章',
    url: 'https://dp.example.test/ch/1',
  );

  late List<String> requested;

  LegadoBookService serviceWith(MockClientHandler handler) {
    requested = <String>[];
    return LegadoBookService(
      client: MockClient((request) async {
        requested.add(request.url.toString());
        return handler(request);
      }),
    );
  }

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });

  // MockClient 的 `Response(String)` 走 latin1，中文会报 invalid characters，
  // 统一改成 UTF-8 字节。
  http.Response jsonRes(Object body) => http.Response.bytes(
    utf8.encode(jsonEncode(body)),
    200,
    headers: {'content-type': 'application/json; charset=utf-8'},
  );

  MockClientHandler happyPath() => (request) async {
    final path = request.url.path;
    if (path.startsWith('/summary/')) {
      // 第 3 段落评论数为 0：不该出气泡，也不该进摘要。
      return jsonRes({
        'items': [
            {'i': 2, 'c': 5, 'd': 'floor-2'},
            {'i': 1, 'c': 3, 'd': 'floor-1'},
            {'i': 3, 'c': 0, 'd': 'floor-3'},
          ],
        });
    }
    if (path.startsWith('/detail/')) {
      return jsonRes({
        'next': '',
        'list': [
            {
              'id': 'c1',
              'name': '小明',
              'avatar': 'https://img.example.test/a.png',
              'badge': '❤ 12',
              'content': jsonEncode({
                'text': '第一段的评论',
                'time': '3小时前',
                'likeCount': 12,
                'replyCount': 2,
              }),
            },
            {
              'id': 'c2',
              'name': '小红',
              'avatar': '',
              'badge': '',
              'content': '纯文本评论',
            },
          ],
        });
    }
    if (path.startsWith('/reply/')) {
      return jsonRes({
        'list': [
            {
              'id': 'r1',
              'name': '路人甲',
              'avatar': '',
              'badge': '❤ 1',
              'content': jsonEncode({
                'text': '回复内容',
                'replyToName': '小明',
                'likeCount': 1,
              }),
            },
          ],
        });
    }
    return http.Response('not found', 404);
  };

  test('摘要：按段落序号给评论数，0 条的段落被丢掉', () async {
    final svc = serviceWith(happyPath());
    final ideas = await svc.reviewIdeas(source, book, chapter);

    expect(ideas.paragraphs.map((p) => p.paraIndex).toList(), [1, 2]);
    expect(ideas.paragraphs.map((p) => p.count).toList(), [3, 5]);
    expect(ideas.bubbleCounts, {1: 3, 2: 5});
    expect(ideas.total, 8);
    expect(requested.single, contains('/summary/0'));
  });

  test('详情：按段落取评论，JSON 内容协议拆成正文与计数', () async {
    final svc = serviceWith(happyPath());
    final ideas = await svc.reviewIdeas(source, book, chapter);
    final page = await svc.reviewDetails(
      source,
      book,
      chapter,
      ideas.forParagraph(1)!,
    );

    // `summaryParagraphDataRule` 的 `floor-1` 要进详情地址。
    expect(requested.last, 'https://dp.example.test/detail/floor-1');
    expect(page.comments, hasLength(2));
    final first = page.comments.first;
    expect(first.id, 'c1');
    expect(first.text, '第一段的评论');
    expect(first.userName, '小明');
    expect(first.diggCount, 12);
    expect(first.replyCount, 2);
    expect(first.dateSuffixText, '3小时前');
    expect(page.comments[1].text, '纯文本评论');
    expect(page.hasMore, isFalse, reason: '没有下一页规则就是单页');
  });

  test('回复：按 reviewId + page 拉取，解析回复人与正文', () async {
    final svc = serviceWith(happyPath());
    final ideas = await svc.reviewIdeas(source, book, chapter);
    final page = await svc.reviewDetails(
      source,
      book,
      chapter,
      ideas.forParagraph(2)!,
    );
    final replies = await svc.reviewReplies(
      source,
      book,
      chapter,
      page.comments.first,
      paragraph: ideas.forParagraph(2),
    );

    expect(requested.last, 'https://dp.example.test/reply/c1/1');
    expect(replies.replies, hasLength(1));
    final reply = replies.replies.first;
    expect(reply.id, 'r1');
    expect(reply.text, '回复内容');
    expect(reply.userName, '路人甲');
    expect(reply.diggCount, 1);
    expect(reply.replyToUserName, '小明');
  });

  test('没配段评（或规则不全）时直接返回空，不发请求', () async {
    final svc = serviceWith((_) async => http.Response('{}', 200));
    expect(await svc.reviewIdeas(noSummarySource, book, chapter), isEmpty);
    expect(requested, isEmpty);
    expect((await svc.reviewSummary(noSummarySource, book, chapter)).counts, isEmpty);
  });

  test('摘要解析失败不炸阅读器，按「无段评」处理', () async {
    final svc = serviceWith((_) async => http.Response('<html>oops</html>', 200));
    final ideas = await svc.reviewIdeas(source, book, chapter);
    expect(ideas, isEmpty);
  });
}