import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 书源接口报错时的可读性回归。
///
/// 线上现象：DEMO 系书源 Token 过期后点开详情，页面只显示
/// 「加载详情与目录失败：[object Object]」。原因是接口返回
/// `{"code":403,"error":"no token provided"}`，`requestApiUrl` 拿到 null，
/// 规则里的 `result.menus` 抛 TypeError，而这个错误经过 Promise 之后在 Dart
/// 侧退化成一个裸的 JSObject，`toString()` 就是 `[object Object]`。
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

  group('legadoApiError', () {
    test('识别接口错误响应', () {
      expect(
        legadoApiError('{"code":403,"msg":"error","error":"no token provided"}'),
        contains('403'),
      );
      expect(
        legadoApiError('{"code":403,"msg":"error","error":"no token provided"}'),
        contains('no token provided'),
      );
    });

    test('正常响应 / HTML / 内联 hex 不算错误', () {
      expect(legadoApiError('{"code":0,"data":{"title":"x"}}'), isNull);
      expect(legadoApiError('<html>403</html>'), isNull);
      expect(legadoApiError('313031'), isNull);
      expect(legadoApiError(''), isNull);
    });
  });

  test('接口 403：目录失败信息是「Token 过期」而不是 [object Object]', () async {
    final svc = LegadoBookService(client: _client(catalogStatus: 403));
    final items = await svc.search(source, '变身');
    final info = await svc.bookInfo(source, items.first);

    Object? error;
    try {
      await svc.toc(source, info);
    } catch (e) {
      error = e;
    }
    expect(error, isNotNull);
    final text = error.toString();
    expect(text, isNot(contains('[object Object]')));
    expect(text, contains('no token provided'));
    expect(text, contains('重新获取 Token'));
    // 脚本层的原因也保留，方便定位规则
    expect(text, contains('TypeError'));
  });

  test('详情接口 403：bookInfo 直接抛出可读错误', () async {
    final svc = LegadoBookService(client: _client(infoStatus: 403));
    final items = await svc.search(source, '变身');

    Object? error;
    try {
      await svc.bookInfo(source, items.first);
    } catch (e) {
      error = e;
    }
    expect(error, isNotNull);
    expect(error.toString(), contains('no token provided'));
  });

  test('接口正常时详情与目录照常解析（没有被错误检查误伤）', () async {
    final svc = LegadoBookService(client: _client());
    final items = await svc.search(source, '变身');
    final info = await svc.bookInfo(source, items.first);
    expect(info.name, '变身之后');
    final toc = await svc.toc(source, info);
    expect(toc.map((c) => c.title), contains('第 1 章'));
  });
}

Map<String, dynamic> _novel() => {
  'id': '101',
  'title': '变身之后',
  'authors': '作者甲',
  'brief': '简介甲',
  'cover': '/file/bucket-media/x.jpg',
  'finished': '0',
  'wordCountFormat': '12.3万字',
  'latestUpdate': '第 12 章',
  'categories': ['都市'],
  'tags': ['变身'],
};

http.Client _client({int catalogStatus = 200, int infoStatus = 200}) {
  return MockClient((req) async {
    final path = req.url.path;
    if (path.endsWith('/novel/search')) {
      return _json({
        'code': 0,
        'data': {
          'data': [_novel()],
        },
      });
    }
    if (path.endsWith('/novel/info')) {
      if (infoStatus != 200) return _error(infoStatus);
      return _json({'code': 0, 'data': _novel()});
    }
    if (path.endsWith('/novel/catalog')) {
      if (catalogStatus != 200) return _error(catalogStatus);
      return _json({
        'code': 0,
        'data': {
          'menus': [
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
    if (path.endsWith('/novel/cache')) {
      return _json({
        'code': 0,
        'data': [
          {'chapId': 'c1', 'onlineTime': 1700000000000},
        ],
      });
    }
    return _json({'code': 0, 'data': {}});
  });
}

http.Response _error(int status) => http.Response(
  jsonEncode({'code': status, 'msg': 'error', 'error': 'no token provided'}),
  status,
  headers: {'content-type': 'application/json'},
);

http.Response _json(Map<String, dynamic> body) => http.Response(
  jsonEncode(body),
  200,
  headers: {'content-type': 'application/json'},
);