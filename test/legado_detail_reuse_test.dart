import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/pages/detail_page.dart';
import 'package:fqapp/pages/series_detail_page.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_fanqie.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 书源作品的详情页**按类型复用番茄界面**，以及「复用了界面却没有章节」的回归。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });

  testWidgets('小说：进番茄 DetailPage，目录有章节', (tester) async {
    final svc = _service(bookSourceType: 0);
    final source = _source(bookSourceType: 0);
    final book = _book();

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => LegadoFanqie.openDetail(
                context,
                source: source,
                book: book,
                service: svc,
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pumpAndSettle(const Duration(milliseconds: 100));

    expect(find.byType(DetailPage), findsOneWidget);
    expect(find.textContaining('第一章 山边小村'), findsWidgets);
  });

  for (final (sourceType, kind) in [(2, 'manga'), (1, 'audio')]) {
    testWidgets('bookSourceType=$sourceType：进番茄 $kind 详情页', (tester) async {
      final svc = _service(bookSourceType: sourceType);
      final source = _source(bookSourceType: sourceType);

      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () => LegadoFanqie.openDetail(
                  context,
                  source: source,
                  book: _book(),
                  service: svc,
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pumpAndSettle(const Duration(milliseconds: 100));

      final page = tester.widget<DetailPage>(find.byType(DetailPage));
      // 漫画 / 听书复用同一个番茄详情页，靠 item.kind 走进各自的阅读器。
      expect(page.item.kind, kind);
      expect(find.textContaining('山边小村'), findsWidgets);
    });
  }

  testWidgets('视频：进番茄短剧详情页，选集有剧集', (tester) async {
    final svc = _service(bookSourceType: 4);
    final source = _source(bookSourceType: 4);
    final book = _book();

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => LegadoFanqie.openDetail(
                context,
                source: source,
                book: book,
                service: svc,
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pumpAndSettle(const Duration(milliseconds: 100));

    // 视频类与其他三类一致，都进番茄 DetailPage（kind=video 走短剧版式）。
    expect(find.byType(DetailPage), findsOneWidget);
    expect(find.byType(SeriesDetailPage), findsNothing);
    final page = tester.widget<DetailPage>(find.byType(DetailPage));
    // 选集来自书源目录（书源没有分集概念，标题照抄章节名）。选集格子要滚到
    // 列表下方才渲染，这里直接验证注入给页面的目录加载器。
    final volumes = await page.directoryLoader!(page.item.id);
    final episodes = volumes.expand((volume) => volume).toList();
    expect(episodes, hasLength(3));
    expect(episodes.first.title, contains('山边小村'));
  });
}

LegadoBookSource _source({required int bookSourceType}) {
  return LegadoBookSource.tryFromJson({
    'bookSourceUrl': 'test-source',
    'bookSourceName': '测试源',
    'bookSourceType': bookSourceType,
    'header': '{"Referer":"https://example.com/"}',
    'ruleBookInfo': {
      'name': r'$.name',
      'author': r'$.author',
      'intro': r'$.intro',
      'tocUrl': r'https://example.com/toc?bid={{$.bookId}}',
    },
    'ruleToc': {
      'chapterList': r'$.rows[*]',
      'chapterName': r'$.name',
      'chapterUrl': r'https://example.com/chapter/{{$.id}}',
    },
    'ruleContent': {'content': r'$.text'},
  })!;
}

LegadoBookItem _book() => const LegadoBookItem(
  sourceUrl: 'test-source',
  sourceName: '测试源',
  bookUrl: 'https://example.com/info?bid=42',
  name: '测试书',
);

LegadoBookService _service({required int bookSourceType}) {
  return LegadoBookService(
    client: MockClient((request) async {
      final path = request.url.path;
      if (path.contains('/info')) {
        return _json({
          'name': '测试书',
          'author': '作者甲',
          'intro': '简介',
          'bookId': '42',
        });
      }
      if (path.contains('/toc')) {
        return _json({
          'rows': [
            {'id': '1', 'name': '第一章 山边小村'},
            {'id': '2', 'name': '第二章 青牛镇'},
            {'id': '3', 'name': '第三章 七玄门'},
          ],
        });
      }
      return _json({'text': '正文'});
    }),
  );
}

http.Response _json(Map<String, dynamic> body) => http.Response(
  jsonEncode(body),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);
