import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_js_asyncify.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// `java.lang.Thread` / 声明放宽 / `Object.hasOwnProperty` 三处兼容层。
///
/// 社区「发布页 + 域名探测」类脚本（`get_domain_by_pub.js` 12118 字节）全靠
/// 这三处：没有 Thread 就 `TypeError: [object Object] is not a constructor`；
/// 线程体里没有同步取网，`get_domain()` 恒为空；`Object.hasOwnProperty.call`
/// 恒为 false，遍历字典拿不到任何键。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  LegadoJsEngine engine() => LegadoJsEngine(
    httpClient: LegadoHttpClient(store: LegadoSourceStore.instance),
    store: LegadoSourceStore.instance,
  );

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    await LegadoSourceStore.instance.init();
  });

  LegadoJsContext ctx() {
    final source = LegadoBookSource.tryFromJson({
      'bookSourceUrl': 'https://x.test',
      'bookSourceName': 'thread 测试源',
    })!;
    return LegadoJsContext(
      source: source,
      baseUrl: source.bookSourceUrl,
      page: 1,
    );
  }

  test('java.lang.Thread 可构造，start() 立即执行、join() 兜底', () async {
    final out = await engine().eval('''
var collected = [];
var t = new Packages.java.lang.Thread(function () { collected.push('a'); });
t.start();
t.join(1000);
t.interrupt();
result = collected.join(',');
''', ctx());
    expect(out, 'a', reason: 'start 之后线程体就应该跑过，join 不能再跑第二遍');
  });

  test('循环里 new Thread 的闭包各自读到自己那次迭代的变量', () async {
    // 解释器里 `let` 的每轮迭代绑定并不独立（实测 u2,u2,u2），所以线程体必须
    // 在 start() 当场执行；这条用例守住「批量探测不会全打到最后一个域名」。
    final out = await engine().eval('''
var got = [];
for (let i = 0; i < 3; i++) {
  let u = 'u' + i;
  var th = new Packages.java.lang.Thread(function () { got.push(u); });
  th.start();
}
result = got.join(',');
''', ctx());
    expect(out, 'u0,u1,u2');
  });

  test('relaxDeclarations 只放宽顶层，保留函数体里的 let', () {
    const code = '''
let topLevel = 1;
function f() {
  let inner = 2;
  return inner;
}
const g = function () { const x = 3; return x; };
''';
    final out = LegadoJsAsyncify.relaxDeclarations(code);
    expect(out, contains('var topLevel'));
    expect(out, contains('let inner'));
    expect(out, contains('const x'));
    expect(out, contains('var g = function'), reason: '顶层声明仍然放宽');
  });

  test('Object.hasOwnProperty 改写为 Object.prototype.hasOwnProperty', () {
    const code = "if (Object.hasOwnProperty.call(dict, k)) { out.push(k); }";
    final out = LegadoJsAsyncify.fixObjectHasOwnProperty(code);
    expect(out, contains('Object.prototype.hasOwnProperty.call'));
  });

  test('线程体不做 await 改写，普通脚本照旧', () {
    const code = '''
var t = new Packages.java.lang.Thread(function () {
  var body = java.ajax('https://a.test/');
});
var html = java.ajax('https://b.test/');
''';
    final out = LegadoJsAsyncify.processLibrary(code).code;
    final threadStart = out.indexOf('Thread(');
    final threadEnd = out.indexOf('});', threadStart);
    expect(
      out.substring(threadStart, threadEnd),
      isNot(contains('await')),
      reason: '线程体必须保持同步语义',
    );
    expect(
      out.substring(threadEnd),
      contains('await java.ajax'),
      reason: '线程体之外的网络调用仍然要 await',
    );
  });
}