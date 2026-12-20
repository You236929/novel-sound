import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 重定向畸形地址的回归测试。
///
/// 崩因：`http` 包对「Location 非 http(s)」「Location 畸形」直接抛
/// `ArgumentError` / `FormatException`（不是 `ClientException`），一路冒到界面
/// 就是闪退。现在全部收敛成「拿到 3xx 原样返回」。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late HttpServer server;
  late String base;

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    await LegadoSourceStore.instance.init();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    base = 'http://127.0.0.1:${server.port}';
    server.listen((req) async {
      final path = req.uri.path;
      void redirect(String location, {int code = 302}) {
        req.response.statusCode = code;
        req.response.headers.set(HttpHeaders.locationHeader, location);
        req.response.close();
      }

      switch (path) {
        case '/loop':
          redirect('/loop');
        case '/chain':
          final n = int.tryParse(req.uri.queryParameters['n'] ?? '0') ?? 0;
          redirect('/chain?n=${n + 1}');
        case '/nonhttp':
          redirect('weixin://dl/business');
        case '/badloc':
          redirect('ht tp://bad space/');
        case '/rel':
          redirect('/final');
        case '/final':
          req.response.write('done');
          await req.response.close();
        case '/ping':
          req.response.write('pong');
          await req.response.close();
        default:
          req.response.statusCode = 404;
          await req.response.close();
      }
    });
  });

  tearDownAll(() async {
    await server.close(force: true);
  });

  Future<LegadoHttpResponse> get(String path) => LegadoHttpClient().send(
    LegadoRequestSpec(url: '$base$path'),
    timeout: const Duration(seconds: 8),
  );

  test('自指 302 不抛异常，回最后一次 3xx', () async {
    final r = await get('/loop');
    expect(r.statusCode, 302);
    expect(r.body, isEmpty);
  });

  test('无限 302 链在 kLegadoMaxRedirects 处停住', () async {
    final r = await get('/chain');
    expect(r.statusCode, 302);
    expect(r.url, contains('n=$kLegadoMaxRedirects'));
  });

  test('Location 非 http(s) 不抛 ArgumentError', () async {
    final r = await get('/nonhttp');
    expect(r.statusCode, 302);
  });

  test('Location 畸形不抛 FormatException', () async {
    final r = await get('/badloc');
    expect(r.statusCode, 302);
  });

  test('相对 Location 正常跟到最终地址', () async {
    final r = await get('/rel');
    expect(r.statusCode, 200);
    expect(r.body, 'done');
    expect(r.url, endsWith('/final'));
  });

  test('畸形请求地址降级为空响应', () async {
    final r = await LegadoHttpClient().send(
      const LegadoRequestSpec(url: 'ht tp://bad space/'),
    );
    expect(r.statusCode, 0);
    expect(r.bodyBytes, isEmpty);
  });

  test('普通 200 响应正常返回', () async {
    final r = await get('/ping');
    expect(r.statusCode, 200);
    expect(r.body, 'pong');
  });
}
