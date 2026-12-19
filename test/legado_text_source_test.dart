import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 社区源「示例文本源·段评」（书源类型 0 / 文本）的回归测试。
///
/// 这个源的每条规则都是 `@js:(function(){ … })()`（跨 100 多行的 IIFE），
/// 而 IIFE 的最后一行常是 `return f_kind(result);})()`。之前「最后一行以
/// return 开头」的快捷分支先命中，整段被塞进函数体却没带 `return`，脚本值
/// 恒为 undefined——详情页七个字段全空、目录靠详情页兜底。这里守住：
/// 1. `@js:` 的 IIFE 规则要被包成 `return (整段)`；
/// 2. 发现（排行榜表格行）、搜索（searchresult 卡片）、详情（og:* + chapterInfo）、
///    目录（list 页）、正文（data-passage-index 段落）全链路都能出数据。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  const detailHtml = '''
<html><head>
<meta property="og:image" content="//pic.site1.example/pic/book/9.jpg">
<meta property="og:description" content="小说简介：一个关于测试的故事……">
</head><body>
<script>var chapterInfo = {}; chapterInfo.bookName = "测试书名"; chapterInfo.authorName = "作者甲";</script>
<div>1.2万字 连载中 共12章</div>
<div class="newestChapters"><div class="chapter-row"><span class="col-pub">2026-12-01</span>
<a href="//www.site1.example/book/123456/10012.html" title="第12章 结局">第12章 结局</a></div></div>
</body></html>
''';

  const rankHtml = '''
<table><tr><th>排名</th><th>书名</th></tr>
<tr><td>1</td><td><a href="//www.site1.example/book/123456.html" class="text-dark" >测试书名</a></td>
<td><a href="//www.site1.example/category/nanpin/">男频</a></td><td><a href="//user.site1.example/99">作者甲</a></td></tr>
<tr><td>2</td><td><a href="//www.site1.example/book/654321.html" class="text-dark" >第二本书</a></td>
<td><a href="//www.site1.example/category/nvpin/">女频</a></td><td><a href="//user.site1.example/98">作者乙</a></td></tr>
</table>
''';

  const searchHtml = '''
<div class="searchresult "><h2><a href="//www.site1.example/book/123456.html">测试<em>书</em>名</a></h2>
<a href="//user.site1.example/99">作者甲</a>
<div class="searchresult-info"><p><a href="//www.site1.example/book/123456.html">简介文本在这</a></p></div>
<a href="//www.site1.example/category/nvpin/">女频</a><span>12万人看过</span></div>
''';

  const tocHtml = '''
<div class="catalog">
<a href="https://www.site1.example/book/123456/1001.html" title="第一章 开始">第一章 开始</a>
<a href="https://www.site1.example/book/123456/1002.html" title="第二章 继续">第二章 继续</a>
</div>
''';

  const contentHtml = '''
<div id="contentsource">
<div data-passage-index="1" aria-id="9001"><div class="talkcontent"><div class="name">角色A</div>你好呀</div></div>
<i class="num">3</i>
<div data-passage-index="2" aria-id="9002"><p>旁白一段。</p></div>
</div>
<div id="preAndNextBar"></div>
''';

  late String raw;

  setUpAll(() {
    raw = File('test/fixtures/legado/text_source.json').readAsStringSync();
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    await LegadoSourceStore.instance.init();
  });

  LegadoBookSource source() => LegadoBookSource.parseJsonText(raw).first;

  test('@js: 的 IIFE 规则被包成 return（整段）', () {
    final rule = source().ruleBookInfo!.kind;
    final code = LegadoJsEngine.stripJsPrefix(rule);
    expect(code.startsWith('(function'), isTrue);
    final wrapped = LegadoJsEngine.debugWrapSync(code);
    expect(
      wrapped.contains('return ($code)') || wrapped.contains('return (('),
      isTrue,
      reason: '以 IIFE 收尾的规则必须整段当值返回，否则字段恒为空',
    );
  });

  test('发现：排行榜表格行解析出书目', () async {
    final service = _service((request) => http.Response(rankHtml, 200,
        headers: {'content-type': 'text/html; charset=utf-8'}));
    final channels = await service.parseExploreChannels(source());
    expect(channels.length, greaterThan(20));
    final books = await service.explore(source(), channels.first.url);
    expect(books.map((b) => b.name), containsAll(<String>['测试书名', '第二本书']));
    expect(books.first.bookUrl, 'https://www.site1.example/book/123456.html');
  });

  test('搜索：searchresult 卡片解析出书名/作者/简介/分类', () async {
    final service = _service((request) => http.Response(searchHtml, 200,
        headers: {'content-type': 'text/html; charset=utf-8'}));
    final books = await service.search(source(), '测试');
    expect(books, hasLength(1));
    final book = books.first;
    expect(book.name, '测试书名');
    expect(book.author, '作者甲');
    expect(book.intro, '简介文本在这');
    expect(book.kind, contains('女频'));
    expect(book.bookUrl, 'https://www.site1.example/book/123456.html');
  });

  test('详情 + 目录 + 正文全链路', () async {
    final service = _service((request) {
      final url = request.url.toString();
      final body = url.contains('so.site1.example')
          ? searchHtml
          : url.contains('/list/')
          ? tocHtml
          : url.contains('/book/123456/')
          ? contentHtml
          : detailHtml;
      return http.Response(body, 200,
          headers: {'content-type': 'text/html; charset=utf-8'});
    });
    final s = source();
    final books = await service.search(s, '测试');
    final info = await service.bookInfo(s, books.first);

    expect(info.name, '测试书名');
    expect(info.author, '作者甲');
    expect(info.kind, contains('万字'));
    expect(info.kind, contains('连载'));
    expect(info.kind, contains('12章'));
    expect(info.lastChapter, '第12章 结局');
    expect(info.coverUrl, 'https://pic.site1.example/pic/book/9.jpg');
    expect(info.intro, contains('一个关于测试的故事'));
    expect(info.tocUrl, 'https://www.site1.example/list/123456.html');

    final chapters = await service.toc(s, info);
    expect(chapters.map((c) => c.title), ['第一章 开始', '第二章 继续']);

    final content = await service.content(s, info, chapters.first);
    expect(content.paragraphs, contains('角色A：你好呀'));
    expect(content.paragraphs, contains('旁白一段。'));
    // 章节目录/正文的地址必须是绝对地址，界面才能直接请求。
    expect(chapters.first.url, startsWith('https://www.site1.example/book/'));
    expect(utf8.encode(content.rawText).isNotEmpty, isTrue);
  });
}

LegadoBookService _service(http.Response Function(http.Request) handler) =>
    LegadoBookService(
      store: LegadoSourceStore.instance,
      client: MockClient((request) async => handler(request)),
    );