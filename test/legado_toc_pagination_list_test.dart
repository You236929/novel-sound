import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// 目录分页和正文分页是同一种语义：`nextTocUrl` 一次给几个地址就排几页。
/// 示例源A 干脆在 `chapterList` 脚本里自己 `ajaxAll` 合并多页目录，
/// 示例源B 用普通选择器；两种都要能拿全。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final sourceJson = '''
{
  "bookSourceName": "目录分页源",
  "bookSourceUrl": "https://legado.example.test",
  "ruleToc": {
    "chapterList": "id.list@li@a",
    "chapterName": "text",
    "chapterUrl": "href",
    "nextTocUrl": "<js>\\nvar u='https://legado.example.test/b/';\\n['2','3'].map(function(i){return u+i+'.html';});\\n</js>"
  }
}
''';

  test('nextTocUrl 返回多个地址时按顺序合并，每页只请求一次', () async {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    final source = LegadoBookSource.parseJsonText(sourceJson).first;

    final hits = <String>[];
    final client = MockClient((request) async {
      hits.add(request.url.path);
      final n = request.url.path.split('/').last.split('.').first;
      return http.Response(
        '<html><body><ul id="list">'
        '<li><a href="/b/${n}a.html">第$n页甲</a></li>'
        '<li><a href="/b/${n}b.html">第$n页乙</a></li>'
        '</ul></body></html>',
        200,
        headers: {'content-type': 'text/html; charset=utf-8'},
      );
    });

    final service = LegadoBookService(
      client: client,
      store: LegadoSourceStore.instance,
    );
    final toc = await service.toc(
      source,
      LegadoBookItem(
        sourceUrl: 'https://legado.example.test',
        sourceName: '目录分页源',
        name: '书',
        bookUrl: 'https://legado.example.test/b/1.html',
      ),
    );

    expect(toc.map((c) => c.title).toList(), [
      '第1页甲',
      '第1页乙',
      '第2页甲',
      '第2页乙',
      '第3页甲',
      '第3页乙',
    ]);
    for (final n in ['1', '2', '3']) {
      expect(
        hits.where((p) => p == '/b/$n.html').length,
        1,
        reason: '/b/$n.html 只该请求一次',
      );
    }
  });
}
