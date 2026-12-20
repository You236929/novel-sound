import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 某站系「按钮筛选」源（shuyuan 75ba2c04…）的发现回归。
///
/// 线上现象：导入后点发现只显示「发现加载错误」。三个原因叠在一起：
/// 1. `exploreUrl` 的脚本以 `try { ... } catch (e) { ... }` 结尾，我们的
///    「最后一个表达式即返回值」改写只认 `if/else`，整段求值成 null → 频道空。
/// 2. 脚本调用定制版阅读器内置的 `infoMap.save()`，标准宿主没有这个对象，
///    脚本直接进 catch。
/// 3. 频道地址里写了 `{{cookie.getKey(url,"_csrfToken")}}`，宿主没有这个
///    方法，URL 求值就抛错。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });

  test('try/catch 结尾的 exploreUrl 脚本能求出频道；infoMap 与 cookie.getKey 可用', () async {
    final source = _source();
    final svc = LegadoBookService(client: MockClient((_) async => _json({})));

    final channels = await svc.parseExploreChannels(source);

    expect(channels.map((c) => c.title), containsAll(['月票榜', '分类-玄幻']));
    expect(channels.first.url, contains('majax/rank/yuepiaolist'));
    // `{{page}}` 与 cookie 模板要原样留给请求阶段。
    expect(channels.first.url, contains('{{page}}'));
    expect(channels.first.url, contains('_csrfToken'));
  });

  test('catch 分支的 toast 会作为错误冒出来，而不是空频道', () async {
    final source = _source(
      exploreUrl: '@js:\ntry {\n  throw new Error("boom");\n} catch (e) {\n'
          '  java.longToast("本书源只支持定制版阅读");\n  result = "";\n}',
    );
    final svc = LegadoBookService(client: MockClient((_) async => _json({})));

    await expectLater(
      svc.parseExploreChannels(source),
      throwsA(
        isA<LegadoJsRuleException>().having(
          (e) => e.toString(),
          'message',
          contains('只支持定制版阅读'),
        ),
      ),
    );
  });

  test('接口返回 {"code":1,"msg":"失败"} 时报可读错误，不是空列表', () async {
    final source = _source();
    final svc = LegadoBookService(
      client: MockClient((_) async => _json({'code': 1, 'msg': '失败'})),
    );

    await expectLater(
      svc.explore(source, '/majax/rank/yuepiaolist?gender=male&pageNum=1'),
      throwsA(
        isA<LegadoJsRuleException>().having(
          (e) => e.toString(),
          'message',
          allOf(contains('code 1'), contains('失败')),
        ),
      ),
    );
  });

  test('cookie 罐为空时先访问书源主页收 cookie，随后的请求带上它', () async {
    // 用独立域名：预热是「每个源一次」的进程内缓存，避免和其它用例串味。
    final source = _source(bookSourceUrl: 'https://m.hotread.example#筛选');
    final cookiesSent = <String>[];
    var homeHits = 0;
    final client = MockClient((request) async {
      if (request.url.path == '/' && request.url.host == 'm.hotread.example') {
        homeHits++;
        return http.Response('ok', 200, headers: {
          'set-cookie': '_csrfToken=abc123; Path=/; Domain=site22.test',
        });
      }
      cookiesSent.add(request.headers['Cookie'] ?? '');
      return _json({
        'data': {
          'records': [
            {'bid': '1', 'bName': '测试书', 'bAuth': '作者'},
          ],
        },
      });
    });
    final svc = LegadoBookService(client: client);

    final books = await svc.explore(
      source,
      '/majax/rank/yuepiaolist?gender=male&pageNum=1',
    );

    expect(homeHits, 1);
    expect(books.single.name, '测试书');
    expect(cookiesSent.single, contains('_csrfToken=abc123'));

    // 同一个源第二次请求不再预热。
    await svc.explore(source, '/majax/rank/hotsaleslist?gender=male&pageNum=1');
    expect(homeHits, 1);
  });

  test('相对频道地址按 bookSourceUrl 解析', () {
    expect(
      LegadoHttpClient.resolveUrl(
        'https://m.site22.test#按钮筛选',
        '/majax/rank/yuepiaolist?gender=male',
      ),
      'https://m.site22.test/majax/rank/yuepiaolist?gender=male',
    );
  });
}

LegadoBookSource _source({String? exploreUrl, String bookSourceUrl = 'https://m.site22.test#按钮筛选'}) {
  return LegadoBookSource.tryFromJson({
    'bookSourceUrl': bookSourceUrl,
    'bookSourceName': '某站测试源',
    'bookSourceType': 0,
    'header': '{"User-Agent":"Mozilla/5.0 test","Accept-Language":"zh-CN"}',
    'exploreUrl': exploreUrl ?? _exploreJs,
    'ruleExplore': {
      'bookList': r'$.data.records',
      'name': r'$.bName',
      'author': r'$.bAuth',
      'bookUrl': r'https://m.site22.test/book/{{$.bid}}',
    },
  })!;
}

const _exploreJs = r'''@js:
try {
    var result = [];
    // 定制版阅读器内置的筛选控件注册表
    infoMap.save();
    var push = (title, url, size) => result.push({
        "title": title,
        "url": url,
        "style": {"layout_flexGrow": 1, "layout_flexBasisPercent": size}
    });
    push("🔥榜单🔥", null, 1);
    push("月票榜", `/majax/rank/yuepiaolist?gender=male&pageNum={{page}}&_csrfToken={{cookie.getKey("https://site22.test","_csrfToken")}}`, 0.25);
    push("分类-玄幻", `majax/category/list?catId=21&pageNum={{page}}`, 1);
    JSON.stringify(result);
} catch (e) {
    java.longToast("本书源只支持最新版定制阅读");
    result = `下载阅读::{"https://example.com/download"}`;
}''';

http.Response _json(Map<String, dynamic> body) => http.Response(
  jsonEncode(body),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);