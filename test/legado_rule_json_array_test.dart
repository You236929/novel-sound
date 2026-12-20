import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_rule_engine.dart';
import 'package:http/http.dart' as http;

/// 脚本直接返回 JSON 数组文本时，规则列表要拿到 N 个元素而不是一整串。
/// 段评摘要（`summaryListRule`）就是这种写法：不拆的话整章只解析出一条，
/// 段落序号和评论数全取不到，阅读器里一个气泡都不显示。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late LegadoRuleEngine rules;
  late LegadoJsContext ctx;

  setUp(() {
    final source = LegadoBookSource.parseJsonText('''
{"bookSourceName":"数组测试源","bookSourceUrl":"https://legado.example.test"}
''').first;
    final js = LegadoJsEngine(
      httpClient: LegadoHttpClient(client: http.Client()),
    );
    rules = LegadoRuleEngine(jsEngine: js);
    ctx = LegadoJsContext(source: source, baseUrl: 'https://legado.example.test');
  });

  test('@js 返回 JSON 数组文本时按元素拆分', () async {
    final elements = await rules.evalElements(
      '@js:return "[{\\"i\\":1,\\"c\\":3},{\\"i\\":2,\\"c\\":7}]";',
      content: '',
      ctx: ctx,
    );
    expect(elements, hasLength(2));
    expect(elements.first, '{"i":1,"c":3}');
    expect(
      await rules.evalString(
        '@js:return String(JSON.parse(result).i);',
        content: elements[1],
        ctx: ctx,
      ),
      '2',
    );
  });

  test('@js 返回普通字符串时不拆分', () async {
    final elements = await rules.evalElements(
      '@js:return "a,b";',
      content: '',
      ctx: ctx,
    );
    expect(elements, ['a,b']);
  });

  test('@js 返回的不是合法 JSON 数组时按原文处理', () async {
    final elements = await rules.evalElements(
      '@js:return "[not json";',
      content: '',
      ctx: ctx,
    );
    expect(elements, ['[not json']);
  });
}