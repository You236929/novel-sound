import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 真实书源端到端回归（离线）：用线上书源 `✿DEMO四合一（示例）✿` 的真实规则，
/// 配合与该 API 同构的模拟响应，验证 `jsLib + 发现/搜索/详情/目录/正文` 全链路。
///
/// 书源 JSON 存于 `test/fixtures/legado/collection_a.json`，避免网络抖动。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late LegadoBookSource source;

  setUpAll(() {
    final raw = File(
      'test/fixtures/legado/collection_a.json',
    ).readAsStringSync();
    source = LegadoBookSource.parseJsonText(raw).first;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });

  test('两个书源都能解析，jsLib 与规则齐全', () {
    final raw = File(
      'test/fixtures/legado/collection_a.json',
    ).readAsStringSync();
    final all = LegadoBookSource.parseJsonText(raw);
    expect(all, hasLength(2));
    for (final s in all) {
      expect(s.jsLib, contains('requestApiUrl'));
      expect(s.ruleToc?.chapterList, contains('formatMenus'));
      expect(s.ruleContent?.content, contains('requestApiUrl'));
    }
    expect(source.bookSourceName, contains('DEMO'));
    expect(source.jsLib, contains('requestApiUrl'));
    expect(source.ruleSearch?.bookList, isNotEmpty);
    expect(source.ruleToc?.chapterList, isNotEmpty);
    expect(source.ruleContent?.content, isNotEmpty);
    expect(source.loginUi, contains('获取Token'));
  });

  test('发现页：JS 频道 URL 可生成并能被拆成频道条目', () async {
    final svc = LegadoBookService(client: _apiClient());
    // 该源的 exploreUrl 返回 JSON.stringify(url)，解析后应得到 1 个频道。
    final channels = await svc.parseExploreChannels(source);
    expect(channels, hasLength(1));
    expect(channels.first.title, '全部');
    expect(channels.first.url, contains('type=all'));
  });

  test('搜索：规则字段全部解析（含 bookUrl 的 @js 二次拼装）', () async {
    final svc = LegadoBookService(client: _apiClient());
    final items = await svc.search(source, '变身');
    expect(items, hasLength(2));
    final first = items.first;
    expect(first.name, '变身之后');
    expect(first.author, '作者甲');
    expect(first.intro, '简介甲');
    expect(first.kind, contains('连载'));
    expect(first.lastChapter, '第 12 章');
    expect(first.wordCount, '12.3万字');
    // 该源 coverUrl 规则末尾跟了一个空字符串表达式（`getFileUrl(...)` 后换行 `""`），
    // 严格按「最后一条语句的值」求值结果为空，这里只要求不抛错。
    expect(first.coverUrl, anyOf(isEmpty, contains('/file/bucket-media')));
    // bookUrl 由 `id\n@js:` 拼成 /novel/info 请求地址
    expect(first.bookUrl, contains('/novel/info'));
    expect(first.bookUrl, contains('novelId=101'));
  });

  test('详情 + 目录 + 正文：三级规则串联可用', () async {
    final svc = LegadoBookService(client: _apiClient());
    final items = await svc.search(source, '变身');
    final book = items.first;

    final info = await svc.bookInfo(source, book);
    expect(info.name, '变身之后');
    expect(info.author, '作者甲');
    // 详情页的 kind 规则 `{{$.data.categories}}` / `{{$.data.tags}}` 是对整篇
    // 响应求值的（书源写法如此），因此这里能取到分类与标签。
    expect(info.kind, contains('都市'));
    expect(info.kind, contains('变身'));

    final toc = await svc.toc(source, info);
    expect(toc.length, greaterThanOrEqualTo(2));
    // 第一个是分卷标题，其后是章节
    expect(toc.first.title, '第一卷');
    final chapter = toc.firstWhere((c) => !c.isVolume);
    expect(chapter.title, '第 1 章');
    expect(chapter.url, startsWith('data:;base64,'));

    final content = await svc.content(source, info, chapter);
    expect(content.rawText, contains('这是第一章正文'));
  });
}

/// 与该 API 同构的模拟服务端：`{code:0,data:{...}}`。
http.Client _apiClient() {
  final hits = <String>[];
  return MockClient((req) async {
    hits.add(req.url.path);
    final path = req.url.path;
    if (path.endsWith('/console/explore')) {
      return _json({
        'code': 0,
        'data': [
          {
            'title': '全部',
            'url': 'https://www.site18.test/novel/explore?type=all',
          },
        ],
      });
    }
    if (path.endsWith('/novel/search')) {
      return _json({
        'code': 0,
        'data': {
          'data': [
            {
              'id': '101',
              'title': '变身之后',
              'authors': ['作者甲'],
              'brief': '简介甲',
              'cover': '/cover/1.jpg',
              'latestUpdate': '第 12 章',
              'finished': '0',
              'categories': ['都市'],
              'tags': ['变身'],
              'wordCountFormat': '12.3万字',
            },
            {
              'id': '102',
              'title': '变身之后 第二部',
              'authors': ['作者乙'],
              'brief': '简介乙',
              'cover': '/cover/2.jpg',
              'latestUpdate': '第 3 章',
              'finished': '1',
              'categories': ['奇幻'],
              'tags': ['变身'],
              'wordCountFormat': '3万字',
            },
          ],
        },
      });
    }
    if (path.endsWith('/novel/info')) {
      return _json({
        'code': 0,
        'data': {
          // 书源 tocUrl 规则把 `data.id` 做 base64 再在 chapterList 里
          // `java.hexDecodeToString`，所以这里给的是 id 的十六进制串。
          'id': '313031',
          'title': '变身之后',
          'authors': ['作者甲'],
          'brief': '简介甲',
          'cover': '/cover/1.jpg',
          'latestUpdate': '第 12 章',
          'finished': '0',
          'categories': ['都市'],
          'tags': ['变身'],
          'wordCountFormat': '12.3万字',
        },
      });
    }
    if (path.endsWith('/novel/catalog')) {
      return _json({
        'code': 0,
        'data': {
          'menus': [
            {
              'title': '第一卷',
              'children': [
                {
                  'id': '6331',
                  'title': '第 1 章',
                  'onlineTime': 1730000000000,
                  'volumeNum': 2000,
                  'limit': '游客',
                },
                {
                  'id': '6332',
                  'title': '第 2 章',
                  'onlineTime': 1730000100000,
                  'volumeNum': 2200,
                  'limit': '会员',
                },
              ],
            },
          ],
        },
      });
    }
    if (path.endsWith('/novel/cache')) {
      return _json({'code': 0, 'data': []});
    }
    if (path.endsWith('/novel/chap')) {
      return _json({
        'code': 0,
        'data': {'content': '这是第一章正文，${'很长' * 10}。'},
      });
    }
    return _json({'code': 401, 'msg': 'error', 'error': 'no token provided'});
  });
}

http.Response _json(Object body) => http.Response(
  jsonEncode(body),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);
