import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_regex_guard.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_rule_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/services/legado_js_engine.dart';

/// 书源正则的灾难性回溯：大文本上必须拒绝执行，而不是把界面卡到 ANR。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });

  test('量化组套量词判为高危', () {
    for (final p in [
      r'(a+)+',
      r'(.*)*',
      r'(\w*)*',
      r'(\d{1,3})+',
      r'^(a|aa)+$',
    ]) {
      expect(LegadoRegexGuard.isRisky(p), isTrue, reason: p);
    }
  });

  test('相邻贪婪通配判为高危', () {
    expect(LegadoRegexGuard.isRisky(r'.*.*'), isTrue);
    expect(LegadoRegexGuard.isRisky(r'.*a.*b.*c'), isTrue);
  });

  test('正常书源正则不受影响', () {
    for (final p in [
      r'作者：(.*)<br',
      r'\$\d+',
      r'^\s*第(\d+)章',
      r'(\d+)\.(\d+)',
      r'https?://[^"\s]+',
      r'<img[^>]+src="([^"]+)"',
    ]) {
      expect(LegadoRegexGuard.isRisky(p), isFalse, reason: p);
      expect(LegadoRegexGuard.allows(p, 10 * 1024 * 1024), isTrue, reason: p);
    }
  });

  test('高危正则只在小文本上放行', () {
    expect(LegadoRegexGuard.allows(r'(.*)*', 1024), isTrue);
    expect(
      LegadoRegexGuard.allows(r'(.*)*', LegadoRegexGuard.riskyInputLimit + 1),
      isFalse,
    );
    expect(LegadoRegexGuard.compile(r'(.*)*', 8 * 1024 * 1024), isNull);
  });

  test('真实 8MB 文本 + 灾难性正则不会卡住', () async {
    final engine = LegadoRuleEngine(
      jsEngine: LegadoJsEngine(
        httpClient: LegadoHttpClient(
          client: MockClient((_) async => http.Response('', 200)),
        ),
      ),
    );
    const source = LegadoBookSource(
      bookSourceUrl: 'https://novel.example.test',
      bookSourceName: '测试源',
    );
    final text = '${'a' * 4 * 1024 * 1024}!';
    final ctx = LegadoJsContext(source: source, baseUrl: '');
    final sw = Stopwatch()..start();
    // 先确认这个正则在纯 Dart 上确实是灾难性的——只对小文本验证它是有效的，
    // 免得测试本身把机器拖死。
    expect(RegExp(r'^(a+)+$').hasMatch('a' * 20), isTrue);
    final out = await engine.evalString(
      r'<js>result</js>' r'##' r'^(a+)+$##hit',
      content: text,
      ctx: ctx,
    );
    sw.stop();
    expect(sw.elapsedMilliseconds, lessThan(5000), reason: '被防护拦下，立即返回');
    expect(out, text, reason: '未替换，原样返回');
  });
}
