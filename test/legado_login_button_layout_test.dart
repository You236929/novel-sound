import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/models/legado_login_ui.dart';
import 'package:fqapp/pages/legado_source_login_page.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 书源没写 `layout_flexBasisPercent` 的按钮是 `wrap_content`：宽度跟着文字
/// 走，同一行放得下几个就并排几个，不该一个按钮独占一整行。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  LegadoBookSource sourceWith(String loginUi) =>
      LegadoBookSource.parseJsonText('''
{
  "bookSourceName": "按钮排版测试源",
  "bookSourceUrl": "https://legado.example.test",
  "loginUrl": "",
  "loginUi": ${_jsonString(loginUi)}
}
''').first;

  test('三个未指定宽度的按钮折在同一行', () {
    final rows = LegadoLoginUi.parseRows('''
[
  {"name": "登录", "type": "button", "action": "a()"},
  {"name": "退出", "type": "button", "action": "b()"},
  {"name": "刷新", "type": "button", "action": "c()"}
]
''')!;
    final lines = LegadoLoginLayout.lines(rows);
    expect(lines, hasLength(1));
    expect(lines.first.map((r) => r.name), ['登录', '退出', '刷新']);
  });

  test('未指定宽度的输入框仍然独占一行', () {
    final rows = LegadoLoginUi.parseRows('''
[
  {"name": "账号", "type": "text"},
  {"name": "密码", "type": "password"}
]
''')!;
    final lines = LegadoLoginLayout.lines(rows);
    expect(lines, hasLength(2));
  });

  testWidgets('单个未指定宽度的按钮不撑满整行', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final source = sourceWith('''
[{"name": "重新登录", "type": "button", "action": "a()"}]
''');
    await tester.pumpWidget(
      MaterialApp(home: LegadoSourceLoginPage(source: source)),
    );
    await tester.pumpAndSettle();

    final button = find.widgetWithText(OutlinedButton, '重新登录');
    expect(button, findsOneWidget);
    final width = tester.getSize(button).width;
    final screenWidth = tester.getSize(find.byType(MaterialApp)).width;
    expect(width, lessThan(screenWidth / 2));
  });

  testWidgets('三个未指定宽度的按钮排在同一行', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final source = sourceWith('''
[
  {"name": "登录", "type": "button", "action": "a()"},
  {"name": "退出", "type": "button", "action": "b()"},
  {"name": "刷新", "type": "button", "action": "c()"}
]
''');
    await tester.pumpWidget(
      MaterialApp(home: LegadoSourceLoginPage(source: source)),
    );
    await tester.pumpAndSettle();

    final buttons = ['登录', '退出', '刷新']
        .map((t) => find.widgetWithText(OutlinedButton, t))
        .toList();
    for (final b in buttons) {
      expect(b, findsOneWidget);
    }
    final tops = <double>{
      for (final b in buttons) tester.getTopLeft(b).dy,
    };
    expect(tops, hasLength(1), reason: '三个按钮应处在同一行');
  });
}

String _jsonString(String value) =>
    '"${value.replaceAll('\\', '\\\\').replaceAll('"', '\\"').replaceAll('\n', '\\n')}"';