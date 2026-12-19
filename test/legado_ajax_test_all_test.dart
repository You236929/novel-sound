import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// `java.ajaxTestAll(urls, timeout)`：**并行**测速，网络错误不抛异常，
/// 错误类型通过 `StrResponse.callTime()` 的负数码值给回脚本：
/// -1 超过设定时间、-2 超时、-3 域名错误、-4 连接被拒绝、
/// -5 连接被重置、-6 SSL 证书错误、-7 其它错误；
/// 无错误时是响应耗时（毫秒）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const source = LegadoBookSource(
    bookSourceUrl: 'https://probe.example.test',
    bookSourceName: '测速源',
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

  /// 在脚本里跑一次 `ajaxTestAll`，把每个结果的 `callTime()` 原样带回来。
  Future<List<num>> callTimes(LegadoJsEngine engine, List<String> urls) async {
    final script = StringBuffer()
      ..writeln('var urls = ${_jsArray(urls)};')
      ..writeln('var res = java.ajaxTestAll(urls, 800);')
      ..writeln('var out = [];')
      ..writeln('for (var i = 0; i < res.length; i++) {')
      ..writeln('  out.push(Number(res[i].callTime()));')
      ..writeln('}')
      ..writeln('JSON.stringify(out)');
    final raw = await engine.eval(
      script.toString(),
      LegadoJsContext(source: source, baseUrl: source.bookSourceUrl),
    );
    final decoded = raw.toString().replaceAll('[', '').replaceAll(']', '');
    if (decoded.trim().isEmpty) return const [];
    return decoded.split(',').map((e) => num.parse(e.trim())).toList();
  }

  test('并行发请求：三个 300ms 的地址总耗时接近一个', () async {
    final engine = engineWith((request) async {
      await Future<void>.delayed(const Duration(milliseconds: 300));
      return http.Response('ok:${request.url.path}', 200);
    });
    // 预热一次：JS 解释器启动和「首次请求前的 cookie 预热」都会耗时，
    // 它们属于一次性开销，不该算进并发指标。
    await callTimes(engine, ['https://probe.example.test/warm']);
    final sw = Stopwatch()..start();
    final times = await callTimes(engine, [
      'https://probe.example.test/a',
      'https://probe.example.test/b',
      'https://probe.example.test/c',
    ]);
    sw.stop();

    expect(times, hasLength(3));
    // 串行至少 900ms；并行应当接近单次耗时。
    expect(sw.elapsedMilliseconds, lessThan(700));
    for (final t in times) {
      expect(t, greaterThanOrEqualTo(280));
      expect(t, lessThan(700));
    }
  });

  test('成功时 callTime 是耗时，body / code 照旧可用', () async {
    final engine = engineWith(
      (_) async => http.Response('line-one', 200, headers: {'x-a': '1'}),
    );
    final out = await engine.eval(
      'var res = java.ajaxTestAll(["https://probe.example.test/ok"], 800);'
      'JSON.stringify({body: String(res[0].body()), code: res[0].code(),'
      '  header: res[0].header("x-a"), ms: Number(res[0].callTime())})',
      LegadoJsContext(source: source, baseUrl: source.bookSourceUrl),
    );
    final text = out.toString();
    expect(text, contains('"body":"line-one"'));
    expect(text, contains('"code":200'));
    expect(text, contains('"header":"1"'));
    expect(text, isNot(contains('"ms":-')));
  });

  test('超过设定时间给 -1，其它网络错误按类型给 -2..-7', () async {
    final engine = engineWith((request) async {
      final path = request.url.path;
      switch (path) {
        case '/slow':
          await Future<void>.delayed(const Duration(seconds: 2));
          return http.Response('late', 200);
        case '/timeout':
          throw TimeoutException('socket timeout');
        case '/dns':
          throw const SocketException('Failed host lookup: gone.example.test');
        case '/refused':
          throw const SocketException(
            'Connection refused',
            osError: OSError('Connection refused', 111),
          );
        case '/reset':
          throw const SocketException(
            'Connection reset by peer',
            osError: OSError('Connection reset by peer', 104),
          );
        case '/ssl':
          throw const HandshakeException('CERTIFICATE_VERIFY_FAILED');
        default:
          throw StateError('boom');
      }
    });

    final times = await callTimes(engine, [
      'https://probe.example.test/slow',
      'https://probe.example.test/timeout',
      'https://probe.example.test/dns',
      'https://probe.example.test/refused',
      'https://probe.example.test/reset',
      'https://probe.example.test/ssl',
      'https://probe.example.test/other',
    ]);

    expect(times, [-1, -2, -3, -4, -5, -6, -7]);
  });

  test('失败结果的 code 是 0、body 为空，脚本不会被异常打断', () async {
    final engine = engineWith(
      (_) async => throw const SocketException('Failed host lookup: gone'),
    );
    final out = await engine.eval(
      'var res = java.ajaxTestAll(["https://probe.example.test/x"], 500);'
      'JSON.stringify({len: String(res[0].body()).length, code: res[0].code(),'
      '  ok: res[0].isSuccessful(), ms: Number(res[0].callTime())})',
      LegadoJsContext(source: source, baseUrl: source.bookSourceUrl),
    );
    final text = out.toString();
    expect(text, contains('"len":0'));
    expect(text, contains('"code":0'));
    expect(text, contains('"ok":false'));
    expect(text, contains('"ms":-3'));
  });
}

String _jsArray(List<String> values) =>
    '[${values.map((v) => '"$v"').join(',')}]';