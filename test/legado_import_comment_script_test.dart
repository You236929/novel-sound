import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_rule_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// `bookSourceComment` 里的 `<js>` 块同样会 `java.importScript('https://…')`
/// 拉补丁脚本（典型的「域名探测」源：注释里定义 `get_domain()`，规则正文
/// 只写 `eval(String(java.importScript(官方 eval_comment 脚本)))`）。
///
/// 预取只扫规则正文时，注释里那个地址永远拿不到，表现为
/// `get_domain is not defined`。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late List<String> requests;

  LegadoJsEngine buildEngine() => LegadoJsEngine(
    httpClient: LegadoHttpClient(
      store: LegadoSourceStore.instance,
      client: MockClient((request) async {
        requests.add(request.url.toString());
        final path = request.url.path;
        if (path.endsWith('/eval_comment.js')) {
          // 官方 eval_comment_self_js_code.js 的行为：把注释里的 <js> 块再 eval 一次。
          return http.Response(
            "var c = source.bookSourceComment;"
            "var a = c.indexOf('<' + 'js>') + 4;"
            "var b = c.indexOf('<' + '/js>');"
            "eval(String(c.substring(a, b)));",
            200,
            headers: {'content-type': 'text/javascript'},
          );
        }
        if (path.endsWith('/domain_helper.js')) {
          return http.Response(
            "function get_domain() { return 'https://site.example'; }",
            200,
            headers: {'content-type': 'text/javascript'},
          );
        }
        return http.Response('', 404);
      }),
    ),
    store: LegadoSourceStore.instance,
  );

  setUp(() async {
    requests = <String>[];
    // importScript 的落盘缓存（systemTemp/legado_files/downloads）会跨测试进程
    // 存活，不清掉的话第二次运行命中缓存、不再发请求，断言 requests 会空。
    final cache = Directory('${Directory.systemTemp.path}/legado_files/downloads');
    if (cache.existsSync()) cache.deleteSync(recursive: true);
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    await LegadoSourceStore.instance.init();
  });

  test('注释里的 importScript 地址也会预取，get_domain 可用', () async {
    final source = LegadoBookSource.tryFromJson({
      'bookSourceUrl': 'https://site.example',
      'bookSourceName': '域名探测源',
      'bookSourceComment': "<js>f = java.importScript('"
          'https://helper.example/domain_helper.js'
          "'); eval(String(f))</js>",
      'searchUrl': "@js:\neval(String(java.importScript('"
          'https://helper.example/eval_comment.js'
          "')))\nget_domain() + '/search?q={{key}}'",
    })!;
    await LegadoSourceStore.instance.upsertAll([source]);
    final engine = buildEngine();
    final rules = LegadoRuleEngine(jsEngine: engine);
    final ctx = LegadoJsContext(
      source: source,
      baseUrl: source.bookSourceUrl,
      page: 1,
      key: 'abc',
    );

    final url = await rules.evalString(
      source.searchUrl,
      content: '',
      ctx: ctx,
      isUrl: true,
    );

    expect(url, 'https://site.example/search?q=abc');
    expect(
      requests,
      contains('https://helper.example/domain_helper.js'),
      reason: '注释里的脚本也要预取',
    );
  });

  test('多语句脚本以「运算符 + 字符串」收尾时仍然返回最后一行', () async {
    // 掩码会把行尾的字面量吃掉，`n + ' 条'` 掩码后以 `+` 结尾，曾被判成
    // 「没有返回值」，整个脚本求值为 undefined。
    final source = LegadoBookSource.tryFromJson({
      'bookSourceUrl': 'https://site.example',
      'bookSourceName': '尾串拼接源',
      'searchUrl': "@js:\nvar n = '3'\nn + ' 条'",
    })!;
    final ctx = LegadoJsContext(
      source: source,
      baseUrl: source.bookSourceUrl,
      page: 1,
    );
    final rules = LegadoRuleEngine(jsEngine: buildEngine());
    final out = await rules.evalString(source.searchUrl, content: '', ctx: ctx);
    expect(out, '3 条');
  });
}