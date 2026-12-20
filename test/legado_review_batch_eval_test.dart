import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_rule_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// `evalFieldsOnElements`：把「20 条 × 5 字段」压成一次求值。
/// 语义必须与逐字段 `evalString` 完全一致，认不出形状就退回逐条。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late LegadoJsEngine js;
  late LegadoRuleEngine rules;
  late LegadoJsContext ctx;

  const idRule =
      "@js:(function(){try{return String(JSON.parse(result).comment_id);}catch(e){return '';}})()";
  const nameRule =
      "@js:(function(){try{var x=JSON.parse(result).user_info||{};return String(x.user_name||'');}catch(e){return '';}})()";
  const badgeRule =
      "@js:(function(){try{var x=JSON.parse(result).user_info||{};return x.is_author?'作者':'';}catch(e){return '';}})()";
  const contentRule =
      "@js:(function(){try{return FQN_testContent(JSON.parse(result));}catch(e){return '';}})()";

  final items = [
    '{"comment_id":101,"text":"第一条","user_info":{"user_name":"甲","is_author":true}}',
    '{"comment_id":102,"text":"第二条","user_info":{"user_name":"乙"}}',
    '{"comment_id":103,"text":"","user_info":{}}',
    'not-json-at-all',
  ];

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    js = LegadoJsEngine(
      httpClient: LegadoHttpClient(store: LegadoSourceStore.instance),
      store: LegadoSourceStore.instance,
    );
    rules = LegadoRuleEngine(jsEngine: js);
    final source = LegadoBookSource.parseJsonText(r'''
{"bookSourceUrl":"https://fq.example.test","bookSourceName":"probe",
 "jsLib":"function FQN_testContent(c){return String(c.text||'')+'|'+String(c.comment_id||0);}"}
''').first;
    ctx = LegadoJsContext(
      source: source,
      baseUrl: 'https://fq.example.test/',
    );
  });

  test('批量求值结果与逐条求值逐字一致', () async {
    final fields = [idRule, nameRule, badgeRule, contentRule];
    final batched = await rules.evalFieldsOnElements(fields, items, ctx);
    expect(batched, isNotNull);
    expect(batched!.length, items.length);

    for (var i = 0; i < items.length; i++) {
      for (final rule in fields) {
        final single = await rules.evalString(
          rule,
          content: items[i],
          ctx: ctx,
        );
        expect(
          batched[i][rule],
          single,
          reason: '第 $i 条的 ${rule.substring(4, 20)} 不一致',
        );
      }
    }
  });

  test('条目顺序不会串', () async {
    final batched = await rules.evalFieldsOnElements(
      [idRule, contentRule],
      items,
      ctx,
    );
    expect(batched!.map((r) => r[idRule]).toList(), [
      '101',
      '102',
      '103',
      '',
    ]);
    expect(batched[1][contentRule], '第二条|102');
  });

  test('有规则不是自包含 IIFE 时不走批量', () async {
    expect(
      await rules.evalFieldsOnElements([idRule, r'$.comment_id'], items, ctx),
      isNull,
    );
    // 裸表达式（@js: 后面没有 function 包裹）也不接管
    expect(
      await rules.evalFieldsOnElements([idRule, '@js:1+1'], items, ctx),
      isNull,
    );
    // 会发请求的脚本留在逐条路径上
    expect(
      await rules.evalFieldsOnElements(
        [
          idRule,
          "@js:(function(){return String(java.get('x'));})()",
        ],
        items,
        ctx,
      ),
      isNull,
    );
  });

  test('空列表返回 null，调用方按无数据处理', () async {
    expect(await rules.evalFieldsOnElements([idRule], const [], ctx), isNull);
    expect(await rules.evalFieldsOnElements(const [], items, ctx), isNull);
  });
}