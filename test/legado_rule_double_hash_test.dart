import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_rule_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// Legado 规则里几条「语义容易写错」的约定：
///
/// * `规则##正则##替换串` 是正则替换，不是文本拼接；
/// * 替换串是**字面量**，里面的 `<js>` 段仍会执行（某站 tocUrl 靠它包 data URI）；
/// * `java.put` 在详情页与目录两个阶段之间共享；
/// * CSS Modules 带构建哈希的类名（`_chapterBar_fps9g_592`）在站点重新构建后
///   仍能按前缀命中。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late LegadoJsEngine js;
  late LegadoRuleEngine rules;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    js = LegadoJsEngine(
      httpClient: LegadoHttpClient(store: LegadoSourceStore.instance),
    );
    rules = LegadoRuleEngine(jsEngine: js);
  });

  LegadoBookSource src([String name = '测试源']) =>
      LegadoBookSource.tryFromJson({
        'bookSourceUrl': 'https://example.com#$name',
        'bookSourceName': name,
        'bookSourceType': 0,
      })!;

  LegadoJsContext ctxOf(LegadoBookSource source, String baseUrl) =>
      LegadoJsContext(source: source, baseUrl: baseUrl);

  test('## 是正则替换，不是文本拼接', () async {
    final out = await rules.evalString(
      r'{{baseUrl}}/catalog/##/catalog/##/list/',
      content: '',
      ctx: ctxOf(src(), 'https://example.com/book/1/'),
      isUrl: true,
    );
    expect(out, 'https://example.com/book/1//list/');
  });

  test('## 只有一段正则时把命中内容删掉', () async {
    final out = await rules.evalString(
      r'{{baseUrl}}/book/1/##/book/',
      content: '',
      ctx: ctxOf(src(), 'https://example.com'),
      isUrl: true,
    );
    expect(out, 'https://example.com1/');
  });

  test('替换串是字面量，里面的 <js> 段照常执行', () async {
    final out = await rules.evalString(
      r'{{baseUrl}}##example##<js>`E${result.length}`</js>',
      content: '',
      ctx: ctxOf(src(), 'https://example.com'),
    );
    expect(out, 'https://E19.com');
  });

  test('<js> 块里的 ## 不会被当成替换分隔符', () async {
    final out = await rules.evalString(
      '<js>`a##b##c`</js>',
      content: '',
      ctx: ctxOf(src(), 'https://example.com'),
    );
    expect(out, 'a##b##c');
  });

  test('java.put 的变量在详情页和目录两个上下文之间共享', () async {
    final source = src();
    final info = ctxOf(source, 'https://example.com/book/9/');
    await js.eval('java.put("bookid", "9")', info);

    final toc = ctxOf(source, 'https://example.com/book/9/catalog/');
    expect(await js.eval('java.get("bookid")', toc), '9');
  });

  test('不同书源之间不共享 java.put 变量', () async {
    final a = ctxOf(src('A'), 'https://a.example.com/');
    await js.eval('java.put("bookid", "1")', a);
    final b = ctxOf(src('B'), 'https://b.example.com/');
    expect(await js.eval('java.get("bookid")', b), '');
  });

  test('java.setContent 之后 java.getElements 用的是新内容', () async {
    final source = src();
    final ctx = ctxOf(source, 'https://example.com/');
    final html =
        '<html><body><div class="y-list__item"><a href="/1/">一</a></div>'
        '<div class="y-list__item"><a href="/2/">二</a></div></body></html>';
    final n = await js.eval(
      'java.setContent(`$html`, "https://example.com/");'
      'var e = java.getElements(".y-list__item@a");'
      'String(e.length)',
      ctx,
    );
    expect(n, '2');
  });

  test('CSS Modules 哈希类名按前缀兜底命中', () async {
    const html =
        '<html><body><div class="_chapterBar_1x6xn_498">第一卷</div>'
        '<div class="_chapterBar_9zzz_7">第二卷</div></body></html>';
    final ctx = ctxOf(src(), 'https://example.com/');
    final els = await rules.evalElements(
      '._chapterBar_fps9g_592',
      content: html,
      ctx: ctx,
    );
    expect(els.length, 2);
    expect(els.join(), contains('第一卷'));
  });

  test('正常类名不会被哈希兜底改动', () async {
    const html = '<html><body><div class="y-list__item">x</div></body></html>';
    final ctx = ctxOf(src(), 'https://example.com/');
    final els = await rules.evalElements(
      '.y-list__item',
      content: html,
      ctx: ctx,
    );
    expect(els.length, 1);
  });

  test('三元表达式作为脚本结尾时返回分支值', () async {
    // 掩码会把最后一个分支的字面量吃掉，剩下的末尾字符是 `:`，
    // 曾经被当成「脚本没有返回值」，整段求值成空（kind/status 类规则全丢）。
    final ctx = ctxOf(src(), 'https://example.com/');
    ctx.result = '{"finished":"0"}';
    expect(await js.eval("'0' === '0' ? '连载' : ''", ctx), '连载');
    expect(await js.eval("java.getString('finished') === '0' ? 'A' : 'B'", ctx), 'A');
    expect(await js.eval("true ? 'a' : 'b'", ctx), 'a');
  });

  test('java.getString 在 bookList 元素上用 result，setContent 之后用新内容', () async {
    final ctx = ctxOf(src(), 'https://example.com/');
    // 当前解析对象是元素，页面 content 是整页响应：应取元素上的字段。
    ctx.content = '{"code":0,"data":{}}';
    ctx.result = '{"title":"元素标题"}';
    expect(await js.eval("java.getString('title')", ctx), '元素标题');
    // 脚本显式 setContent 之后应改用新内容。
    await js.eval(
      "java.setContent('<html><body><p id=\"k\">换页</p></body></html>')",
      ctx,
    );
    expect(await js.eval("java.getString('#k@text')", ctx), '换页');
  });

  test('java.getString 的上一步 result 是纯文本时回落到页面内容', () async {
    // 示例漫画的 wordCount 规则：`class.tag-block.2@tag.a@text` 先取出「连载中」，
    // 后面 `<js>` 里再 `java.getString("class.btn-toolbar.0@tag.a@text")` 判断
    // 是否「开始阅读」。result 是纯文本，在它上面查 class 选择器必然落空，
    // 于是 JS 拿到空串、整类状态判断失效。Legado 里 java.getString 本来就绑在
    // 当前页面内容上，result 只是另一个变量。
    final ctx = ctxOf(src(), 'https://example.com/');
    ctx.content =
        '<html><body><div class="btn-toolbar"><a>开始阅读</a></div>'
        '<div class="tag-block">连载中</div></body></html>';
    ctx.result = '连载中';
    expect(
      await js.eval(
        'java.getString("class.btn-toolbar.0@tag.a@text")',
        ctx,
      ),
      '开始阅读',
    );
    // result 是标记/JSON 时仍然优先用它（bookList 逐元素取值靠这个）。
    ctx.result = '{"title":"元素标题"}';
    expect(await js.eval("java.getString('title')", ctx), '元素标题');
  });
}
