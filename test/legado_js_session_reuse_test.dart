import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 每条规则新建一次 JS 解释器时，光 bootstrap 就要 40ms 以上；现在按书源
/// 复用，必须保证「复用」不改变 Legado 的作用域语义：上一次脚本定义的全局
/// 变量不能在这一次还看得到。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });

  const source = LegadoBookSource(
    bookSourceUrl: 'https://novel.example.test',
    bookSourceName: '会话复用源',
    jsLib: 'function libFn(s) { return "[LIB]" + s; }',
  );

  LegadoJsEngine engine() => LegadoJsEngine(
    httpClient: LegadoHttpClient(
      client: MockClient((_) async => http.Response('', 200)),
    ),
    store: LegadoSourceStore.instance,
  );

  test('复用解释器：上一次脚本的全局变量与函数不会残留', () async {
    final js = engine();
    final ctx = LegadoJsContext(source: source, baseUrl: 'https://novel.example.test');

    expect(await js.eval('var leaked = 42; leaked', ctx), 42);
    expect(await js.eval('typeof leaked', ctx), 'undefined');

    expect(await js.eval('function tempFn(){ return 1 }; tempFn()', ctx), 1);
    expect(await js.eval('typeof tempFn', ctx), 'undefined');
  });

  test('复用解释器：jsLib 里的函数每次都可用', () async {
    final js = engine();
    final ctx = LegadoJsContext(source: source, baseUrl: 'https://novel.example.test');
    expect(await js.eval('libFn("a")', ctx), '[LIB]a');
    expect(await js.eval('libFn("b")', ctx), '[LIB]b');
  });

  test('复用解释器：result / key / page 每次都是本次调用的值', () async {
    final js = engine();
    final ctx = LegadoJsContext(source: source, baseUrl: 'https://novel.example.test');
    ctx.key = '第一次';
    ctx.page = 2;
    ctx.result = {'title': '书一'};
    expect(await js.eval('result.title + "|" + key + "|" + page', ctx), '书一|第一次|2');

    final second = LegadoJsContext(
      source: source,
      baseUrl: 'https://novel.example.test',
      key: '第二次',
      page: 3,
      result: {'title': '书二'},
    );
    expect(
      await js.eval('result.title + "|" + key + "|" + page', second),
      '书二|第二次|3',
    );
  });

  test('复用解释器：脚本异常后仍能继续求值', () async {
    final js = engine();
    final ctx = LegadoJsContext(source: source, baseUrl: 'https://novel.example.test');
    await expectLater(js.eval('throw new Error("boom")', ctx), throwsA(anything));
    expect(await js.eval('1 + 1', ctx), 2);
  });
}
