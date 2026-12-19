import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late LegadoBookSource source;
  late LegadoJsEngine engine;

  setUp(() async {
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    await LegadoSourceStore.instance.init();
    source = LegadoBookSource.parseJsonText(
      '{"bookSourceName":"t","bookSourceUrl":"https://t.test"}',
    ).first;
    engine = LegadoJsEngine(httpClient: LegadoHttpClient());
  });

  LegadoJsContext ctxWith(String result) =>
      LegadoJsContext(source: source, baseUrl: 'https://t.test')
        ..result = result;

  test('JSON 响应被预解析后，规则里的 JSON.parse(result) 仍然可用', () async {
    final ctx = ctxWith('{"code":0,"map":{"37":{"count":3,"id":19683587}}}');
    final out = await engine.eval(
      r'''(function(){
  var m = (JSON.parse(result) || {}).map || {};
  var list = [];
  for (var k in m) { list.push(k + ':' + m[k].count); }
  return list.join(',');
})()''',
      ctx,
    );
    expect('$out', '37:3');
  });

  test('响应原文不是 JSON 时 result 仍是字符串', () async {
    final ctx = ctxWith('<html><body>hi</body></html>');
    final out = await engine.eval(
      r'''(function(){ return typeof result + ':' + String(result).length; })()''',
      ctx,
    );
    expect('$out'.startsWith('string:'), isTrue);
  });

  test('规则变量在 @js: 里可以直接当标识符使用', () async {
    final ctx = ctxWith('')..variables['paraData'] = '19683587';
    final out = await engine.eval(
      r'''(function(){ return 'https://t.test/cosplay?index=' + paraData; })()''',
      ctx,
    );
    expect('$out', 'https://t.test/cosplay?index=19683587');
  });
}
