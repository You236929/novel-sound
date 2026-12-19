import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/pages/legado_book_pages.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 发现 / 搜索翻页回归：列表滚到底要能继续取第 2、3 页，
/// 服务端返回空页或重复数据时停止。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });

  test('search 会把 page 带进请求', () async {
    final pages = <String>[];
    final svc = LegadoBookService(client: _pagedClient(pages));
    final source = _searchSource();
    await svc.search(source, '变身', page: 1);
    await svc.search(source, '变身', page: 2);
    expect(pages, ['1', '2']);
  });

  test('explore 会把 page 带进请求', () async {
    final pages = <String>[];
    final svc = LegadoBookService(client: _pagedClient(pages));
    final source = _exploreSource();
    await svc.explore(source, 'https://api.test/explore?page={{page}}', page: 1);
    await svc.explore(source, 'https://api.test/explore?page={{page}}', page: 2);
    expect(pages, ['1', '2']);
  });

  testWidgets('发现列表滚到底会追加下一页', (tester) async {
    final pages = <String>[];
    final svc = LegadoBookService(client: _pagedClient(pages));
    final source = _exploreSource();

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LegadoSourceHomeBody(source: source, service: svc),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('第 1 页书 1'), findsOneWidget);

    // 滚到底触发翻页
    await tester.drag(find.byType(ListView).last, const Offset(0, -1200));
    await tester.pumpAndSettle();

    expect(find.text('第 2 页书 1'), findsOneWidget);
    expect(pages, contains('2'));
  });

  testWidgets('单书源搜索滚到底会追加下一页', (tester) async {
    final pages = <String>[];
    final svc = LegadoBookService(client: _pagedClient(pages));
    final source = _searchSource();

    await tester.pumpWidget(
      MaterialApp(
        home: LegadoSearchPage(
          initialSource: source,
          initialQuery: '变身',
          bookService: svc,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('第 1 页书 1'), findsOneWidget);

    await tester.drag(find.byType(ListView).last, const Offset(0, -1200));
    await tester.pumpAndSettle();

    expect(find.text('第 2 页书 1'), findsOneWidget);
  });
}

/// 分页假服务端：按 `page` 返回不同的书名，第 3 页起为空。
http.Client _pagedClient(List<String> pages) => MockClient((req) async {
  // 请求前可能有「cookie 预热」打向书源主页，那种请求没有 page 参数。
  final page = req.url.queryParameters['page'];
  if (page == null) return http.Response('ok', 200);
  pages.add(page);
  final n = int.tryParse(page) ?? 1;
  final books = n > 2
      ? <Map<String, dynamic>>[]
      : [
          for (var i = 1; i <= 3; i++)
            {
              'id': '$n$i',
              'title': '第 $n 页书 $i',
              'authors': '作者$i',
              'brief': '简介',
              'finished': '0',
            },
        ];
  return http.Response(
    jsonEncode({
      'code': 0,
      'data': {
        'data': books,
        'novels': books,
      },
    }),
    200,
    headers: {'content-type': 'application/json'},
  );
});

LegadoBookSource _searchSource() => LegadoBookSource.parseJsonText(
  jsonEncode([
    {
      'bookSourceUrl': 'https://api.test',
      'bookSourceName': '分页搜索源',
      'bookSourceType': 0,
      'searchUrl': 'https://api.test/search?keyword={{key}}&page={{page}}',
      'ruleSearch': {
        'bookList': 'data.data[*]',
        'name': 'title',
        'author': 'authors',
        'intro': 'brief',
        'bookUrl': 'https://api.test/book/{{\$.id}}',
      },
    },
  ]),
).first;

LegadoBookSource _exploreSource() => LegadoBookSource.parseJsonText(
  jsonEncode([
    {
      'bookSourceUrl': 'https://api.test',
      'bookSourceName': '分页发现源',
      'bookSourceType': 0,
      'exploreUrl': '全部::https://api.test/explore?page={{page}}',
      'ruleExplore': {
        'bookList': 'data.novels[*]',
        'name': 'title',
        'author': 'authors',
        'intro': 'brief',
        'bookUrl': 'https://api.test/book/{{\$.id}}',
      },
    },
  ]),
).first;