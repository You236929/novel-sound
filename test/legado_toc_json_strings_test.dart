import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_rule_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 几千章的目录里，章节条目通常是「JSON 字符串」，字段规则是 `$.name`。
/// 以前每章要 `jsonDecode` 两三次（jsonpath 每次自己解析一遍），现在解析
/// 一次、几个字段共用同一份 Map。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });

  group('jsonFieldPath', () {
    test('认得单层字段', () {
      expect(LegadoRuleEngine.jsonFieldPath(r'$.name'), 'name');
      expect(LegadoRuleEngine.jsonFieldPath(r'@json:$.chapter_url'), 'chapter_url');
      expect(LegadoRuleEngine.jsonFieldPath(r'  $.url  '), 'url');
    });

    test('嵌套、列表、带替换的不接管', () {
      expect(LegadoRuleEngine.jsonFieldPath(r'$.a.b'), isNull);
      expect(LegadoRuleEngine.jsonFieldPath(r'$[*]'), isNull);
      expect(LegadoRuleEngine.jsonFieldPath(r'$.url##x##y'), isNull);
      expect(LegadoRuleEngine.jsonFieldPath('//div/@href'), isNull);
    });
  });

  group('fieldOf', () {
    test('按 Legado 语义取值', () {
      final map = jsonDecode('{"name":"第1章","url":"","n":12,"f":3.0}');
      expect(LegadoRuleEngine.fieldOf(map, 'name'), '第1章');
      expect(LegadoRuleEngine.fieldOf(map, 'url'), '');
      expect(LegadoRuleEngine.fieldOf(map, 'n'), '12');
      expect(LegadoRuleEngine.fieldOf(map, 'f'), '3');
      expect(LegadoRuleEngine.fieldOf(map, 'missing'), '');
    });
  });

  test(r'目录：JSON 字符串条目 + $.name/$.url 能解析出全部章节', () async {
    const page = {
      'items': [
        {'name': '第1章 开局', 'url': 'https://site.test/1'},
        {'name': '第2章 摆摊', 'url': '/2'},
        {'name': '第3章 收摊', 'url': 'https://site.test/3'},
      ],
    };
    var requests = 0;
    final svc = LegadoBookService(
      client: MockClient((request) async {
        requests++;
        return http.Response.bytes(
          utf8.encode(jsonEncode(page)),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );

    final source = LegadoBookSource.parseJsonText(r'''
{
  "bookSourceUrl": "https://site.test",
  "bookSourceName": "目录源",
  "enabledCookieJar": false,
  "ruleToc": {
    "chapterList": "@js:(function(){var d=JSON.parse(result);var o=[];for(var i=0;i<d.items.length;i++)o.push(JSON.stringify(d.items[i]));return o;})()",
    "chapterName": "$.name",
    "chapterUrl": "$.url"
  }
}
''').first;

    final chapters = await svc.toc(
      source,
      const LegadoBookItem(
        sourceUrl: 'https://site.test',
        sourceName: '目录源',
        bookUrl: 'https://site.test/book/1',
        name: '示例书',
        tocUrl: 'https://site.test/toc/1',
      ),
    );

    expect(chapters.map((c) => c.title).toList(), [
      '第1章 开局',
      '第2章 摆摊',
      '第3章 收摊',
    ]);
    // 相对地址要按 baseUrl 补全
    expect(chapters[1].url, 'https://site.test/2');
    expect(chapters[2].url, 'https://site.test/3');
    expect(requests, 1);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('目录：isVolume 分卷与空地址章节照旧处理', () async {
    const page = {
      'items': [
        {'name': '第一卷', 'url': '', 'isVolume': true},
        {'name': '第1章', 'url': 'https://site.test/1'},
      ],
    };
    final svc = LegadoBookService(
      client: MockClient(
        (request) async => http.Response.bytes(
          utf8.encode(jsonEncode(page)),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        ),
      ),
    );

    final source = LegadoBookSource.parseJsonText(r'''
{
  "bookSourceUrl": "https://site.test",
  "bookSourceName": "目录源",
  "enabledCookieJar": false,
  "ruleToc": {
    "chapterList": "@js:(function(){var d=JSON.parse(result);var o=[];for(var i=0;i<d.items.length;i++)o.push(JSON.stringify(d.items[i]));return o;})()",
    "chapterName": "$.name",
    "chapterUrl": "$.url",
    "isVolume": "$.isVolume"
  }
}
''').first;

    final chapters = await svc.toc(
      source,
      const LegadoBookItem(
        sourceUrl: 'https://site.test',
        sourceName: '目录源',
        bookUrl: 'https://site.test/book/1',
        name: '示例书',
        tocUrl: 'https://site.test/toc/1',
      ),
    );

    expect(chapters.length, 2);
    expect(chapters.first.isVolume, isTrue);
    expect(chapters.first.title, '第一卷');
    expect(chapters.last.volumeName, '第一卷');
  }, timeout: const Timeout(Duration(minutes: 2)));
}