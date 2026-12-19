import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 对齐 Legado 的 `java.cacheFile` / `java.importScript`：
///
/// - `cacheFile(url[, saveTime])` 缓存文本文件到私有目录，**返回文件内容**，
///   缓存键是 `md5Encode16(url)`，`saveTime`（秒，0 = 永久）；
/// - `importScript(path)` 拿不到内容时直接抛
///   「$path 内容获取失败或者为空」，而不是把空串交给 `eval()`。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const source = LegadoBookSource(
    bookSourceUrl: 'https://cache.example.test',
    bookSourceName: '缓存源',
    // 关掉 cookie 罐预热：它会在首个请求前额外打一次主页，干扰请求计数。
    enabledCookieJar: false,
  );

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });

  LegadoJsEngine engineWith(MockClientHandler handler) {
    final store = LegadoSourceStore.instance;
    return LegadoJsEngine(
      httpClient: LegadoHttpClient(client: MockClient(handler), store: store),
      store: store,
    );
  }

  Future<dynamic> run(LegadoJsEngine engine, String code) => engine.eval(
    code,
    LegadoJsContext(source: source, baseUrl: source.bookSourceUrl),
  );

  test('cacheFile 返回文件内容，并在 saveTime 内复用缓存', () async {
    // 缓存是落在私有目录里的（跨测试运行还在），地址带上时间戳避免读到旧值。
    final stamp = DateTime.now().microsecondsSinceEpoch;
    var hits = 0;
    final engine = engineWith((request) async {
      hits++;
      return http.Response('console.log(1); // ${request.url.path}', 200);
    });

    final first = await run(
      engine,
      'String(java.cacheFile("https://cdn.example.test/a-$stamp.js"))',
    );
    expect(first.toString(), contains('console.log(1)'));
    expect(hits, 1);

    final second = await run(
      engine,
      'String(java.cacheFile("https://cdn.example.test/a-$stamp.js"))',
    );
    expect(second.toString(), first.toString());
    expect(hits, 1, reason: '第二次应当直接读缓存，不再发请求');
  });

  test('cacheFile 的 saveTime 过期后重新下载', () async {
    final stamp = DateTime.now().microsecondsSinceEpoch;
    var hits = 0;
    final engine = engineWith((_) async {
      hits++;
      return http.Response('v$hits', 200);
    });

    final first = await run(
      engine,
      'String(java.cacheFile("https://cdn.example.test/ttl-$stamp.txt", 1))',
    );
    expect(first.toString(), 'v1');

    await Future<void>.delayed(const Duration(milliseconds: 1100));

    final second = await run(
      engine,
      'String(java.cacheFile("https://cdn.example.test/ttl-$stamp.txt", 1))',
    );
    expect(second.toString(), 'v2');
    expect(hits, 2);
  });

  test('importScript 取不到内容时抛「内容获取失败或者为空」', () async {
    final engine = engineWith(
      (_) async => http.Response('not found', 404),
    );

    Object? error;
    try {
      await run(
        engine,
        'java.importScript("https://cdn.example.test/missing-${DateTime.now().microsecondsSinceEpoch}.js")',
      );
    } catch (e) {
      error = e;
    }
    expect(error, isNotNull);
    expect(error.toString(), contains('内容获取失败或者为空'));
  });
}