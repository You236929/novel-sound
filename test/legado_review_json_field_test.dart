import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_rule_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 段评摘要的「取字段」快路径：
/// `summaryParagraphIndexRule` / `summaryCountRule` / `summaryParagraphDataRule`
/// 形如 `return String(JSON.parse(result).f)` 时，Dart 侧直接读已解码的 JSON，
/// 不再为每个条目、每个字段各起一次 JS 会话（84 段时约 440ms → 20ms）。
/// 认不出来的形状必须退回完整求值，行为一点不能变。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const indexRule =
      "@js:(function(){try{return String(JSON.parse(result).i);}catch(e){return '';}})()";
  const countRule =
      "@js:(function(){try{return String(JSON.parse(result).c);}catch(e){return '0';}})()";
  const dataRule =
      "@js:(function(){try{return String(JSON.parse(result).d);}catch(e){return '';}})()";

  const book = LegadoBookItem(
    sourceUrl: 'https://dp.example.test',
    sourceName: '段评源',
    bookUrl: 'https://dp.example.test/book/1',
    name: '示例书',
  );
  const chapter = LegadoChapterItem(
    index: 0,
    title: '第一章',
    url: 'https://dp.example.test/ch/1',
  );

  LegadoBookService serviceReturning(Object body) => LegadoBookService(
    client: MockClient(
      (request) async => http.Response.bytes(
        utf8.encode(jsonEncode(body)),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      ),
    ),
  );

  LegadoBookSource sourceWith({
    required String count,
    String data = dataRule,
  }) => LegadoBookSource(
    bookSourceUrl: 'https://dp.example.test',
    bookSourceName: '段评源',
    enabledCookieJar: false,
    ruleReview: LegadoReviewRule(
      enabled: true,
      reviewSummaryUrl: '@js:"https://dp.example.test/summary/1"',
      summaryListRule:
          '@js:(function(){var d=JSON.parse(result);return JSON.stringify(d.items);})()',
      summaryParagraphIndexRule: indexRule,
      summaryCountRule: count,
      summaryParagraphDataRule: data,
    ),
  );

  final summaryBody = {
    'items': [
      {'i': 2, 'c': 5, 'd': 'floor-2'},
      {'i': 1, 'c': 3, 'd': 'floor-1'},
      {'i': 3, 'c': 0, 'd': 'floor-3'},
      {'i': 4, 'd': 'missing-count'},
    ],
  };

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });

  group('jsonFieldName', () {
    test('认得 IIFE + try/catch 取字段', () {
      expect(LegadoRuleEngine.jsonFieldName(countRule), 'c');
      expect(LegadoRuleEngine.jsonFieldName('@js:JSON.parse(result).i'), 'i');
      expect(
        LegadoRuleEngine.jsonFieldName(
          '<js>return String(JSON.parse(result).content_md5);</js>',
        ),
        'content_md5',
      );
    });

    test('不是这个形状就返回 null', () {
      expect(LegadoRuleEngine.jsonFieldName(r'$.i'), isNull);
      expect(LegadoRuleEngine.jsonFieldName(''), isNull);
      // 带运算的必须走 JS，不能当字段直读
      expect(
        LegadoRuleEngine.jsonFieldName(
          "@js:(function(){return String(JSON.parse(result).c*2);})()",
        ),
        isNull,
      );
      // 嵌套字段不在快路径范围内
      expect(
        LegadoRuleEngine.jsonFieldName(
          "@js:(function(){return String(JSON.parse(result).user.name);})()",
        ),
        isNull,
      );
    });
  });

  group('reviewSummary 快路径', () {
    test('取字段结果与逐条求值一致', () async {
      final summary = await serviceReturning(
        summaryBody,
      ).reviewSummary(sourceWith(count: countRule), book, chapter);
      expect(summary.counts, {2: 5, 1: 3});
      expect(summary.paraData, {2: 'floor-2', 1: 'floor-1'});
    });

    test('形状不匹配时退回 JS 求值', () async {
      final summary = await serviceReturning(summaryBody).reviewSummary(
        sourceWith(count: '@js:(function(){return String(JSON.parse(result).c*2);})()'),
        book,
        chapter,
      );
      expect(summary.counts, {2: 10, 1: 6});
      expect(summary.paraData, {2: 'floor-2', 1: 'floor-1'});
    });

    test('字段缺失按空串处理，条目序号兜底为顺序号', () async {
      final summary = await serviceReturning(
        summaryBody,
      ).reviewSummary(sourceWith(count: countRule), book, chapter);
      // 第 4 条没有 c：计数 0，直接丢掉，不会挂出气泡
      expect(summary.counts.containsKey(4), isFalse);
    });
  });
}