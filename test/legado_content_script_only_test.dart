import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 正文规则整条是脚本、脚本自己发请求时，引擎不该先把 `chapter.url` 拉一遍。
/// 番茄这类源的正文地址就是几十 KB 的详情页，白拉一次等于每章多 0.4 秒。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final sourceJson = '''
{
  "bookSourceName": "正文脚本源",
  "bookSourceUrl": "https://legado.example.test",
  "ruleContent": {
    "content": "@js:(function(){var d=JSON.parse(String(java.ajax('https://legado.example.test/api/chapter?item_id=9')));return d.content;})()"
  }
}
''';

  test('纯脚本正文规则不预取 chapter.url', () async {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    final source = LegadoBookSource.parseJsonText(sourceJson).first;

    final hits = <String>[];
    final client = MockClient((request) async {
      hits.add(request.url.path);
      if (request.url.path == '/api/chapter') {
        return http.Response(
          '{"content":"<p>第一段</p><p>第二段</p>"}',
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }
      if (request.url.path == '/page/1') {
        return http.Response('<html>detail page</html>', 200);
      }
      return http.Response('', 404);
    });

    final service = LegadoBookService(
      client: client,
      store: LegadoSourceStore.instance,
    );
    final content = await service.content(
      source,
      LegadoBookItem(
        sourceUrl: 'https://legado.example.test',
        sourceName: '正文脚本源',
        name: '书',
        bookUrl: 'https://legado.example.test/page/1',
      ),
      const LegadoChapterItem(index: 0, title: '第1章', url: 'https://legado.example.test/page/1'),
    );

    expect(content.paragraphs, ['第一段', '第二段']);
    expect(hits, isNot(contains('/page/1')), reason: '脚本不读 result，不该预取详情页');
    expect(hits, contains('/api/chapter'));
  });

  test('脚本读 result 时仍然预取', () async {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    final source = LegadoBookSource.parseJsonText('''
{
  "bookSourceName": "正文脚本源2",
  "bookSourceUrl": "https://legado.example.test",
  "ruleContent": {
    "content": "@js:(function(){return String(result);})()"
  }
}
''').first;

    final hits = <String>[];
    final client = MockClient((request) async {
      hits.add(request.url.path);
      if (request.url.path == '/page/1') {
        return http.Response(
          '<p>正文来自页面</p>',
          200,
          headers: {'content-type': 'text/html; charset=utf-8'},
        );
      }
      return http.Response('', 404);
    });

    final service = LegadoBookService(
      client: client,
      store: LegadoSourceStore.instance,
    );
    final content = await service.content(
      source,
      LegadoBookItem(
        sourceUrl: 'https://legado.example.test',
        sourceName: '正文脚本源2',
        name: '书',
        bookUrl: 'https://legado.example.test/page/1',
      ),
      const LegadoChapterItem(index: 0, title: '第1章', url: 'https://legado.example.test/page/1'),
    );

    expect(hits, contains('/page/1'));
    expect(content.rawText, contains('正文来自页面'));
  });
}