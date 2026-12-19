import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// QQ 阅读（DEMO 系）书源的回归。
///
/// 线上现象：`f24cbbf3…` 这个源打开详情显示「无法获取章节」。实测它依赖的
/// `bookshelf.html5.site23.test/qbread/api/book/all-chapter` 对匿名请求恒返回
/// `{"ret":0,"rows":[]}`，详情接口 `intro-info` 返回
/// `{"ret":-99,"code":-99,"message":"…"}`。客户端原来把这两种响应当成正常
/// 数据，目录解析出空列表后静默返回，界面上只剩「暂无章节」。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late LegadoBookSource source;

  setUpAll(() {
    final raw = File(
      'test/fixtures/legado/ranking_source.json',
    ).readAsStringSync();
    source = LegadoBookSource.parseJsonText(raw).first;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });

  group('TAF 风格错误响应', () {
    test('ret/code 为负且带 message 判为接口错误', () {
      final err = legadoApiError(
        '{"ret":-99,"code":-99,"message":"Unknow taf error, '
        'controller.adread.getIntroInfo throw error"}',
      );
      expect(err, isNotNull);
      expect(err, contains('-99'));
      expect(err, contains('Unknow taf error'));
    });

    test('空目录响应本身不是错误（交给目录解析报）', () {
      expect(legadoApiError('{"ret":0,"rows":[],"bookId":"1100000465030"}'), isNull);
    });
  });

  test('目录接口返回空 rows：抛出带地址与响应片段的错误', () async {
    final svc = LegadoBookService(
      client: MockClient((request) async {
        if (request.url.path.contains('all-chapter')) {
          return http.Response(
            '{"ret":0,"rows":[],"bookId":"1100000465030"}',
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response(
          '{"resourceName":"凡人修仙传","resourceID":"1100000465030",'
          '"data":{"bookInfo":{"author":"忘语"}}}',
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );

    final book = await svc.bookInfo(
      source,
      const LegadoBookItem(
        sourceUrl: 'DragonQuestdemox',
        sourceName: '  🐧DEMO  qq男榜',
        bookUrl:
            'https://bookshelf.html5.site23.test/qbread/api/novel/intro-info'
            '?bookid=1100000465030',
        name: '凡人修仙传',
      ),
    );
    // tocUrl 里的 `{{$.resourceID}}` 要正确代进详情解析出的 bookId。
    expect(book.tocUrl, contains('bookId=1100000465030'));

    await expectLater(
      svc.toc(source, book),
      throwsA(
        isA<LegadoJsRuleException>().having(
          (e) => e.toString(),
          'message',
          allOf(contains('目录为空'), contains('all-chapter'), contains('rows')),
        ),
      ),
    );
  });
}