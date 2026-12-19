import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_rule_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// `java.importScript` 与 csrf token 的宿主行为。
///
/// 某站系源的目录规则全靠 `java.importScript('https://…/chapter_script.js')`
/// 拉一个 GitHub 上的补丁脚本，再直接调用它定义的 `get_qd_chapter_list()`。
/// 这里钉住三件事：远程脚本要能取到、函数要落进全局、镜像前缀挂了要能直连。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });

  test('importScript 拉远程脚本，函数落进全局可以直接调用', () async {
    const script = 'function hello(){ return "hi"; }';
    final js = _engine(
      MockClient((request) async {
        if (request.url.toString() == 'https://cdn.test/a.js') {
          return http.Response(script, 200);
        }
        return http.Response('missing', 404);
      }),
    );

    final value = await js.eval(
      'var code = java.importScript("https://cdn.test/a.js");'
      'hello() + "|" + String(code).length',
      _ctx(),
    );
    expect(value, 'hi|${script.length}');
  });

  test('镜像前缀不可达时退回内层原始地址', () async {
    const script = 'function v(){ return 42; }';
    final js = _engine(
      MockClient((request) async {
        final url = request.url.toString();
        if (url == 'https://raw.site29.test/x/a.js') {
          return http.Response(script, 200);
        }
        return http.Response('blocked', 502);
      }),
    );

    final value = await js.eval(
      'java.importScript("https://site31.test/https://raw.site29.test/x/a.js");'
      'v()',
      _ctx(),
    );
    expect(value, 42);
  });

  test('importScript 取不到时抛错（对齐 Legado 的 NoStackTraceException）', () async {
    final js = _engine(MockClient((_) async => http.Response('', 500)));
    Object? error;
    try {
      await js.eval(
        'java.importScript("https://cdn.test/gone.js");'
        '"len=0"',
        _ctx(),
      );
    } catch (e) {
      error = e;
    }
    // Legado：`throw NoStackTraceException("$path 内容获取失败或者为空")`。
    // 返回空串只会让 `eval(String(...))` 抛一句 `SyntaxError: Unexpected end
    // of input`，看不出是哪个脚本没拉到，所以这里跟 Legado 保持一致。
    expect(error, isNotNull);
    expect(error.toString(), contains('内容获取失败或者为空'));
  });

  test('章节列表脚本：setContent + getElements 在 JS 里可用', () async {
    const html = '<!DOCTYPE html><html><body>'
        '<div class="y-list__item"><a href="//m.x/1/">第一章</a></div>'
        '<div class="y-list__item"><a href="//m.x/2/">第二章</a></div>'
        '</body></html>';
    final js = _engine(
      MockClient((request) async {
        if (request.url.host == 'm.test') {
          return http.Response(html, 200, headers: {
            'content-type': 'text/html; charset=utf-8',
          });
        }
        return http.Response('', 404);
      }),
    );
    final rules = LegadoRuleEngine(jsEngine: js);

    final value = await js.eval(
      'var h = java.ajax("https://m.test/catalog/");'
      'java.setContent(h, "https://m.test/catalog/");'
      'var eles = java.getElements(".y-list__item@a");'
      'var out = [];'
      'for (var i = 0; i < eles.length; i++) { out.push(eles[i].attr("href")); }'
      'JSON.stringify(out)',
      _ctx(),
    );
    expect(value, contains('//m.x/1/'));
    expect(value, contains('//m.x/2/'));

    // 书源里写的是 `<js>…</js>` 段，走规则引擎这条路径也要通。
    final viaRule = await rules.evalString(
      '<js>'
      'var h = java.ajax("https://m.test/catalog/");'
      'java.setContent(h, "https://m.test/catalog/");'
      'var eles = java.getElements(".y-list__item@a");'
      'var out = [];'
      'for (var i = 0; i < eles.length; i++) { out.push(eles[i].attr("href")); }'
      'JSON.stringify(out)'
      '</js>',
      content: '',
      ctx: _ctx(),
    );
    expect(viaRule, contains('//m.x/1/'));
  });

  test('csrf cookie 缺失时补一个 UUID，并复用同一个值', () async {
    final js = _engine(MockClient((_) async => http.Response('', 200)));
    final ctx = _ctx();
    final first = await js.eval(
      'cookie.getKey("https://site22.test", "_csrfToken")',
      ctx,
    );
    expect(first, isA<String>());
    expect((first as String).length, 36);
    expect(
      RegExp(
        r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
      ).hasMatch(first),
      isTrue,
    );

    final second = await js.eval(
      'cookie.getKey("https://site22.test", "_csrfToken")',
      ctx,
    );
    expect(second, first);
  });

  test('普通 cookie 缺失时不会凭空造值', () async {
    final js = _engine(MockClient((_) async => http.Response('', 200)));
    final value = await js.eval(
      'cookie.getKey("https://site22.test", "fu")',
      _ctx(),
    );
    expect(value, '');
  });
}

LegadoJsEngine _engine(http.Client client) => LegadoJsEngine(
  httpClient: LegadoHttpClient(
    client: client,
    store: LegadoSourceStore.instance,
  ),
);

LegadoJsContext _ctx() => LegadoJsContext(
  source: LegadoBookSource.tryFromJson({
    'bookSourceUrl': 'https://m.test',
    'bookSourceName': '测试源',
  })!,
  baseUrl: 'https://m.test/book/1/',
);