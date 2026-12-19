import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/pages/legado_book_pages.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_reader_bridge.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/services/plugin_manager.dart';
import 'package:fqapp/widgets/book_source_switcher.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const searchOnlyLegado = LegadoBookSource(
    bookSourceUrl: 'https://search-only.example.test',
    bookSourceName: '纯搜索社区源',
    bookSourceGroup: '精选',
    searchUrl: 'https://search-only.example.test/s?q={{key}}',
    ruleSearch: LegadoSearchRule(
      bookList: '.item',
      name: 'a@text',
      bookUrl: 'a@href',
    ),
  );

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });

  test(
    'LegadoReaderBridge remembers book metadata and produces scoped IDs',
    () async {
      const book = LegadoBookItem(
        sourceUrl: 'https://search-only.example.test',
        sourceName: '纯搜索社区源',
        bookUrl: 'https://search-only.example.test/book/42',
        name: '凡人修仙传',
        author: '忘语',
      );
      expect(LegadoReaderBridge.isLegadoBookId(book.scopedBookId), isTrue);

      await LegadoReaderBridge.rememberBook(searchOnlyLegado, book);
      final loaded = await LegadoReaderBridge.loadRememberedBook(
        book.scopedBookId,
      );
      expect(loaded, isNotNull);
      expect(loaded!.name, '凡人修仙传');
      expect(loaded.bookUrl, book.bookUrl);

      final media = LegadoReaderBridge.toShelfMediaItem(searchOnlyLegado, book);
      expect(LegadoReaderBridge.isLegadoItem(media), isTrue);
      expect(media.source, searchOnlyLegado.sourceKey);
      expect(media.kind, 'book');
    },
  );

  test('书架条目的 kind 按图书类型给：漫画必须是 manga，下载才不会报错', () {
    final source = LegadoBookSource.parseJsonText(
      jsonEncode([
        {
          'bookSourceUrl': 'https://kind.test',
          'bookSourceName': 'kind 测试源',
          'bookSourceType': 0,
        },
      ]),
    ).first;
    LegadoBookItem book(int type) => LegadoBookItem(
      sourceUrl: source.bookSourceUrl,
      sourceName: source.bookSourceName,
      bookUrl: 'https://kind.test/b$type',
      name: '书$type',
      type: type,
    );
    expect(LegadoReaderBridge.toShelfMediaItem(source, book(8)).kind, 'book');
    expect(
      LegadoReaderBridge.toShelfMediaItem(source, book(64)).kind,
      'manga',
    );
    expect(
      LegadoReaderBridge.toShelfMediaItem(source, book(32)).kind,
      'audio',
    );
    expect(
      LegadoReaderBridge.toShelfMediaItem(source, book(4)).kind,
      'video',
    );
  });

  testWidgets(
    'BookSourceSwitcherChip switches between default, Legado, and WASM sources side-by-side',
    (tester) async {
      await LegadoSourceStore.instance.upsertAll([searchOnlyLegado]);
      await PluginManager.instance.setActiveSource(null);
      await LegadoSourceStore.instance.setActiveSource(null);

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(body: Center(child: BookSourceSwitcherChip())),
        ),
      );
      expect(find.text('默认书源'), findsOneWidget);

      await tester.tap(find.text('默认书源'));
      await tester.pumpAndSettle();

      expect(find.text('内置默认（番茄）'), findsOneWidget);
      expect(find.text('社区书源（Legado JSON）'), findsOneWidget);
      expect(find.text('插件书源（WASM）'), findsOneWidget);
      expect(find.text('当前'), findsOneWidget);
      expect(find.text('纯搜索社区源'), findsOneWidget);

      await tester.tap(find.text('纯搜索社区源'));
      await tester.pumpAndSettle();

      expect(LegadoSourceStore.instance.activeSource?.bookSourceName, '纯搜索社区源');
      expect(PluginManager.instance.activePlugin, isNull);
    },
  );

  testWidgets(
    'LegadoSourceHomeBody shows explicit degradation when source has no exploreUrl',
    (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(body: LegadoSourceHomeBody(source: searchOnlyLegado)),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('当前 Legado 书源未配置「发现」频道'), findsOneWidget);
      expect(find.text('搜索本书源'), findsWidgets);
      expect(find.text('切回默认书源'), findsOneWidget);
    },
  );
}
