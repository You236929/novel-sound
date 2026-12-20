import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_fanqie.dart';

/// 书源的 `ruleToc.isVolume` 命中时是卷分隔行：它自己不该变成可点的章节，
/// 之后的章节要带上卷名，详情页目录才能照番茄的样子折叠成「卷名 + 章节」。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() => SharedPreferences.setMockInitialValues({}));

  final source = LegadoBookSource.tryFromJson({
    'bookSourceUrl': 'test-source',
    'bookSourceName': '测试源',
    'ruleBookInfo': {
      'name': r'$.name',
      'tocUrl': r'https://example.com/toc',
    },
    'ruleToc': {
      'chapterList': r'$.rows[*]',
      'chapterName': r'$.name',
      'chapterUrl': r'https://example.com/chapter/{{$.id}}',
      'isVolume': r'$.volume',
    },
    'ruleContent': {'content': r'$.text'},
  })!;

  final book = const LegadoBookItem(
    sourceUrl: 'test-source',
    sourceName: '测试源',
    bookUrl: 'https://example.com/info',
    tocUrl: 'https://example.com/toc',
    name: '测试书',
  );

  LegadoBookService service() => LegadoBookService(
    client: MockClient((request) async {
      if (request.url.path.contains('/toc')) {
        return http.Response(
          jsonEncode({
            'rows': [
              {'id': '0', 'name': '第一卷 初入江湖', 'volume': 'true'},
              {'id': '1', 'name': '第一章 出门'},
              {'id': '2', 'name': '第二章 遇敌'},
              {'id': '3', 'name': '第二卷 风起', 'volume': 'true'},
              {'id': '4', 'name': '第三章 再会'},
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }
      return http.Response(
        jsonEncode({'name': '测试书'}),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    }),
  );

  test('卷分隔行不当作章节，后续章节带上卷名', () async {
    final result = await service().tocWithBook(source, book);
    final chapters = result.chapters.where((c) => !c.isVolume).toList();
    expect(chapters.map((c) => c.title), ['第一章 出门', '第二章 遇敌', '第三章 再会']);
    expect(chapters.map((c) => c.volumeName), ['第一卷 初入江湖', '第一卷 初入江湖', '第二卷 风起']);
  });

  test('详情页目录按卷分组，卷名与章数正确', () async {
    final volumes = await LegadoFanqie.directory(
      source,
      book,
      service: service(),
    );
    expect(volumes, hasLength(2));
    expect(volumes[0].map((c) => c.title), ['第一章 出门', '第二章 遇敌']);
    expect(volumes[0].every((c) => c.volumeName == '第一卷 初入江湖'), isTrue);
    expect(volumes[1].map((c) => c.title), ['第三章 再会']);
    expect(volumes[1].single.volumeName, '第二卷 风起');
  });

  test('没有 isVolume 规则时是单卷，卷名为空', () async {
    final plain = LegadoBookSource.tryFromJson({
      'bookSourceUrl': 'plain',
      'bookSourceName': '无卷源',
      'ruleBookInfo': {'name': r'$.name', 'tocUrl': r'https://example.com/toc'},
      'ruleToc': {
        'chapterList': r'$.rows[*]',
        'chapterName': r'$.name',
        'chapterUrl': r'https://example.com/chapter/{{$.id}}',
      },
      'ruleContent': {'content': r'$.text'},
    })!;
    final volumes = await LegadoFanqie.directory(
      plain,
      const LegadoBookItem(
        sourceUrl: 'plain',
        sourceName: '无卷源',
        bookUrl: 'https://example.com/info',
        tocUrl: 'https://example.com/toc',
        name: '测试书',
      ),
      service: service(),
    );
    expect(volumes, hasLength(1));
    expect(volumes.single.every((c) => c.volumeName.isEmpty), isTrue);
  });
}