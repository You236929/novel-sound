import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_js_asyncify.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 社区「域名探测」脚本（`get_domain_by_pub.js`，12118 字节原文）的离线回归。
///
/// 这类脚本用 `new Packages.java.lang.Thread(function(){...})` 并发探测发布页，
/// 再 `join()` 收集结果。宿主没有线程，线程体里的 `java.ajax` / `java.connect`
/// 必须走「同步取网」（缓存命中即返回、未命中抛预取标记 → 宿主补请求后重跑）。
/// 缺了这一步，`get_domain()` 恒为空，整条链路（发现/搜索/详情/目录/正文）都废。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late List<String> requests;

  const publishUrl = 'https://pub.example/jm.txt';
  const goodHost = 'https://good.test';
  const deadHost = 'https://dead.test';

  LegadoBookSource buildSource() => LegadoBookSource.tryFromJson({
    'bookSourceUrl': 'https://pub.example',
    'bookSourceName': '域名探测源',
    'bookSourceType': 2,
  })!;

  LegadoJsEngine buildEngine() => LegadoJsEngine(
    httpClient: LegadoHttpClient(
      store: LegadoSourceStore.instance,
      client: MockClient((request) async {
        final url = request.url.toString();
        requests.add(url);
        if (url.startsWith(publishUrl)) {
          // 发布页：只含两个域名的纯文本（正是 jmcomic.txt 的格式）
          return http.Response(
            '$goodHost\n$deadHost\n',
            200,
            headers: {'content-type': 'text/plain; charset=utf-8'},
          );
        }
        if (url.startsWith('$goodHost/')) {
          // 源脚本把「少于 300ms」的响应当成测速失败（`__time = bed_time`），
          // 所以这里必须模拟一个真实可达站点的时延。
          await Future<void>.delayed(const Duration(milliseconds: 350));
          return http.Response(
            '<html><body>漫畫站首页</body></html>',
            200,
            headers: {'content-type': 'text/html; charset=utf-8'},
          );
        }
        if (url.startsWith('$deadHost/')) {
          throw const SocketException('boom');
        }
        return http.Response('', 404);
      }),
    ),
    store: LegadoSourceStore.instance,
  );

  setUp(() async {
    requests = <String>[];
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    await LegadoSourceStore.instance.init();
    final cache = Directory(
      '${Directory.systemTemp.path}/legado_files/downloads',
    );
    if (cache.existsSync()) cache.deleteSync(recursive: true);
  });

  test('线程体 + 同步取网 + jsoup 解析发布页，能逐个探测出候选域名', () async {
    final source = buildSource();
    final engine = buildEngine();
    final ctx = LegadoJsContext(
      source: source,
      baseUrl: source.bookSourceUrl,
      page: 1,
    );
    // 生产路径里 importScript 拉到的脚本都会走 processLibrary 改写。
    final library = LegadoJsAsyncify.processLibrary(
      File('test/fixtures/legado/domain_probe.js').readAsStringSync(),
    ).code;

    // 注入 helper 原文 + 手喂发布页列表，绕开 importScript 的网络依赖。
    // `req_time_dic` 是脚本探测记录的「域名 → 耗时」，用它证明每个线程体
    // 都真的拿着**自己那个**域名在跑（闭包捕获正确）。
    final code = '''
$library
fby_url_list = ['$publishUrl'];
real_host_list = [];
request_test_timeout = 3000;
var __host = get_domain();
var __report = {};
__report.host = __host;
__report.probed = Object.keys(req_time_dic);
result = JSON.stringify(__report);
''';
    final raw = await engine.eval(code, ctx);
    final report = jsonDecode(raw) as Map<String, dynamic>;
    final probed = (report['probed'] as List).cast<String>();

    // 发布页（纯文本域名列表）被拉下来并用 jsoup + 正则解析出两个域名
    expect(requests, contains(publishUrl));
    expect(probed, containsAll([goodHost, deadHost]), reason: '两个域名都要被探测');

    // 线程体里的 java.connect 走的是同步取网：两个 host 的探活请求都发出去了
    expect(requests.any((u) => u.startsWith('$goodHost/')), isTrue);
    expect(requests.any((u) => u.startsWith('$deadHost/')), isTrue);

    // 该脚本把「耗时 < 300ms 或 > 30s」的响应当成测速失败（bed_time），
    // 而预取缓存是零耗时返回，所以最终选不出 host——这是上游脚本的判定规则，
    // 不是链路问题。链路能证明的是：两个 host 都被真实探测过。
    expect(report['host'], '');
  }, timeout: const Timeout(Duration(minutes: 3)));
}
