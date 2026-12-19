import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 搜索 / 发现列表的字段批量求值（`LegadoBookService._evalListRows`）。
///
/// 原来一页 20 本书 × 8 个字段要 160 次 `evalString`，每次重走一遍会话准备。
/// 现在按规则形状分三档：`$.xxx` 直接读已解码 JSON、自包含 `@js:` 编进一个
/// 脚本只求值一次、其余退回逐条。三条路都不能改变解析结果。
Map<String, dynamic> _jsonRules({bool jsFields = false}) {
  if (!jsFields) {
    return {
      'bookList': r'$.data.list',
      'name': r'$.name',
      'bookUrl': r'$.url',
      'author': r'$.author',
      'intro': r'$.intro',
      'kind': r'$.kind',
      'lastChapter': r'$.lastChapter',
      'coverUrl': r'$.cover',
      'wordCount': r'$.words',
    };
  }
  return {
    'bookList': r'$.data.list',
    'name': r'@js:(function(){return String(JSON.parse(result).name);})()',
    'bookUrl': r'@js:(function(){return String(JSON.parse(result).url);})()',
    'author': r'@js:(function(){return String(JSON.parse(result).author);})()',
    'intro': r'@js:(function(){return String(JSON.parse(result).intro);})()',
    'kind': r'@js:(function(){return String(JSON.parse(result).kind);})()',
    'lastChapter':
        r'@js:(function(){return String(JSON.parse(result).lastChapter);})()',
    'coverUrl':
        r'@js:(function(){return String(JSON.parse(result).cover);})()',
    'wordCount':
        r'@js:(function(){return String(JSON.parse(result).words);})()',
  };
}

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
      req.response.headers.contentType = ContentType.json;
      req.response.write(
        jsonEncode({
          'data': {
            'list': [
              for (var i = 1; i <= 3; i++)
                {
                  'name': '书$i',
                  'url': '/book/$i',
                  'author': '作者$i',
                  'intro': '简介$i',
                  'kind': '玄幻',
                  'lastChapter': '第$i章',
                  'cover': '/cover/$i.jpg',
                  'words': '${i}0000',
                },
            ],
          },
        }),
      );
      await req.response.close();
    });
  });

  tearDownAll(() async {
    await server.close(force: true);
  });

  LegadoBookService service() => LegadoBookService(
    client: http.Client(),
    store: LegadoSourceStore.instance,
  );

  test('jsonpath 字段：地址按 URL 规则解析相对路径', () async {
    final src = LegadoBookSource.tryFromJson({
      'bookSourceUrl': 'https://list-batch.example.com',
      'bookSourceName': '列表批量源',
      'bookSourceType': 0,
      'searchUrl': '$base/search?q={{key}}',
      'ruleSearch': _jsonRules(),
    })!;
    final hits = await service().search(src, '关键词');
    expect(hits.map((b) => b.bookUrl), [
      '$base/book/1',
      '$base/book/2',
      '$base/book/3',
    ]);
    expect(hits.map((b) => b.coverUrl).first, contains('/cover/1.jpg'));
  });

  test('自包含 @js: 字段整页只求值一次，结果与逐条一致', () async {
    final src = LegadoBookSource.tryFromJson({
      'bookSourceUrl': 'https://list-batch.example.com',
      'bookSourceName': '列表批量源',
      'bookSourceType': 0,
      'searchUrl': '$base/search?q={{key}}',
      'ruleSearch': _jsonRules(jsFields: true),
    })!;
    final hits = await service().search(src, '关键词');
    expect(hits.length, 3);
    expect(hits.map((b) => b.name), ['书1', '书2', '书3']);
    expect(hits.map((b) => b.author), ['作者1', '作者2', '作者3']);
    expect(hits.first.lastChapter, '第1章');
  });
}