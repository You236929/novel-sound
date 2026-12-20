import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// 正文分页有两种书源写法，引擎都要走通：
///
/// * 链式：`nextContentUrl` 每页只给一个地址（`text.下一页@href`）；
/// * 一次性给全：脚本直接返回这一章的所有分页（示例源A `/${cid}-1..4.html`）。
///
/// 只取 `first` 会让第二种永远只读到第一页，表现就是「正文下一页没解析」。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final sourceJson = '''
{
  "bookSourceName": "分页源",
  "bookSourceUrl": "https://legado.example.test",
  "ruleContent": {
    "content": "class.con@html",
    "nextContentUrl": "<js>\\nvar u = 'https://legado.example.test/b/';\\n['1','2','3'].map(function(i){return u + i + '.html';});\\n</js>"
  }
}
''';

  test('nextContentUrl 返回多个地址时逐页合并、不重复', () async {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    final source = LegadoBookSource.parseJsonText(sourceJson).first;

    final hits = <String>[];
    final client = MockClient((request) async {
      hits.add(request.url.path);
      final n = request.url.path.split('/').last.split('.').first;
      return http.Response(
        '<html><body><div class="con"><p>第$n页</p></div></body></html>',
        200,
        headers: {'content-type': 'text/html; charset=utf-8'},
      );
    });

    final service = LegadoBookService(
      client: client,
      store: LegadoSourceStore.instance,
    );
    final content = await service.content(
      source,
      LegadoBookItem(
        sourceUrl: 'https://legado.example.test',
        sourceName: '分页源',
        name: '书',
        bookUrl: 'https://legado.example.test/b/1.html',
      ),
      const LegadoChapterItem(
        index: 0,
        title: '第1章',
        url: 'https://legado.example.test/b/1.html',
      ),
    );

    expect(content.paragraphs, ['第1页', '第2页', '第3页']);
    // 每页只请求一次：visited 已经拦住了第二轮返回的 1/2/3。
    expect(hits.where((p) => p == '/b/1.html').length, 1);
    expect(hits.where((p) => p == '/b/2.html').length, 1);
    expect(hits.where((p) => p == '/b/3.html').length, 1);
  });
}
