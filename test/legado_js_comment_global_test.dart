import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 社区源的 `bookSourceComment` 里放 `<js>`，规则直接依赖那段脚本定义的全局
/// （`allow_day`、`options`、`exclude_domain_key_list`、`get_domain`）。
///
/// Rhino 里这段脚本是全局作用域；我们之前只在运行期 `eval(comment)` 里执行，
/// 解释器的 eval 作用域隔离，声明出不来，于是
/// `S is not defined` / `get_domain is not defined`。现在由宿主当顶层脚本注入。
const comment = '''
发布页：https://pub.example.com
<js>
allow_day = 3;
request_test_timeout = 8000;
options = { "charset": "GBK", "method": "POST" };
let exclude_domain_key_list = ["apk", "t.me", "github.com"];
function is_exclude(host) {
  for (var i = 0; i < exclude_domain_key_list.length; i++) {
    if (String(host).indexOf(exclude_domain_key_list[i]) >= 0) return true;
  }
  return false;
}
</js>
''';

LegadoBookSource _source({String extraComment = ''}) {
  final json = <String, dynamic>{
    'bookSourceUrl': 'https://comment-global.example.com',
    'bookSourceName': '注释全局源',
    'bookSourceType': 0,
    'bookSourceComment': comment + extraComment,
    'searchUrl': '/s?k={{key}}',
    'ruleSearch': {'bookList': 'div', 'name': 'a', 'bookUrl': 'a@href'},
  };
  return LegadoBookSource.tryFromJson(json)!;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late LegadoJsEngine engine;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    await LegadoSourceStore.instance.init();
    engine = LegadoJsEngine(httpClient: LegadoHttpClient());
  });

  LegadoJsContext ctxOf(LegadoBookSource source) =>
      LegadoJsContext(source: source, baseUrl: source.bookSourceUrl, page: 1);

  test('注释 <js> 定义的变量在规则里可见', () async {
    final ctx = ctxOf(_source());
    final out = await engine.eval(
      'String(allow_day) + "|" + String(request_test_timeout) + "|" + '
      'String(options.method)',
      ctx,
    );
    expect(out.toString(), '3|8000|POST');
  });

  test('注释 <js> 定义的 let 变量与函数在规则里可见', () async {
    final ctx = ctxOf(_source());
    final out = await engine.eval(
      'String(exclude_domain_key_list.length) + "|" + '
      'String(is_exclude("x.telegram.t.me")) + "|" + '
      'String(is_exclude("good.host"))',
      ctx,
    );
    expect(out.toString(), '3|true|false');
  });

  test('多条规则（批量求值）共享注释脚本的全局', () async {
    final source = _source();
    final ctx = ctxOf(source);
    final results = await engine.evalMany(
      <String>['String(allow_day)', 'String(is_exclude("github.com"))'],
      ctx,
    );
    expect(results[0].toString(), '3');
    expect(results[1].toString(), 'false'.replaceAll('false', 'true'));
  });

  test('没有 <js> 的纯文字注释不会让规则挂掉', () async {
    final source = LegadoBookSource.tryFromJson({
      'bookSourceUrl': 'https://comment-plain.example.com',
      'bookSourceName': '纯文字注释',
      'bookSourceType': 0,
      'bookSourceComment': '仅供学习使用，请勿传播。',
      'searchUrl': '/s?k={{key}}',
      'ruleSearch': {'bookList': 'div', 'name': 'a'},
    })!;
    final out = await engine.eval('"ok"', ctxOf(source));
    expect(out.toString(), 'ok');
  });
}