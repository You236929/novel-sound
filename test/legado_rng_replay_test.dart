import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';

/// 预取重跑必须复现同一组随机数。
///
/// 番茄的 DH 正文通道每次执行都会用 `SecureRandom` 现生成私钥，并把公钥塞进
/// `y` 请求头。脚本因为 `java.net` 阻塞调用被整段重放时，如果随机数重新取，
/// 新公钥和缓存里那份响应对不上，解出来的正文就是乱码。这里直接跑两次：
/// 一次撞上阻塞调用触发重跑，断言两轮的随机数逐位相同。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('prefetch rerun replays the same SecureRandom sequence', () async {
    final source = LegadoBookSource.parseJsonText('''
{
  "bookSourceName": "rng",
  "bookSourceUrl": "https://example.test",
  "bookSourceType": 0,
  "ruleContent": {"content": "@js:''"}
}''').first;

    final engine = LegadoJsEngine(
      httpClient: LegadoHttpClient(
        client: MockClient((request) async => http.Response('ok', 200)),
      ),
    );
    final ctx = LegadoJsContext(
      source: source,
      baseUrl: 'https://example.test/page/1',
      book: const <String, dynamic>{},
      chapter: const <String, dynamic>{},
    );

    final script = r'''
(function(){
  var r = new Packages.java.security.SecureRandom();
  var b = String(r.generateSeed(6));
  var hex = '';
  for (var i = 0; i < b.length; i++) {
    var v = b.charCodeAt(i) & 255;
    hex += (v < 16 ? '0' : '') + v.toString(16);
  }
  java.log('SEED=' + hex);
  try {
    var c = new Packages.java.net.URL('http://example.test/x').openConnection();
    c.setConnectTimeout(2000);
    c.setReadTimeout(2000);
    c.getInputStream();
  } catch (e) {}
  return hex;
})()
''';

    await engine.eval(script, ctx);

    final seeds = ctx.logs
        .where((l) => l.contains('SEED='))
        .map((l) => l.substring(l.indexOf('SEED=') + 5).trim())
        .toList();
    expect(seeds.length, greaterThanOrEqualTo(2),
        reason: '没有触发预取重跑，用例失去意义');
    expect(seeds.toSet().length, 1, reason: '重跑换了随机数：$seeds');
  });
}
