import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/models/legado_login_ui.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_login_service.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 视频类真实书源 `示例短剧🔞`（bookSourceType = 4）的登录面板回归。
///
/// 它的 `loginUi` 带 Legado 的 flex 排版参数：说明文字 / 输入框整行
/// （`layout_flexBasisPercent: 1`），线路按钮 `0.32`（一行三个）。
/// 登录页必须按这些参数折行，而不是一个控件占一整行。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late LegadoBookSource source;

  setUpAll(() {
    final raw = File(
      'test/fixtures/legado/video_login.json',
    ).readAsStringSync();
    source = LegadoBookSource.parseJsonText(raw).first;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });

  test('视频源能被解析，登录面板与登录脚本齐全', () {
    expect(source.bookSourceType, 4);
    expect(source.loginUi, contains('layout_flexBasisPercent'));
    expect(source.loginUrl, contains('FQ_hgGo'));
  });

  test('loginUi 的 style / viewName 被正确解析', () {
    final rows = LegadoLoginUi.parseRows(source.loginUi);
    expect(rows, isNotNull);
    expect(rows!.length, greaterThan(10));

    final title = rows.first;
    expect(title.type, 'label');
    expect(title.layout.flexBasisPercent, 1);

    final urlField = rows[1];
    expect(urlField.type, 'text');
    expect(urlField.defaultValue, contains('http'));
    expect(urlField.hint, isNotEmpty);
    expect(urlField.layout.flexBasisPercent, 1);

    final speedButton = rows[2];
    expect(speedButton.type, 'button');
    expect(speedButton.action, 'FQ_hgGo()');

    // 线路按钮：0.32 宽度 + viewName 动态文案。
    final line1 = rows.firstWhere((r) => r.name == '线路1');
    expect(line1.action, 'FQ_hgPick(0)');
    expect(line1.viewName, 'FQ_siteName(0)');
    expect(line1.layout.flexBasisPercent, closeTo(0.32, 1e-6));
  });

  test('按 basisPercent 折行：整行控件独占一行，线路按钮一行三个', () {
    final rows = LegadoLoginUi.parseRows(source.loginUi)!;
    final lines = LegadoLoginLayout.lines(rows);

    // 前四行（标题 / 输入框 / 测速按钮 / 结果标题）都是整行。
    for (var i = 0; i < 4; i++) {
      expect(lines[i], hasLength(1));
      expect(lines[i].first.name, rows[i].name);
    }

    // 之后 15 个 0.32 的按钮 → 每行 3 个，共 5 行。
    expect(lines.length, 4 + 5);
    for (var i = 4; i < lines.length; i++) {
      expect(lines[i], hasLength(3));
      for (final row in lines[i]) {
        expect(row.layout.flexBasisPercent, closeTo(0.32, 1e-6));
      }
    }
    // 最后一行是「当前线路 / 检查登录状态 / 恢复默认」。
    expect(lines.last.map((r) => r.name).toList(), [
      '当前线路',
      '检查登录状态',
      '恢复默认',
    ]);
  });

  test('wrapBefore 强制换行，无 style 的行占满整行', () {
    const wrap = LegadoLoginField(
      name: 'b',
      type: 'button',
      style: LegadoFlexChildStyle(flexBasisPercent: 0.5, wrapBefore: true),
    );
    const half1 = LegadoLoginField(
      name: 'a',
      type: 'button',
      style: LegadoFlexChildStyle(flexBasisPercent: 0.5),
    );
    const half2 = LegadoLoginField(
      name: 'c',
      type: 'button',
      style: LegadoFlexChildStyle(flexBasisPercent: 0.5),
    );
    const full = LegadoLoginField(name: 'd', type: 'label');

    final lines = LegadoLoginLayout.lines([half1, wrap, half2, full]);
    expect(lines.map((l) => l.map((r) => r.name).toList()).toList(), [
      ['a'],
      ['b', 'c'],
      ['d'],
    ]);
  });

  test('viewName 表达式按书源脚本求值（无线路数据时退回「线路N」）', () async {
    final service = LegadoLoginService();
    final label = await service.evaluateLabel(source, 'FQ_siteName(0)');
    expect(label, '线路1');
    // 静态文案（带单引号）直接去引号显示。
    expect(await service.evaluateLabel(source, "'固定文案'"), '固定文案');
    // 求值失败时不抛错，返回空串让界面退回 name。
    expect(await service.evaluateLabel(source, 'FQ_notExist(1)'), '');
  });

  test('ajaxAll 结果支持 Legado 的 raw()/callTime() 写法', () async {
    final store = LegadoSourceStore.instance;
    final engine = LegadoJsEngine(
      httpClient: LegadoHttpClient(
        client: MockClient(
          (request) async => http.Response('x' * 30000, 200),
        ),
        store: store,
      ),
      store: store,
    );
    final ctx = LegadoJsContext(source: source, baseUrl: source.bookSourceUrl);
    final out = await engine.eval(
      'var res = java.ajaxAll(["https://example.test/a"], true);'
      'var code = -9; try { code = res[0].raw().code(); } catch (e) {}'
      'var text = ""; try { text = res[0].raw().toString(); } catch (e) {}'
      'JSON.stringify({code: code, len: String(res[0].body()).length,'
      '  ms: res[0].callTime(), url: text, codeFn: res[0].code()})',
      ctx,
    );
    final text = out.toString();
    expect(text, contains('"code":200'));
    expect(text, contains('"len":30000'));
    expect(text, contains('https://example.test/a'));
    expect(text, contains('"codeFn":200'));
  });
}