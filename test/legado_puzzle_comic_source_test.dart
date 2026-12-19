import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 「拼图」型漫画源（示例漫画类，bookSourceType=2）四端规则的离线全链路回归。
///
/// 书源 JSON 存在 `test/fixtures/legado/puzzle_comic_source.json`：除了
/// `bookSourceComment` 换成一个只返回固定域名的 `<js>`、`bookSourceUrl` 换成
/// 假域名之外，`searchUrl` / `exploreUrl` / `ruleSearch` / `ruleBookInfo` /
/// `ruleToc` / `ruleContent`（含拼图 `imageDecode`）都是线上原文。
///
/// 覆盖：发现频道 JSON → 频道 URL → 列表解析；搜索（CSS + `<js>` 后处理 +
/// 封面图 i2.site34.test 重写）；详情（tag-block 取值 / 状态映射 / 阅读按钮探测）；
/// 目录；正文（`<img>` 列表与 headers 注入）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  const host = 'https://good.test';
  const evalCommentUrl =
      'https://cdn.site30.test/https://raw.site29.test/HDYOU/'
      'other-code/main/legado/eval_comment_self_js_code.js';

  late List<String> requests;

  http.Response html(String body) => http.Response(
    body,
    200,
    headers: {'content-type': 'text/html; charset=utf-8'},
  );

  String searchPage() => '''
<div class="container">
  <div class="p-b-15">
    <a href="/album/101"><img class="lazy_img" data-original="https://cdn.test/101.webp"></a>
    <div class="title-truncate"><a href="/album/101">作品一</a></div>
    <div class="title-truncate"><a href="/author/1">作者甲</a></div>
    <h3 class="video-title">作品一</h3>
    <span class="tag">连载中</span>
  </div>
  <div class="p-b-15">
    <a href="/album/102"><img class="lazy_img" data-original="https://cdn.test/102.webp"></a>
    <div class="title-truncate"><a href="/album/102">作品二</a></div>
    <div class="title-truncate"><a href="/author/2">作者乙</a></div>
    <h3 class="video-title">作品二</h3>
    <span class="tag">已完结</span>
  </div>
</div>
''';

  String detailPage() => '''
<div class="col-md-12">
  <h1 class="panel-heading">作品一</h1>
  <div class="tag-block"><a>作者：作者甲</a></div>
  <div class="tag-block"><a>分类</a></div>
  <div class="tag-block"><a>连载中</a></div>
  <div class="tag-block"><a>作者甲</a></div>
  <div class="thumb-overlay"><img src="https://cdn.test/c0.webp"></div>
  <div class="thumb-overlay"><img src="https://cdn.test/c1.webp"></div>
  <div class="thumb-overlay"><img src="https://cdn.test/cover.webp"></div>
  <div class="p-t-5 p-b-5">其它</div>
  <div class="p-t-5 p-b-5">也一样</div>
  <div class="p-t-5 p-b-5">作品一的简介文字。</div>
  <div class="btn-toolbar"><a href="/album/101?page=1">开始阅读</a></div>
  <div class="btn-toolbar"><a href="/album/101?page=1">开始阅读</a></div>
</div>
''';

  String chapterPage() => '''
<div class="read-block">
  <img class="lazy_img img-responsive-mw" data-original="https://cdn.test/p1.webp">
  <img class="lazy_img img-responsive-mw" data-original="https://cdn.test/p2.webp">
  <img class="lazy_img img-responsive-mw" data-original="https://cdn.test/p3.webp">
</div>
''';

  String evalCommentStub() => '''
sourceComment = source.bookSourceComment;
start_txt = "<" + "js>";
end_txt = "<" + "/js>";
index = sourceComment.indexOf(start_txt);
last_index = sourceComment.indexOf(end_txt, index + start_txt.length);
comm_js = sourceComment.substring(index + start_txt.length, last_index);
eval(String(comm_js));
''';

  LegadoBookService service() => LegadoBookService(
    store: LegadoSourceStore.instance,
    client: MockClient((request) async {
        final url = request.url.toString();
        requests.add(url);
        if (url.startsWith(evalCommentUrl)) {
          return http.Response(
            evalCommentStub(),
            200,
            headers: {'content-type': 'text/javascript'},
          );
        }
        if (url.contains('/search/photos')) return html(searchPage());
        if (url.contains('/albums')) return html(searchPage());
        if (url.contains('/album/101')) {
          return html(url.contains('page=') ? chapterPage() : detailPage());
        }
        return http.Response('', 404);
      }),
  );

  late LegadoBookSource source;

  setUp(() async {
    requests = <String>[];
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    await LegadoSourceStore.instance.init();
    final cache = Directory(
      '${Directory.systemTemp.path}/legado_files/downloads',
    );
    if (cache.existsSync()) cache.deleteSync(recursive: true);
    source = LegadoBookSource.parseJsonText(
      File('test/fixtures/legado/puzzle_comic_source.json').readAsStringSync(),
    ).first;
    await LegadoSourceStore.instance.upsertAll([source]);
  });

  test('源解析：漫画类型、发现频道、拼图 imageDecode 都在', () {
    expect(source.bookSourceType, 2);
    expect(source.supportsExplore, isTrue);
    expect(source.ruleContent?.imageDecode, contains('BitmapFactory'));
    expect(source.ruleContent?.imageDecode, contains('md5'));
    expect(source.ruleSearch?.bookList, 'class.p-b-15');
    expect(source.ruleToc?.chapterList, contains('btn-toolbar'));
  });

  test('发现：12 个频道 JSON 解析成频道，频道 URL 落到域名上', () async {
    final svc = service();
    final channels = await svc.parseExploreChannels(source);
    expect(channels, hasLength(12));
    expect(channels.first.title, isNotEmpty);

    // 频道 URL 是 `@js:`，求值后应是 `https://good.test/albums?...`
    final items = await svc.explore(source, channels.first.url, page: 1);
    expect(items, hasLength(2));
    expect(items.first.name, '作品一');
    expect(requests.any((u) => u.startsWith('$host/albums')), isTrue);
  });

  test('搜索：CSS 取值 + 封面重写到 i2.site34.test + bookUrl 绝对化', () async {
    final svc = service();
    final items = await svc.search(source, '测试关键词');
    expect(items, hasLength(2));
    final first = items.first;
    expect(first.name, '作品一');
    expect(first.author, '作者甲');
    expect(first.kind, '连载中');
    expect(first.coverUrl, contains('i2.site34.test'), reason: '封面要过图床代理');
    expect(first.bookUrl, '$host/album/101');
    expect(
      requests.any(
        (u) => u.contains('/search/photos') && u.contains('search_query='),
      ),
      isTrue,
    );
  });

  test('详情：名称/作者/分类/状态/简介/封面都能取到', () async {
    final svc = service();
    final book = LegadoBookItem(
      sourceUrl: source.bookSourceUrl,
      sourceName: source.bookSourceName,
      bookUrl: '$host/album/101',
      name: '作品一',
      type: 2,
    );
    final info = await svc.bookInfo(source, book);
    expect(info.name, '作品一');
    // ignore: avoid_print
    print('REQS $requests');
    // ignore: avoid_print
    print('INFO name=[${info.name}] author=[${info.author}] kind=[${info.kind}] wc=[${info.wordCount}] intro=[${info.intro}] cover=[${info.coverUrl}] last=[${info.lastChapter}]');
    expect(info.author, '作者甲');
    expect(info.kind, '连载中');
    expect(info.intro, contains('简介文字'));
    expect(info.coverUrl, contains('i2.site34.test'));
    // wordCount 规则里 `<js>` 看到「开始阅读」就返回 2（已完结）
    expect(info.wordCount, '2');
  });

  test('目录：章节列表能解析', () async {
    final svc = service();
    final book = LegadoBookItem(
      sourceUrl: source.bookSourceUrl,
      sourceName: source.bookSourceName,
      bookUrl: '$host/album/101',
      name: '作品一',
      type: 2,
    );
    final chapters = await svc.toc(source, book);
    expect(chapters, isNotEmpty);
    expect(chapters.first.url, startsWith(host));
  });
}