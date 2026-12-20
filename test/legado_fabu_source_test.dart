import 'dart:io';

import 'package:charset/charset.dart' show gbk;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 「发布页 + 多域名 + GBK + 分页拼接」型书源（某社区源类）的离线全链路回归。
///
/// 书源原文存在 `test/fixtures/legado/fabu_source.json`，只把三处换成本地可
/// 控的值：`bookSourceUrl` 换成假域名、`bookSourceComment` 换成一个只返回固定
/// 域名的 `<js>`（原文靠 `get_domain_by_pub_v2.js` 探活多个发布页）、`header`
/// 收敛成一段固定 Cookie。`searchUrl` / `exploreUrl` / `ruleSearch` /
/// `ruleBookInfo` / `ruleToc` / `ruleContent`（含 AES、乱序恢复、图文映射）都
/// 是线上原文。
///
/// 覆盖：发现频道 → 频道 URL → 列表；搜索（`@js:` 拼 POST + GBK + `surl`
/// 变量 + 重定向校正）；详情（整页正则 + `{{@@}}` 内嵌规则）；目录（尾页推算
/// 分页 + 拼页脚本 + 章节排序）；正文（段落、字体还原、分页拼接、正文清洗）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  const host = 'https://site.test';
  const evalCommentUrl =
      'https://cdn.site30.test/https://raw.site29.test/HDYOU/'
      'other-code/main/legado/eval_comment_self_js_code.js';

  const combineScriptUrl =
      'https://cdn.site30.test/https://raw.site29.test/HDYOU/'
      'other-code/main/legado/combine_chapter_page_html.js';

  /// 拼页脚本的替身：真的把 `chapter_url_list` 逐页取回并拼起来，验证宿主
  /// 侧的 `java.ajax` / 变量传递是通的（原文那版还带断页去重，与链路无关）。
  String combineStub() => '''
function get_combine_chapter_page(){
  var out = java.ajax(String(baseUrl));
  for (var i = 0; i < chapter_url_list.length; i++) {
    out += java.ajax(chapter_url_list[i]);
  }
  return out;
}
''';

  /// 官方 `eval_comment_self_js_code.js` 的替身：把 comment 里 `<js>` 段的代码
  /// eval 一遍（原文还带 `with(javaImport)` 之类的兼容处理，与链路无关）。
  String evalCommentStub() => '''
var c = String(source.bookSourceComment);
var a = c.indexOf('<js>');
var b = c.indexOf('</js>');
eval(String(c.substring(a + 4, b)));
''';

  late List<String> requests;

  /// GBK 响应：站点是 GBK，宿主要按 `charset=gbk` 解码才对得上。
  http.Response gbkHtml(String body) => http.Response.bytes(
    gbk.encode(body),
    200,
    headers: {'content-type': 'text/html; charset=gbk'},
  );

  String listPage() => '''
<html><body>
<div class="container">
<div class="title">某社区源网</div>
<div class="column-2">
  <a class="name" href="/41/41145/">书名甲</a>
  <div class="author">作者甲</div>
  <div class="words">字数：20万字</div>
  <div class="update"><a href="/41/41145/9.html">第九章 终章</a></div>
  <span style="color:red">连载中</span>
</div>
<div class="column-2">
  <a class="name" href="/42/42222/">书名乙</a>
  <div class="author">作者乙</div>
  <div class="words">字数：5万字</div>
  <div class="update"><a href="/42/42222/3.html">第三章</a></div>
  <span style="color:green">已完本</span>
</div>
</div>
</body></html>''';

  /// 详情页和目录第一页是同一个页面（站点的书页上就带着章节列表）。
  String detailPage() => '''
<html><body>
<div class="container">
<div class="title">某社区源网</div>
<h1>书名甲</h1>
<div class="book-intro">
简介：第一行简介。<br>
作者：作者甲<br>
类型：都市<br>
字数：20万字<br>
状态：连载中<br>
</div>
<div class="status">连载中</div>
<ul class="list"><li><a href="/41/41145/9.html">第九章 终章</a></li></ul>
<ul class="chapter-list">
<li><a href="/41/41145/1.html">第一章 开端</a></li>
<li><a href="/41/41145/2.html">第二章 发展</a></li>
</ul>
<a href="/41/41145_3/">尾页</a>
</div>
</body></html>''';

  String tocPage(int index) {
    final chapters = index == 1
        ? ['第一章 开端', '第二章 发展']
        : ['第三章 转折', '第四章 尾声'];
    final items = chapters
        .map((t) => '<li><a href="/41/41145/$t.html">$t</a></li>')
        .join();
    return '''
<html><body>
<div class="title">某社区源网</div>
<ul class="chapter-list">$items</ul>
<a href="/41/41145_3/">尾页</a>
</body></html>''';
  }

  String chapterPage() => '''
<html><body>
<div class="title">第一章 开端</div>
<div class="page-content"><p>　　第一段正文。</p><p>　　第二段<i>&#xe800;</i>带字。</p></div>
</body></html>''';

  LegadoBookService service() => LegadoBookService(
    store: LegadoSourceStore.instance,
    client: MockClient((request) async {
      final url = request.url.toString();
      requests.add('${request.method} $url');
      if (url.startsWith(evalCommentUrl)) {
        return http.Response(
          evalCommentStub(),
          200,
          headers: {'content-type': 'text/javascript'},
        );
      }
      if (url.startsWith(combineScriptUrl)) {
        return http.Response(
          combineStub(),
          200,
          headers: {'content-type': 'text/javascript'},
        );
      }
      if (url.contains('/s.php')) return gbkHtml(listPage());
      if (url.contains('/shuku/')) return gbkHtml(listPage());
      if (url.contains('_2/') || url.contains('_3/')) {
        return gbkHtml(tocPage(2));
      }
      if (url == '$host/41/41145/' || url == '$host/41/41145') {
        return gbkHtml(detailPage());
      }
      if (url.contains('/41/41145/')) {
        // 目录分页（`..._2/`）与章节页共用前缀，按是否带 `.html` 区分
        return url.endsWith('.html')
            ? gbkHtml(chapterPage())
            : gbkHtml(tocPage(1));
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
      File('test/fixtures/legado/fabu_source.json').readAsStringSync(),
    ).first;
    await LegadoSourceStore.instance.upsertAll([source]);
  });

  test('源解析：小说类型、发现频道、搜索走 js 拼 POST', () {
    expect(source.bookSourceType, 0);
    expect(source.supportsExplore, isTrue);
    expect(source.searchUrl, startsWith('@js:'));
    expect(source.ruleSearch?.bookList, contains('surl'));
  });

  test('发现：频道 URL 求值成 shuku 列表地址', () async {
    final svc = service();
    final channels = await svc.parseExploreChannels(source);
    expect(channels, isNotEmpty);
    final items = await svc.explore(source, channels.first.url, page: 1);
    expect(items, hasLength(2));
    expect(items.first.name, '书名甲');
  });

  test('搜索：GBK 关键词 + POST + surl 变量 + 列表解析', () async {
    final svc = service();
    final items = await svc.search(source, '关键词');
    expect(items, hasLength(2));
    expect(items.first.name, '书名甲');
    expect(items.first.author, '作者甲');
    expect(items.first.bookUrl, '$host/41/41145/');
  });

  test('详情：整页正则取作者/字数，内嵌规则取状态', () async {
    final svc = service();
    final book = LegadoBookItem(
      sourceUrl: source.bookSourceUrl,
      sourceName: source.bookSourceName,
      bookUrl: '$host/41/41145/',
      name: '书名甲',
    );
    final info = await svc.bookInfo(source, book);
    expect(info.name, '书名甲');
    expect(info.author, '作者甲');
    expect(info.wordCount, contains('20万'));
    expect(info.kind, contains('都市'));
    expect(info.intro, isNotEmpty);
    expect(info.lastChapter, '第九章 终章');
  });

  test('目录：尾页推算分页 + 拼页 + 章节列表', () async {
    final svc = service();
    final book = LegadoBookItem(
      sourceUrl: source.bookSourceUrl,
      sourceName: source.bookSourceName,
      bookUrl: '$host/41/41145/',
      name: '书名甲',
    );
    final toc = await svc.toc(source, book);
    expect(toc, isNotEmpty);
    expect(toc.first.title, contains('第一章'));
  });

  test('正文：段落/字体还原/清洗后仍是分段正文', () async {
    final svc = service();
    final book = LegadoBookItem(
      sourceUrl: source.bookSourceUrl,
      sourceName: source.bookSourceName,
      bookUrl: '$host/41/41145/',
      name: '书名甲',
    );
    final chapter = LegadoChapterItem(
      index: 0,
      title: '第一章 开端',
      url: '$host/41/41145/ch1.html',
    );
    final content = await svc.content(source, book, chapter);
    expect(content.rawText, contains('第一段正文'));
  });
}