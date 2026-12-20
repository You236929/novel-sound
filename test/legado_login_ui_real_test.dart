import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/models/legado_login_ui.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_login_service.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 真实书源「✿DEMO四合一/三合一（示例）✿」的登录界面回归。
///
/// 该书源的 `loginUi` 是**宽松 JSON**（部分行的键/值用单引号写），正是这一处
/// 让「登录界面解析失败」。这里同时覆盖解析结果与几个关键按钮的动作脚本
/// （`getTempToken` / `_login` / 无 action 的分区标题按钮）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late List<LegadoBookSource> sources;

  setUpAll(() {
    final raw = File(
      'test/fixtures/legado/collection_a.json',
    ).readAsStringSync();
    sources = LegadoBookSource.parseJsonText(raw);
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });

  test('loginUi 是宽松 JSON（单引号键）也能解析出全部行', () {
    final rows = LegadoLoginUi.parseRows(sources.first.loginUi);
    expect(rows, isNotNull);
    expect(rows!.length, greaterThanOrEqualTo(20));

    final actions = rows.map((r) => r.action).whereType<String>().toList();
    expect(actions, contains('getTempToken()'));
    expect(actions, contains('_login()'));
    expect(actions, contains('queryToken()'));

    // 分区标题按钮（没有 action）应保留为不可点击的行，而不是让表单解析失败。
    final header = rows.firstWhere((r) => r.name.contains('发现页模式'));
    expect(header.type, 'button');
    expect(header.isClickable, isFalse);
  });

  test('两个书源的表单都能解析，且有账号/密码输入框', () {
    for (final source in sources) {
      final rows = LegadoLoginUi.parseRows(source.loginUi);
      expect(rows, isNotNull, reason: source.bookSourceName);
      expect(
        rows!.where((r) => r.type == 'password'),
        isNotEmpty,
        reason: source.bookSourceName,
      );
      expect(
        rows.any((r) => r.name == '账号'),
        isTrue,
        reason: source.bookSourceName,
      );
    }
  });

  test('getTempToken：走 /user/temp 取回 token 并写入书源变量', () async {
    final source = sources.first;
    final svc = LegadoLoginService(
      books: LegadoBookService(client: _apiClient()),
    );

    final result = await svc.runAction(source, 'getTempToken()', const {});
    expect(result.ok, isTrue, reason: result.message);
    expect(result.logs.join('\n'), contains('获取临时token成功'));

    final store = LegadoSourceStore.instance;
    expect(await store.getSourceVariable(source.sourceKey), 'temp-token-abc');
  });

  test('_login：用户名密码登录后写入 account_id 与 loginInfo', () async {
    final source = sources.first;
    final svc = LegadoLoginService(
      books: LegadoBookService(client: _apiClient()),
    );

    final result = await svc.runAction(source, '_login()', const {
      '账号': 'tester',
      '密码': 'secret',
    });
    expect(result.ok, isTrue, reason: result.message);
    expect(result.logs.join('\n'), contains('登录成功'));

    final store = LegadoSourceStore.instance;
    expect(store.getSourceValuesSync(source.sourceKey)['account_id'], '9527');
    final info = await store.getLoginInfoMap(source.sourceKey);
    expect(info['账号'], 'tester');
  });

  test('无 action 的分区标题按钮被点击时不报错', () async {
    final svc = LegadoLoginService(
      books: LegadoBookService(client: _apiClient()),
    );
    final result = await svc.runAction(sources.first, '', const {});
    expect(result.ok, isTrue);
  });
}

/// 只模拟登录相关接口，其余返回 401。
http.Client _apiClient() {
  return MockClient((req) async {
    final path = req.url.path;
    if (path.endsWith('/user/temp')) {
      return _json({
        'code': 0,
        'data': {
          'id': 8899,
          'token': 'temp-token-abc',
          'left': 98,
          'createTime': '2024-10-27 11:33:20',
          'ddlTime': '2024-11-27 11:33:20',
        },
      });
    }
    if (path.endsWith('/console/login')) {
      return _json({
        'code': 0,
        'data': {'id': '9527', 'nickName': '测试用户', 'vip': 1},
      });
    }
    if (path.endsWith('/console/info')) {
      return _json({
        'code': 0,
        'data': {'id': '9527', 'nickName': '测试用户', 'isVip': true},
      });
    }
    return _json({
      'code': 401,
      'msg': 'error',
      'error': 'no token provided',
    });
  });
}

http.Response _json(Object body) => http.Response(
  jsonEncode(body),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);