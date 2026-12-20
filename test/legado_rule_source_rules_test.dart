import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_rule_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 三个「按 Legado 语义才算对」的规则细节，都是真实书源踩出来的：
///
/// * `a@href` 这类「选择器 + 属性」在标量取值时只取**第一个**命中元素
///   （jsoup `Elements.attr()`），否则 `.item` 里的 5 个 `<a>` 会把 bookUrl
///   拼成一串多行地址，目录请求直接 400；
/// * `规则1||\n规则2||\n规则3` 的备选可以跨行写，按行切开会让第一条之后的
///   备选永远不生效（示例源B的正文规则因此取到 0 字）；
/// * JS 里可以读 `source.ruleContent.content` 这些规则对象，目录清洗脚本
///   靠它判断章节正文是否为空。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late LegadoJsEngine js;
  late LegadoRuleEngine rules;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    js = LegadoJsEngine(
      httpClient: LegadoHttpClient(store: LegadoSourceStore.instance),
    );
    rules = LegadoRuleEngine(jsEngine: js);
  });

  LegadoBookSource src([Map<String, dynamic> extra = const {}]) =>
      LegadoBookSource.tryFromJson({
        'bookSourceUrl': 'https://example.com#规则',
        'bookSourceName': '规则',
        'bookSourceType': 0,
        ...extra,
      })!;

  const listHtml = '''
<div class="item">
  <a href="https://example.com/1/">封面</a>
  <h3><a href="https://example.com/2/">书名</a></h3>
  <a href="https://example.com/3/">作者</a>
</div>
''';

  test('选择器 + 属性在标量取值时只取第一个命中元素', () async {
    final ctx = LegadoJsContext(source: src(), baseUrl: 'https://example.com');
    final one = await rules.evalString(
      'class.item@tag.a@href',
      content: listHtml,
      ctx: ctx,
    );
    expect(one, 'https://example.com/1/');
    expect(one.contains('\n'), isFalse);

    // `getStringList` 仍是全部：图片列表这类规则靠它。
    final all = await rules.evalStringList(
      'class.item@tag.a@href',
      content: listHtml,
      ctx: ctx,
    );
    expect(all.length, 3);
  });

  test('跨行书写的 || 备选按一个整体求值', () async {
    final ctx = LegadoJsContext(source: src(), baseUrl: 'https://example.com');
    final out = await rules.evalString(
      'id.missing@p@text||\nid.other@p@text||\nclass.item@tag.h3@text',
      content: listHtml,
      ctx: ctx,
    );
    expect(out, '书名');
  });

  test('JS 里能读到 source.ruleContent / ruleToc', () async {
    final source = src({
      'ruleContent': {'content': 'id.content@p@html'},
      'ruleToc': {'chapterList': 'id.list@dd@a'},
    });
    final ctx = LegadoJsContext(source: source, baseUrl: 'https://example.com');
    final out = await rules.evalString(
      '<js>\nsource.ruleContent.content + "|" + source.ruleToc.chapterList\n</js>',
      content: listHtml,
      ctx: ctx,
    );
    expect(out, 'id.content@p@html|id.list@dd@a');
  });
}
