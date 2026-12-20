import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_rule_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 同一份 content 上的多条规则只该解析一次 HTML：某站详情页 100KB 一次解析
/// 约 40ms，8 个字段规则就是 8 次。缓存必须不影响结果。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    LegadoRuleEngine.clearDocumentCache();
  });

  const source = LegadoBookSource(
    bookSourceUrl: 'https://novel.example.test',
    bookSourceName: '缓存源',
  );

  LegadoRuleEngine engine() => LegadoRuleEngine(
    jsEngine: LegadoJsEngine(
      httpClient: LegadoHttpClient(
        client: MockClient((_) async => http.Response('', 200)),
      ),
      store: LegadoSourceStore.instance,
    ),
  );

  String page(int round) {
    final padding = 'x' * 3000;
    return '<html><body><div class="title">书名$round</div>'
        '<div class="author">作者$round</div><div class="pad">$padding</div>'
        '</body></html>';
  }

  test('同一份 content 多次求值结果一致', () async {
    final rules = engine();
    final ctx = LegadoJsContext(source: source, baseUrl: 'https://novel.example.test');
    final html = page(1);
    for (var i = 0; i < 3; i++) {
      expect(
        await rules.evalString('class.title@text', content: html, ctx: ctx),
        '书名1',
      );
      expect(
        await rules.evalString('class.author@text', content: html, ctx: ctx),
        '作者1',
      );
    }
  });

  test('不同 content 不会串结果', () async {
    final rules = engine();
    final ctx = LegadoJsContext(source: source, baseUrl: 'https://novel.example.test');
    final a = page(1);
    final b = page(2);
    expect(await rules.evalString('class.title@text', content: a, ctx: ctx), '书名1');
    expect(await rules.evalString('class.title@text', content: b, ctx: ctx), '书名2');
    expect(await rules.evalString('class.title@text', content: a, ctx: ctx), '书名1');
  });

  test('短片段不进入缓存，仍按原样解析', () async {
    final rules = engine();
    final ctx = LegadoJsContext(source: source, baseUrl: 'https://novel.example.test');
    expect(
      await rules.evalString('tag.a@text', content: '<a href="/c/1">x</a>', ctx: ctx),
      'x',
    );
  });
}
