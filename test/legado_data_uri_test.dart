import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// `data:` 内联地址的语义回归。
///
/// DEMO 系书源会把书号 / 章节号塞进 `data:;base64,<id>,{...}` 当 tocUrl 和
/// chapterUrl，规则脚本再用 `java.hexDecodeToString(result)` 解回 id。
/// Legado 对该地址返回的是 **hex 编码的 body**，不是原文；返回原文会让
/// `hexDecodeToString` 因非 hex 字符抛错（线上表现为目录解析 `[object Object]`）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const dataUrl = 'data:;base64,NzY4NzAyMTM3MDI5MzY1NzYw,{"type":"novel"}';

  test('data: 地址的响应体是 hex 编码，bodyBytes 是原始字节', () async {
    final client = LegadoHttpClient();
    final resp = await client.send(
      LegadoHttpClient.buildRequestSpec(dataUrl, baseUrl: 'https://x.test'),
    );
    expect(resp.statusCode, 200);
    // `NzY4...` base64 解出来是 "768702137029365760"。
    expect(resp.bodyBytes, utf8.encode('768702137029365760'));
    expect(resp.body, '373638373032313337303239333635373630');
    // 尾部 `,{...}` 元信息保留在 url 里，供规则用 baseUrl 取 type。
    expect(resp.url, endsWith(',{"type":"novel"}'));
  });

  test('java.hexDecodeToString 能把 data: 响应体还原成书号', () async {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    final source = LegadoBookSource(
      bookSourceUrl: 'https://x.test',
      bookSourceName: 't',
      bookSourceType: 0,
    );
    final engine = LegadoJsEngine(
      httpClient: LegadoHttpClient(),
      store: LegadoSourceStore.instance,
    );
    final ctx = LegadoJsContext(source: source, baseUrl: dataUrl);
    final id = await engine.eval(
      r'java.hexDecodeToString("373638373032313337303239333635373630")',
      ctx,
    );
    expect(id, '768702137029365760');
    final type = await engine.eval(
      r'JSON.parse(baseUrl.slice(baseUrl.indexOf("{"))).type',
      ctx,
    );
    expect(type, 'novel');
  });

  test('非 base64 的 data: 地址也能取回原文', () async {
    final client = LegadoHttpClient();
    final resp = await client.send(
      LegadoHttpClient.buildRequestSpec(
        'data:,hello%20world',
        baseUrl: 'https://x.test',
      ),
    );
    expect(resp.bodyBytes, utf8.encode('hello world'));
  });
}