import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_asyncify.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_rule_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 真实书源批量验证（13 源合集 + 某站补丁脚本）里暴露的 JS 改写问题回归。
///
/// 这些 bug 的共同表现是「书源看起来规则没问题，但一跑就报语法错或空结果」：
/// - 匿名函数表达式里 `await` 没把函数变成 async；
/// - 嵌套函数（importScript 补丁脚本里的 `isAllow`）漏了异步化；
/// - 多轮改写把同一个函数插成 `async async function`；
/// - 规则以 `expr;` 结尾时整个脚本求值为 null；
/// - `<js>` 块只有一条 `变量=`模板串`` 赋值时没有返回值；
/// - `@js:` 规则里内嵌的 `{{$.id}}` / `{{key}}` 没在脚本执行前替换。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });

  LegadoJsEngine engineWith(MockClient client) => LegadoJsEngine(
    httpClient: LegadoHttpClient(
      client: client,
      store: LegadoSourceStore.instance,
    ),
  );

  MockClient jsonClient(String body) => MockClient(
    (_) async => http.Response(
      body,
      200,
      headers: {'content-type': 'application/json; charset=utf-8'},
    ),
  );

  LegadoJsContext ctxFor(LegadoJsEngine js) => LegadoJsContext(
    source: LegadoBookSource.tryFromJson({
      'bookSourceUrl': 'https://demo.test',
      'bookSourceName': '测试源',
    })!,
    baseUrl: 'https://demo.test',
  );

  test('匿名函数表达式里的 await 会把函数变成 async', () async {
    final out = LegadoJsAsyncify.processCode(
      'var fetchIt = function () {\n'
      '  return (await java.ajax("https://demo.test/api"));\n'
      '};\n'
      'fetchIt()',
      const {},
    );
    expect(out, contains('var fetchIt = async function'));
    expect(out, isNot(contains('async async')));

    final js = engineWith(jsonClient('{"ok":1}'));
    final v = await js.eval(
      'var fetchIt = function () {\n'
      '  return (await java.ajax("https://demo.test/api"));\n'
      '};\n'
      'fetchIt()',
      ctxFor(js),
    );
    expect(v.toString(), contains('ok'));
  });

  test('嵌套函数里的 await 也会被异步化（importScript 补丁脚本场景）', () {
    const lib =
        'function outer(list) {\n'
        '  function isAllow(item) {\n'
        '    return (await java.ajax(item));\n'
        '  }\n'
        '  return isAllow(list[0]);\n'
        '}\n';
    final processed = LegadoJsAsyncify.processLibrary(lib);
    expect(processed.code, contains('async function isAllow'));
    expect(processed.code, contains('async function outer'));
    expect(processed.asyncFunctions, containsAll(<String>['outer', 'isAllow']));
    expect(processed.code, isNot(contains('async async')));

    // 生成的代码必须是可解析的（重复 async 就是靠这里暴露的）。
    final js = LegadoJsEngine(
      httpClient: LegadoHttpClient(store: LegadoSourceStore.instance),
    );
    final ctx = ctxFor(js);
    expect(
      () => js.eval(
        '${processed.code}\nouter(["https://demo.test/x"])',
        ctx,
      ),
      returnsNormally,
    );
  });

  test('以 `JSON.stringify(x);` 结尾的脚本仍然返回表达式的值', () async {
    final js = engineWith(jsonClient('[{"title":"玄幻","url":"/list/1"}]'));
    final v = await js.eval(
      'var list = JSON.parse(java.ajax("https://demo.test/list"));\n'
      'var out = [];\n'
      'for (var i = 0; i < list.length; i++) {\n'
      '  out.push({title: list[i].title, url: list[i].url});\n'
      '}\n'
      'JSON.stringify(out);',
      ctxFor(js),
    );
    expect(v.toString(), contains('玄幻'));
  });

  test('<js> 块只有一条 `变量=`模板串`` 赋值时返回模板串内容', () async {
    final js = engineWith(MockClient((r) async => http.Response('', 404)));
    final rules = LegadoRuleEngine(jsEngine: js);
    final ctx = ctxFor(js);
    final raw = await rules.evalString(
      '<js>\n'
      's_url1=`\n'
      '/search.html,{"method":"POST","body":"searchkey=甲"}\n'
      '`\n'
      '</js>',
      content: '',
      ctx: ctx..key = '甲',
    );
    expect(raw, contains('/search.html'));
  });

  test(r'@js 规则里的 {{$.id}} 走 JSONPath，{{key}} 走关键词', () async {
    final js = engineWith(MockClient((r) async => http.Response('', 404)));
    final rules = LegadoRuleEngine(jsEngine: js);
    final ctx = ctxFor(js)..key = '诡秘';
    final out = await rules.evalString(
      '<js>\n'
      r'id={{$.id}}'
      '\n'
      'kw="{{key}}"\n'
      'JSON.stringify({id: id, kw: kw})\n'
      '</js>',
      content: '{"id": 4242, "name": "书"}',
      ctx: ctx,
    );
    expect(out, contains('4242'));
    expect(out, contains('诡秘'));
  });

  test('cache 提供 Legado 的内存缓存方法', () async {
    final js = engineWith(MockClient((r) async => http.Response('', 404)));
    final v = await js.eval(
      'cache.putMemory("k", true);\n'
      'cache.getFromMemory("k")',
      ctxFor(js),
    );
    expect(v, isTrue);
  });

  test('真实补丁脚本能被改写并通过解析', () {
    final file = File('test/fixtures/legado/chapter_script.js');
    if (!file.existsSync()) return;
    final lib = LegadoJsAsyncify.processLibrary(file.readAsStringSync());
    expect(lib.code, isNot(contains('async async')));
    final js = LegadoJsEngine(
      httpClient: LegadoHttpClient(store: LegadoSourceStore.instance),
    );
    // 只验证语法可解析：脚本内部依赖 book/cache 等运行期数据。
    expect(() => js.eval(lib.code, ctxFor(js)), returnsNormally);
  });

  test('注释里的调用不会被 await 改写（DEMO 源正文规则）', () {
    const code = '''
let data = requestApiUrl(`/novel/chap`, { novelId: 1 }, this)
// let data = requestApiUrl(`/novel/chap`, { novelId: 1 }, this)
if (data) {
  data.content
}
''';
    final out = LegadoJsAsyncify.processCode(code, const {'requestApiUrl'});
    // 注释行必须保持原样，否则 `if (...) {` 会被切碎成语法错误。
    // 注释行保持原样（`let`→`var` 的宽松声明替换不影响语义），不能出现 await。
    expect(
      out,
      contains('// var data = requestApiUrl(`/novel/chap`, { novelId: 1 }, this)'),
    );
    expect(out.split('\n')[1], isNot(contains('await')));
    // 结构没被切碎：`if (data) {` 这行还在。
    expect(out, contains('if (data) {'));
  });

  test('注释里的 java.ajax 不会被当作宿主调用改写', () {
    const code = '''
// java.ajax('https://example.com')
let x = 1
x
''';
    final out = LegadoJsAsyncify.liftHostCalls(code);
    expect(out, contains("// java.ajax('https://example.com')"));
    expect(out, isNot(contains('(await java.ajax(')));
  });
}
