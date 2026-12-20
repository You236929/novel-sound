import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/pages/legado_book_pages.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_explore_cache.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 发现页缓存：解析好的频道与书要能落盘复用、规则变化/手动刷新要能正常失效。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });

  LegadoBookSource exploreSource({String name = '缓存源'}) =>
      LegadoBookSource.tryFromJson({
        'bookSourceUrl': 'cache-source',
        'bookSourceName': name,
        'exploreUrl': '频道A::https://api.test/a',
        'ruleExplore': {
          'bookList': r'$.rows[*]',
          'name': r'$.name',
          'author': r'$.author',
          'bookUrl': r'$.url',
        },
      })!;

  MockClient exploreClient(List<String> hits, {String bookName = '缓存书'}) =>
      MockClient((request) async {
        hits.add(request.url.toString());
        return http.Response(
          jsonEncode({
            'rows': [
              {'name': bookName, 'author': '作者甲', 'url': 'https://api.test/b/1'},
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      });

  test('快照落盘后能读回频道、书与选中频道', () async {
    final source = exploreSource();
    await LegadoExploreCache.instance.save(
      source: source,
      channels: const [
        LegadoExploreChannel(title: '频道A', url: 'https://api.test/a'),
        LegadoExploreChannel(title: '频道B', url: 'https://api.test/b'),
      ],
      booksByChannel: {
        'https://api.test/a': const [
          LegadoBookItem(
            sourceUrl: 'cache-source',
            sourceName: '缓存源',
            bookUrl: 'https://api.test/b/1',
            name: '缓存书',
            author: '作者甲',
          ),
        ],
        'https://api.test/b': const [
          LegadoBookItem(
            sourceUrl: 'cache-source',
            sourceName: '缓存源',
            bookUrl: 'https://api.test/b/2',
            name: '第二频道的书',
          ),
        ],
      },
      channelIndex: 1,
    );

    final snapshot = await LegadoExploreCache.instance.read(source);
    expect(snapshot, isNotNull);
    expect(snapshot!.channels.map((c) => c.title), ['频道A', '频道B']);
    expect(snapshot.channelIndex, 1);
    expect(snapshot.books.single.name, '第二频道的书');
    expect(LegadoExploreCache.instance.isStale(snapshot), isFalse);
  });

  test('书源规则变化后旧缓存自动失效', () async {
    final source = exploreSource();
    await LegadoExploreCache.instance.save(
      source: source,
      channels: const [
        LegadoExploreChannel(title: '频道A', url: 'https://api.test/a'),
      ],
      booksByChannel: {
        'https://api.test/a': const [
          LegadoBookItem(
            sourceUrl: 'cache-source',
            sourceName: '缓存源',
            bookUrl: 'https://api.test/b/1',
            name: '缓存书',
          ),
        ],
      },
    );
    expect(await LegadoExploreCache.instance.read(source), isNotNull);

    // 规则改了（exploreUrl 不再是同一个）→ 指纹变化 → 缓存作废。
    final changed = source.copyWith(
      exploreUrl: '频道A::https://api.test/a2',
    );
    expect(await LegadoExploreCache.instance.read(changed), isNull);
  });

  test('手动失效后读不到缓存', () async {
    final source = exploreSource();
    await LegadoExploreCache.instance.save(
      source: source,
      channels: const [
        LegadoExploreChannel(title: '频道A', url: 'https://api.test/a'),
      ],
      booksByChannel: {
        'https://api.test/a': const [
          LegadoBookItem(
            sourceUrl: 'cache-source',
            sourceName: '缓存源',
            bookUrl: 'https://api.test/b/1',
            name: '缓存书',
          ),
        ],
      },
    );
    await LegadoExploreCache.instance.invalidate(source);
    expect(await LegadoExploreCache.instance.read(source), isNull);
  });

  testWidgets('进入书源首页先用缓存直出，不再等发现规则解析', (tester) async {
    final source = exploreSource();
    final firstHits = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LegadoSourceHomeBody(
            source: source,
            service: LegadoBookService(client: exploreClient(firstHits)),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('缓存书'), findsOneWidget);
    expect(firstHits, isNotEmpty);

    // 缓存写好了：换一个「会失败」的客户端重新进页面，仍然能看到书。
    final failing = <String>[];
    final failingClient = MockClient((request) async {
      failing.add(request.url.toString());
      return http.Response('boom', 500);
    });
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LegadoSourceHomeBody(
            source: source,
            service: LegadoBookService(client: failingClient),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('缓存书'), findsOneWidget);
    expect(failing, isEmpty, reason: '缓存新鲜时不该再请求发现接口');
  });

  testWidgets('「刷新发现」会作废缓存并重新请求', (tester) async {
    final source = exploreSource();
    final hits = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LegadoSourceHomeBody(
            source: source,
            service: LegadoBookService(client: exploreClient(hits)),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final before = hits.length;

    await tester.tap(find.text('刷新发现'));
    await tester.pumpAndSettle();
    expect(hits.length, greaterThan(before), reason: '刷新必须重新打接口');
  });

  testWidgets('一页 100 条时分批上屏，但缓存仍写完整 100 条', (tester) async {
    final source = exploreSource(name: '大列表源');
    final hits = <String>[];
    final client = MockClient((request) async {
      hits.add(request.url.toString());
      return http.Response(
        jsonEncode({
          'rows': [
            for (var i = 1; i <= 100; i++)
              {'name': '书$i', 'author': '作者甲', 'url': 'https://api.test/b/$i'},
          ],
        }),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: LegadoSourceHomeBody(
            source: source,
            service: LegadoBookService(client: client),
          ),
        ),
      ),
    );
    // 只等一帧：此时列表里只该有首批 20 条。
    await tester.pump();
    await tester.pump();
    expect(find.text('书1'), findsOneWidget);
    expect(find.text('书100'), findsNothing, reason: '首批之外的还没上屏');

    // 全部补齐后仍能滚到最后一条的数据（缓存里必须是完整的 100 条）。
    await tester.pumpAndSettle();
    final snap = await LegadoExploreCache.instance.read(source);
    expect(snap, isNotNull);
    expect(snap!.booksByChannel['https://api.test/a']?.length, 100);
  });
}
