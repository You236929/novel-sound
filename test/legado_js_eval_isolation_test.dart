import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 同一书源上的两次求值不能互相串结果。
///
/// 阅读器打开一章时会同时发起「正文」和「段评」两条链路，两条链路都在同一个
/// 解释器上 `await` 脚本。解释器的 `baseUrl` / `result` 是单份全局，QuickJS 的
/// async 结果槽也是单份的：不加串行时，先结束的那条求值会读到后结束那条的
/// 产物。实网表现就是「第 3 章显示第 6 章正文」，且只在网络抖动时出现。
///
/// 这里用两个响应时延不同的本机地址把「先发后到」的顺序固定下来。
LegadoBookSource _source() => LegadoBookSource.tryFromJson(<String, dynamic>{
  'bookSourceUrl': 'https://serial-eval.example.com',
  'bookSourceName': '串行求值源',
  'bookSourceType': 0,
  'searchUrl': '/s?k={{key}}',
  'ruleSearch': {'bookList': 'div', 'name': 'a', 'bookUrl': 'a@href'},
})!;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late HttpServer server;
  late LegadoJsEngine engine;

  setUp(() async {
    // flutter_test 默认拦掉真实网络；这条用例要打本机端口。
    HttpOverrides.global = null;
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    await LegadoSourceStore.instance.init();
    engine = LegadoJsEngine(httpClient: LegadoHttpClient());
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final slow = request.uri.path.contains('slow');
      await Future<void>.delayed(Duration(milliseconds: slow ? 150 : 10));
      request.response.write(request.uri.path);
      await request.response.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
  });

  test('同一书源上并发的两次求值各拿各的结果', () async {
    final source = _source();
    final base = 'http://127.0.0.1:${server.port}';
    LegadoJsContext ctx(String path) =>
        LegadoJsContext(source: source, baseUrl: '$base/$path', page: 1);

    const rule = 'await java.ajax(baseUrl)';
    final slow = engine.eval(rule, ctx('slow'));
    final fast = engine.eval(rule, ctx('fast'));
    final results = await Future.wait<dynamic>([slow, fast]);

    expect(results[0].toString(), contains('/slow'));
    expect(results[1].toString(), contains('/fast'));
  });
}