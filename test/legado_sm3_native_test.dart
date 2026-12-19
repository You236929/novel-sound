import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_js_runtime.dart';

/// 宿主侧的 `__legadoSm3Hex` 必须和书源自带的纯 JS SM3 结果逐字节一致。
///
/// 番茄源的 `x-argus` / `x-ladon` 签名每个请求要算两次 SM3，JS 版在解释器里
/// 400 字节要 150ms，改走原生后同样输入必须给出同样的摘要，否则签名被服务端
/// 判死（表现为正文空响应）。这里用国标样例 `abc` 和一段含非 ASCII 的输入
/// 各验一次。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // 这个入口只在纯 Dart 解释器下有意义：QuickJS 里 `FQ_sm3` 纯 JS 只要 6.7ms，
  // 走原生通道反而更慢，引擎会主动删掉它（见 LegadoJsEngine._createRuntime 旁注）。
  setUp(() => LegadoJsRuntime.preferQuickJs = false);
  tearDown(() => LegadoJsRuntime.preferQuickJs = true);

  test('native SM3 matches the book-source JS implementation', () async {
    final source = LegadoBookSource.parseJsonText('''
{
  "bookSourceName": "sm3",
  "bookSourceUrl": "https://example.test",
  "bookSourceType": 0,
  "ruleContent": {"content": "@js:''"}
}''').first;

    final engine = LegadoJsEngine(
      httpClient: LegadoHttpClient(client: _NoopClient()),
    );
    final ctx = LegadoJsContext(
      source: source,
      baseUrl: 'https://example.test/page/1',
      book: const <String, dynamic>{},
      chapter: const <String, dynamic>{},
    );

    final abc = await engine.eval("__legadoSm3Hex('abc')", ctx);
    expect(
      abc,
      '66c7f0f462eeedd9d1f2d46bdc10e4e24167c4875cf2f7a2297da02b8f4ba8e0',
    );

    // 非 ASCII：书源侧按 `charCodeAt(i) & 0xFF` 取字节，原生侧必须同口径。
    final wide = await engine.eval(
      "String(__legadoSm3Hex('中文abc')) === "
      "String(__legadoSm3Hex(String.fromCharCode(0x4e2d & 255, 0x6587 & 255, 97, 98, 99)))",
      ctx,
    );
    expect(wide, true);
  });
}

class _NoopClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    return http.StreamedResponse(const Stream<List<int>>.empty(), 200);
  }
}
