import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// URL 规则里的 `{{...}}` 要在 JS 执行**之前**解析掉。
///
/// 社区书源大量这样写：
/// ```js
/// @js:var base = `{{source.key}}/discover.php`; var r = java.ajax(base); ...
/// ```
/// 不先替换的话 JS 拿到的是字面量 `"{{source.key}}"`，拼出的地址必然请求失败，
/// 而外部只看到 `JSON.parse` 抛的 "Unexpected end of input"。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });

  test('发现规则 @js: 里的 {{source.key}} 在求值前被替换', () async {
    final seen = <String>[];
    final service = _service((request) async {
      seen.add(request.url.toString());
      if (request.url.path.endsWith('/discover.php')) {
        return http.Response(
          '{"data":[{"title":"玄幻","url":"/list/1"}]}',
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response('', 404);
    });

    final source = _source({
      'bookSourceUrl': 'https://api.demo.test',
      'exploreUrl':
          '@js:var base = `{{source.key}}/discover.php`;\n'
          'var json = JSON.parse(java.ajax(base));\n'
          'var out = [];\n'
          'for (var i = 0; i < json.data.length; i++) {\n'
          '  out.push({title: json.data[i].title, url: json.data[i].url});\n'
          '}\n'
          'JSON.stringify(out);',
    });

    final channels = await service.parseExploreChannels(source);
    expect(seen, contains('https://api.demo.test/discover.php'));
    expect(channels.length, 1);
    expect(channels.first.title, '玄幻');
  });

  test('搜索地址的 <js> 块里 {{key}} 被替换成关键词', () async {
    final seen = <String>[];
    final service = _service((request) async {
      seen.add('${request.method} ${request.url}');
      return http.Response(
        '<div class="item"><a href="/1/">一本书</a></div>',
        200,
        headers: {'content-type': 'text/html; charset=utf-8'},
      );
    });

    final source = _source({
      'bookSourceUrl': 'https://site.demo.test',
      'searchUrl':
          '<js>\n'
          'u = `/search.html,{"body": "searchkey={{key}}", "method": "POST"}`\n'
          'u\n'
          '</js>',
      'ruleSearch': {'bookList': '.item', 'name': 'a@text', 'bookUrl': 'a@href'},
    });

    final books = await service.search(source, '诡秘之主');
    // 第一次是 cookie 预热（GET 站点首页），正经搜索只有一次。
    final searchCalls = seen.where((s) => s.contains('search.html')).toList();
    expect(searchCalls.length, 1);
    expect(books.length, 1);
    expect(books.first.name, '一本书');
  });
}

LegadoBookService _service(MockClientHandler handler) => LegadoBookService(
  client: MockClient(handler),
  store: LegadoSourceStore.instance,
);

LegadoBookSource _source(Map<String, dynamic> json) =>
    LegadoBookSource.tryFromJson({
      'bookSourceName': '测试源',
      'bookSourceType': 0,
      ...json,
    })!;