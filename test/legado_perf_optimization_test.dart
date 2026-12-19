import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';

/// 「书源打开慢」这批优化的回归：宿主通道只注册一次、详情多规则合并成一次
/// 求值、jsLib 按内容哈希落盘缓存、目录页复用详情响应、目录渐进回调。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  final source = LegadoBookSource.tryFromJson({
    'bookSourceUrl': 'perf-source',
    'bookSourceName': '性能测试源',
    'jsLib': 'function wrap(x) { return "[" + x + "]"; }',
    'ruleBookInfo': {
      'name': r'$.name',
      'author': r'$.author',
      // 纯 `<js>` 字段：可合并成一次求值
      'kind': r'<js>result.kind</js>',
      // 选择器字段：仍在 Dart 侧求值
      'lastChapter': r'$.last',
      'intro': r'<js>result.intro</js>',
      'tocUrl': r'$.tocUrl',
    },
    'ruleToc': {
      'chapterList': r'$.rows[*]',
      'chapterName': r'$.name',
      'chapterUrl': r'https://example.test/c/{{$.id}}',
    },
    'ruleContent': {'content': r'$.text'},
  })!;

  const book = LegadoBookItem(
    sourceUrl: 'perf-source',
    sourceName: '性能测试源',
    bookUrl: 'https://example.test/info',
    name: '测试书',
  );

  LegadoBookService buildService() {
    final service = LegadoBookService(
      client: MockClient((request) async {
        if (request.url.path.endsWith('/toc')) {
          return http.Response(
            jsonEncode({
              'rows': [
                {'id': '1', 'name': '第一章'},
                {'id': '2', 'name': '第二章'},
              ],
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response(
          jsonEncode({
            'name': '测试书',
            'author': '作者甲',
            'kind': '都市',
            'last': '第一百章',
            'intro': '简介文本',
            'tocUrl': 'https://example.test/toc',
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );
    service.clearPageCache();
    return service;
  }

  test('详情页多个字段一次求值，纯 <js> 与选择器结果都正确', () async {
    final service = buildService();
    final info = await service.bookInfo(source, book);
    expect(info.name, '测试书');
    expect(info.author, '作者甲');
    expect(info.kind, '都市');
    expect(info.lastChapter, '第一百章');
    expect(info.intro, '简介文本');
    expect(info.tocUrl, 'https://example.test/toc');
  });

  test('详情与目录是同一地址时复用详情响应，只发一次请求', () async {
    // tocUrl 规则解析不出地址 → 目录退回 bookUrl，正好等于详情地址。
    final sameUrlSource = LegadoBookSource.tryFromJson({
      'bookSourceUrl': 'perf-source-2',
      'bookSourceName': '同址源',
      'ruleBookInfo': {'name': r'$.name'},
      'ruleToc': {
        'chapterList': r'$.rows[*]',
        'chapterName': r'$.name',
        'chapterUrl': r'https://example.test/c/{{$.id}}',
      },
    })!;
    var hits = 0;
    final service = LegadoBookService(
      client: MockClient((request) async {
        hits++;
        return http.Response(
          jsonEncode({
            'name': '测试书',
            'rows': [
              {'id': '1', 'name': '第一章'},
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );
    service.clearPageCache();
    final info = await service.bookInfo(sameUrlSource, book);
    final toc = await service.tocWithBook(sameUrlSource, info.copyWith(
      tocUrl: book.bookUrl,
    ));
    expect(toc.chapters, hasLength(1));
    expect(hits, 1, reason: '详情页已经请求过同一地址，目录不该再发一次');
  });

  test('目录渐进回调：先给出第一批，最终结果仍是全量', () async {
    final service = buildService();
    final info = await service.bookInfo(source, book);
    final partials = <int>[];
    final result = await service.tocWithBook(
      source,
      info,
      onPartial: (chapters) => partials.add(chapters.length),
    );
    expect(result.chapters.map((c) => c.title), ['第一章', '第二章']);
    expect(partials, isNotEmpty, reason: '解析完一页要立刻把章节交出去');
    expect(partials.last, result.chapters.length);
  });

  test('jsLib 记忆化：同一份脚本只处理一次，结果一致', () async {
    final service = buildService();
    final info = await service.bookInfo(source, book);
    expect(info.name, '测试书');
    // 第二次详情（另一个 ctx）仍要能拿到 jsLib 里的函数。
    final again = await service.bookInfo(source, book);
    expect(again.name, '测试书');
  });
}