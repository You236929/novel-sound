import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';

/// 探针：解释器 + 宿主 shim 能不能在后台 isolate 里独立跑一条规则。
///
/// 这决定「把 JS 求值搬出 UI 线程」这件事在技术上是否成立。这里不碰任何
/// Flutter 插件（HTTP 用 MockClient 在 isolate 内自建），只验证解释器、shim、
/// 通道和异步宿主调用在另一个 isolate 里行为一致。
Future<String> _runInIsolate() {
  return Isolate.run(() async {
    final source = LegadoBookSource.parseJsonText('''
{
  "bookSourceName": "iso",
  "bookSourceUrl": "https://example.test",
  "bookSourceType": 0,
  "ruleContent": {"content": "@js:''"}
}''').first;
    final engine = LegadoJsEngine(
      httpClient: LegadoHttpClient(
        client: MockClient((request) async => http.Response('{"t":"ok"}', 200)),
      ),
    );
    final ctx = LegadoJsContext(
      source: source,
      baseUrl: 'https://example.test/page/1',
      book: const <String, dynamic>{},
      chapter: const <String, dynamic>{},
    );
    final body = await engine.eval("java.ajax('https://example.test/api')", ctx);
    // 原生 SM3 / 分组加密入口只在解释器下注入，这里验证的是「引擎在后台
    // isolate 里能完整跑通 JS（含 Promise、宿主通道、字符串处理）」。
    final sm3 = await engine.eval(
      "String(java.base64Encode('abc')) + '|' + '0123456789abcdef'.substring(0,16)",
      ctx,
    );
    return '$body|$sm3';
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('engine + shim run inside a background isolate', () async {
    final out = await _runInIsolate();
    expect(out.split('|')[0], '{"t":"ok"}');
    expect(out.trim(), endsWith('|YWJj|0123456789abcdef'));
  });
}
