import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 规则以 IIFE（`(function(){ … })()`）收尾时，脚本值必须是 IIFE 的返回值。
///
/// 之前包装器按「最后一个 `;`」切分顶层语句，会把函数体里那句 `return o;`
/// 当成语句边界，尾部 `})()` 塞进 `return (})()` 直接语法错误 —— 表现为整段
/// 规则求值失败（图片解密、正文规则全空）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late LegadoJsEngine js;
  late LegadoJsContext ctx;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    await LegadoSourceStore.instance.init();
    final source = LegadoBookSource.tryFromJson({
      'bookSourceUrl': 'https://example.com',
      'bookSourceName': '包装器测试源',
      'ruleContent': {'content': 'div'},
    })!;
    js = LegadoJsEngine(
      httpClient: LegadoHttpClient(store: LegadoSourceStore.instance),
      store: LegadoSourceStore.instance,
    );
    ctx = LegadoJsContext(source: source, baseUrl: 'https://example.com');
  });

  test('单行 IIFE 收尾', () async {
    final out = await js.eval(
      '(function(){ var a = 1; return a + 1; })()',
      ctx,
    );
    expect(out, 2);
  });

  test('多行 IIFE 收尾', () async {
    final out = await js.eval('''(function () {
  var parts = [];
  for (var i = 0; i < 3; i++) { parts.push(i); }
  return parts.join("-");
})()''', ctx);
    expect(out, '0-1-2');
  });

  test('前置语句 + IIFE 收尾', () async {
    final out = await js.eval('''var base = 10;
(function () {
  var a = base * 2;
  return a;
})()''', ctx);
    expect(out, 20);
  });

  test('前置语句 + 末尾标识符（原行为不回归）', () async {
    final out = await js.eval('var a = 1; a;', ctx);
    expect(out, 1);
  });

  test('末尾只有孤立分号时脚本值为空', () async {
    final out = await js.eval('var a = 1;', ctx);
    expect(out, isNull);
  });

  test('顶层分号 + 行注释 + 末尾标识符（腾讯漫画 searchUrl 形态）', () async {
    final out = await js.eval('''var seed = 1;

var rq_data = { a: seed };
// /finish_condition_id/999/page/1/tag_id/1/
var url = "/Search/commonSearchList/";
url + "|" + rq_data.a''', ctx);
    expect(out, '/Search/commonSearchList/|1');
  });

  test('前置语句 + 末尾 IIFE（中间夹 for 块）', () async {
    final out = await js.eval('''var parts = [];
for (var i = 0; i < 3; i++) { parts.push(i * 2); }
(function () { return parts.join(","); })()''', ctx);
    expect(out, '0,2,4');
  });

  test('一行一句、末行为对象/数组字面量', () async {
    final out = await js.eval('''var n = 2;
var book = { type: 0 };
book.type = 64
[{ t: n }]''', ctx);
    expect(out, isA<List<dynamic>>());
    expect((out as List).first['t'], 2);
  });

  test('以模板串收尾且模板里带 ; 时，返回模板串本身', () async {
    final out = await js.eval(
      r'let id = "245"' '\n'
      r'let url = `data:;base64,${id},{"type":"audio"}`' '\n'
      r'url',
      ctx,
    );
    expect(out, 'data:;base64,245,{"type":"audio"}');
  });

  test('多语句 + 末尾模板串（模板内含 ; 与 {}）', () async {
    final out = await js.eval(
      r'let type = "novel"' '\n'
      r'if (type == "comic") {' '\n'
      r'  type = "comic"' '\n'
      r'}' '\n'
      r'`data:;base64,MjQ1,{"type":"${type}"}`',
      ctx,
    );
    expect(out, 'data:;base64,MjQ1,{"type":"novel"}');
  });
}
