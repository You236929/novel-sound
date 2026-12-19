import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_js_asyncify.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 社区源「示例漫画源 · 直连API」的回归测试。
///
/// 这个源的 jsLib 有 98KB（2531 行、上百个函数），之前每次求值都把整段脚本
/// 重新掩码 N 次（`_matchPair` 每调一次就 `_maskLiterals(整段)`），处理一次要
/// 4 秒以上；发现 / 详情 / 目录 / 正文各有一次求值，真机上直接卡死到被系统
/// 杀掉（用户反馈的「软件奔溃」）。这里守住三件事：
/// 1. 整段脚本只掩码常数次（结构性断言，比计时稳）；
/// 2. 同一份 jsLib 重复处理直接命中缓存；
/// 3. `{{cmBase()}}` 这种「模板里调 jsLib 函数」能真的拼出可请求的地址。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late String raw;

  setUpAll(() {
    raw = File(
      'test/fixtures/legado/comic_api_source.json',
    ).readAsStringSync();
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    await LegadoSourceStore.instance.init();
  });

  LegadoBookSource source() => LegadoBookSource.parseJsonText(raw).first;

  test('源解析：漫画类型、jsLib 完整', () {
    final s = source();
    expect(s.bookSourceName, contains('示例漫画源'));
    expect(s.bookSourceType, 2);
    expect(s.jsLib.length, greaterThan(90000));
    expect(s.searchUrl, contains('cmBase()'));
  });

  test('jsLib 只掩码常数次，重复处理命中缓存', () {
    final lib = source().jsLib;
    LegadoJsAsyncify.debugMaskLiteralsCalls = 0;
    final first = LegadoJsAsyncify.processLibrary(lib);
    final masks = LegadoJsAsyncify.debugMaskLiteralsCalls;
    expect(first.code, isNotEmpty);
    // 98KB 脚本、上百个函数声明：掩码超过个位数就意味着又退回到
    // 「每个括号配对都重新掩码一遍」的 O(n²) 写法。
    expect(masks, lessThan(12), reason: '整段 jsLib 被掩码了 $masks 次');

    final second = LegadoJsAsyncify.processLibrary(lib);
    expect(identical(first, second), isTrue, reason: '同一份 jsLib 应命中缓存');
    expect(LegadoJsAsyncify.debugMaskLiteralsCalls, masks);
  });

  test('发现：60 个频道，地址保留 {{cmBase()}} 模板', () async {
    final s = source();
    final result = await _service(
      (_) => http.Response('', 404),
    ).parseExploreChannels(s);
    expect(result.length, 60);
    expect(result.map((c) => c.title), contains('🔥 最新更新'));
    final latest = result.firstWhere((c) => c.title == '🔥 最新更新');
    expect(latest.url, contains('{{cmBase()}}/latest'));
  });

  test('搜索：模板里的 jsLib 函数被求值，JSON 接口解析出书目', () async {
    final s = source();
    final requests = <String>[];
    final service = _service((request) {
      requests.add(request.url.toString());
      return http.Response(
        '{"code":"200","data":{"content":['
        '{"id":"123456","name":"测试本子","author":["作者A"],'
        '"tags":["标签1","标签2"],"description":"简介内容"}]}}',
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });

    final books = await service.search(s, 'abc');

    expect(requests.last, contains('https://www.site2.test/search'));
    expect(requests.last, contains('search_query=abc'));
    expect(requests.last, isNot(contains('{{')));
    expect(books, hasLength(1));
    final book = books.first;
    expect(book.name, '测试本子');
    expect(book.author, '作者A');
    expect(book.bookUrl, 'https://www.site2.test/album?id=123456');
    expect(book.coverUrl, contains('/media/albums/123456.jpg'));
  });
test('搜索：书源 header 规则要真求值，签名头必须带上', () async {
    final s = source();
    expect(s.header, startsWith('@js:'), reason: '这个源的 header 是算出来的');
    final headers = <String, String>{};
    final service = _service((request) {
      headers
        ..clear()
        ..addAll(request.headers);
      return http.Response(
        '{"code":"200","data":{"content":[]}}',
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });

    await service.search(s, 'abc');

    // 只带 UA 会拿到网关的 403 HTML，表现为「发现、搜索都没有数据」。
    expect(headers.keys.join(',').toLowerCase(), contains('token'));
    expect(headers.keys.join(',').toLowerCase(), contains('tokenparam'));
    expect(headers.keys.join(',').toLowerCase(), contains('user-agent'));
  });
}

LegadoBookService _service(http.Response Function(http.Request) handler) =>
    LegadoBookService(
      store: LegadoSourceStore.instance,
      client: MockClient((request) async => handler(request)),
    );