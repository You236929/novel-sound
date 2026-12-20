import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// `book.type` 支持：书源脚本可以按书籍类型动态改图书类型，
/// 8 小说 / 64 漫画 / 32 听书 / 4 视频。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });

  group('bookSourceType → 默认书类型（0 文本 / 1 音频 / 2 图片 / 3 下载 / 4 视频）', () {
    test('对照 Legado 的 BookSource.getBookType()', () {
      expect(legadoBookTypeOfSource(0), 8); // 文本
      expect(legadoBookTypeOfSource(1), 32); // 音频
      expect(legadoBookTypeOfSource(2), 64); // 图片（漫画）
      expect(legadoBookTypeOfSource(3), 136); // 文本 | 只提供下载
      expect(legadoBookTypeOfSource(4), 4); // 视频
    });

    test('视频源的书默认就是视频', () {
      expect(legadoBookKindOf(legadoBookTypeOfSource(4)), LegadoBookKind.video);
      expect(legadoBookKindOf(legadoBookTypeOfSource(2)), LegadoBookKind.comic);
      expect(legadoBookKindOf(legadoBookTypeOfSource(1)), LegadoBookKind.audio);
      expect(legadoBookKindOf(legadoBookTypeOfSource(0)), LegadoBookKind.novel);
      expect(legadoBookKindOf(legadoBookTypeOfSource(3)), LegadoBookKind.novel);
    });

    test('BookType 是位标志，组合值也能认对', () {
      expect(legadoBookKindOf(8 | 64), LegadoBookKind.comic);
      expect(legadoBookKindOf(8 | 4), LegadoBookKind.video);
      expect(legadoBookKindOf(8 | 128), LegadoBookKind.novel);
      expect(legadoBookKindOf(8 | 32), LegadoBookKind.audio);
    });
  });

  test('视频书源（bookSourceType=4）目录脚本不写 type，也按视频打开', () async {
    final source = _videoSource();
    final svc = LegadoBookService(client: _client());
    final result = await svc.tocWithBook(source, _book(source));
    expect(result.book.type, 4);
    expect(result.book.kindType, LegadoBookKind.video);
    expect(result.chapters, hasLength(1));
  });

  test('视频书源搜出的条目本身就带类型（详情页不用等目录就能标出视频）', () async {
    final source = _videoSource();
    final svc = LegadoBookService(
      client: MockClient(
        (req) async => _json({
          'data': {
            'data': [
              {'id': '1', 'title': '视频书', 'cover': '', 'authors': 'up'},
            ],
          },
        }),
      ),
    );
    final books = await svc.search(source, '视频');
    expect(books, hasLength(1));
    expect(books.first.type, 4);
    expect(books.first.kindType, LegadoBookKind.video);
  });

  group('legadoBookKindOf', () {
    test('书源常用的四个值', () {
      expect(legadoBookKindOf(8), LegadoBookKind.novel);
      expect(legadoBookKindOf(64), LegadoBookKind.comic);
      expect(legadoBookKindOf(32), LegadoBookKind.audio);
      expect(legadoBookKindOf(4), LegadoBookKind.video);
    });

    test('0 和不认识的值按小说，避免书打不开', () {
      expect(legadoBookKindOf(0), LegadoBookKind.novel);
      expect(legadoBookKindOf(12345), LegadoBookKind.novel);
    });

    test('类型标签', () {
      expect(LegadoBookKind.comic.label, '漫画');
      expect(LegadoBookKind.audio.label, '听书');
      expect(LegadoBookKind.video.label, '视频');
    });
  });

  test('目录脚本写 book.type = 64，能回到 book 上', () async {
    final source = _source(
      tocJs: """
book.type = 64
[{ title: '第 1 话', url: 'https://cdn.test/1' }]
""",
    );
    final svc = LegadoBookService(client: _client());
    final book = _book(source);
    final result = await svc.tocWithBook(source, book);
    expect(result.book.type, 64);
    expect(result.book.kindType, LegadoBookKind.comic);
    expect(result.chapters, hasLength(1));
    expect(result.chapters.first.title, '第 1 话');
  });

  test('目录脚本不写 book.type 时保持原值', () async {
    final source = _source(tocJs: "[{ title: '第 1 章', url: 'https://cdn.test/1' }]");
    final svc = LegadoBookService(client: _client());
    final result = await svc.tocWithBook(source, _book(source));
    // 脚本没写类型时用书源默认值兜底：bookSourceType=0（文本）→ BookType.text = 8。
    expect(result.book.type, 8);
    expect(result.book.kindType, LegadoBookKind.novel);
  });

  test('漫画正文把 <img> 拆成图片（含 Referer 等请求头）', () async {
    final source = _source(
      tocJs: "book.type = 64\n[{ title: '第 1 话', url: 'https://cdn.test/1' }]",
      contentJs: '\'<p>作者的话</p>'
          '<img src="https://cdn.test/a.jpg,{"headers":{"Referer":"https://site16.test"}}">'
          '<img src="https://cdn.test/b.jpg">\'',
    );
    final svc = LegadoBookService(client: _client());
    final book = _book(source).copyWith(type: 64);
    final content = await svc.content(
      source,
      book,
      const LegadoChapterItem(index: 0, title: '第 1 话', url: 'https://cdn.test/1'),
    );
    expect(content.images.map((i) => i.url), [
      'https://cdn.test/a.jpg',
      'https://cdn.test/b.jpg',
    ]);
    expect(content.images.first.headers['Referer'], 'https://site16.test');
    expect(content.rawText, contains('作者的话'));
    expect(content.rawText, isNot(contains('<img')));
  });

  test('小说正文不含图片时 images 为空', () async {
    final source = _source(
      tocJs: "[{ title: '第 1 章', url: 'https://cdn.test/1' }]",
      contentJs: r"""'<div>正文第一段</div>'""",
    );
    final svc = LegadoBookService(client: _client());
    final content = await svc.content(
      source,
      _book(source),
      const LegadoChapterItem(index: 0, title: '第 1 章', url: 'https://cdn.test/1'),
    );
    expect(content.images, isEmpty);
    expect(content.rawText, contains('正文第一段'));
  });

  group('线上书源 5fec…（DEMO 四合一新版）全链路', () {
    late LegadoBookSource uaa;

    setUpAll(() {
      uaa = LegadoBookSource.parseJsonText(
        File('test/fixtures/legado/collection_b.json').readAsStringSync(),
      ).first;
    });

    test('小说：目录脚本写 book.type = 8，章节为分卷 + 正文章节', () async {
      final svc = LegadoBookService(client: _uaaClient());
      final books = await svc.search(uaa, '变身');
      expect(books, hasLength(1));
      final info = await svc.bookInfo(uaa, books.first);
      expect(info.name, '变身之后');

      final result = await svc.tocWithBook(uaa, info);
      expect(result.book.type, 8);
      expect(result.book.kindType, LegadoBookKind.novel);
      expect(result.chapters.first.title, '第一卷');
      expect(result.chapters.first.isVolume, isTrue);
      expect(result.chapters[1].title, '第 1 章');
    });

    test('漫画：c 前缀搜索走 comic 分支，book.type = 64', () async {
      final svc = LegadoBookService(client: _uaaClient());
      final books = await svc.search(uaa, 'c变身');
      expect(books, hasLength(1));
      final info = await svc.bookInfo(uaa, books.first);
      final result = await svc.tocWithBook(uaa, info);
      expect(result.book.type, 64);
      expect(result.book.kindType, LegadoBookKind.comic);
      expect(result.chapters.map((c) => c.title), contains('第 1 话'));
    });
  });

  test('线上书源 5fec…（DEMO 四合一新版）解析正常且声明了 book.type', () {
    final raw = File(
      'test/fixtures/legado/collection_b.json',
    ).readAsStringSync();
    final all = LegadoBookSource.parseJsonText(raw);
    expect(all, hasLength(1));
    final s = all.first;
    expect(s.bookSourceName, contains('DEMO'));
    expect(s.jsLib, contains('requestApiUrl'));
    expect(s.ruleToc?.chapterList, contains('book.type'));
    expect(s.ruleToc?.chapterList, contains("book.type = 64"));
    expect(s.ruleToc?.chapterList, contains("book.type = 32"));
    expect(s.ruleToc?.chapterList, contains("book.type = 4"));
    expect(s.ruleContent?.content, contains('hexDecodeToString'));
    expect(s.ruleBookInfo?.tocUrl, contains('data:;base64,'));
  });
}

LegadoBookItem _book(LegadoBookSource source) => LegadoBookItem(
  sourceUrl: source.bookSourceUrl,
  sourceName: source.bookSourceName,
  bookUrl: 'https://api.test/info?novelId=101',
  name: '测试书',
);

/// 极简书源：只保留目录 / 正文规则，专注 `book.type` 的行为。
LegadoBookSource _source({required String tocJs, String? contentJs}) {
  final json = {
    'bookSourceUrl': 'https://api.test',
    'bookSourceName': 'book.type 测试源',
    'bookSourceType': 0,
    'ruleToc': {
      'chapterList': '@js:\n$tocJs',
      'chapterName': 'title',
      'chapterUrl': 'url',
    },
    'ruleContent': {
      'content': '@js:\n${contentJs ?? "''"}',
    },
  };
  return LegadoBookSource.parseJsonText(jsonEncode([json])).first;
}

/// 纯视频书源：`bookSourceType = 4`，目录脚本**不写** `book.type`。
LegadoBookSource _videoSource() {
  final json = {
    'bookSourceUrl': 'https://video.test',
    'bookSourceName': '视频测试源',
    'bookSourceType': 4,
    'searchUrl': 'https://video.test/search?kw={{key}}',
    'ruleSearch': {
      'bookList': 'data.data[*]',
      'name': 'title',
      'author': 'authors',
      'bookUrl': 'id',
    },
    'ruleToc': {
      'chapterList': "@js:\n[{ title: '全一集', url: 'https://video.test/1' }]",
      'chapterName': 'title',
      'chapterUrl': 'url',
    },
    'ruleContent': {
      'content': "@js:\n'https://cdn.test/video.m3u8'",
    },
  };
  return LegadoBookSource.parseJsonText(jsonEncode([json])).first;
}

http.Client _client() => MockClient(
  (req) async => http.Response(
    '<html><body>ok</body></html>',
    200,
    headers: {'content-type': 'text/html'},
  ),
);
/// 与 DEMO 接口同构的模拟服务端（搜索 / 详情 / 目录 / 缓存）。
http.Client _uaaClient() => MockClient((req) async {
  final path = req.url.path;
  final isComic = path.contains('/comic/');
  if (path.endsWith('/novel/search') ||
      path.endsWith('/comic/search') ||
      path.endsWith('/novel/search')) {
    return _json({
      'code': 0,
      'data': {
        'data': [_novel()],
      },
    });
  }
  if (path.endsWith('/novel/info') || path.endsWith('/comic/info')) {
    return _json({'code': 0, 'data': _novel()});
  }
  if (path.endsWith('/novel/catalog') || path.endsWith('/comic/catalog')) {
    return _json({
      'code': 0,
      'data': {
        'menus': isComic
            ? [
                {
                  'id': 'c1',
                  'title': '第 1 话',
                  'onlineTime': 1700000000000,
                  'limit': '游客',
                },
              ]
            : [
                {
                  'id': 'v1',
                  'title': '第一卷',
                  'children': [
                    {
                      'id': 'c1',
                      'title': '第 1 章',
                      'onlineTime': 1700000000000,
                      'volumeNum': 2000,
                      'limit': '游客',
                    },
                  ],
                },
              ],
      },
    });
  }
  if (path.endsWith('/cache')) {
    return _json({'code': 0, 'data': <Object>[]});
  }
  return _json({'code': 0, 'data': {}});
});

Map<String, dynamic> _novel() => {
  'id': '101',
  'title': '变身之后',
  'authors': '作者甲',
  'brief': '简介甲',
  'finished': '0',
  'wordCountFormat': '12.3万字',
  'latestUpdate': '第 1 章',
  'categories': ['都市'],
  'tags': ['变身'],
};

http.Response _json(Map<String, dynamic> body) => http.Response(
  jsonEncode(body),
  200,
  headers: {'content-type': 'application/json'},
);
