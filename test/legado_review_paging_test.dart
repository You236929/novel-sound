import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_rule_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 段评翻页：书源的 `reviewDetailUrl` 写的是 `…&page=' + page`，而 `page`
/// 在 JS 里是被保留的全局名（Legado 的 `out.page`），`ctx.variables['page']`
/// 覆盖不了它。只塞变量不设 `ctx.page`，第二页的地址还是 page=1，翻页拿到
/// 的全是第一页的评论，列表就停在「加载中」。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late LegadoRuleEngine rules;
  late LegadoBookSource source;

  setUpAll(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    source = LegadoBookSource.tryFromJson({
      'bookSourceUrl': 'https://www.ihuaben.test',
      'bookSourceName': 'probe',
    })!;
    rules = LegadoRuleEngine(
      jsEngine: LegadoJsEngine(
        httpClient: LegadoHttpClient(store: LegadoSourceStore.instance),
        store: LegadoSourceStore.instance,
      ),
    );
  });

  const rule = "@js:'https://www.ihuaben.test/cosplay?page=' + page";

  test('ctx.page 决定 @js: 里 page 的取值', () async {
    for (final page in [1, 2, 7]) {
      final ctx = LegadoJsContext(
        source: source,
        baseUrl: 'https://www.ihuaben.test',
        page: page,
      )..variables['page'] = '$page';
      expect(
        await rules.evalString(rule, content: '', ctx: ctx, isUrl: true),
        'https://www.ihuaben.test/cosplay?page=$page',
      );
    }
  });

  test('只写 variables 不改 ctx.page 时仍然是第 1 页（这就是原来的 bug）', () async {
    final ctx = LegadoJsContext(
      source: source,
      baseUrl: 'https://www.ihuaben.test',
    )..variables['page'] = '3';
    expect(
      await rules.evalString(rule, content: '', ctx: ctx, isUrl: true),
      'https://www.ihuaben.test/cosplay?page=1',
    );
  });
}