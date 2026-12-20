import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 社区源运行期 `eval(...)` 的三类真实形态：
///
/// 1. `eval(String(source.bookSourceComment))` —— 注释里是「说明文字 + `<js>`」，
///    解释器对这种文本直接 `ParseError`。
/// 2. 注释脚本写 `var f = "…"\n      + "…";`（下一行以 `+` 开头）——解释器的
///    自动分号插入比 Rhino 激进，`+ "…"` 成了独立语句，同样 ParseError。
/// 3. `eval("表达式")` 依赖返回值（`var x = eval("1+1")`），包装不能吃掉它。
///
/// 声明可见性（`get_domain` / `S is not defined`）不在这里测：解释器的 eval
/// 作用域是隔离的，靠宿主把注释 `<js>` 与 importScript 脚本按顶层脚本注入来
/// 解决，见 legado_js_comment_global_test.dart。
LegadoBookSource _source({String comment = ''}) {
  final json = <String, dynamic>{
    'bookSourceUrl': 'https://eval-runtime.example.com',
    'bookSourceName': '运行期 eval 源',
    'bookSourceType': 0,
    if (comment.isNotEmpty) 'bookSourceComment': comment,
    'searchUrl': '/s?k={{key}}',
    'ruleSearch': {'bookList': 'div', 'name': 'a', 'bookUrl': 'a@href'},
  };
  return LegadoBookSource.tryFromJson(json)!;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late LegadoJsEngine engine;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    await LegadoSourceStore.instance.init();
    engine = LegadoJsEngine(httpClient: LegadoHttpClient());
  });

  LegadoJsContext ctxOf(LegadoBookSource source) =>
      LegadoJsContext(source: source, baseUrl: source.bookSourceUrl, page: 1);

  test('eval(comment) 只跑 <js> 块，不因为说明文字报错', () async {
    const comment = '''
发布页：https://pub.example.com
<js>
allow_day = 3;
</js>
''';
    final out = await engine.eval(
      'eval(String(source.bookSourceComment)); "done"',
      ctxOf(_source(comment: comment)),
    );
    expect(out.toString(), 'done');
  });

  test('注释脚本里的多行字符串续行（下一行以 + 开头）能解析', () async {
    const comment = '''
说明文字
<js>
var greeting = "第一段"
      + "第二段";
</js>
''';
    final out = await engine.eval(
      'eval(String(source.bookSourceComment)); "ok"',
      ctxOf(_source(comment: comment)),
    );
    expect(out.toString(), 'ok');
  });

  test('纯表达式 eval 保留返回值', () async {
    final out = await engine.eval(
      r'''(function(){ return String(eval('1 + 2')); })()''',
      ctxOf(_source()),
    );
    expect(out.toString(), '3');
  });

  test('单层 eval 里的函数声明在本段代码内可用', () async {
    final out = await engine.eval(
      r'''(function(){
        eval("function only(){return 'f1'}");
        return only();
      })()''',
      ctxOf(_source()),
    );
    expect(out.toString(), 'f1');
  });
}