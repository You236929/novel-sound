import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_rule_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 社区源（速读谷🐮V2）全链路测试里暴露的四个兼容性缺口：
///
/// 1. `source.getLoginInfoMap().get(...)` —— Legado 返回 HashMap，书源按 Map
///    调用，我们跨桥只有普通对象，整个脚本 `not a function`。
/// 2. 规则链 `选择器段 → JS 段` 传下来的 HTML 片段数组，Legado 是 Jsoup
///    Element，脚本写 `item.text()` / `item.attr('href')`。
/// 3. `@html` 在 Legado 是 `outerHtml()`，返回 innerHTML 会把链接拼成纯文本。
/// 4. 脚本末尾留一行 `//java.getString(...)` 调试注释时，`_scriptValue`
///    把注释当返回值，整段 `SyntaxError`。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late LegadoJsEngine js;
  late LegadoRuleEngine rules;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    final httpClient = LegadoHttpClient(
      client: MockClient((request) async {
        return http.Response.bytes(
          utf8.encode(
            '<html><body><div class="con"><p>正文第一段</p></div>'
            '<div id="list"><ul>'
            '<li><a href="/1647/1.html">第1章 甲</a></li>'
            '<li><a href="/1647/2.html">第2章 乙</a></li>'
            '</ul></div></body></html>',
          ),
          200,
          headers: {'content-type': 'text/html; charset=utf-8'},
        );
      }),
    );
    js = LegadoJsEngine(httpClient: httpClient);
    rules = LegadoRuleEngine(jsEngine: js);
  });

  const source = LegadoBookSource(
    bookSourceUrl: 'https://sudugu.example##V2',
    bookSourceName: '兼容性测试源',
  );

  LegadoJsContext ctx({
    String baseUrl = 'https://sudugu.example/1647/',
    String content = '',
    dynamic result = '',
  }) => LegadoJsContext(
    source: source,
    baseUrl: baseUrl,
    content: content,
    result: result,
  );

  test('source.getLoginInfoMap() 支持 .get / .containsKey / .size', () async {
    LegadoSourceStore.instance.putLoginInfoSync(
      source.sourceKey,
      jsonEncode({'下载书籍': '✅'}),
    );
    final value = await js.eval(
      'return String(source.getLoginInfoMap().get("下载书籍"));',
      ctx(),
    );
    expect(value, '✅');

    final missing = await js.eval(
      'return String(source.getLoginInfoMap().get("没有这个键"));',
      ctx(),
    );
    expect(missing, 'null');

    final has = await js.eval(
      'return source.getLoginInfoMap().containsKey("下载书籍") '
          '+ "/" + source.getLoginInfoMap().size();',
      ctx(),
    );
    expect(has, 'true/1');
  });

  test('HTML 片段数组传给 JS 段时是元素对象（.text / .attr 可用）', () async {
    final html = '<html><body><div id="list"><ul>'
        '<li><a href="/1647/1.html">第1章 甲</a></li>'
        '<li><a href="/1647/2.html">第2章 乙</a></li>'
        '</ul></div></body></html>';
    // 选择器段先取 li>a，再交给 JS 段（规则链 `a` → `<js>`）。
    final items = await rules.evalElementsTyped(
      '#list@ul@li@a',
      content: html,
      ctx: ctx(content: html),
    );
    expect(items.length, 2);

    // 走完整段落链（选择器段 → JS 段），与书源里的写法一致。
    final out = await rules.evalElementsTyped(
      '#list@ul@li@a\n<js>'
      'var rs = [];'
      'for (var i = 0; i < result.length; i++) {'
      '  rs.push(result[i].text() + "|" + result[i].attr("href"));'
      '}'
      'rs.join(",");'
      '</js>',
      content: html,
      ctx: ctx(content: html),
    );
    expect(out, ['第1章 甲|/1647/1.html,第2章 乙|/1647/2.html']);
  });

  test('@html 返回 outerHtml（含标签），不是 innerHTML', () async {
    const html = '<html><body><div class="con"><p>正文第一段</p></div>'
        '<div id="list"><ul><li><a href="/1.html">第1章</a></li></ul></div>'
        '</body></html>';
    final inner = await rules.evalString(
      '.con@html',
      content: html,
      ctx: ctx(content: html),
    );
    expect(inner, contains('<p>正文第一段</p>'));
    // outerHtml：元素自己的标签与属性也要在（innerHTML 就没有这一层）。
    expect(inner, contains('class="con"'));

    final linkHtml = await rules.evalString(
      '#list@ul@li@a@html',
      content: html,
      ctx: ctx(content: html),
    );
    // outerHtml：链接地址必须还在，否则目录拼页后只剩章节名。
    expect(linkHtml, contains('href="/1.html"'));
    expect(linkHtml, contains('第1章'));
  });

  test('脚本末尾的调试注释不会被当成返回值', () async {
    const code = 'function get_page() { return 1; }\n'
        'get_page();\n'
        '//java.getString("text.下一页@href");';
    final value = await js.eval(code, ctx());
    expect(value, 1);

    // 包装后的代码里不能再出现 `return (//…`
    final wrapped = LegadoJsEngine.debugWrapSync(code);
    expect(wrapped.contains('return (//'), isFalse);
  });

  test('\\n结尾与多行尾部注释都能正确取值', () async {
    const code = 'var out = "x";\nout;\n\n// 说明一\n// 说明二\n';
    expect(await js.eval(code, ctx()), 'x');
  });
}