import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/services/legado_js_loop_guard.dart';

/// 纯 CPU 死循环没法从 Dart 侧打断，只能在跑之前静态判掉。
void main() {
  String? check(String code) => LegadoJsLoopGuard.findRunawayLoop(code);

  test('while (true) 没有出口 → 报错并带行号', () {
    final msg = check('var a = 1;\nwhile (true) { a++; }');
    expect(msg, isNotNull);
    expect(msg, contains('第 2 行'));
    expect(msg, contains('while'));
  });

  test('while(true) 带 break 的轮询写法放行', () {
    expect(
      check('while (true) { var r = java.ajax(u); if (r) break; }'),
      isNull,
    );
  });

  test('while(true) 里 return / throw 也算出口', () {
    expect(check('while(true){ if (x) return 1; }'), isNull);
    expect(check('while(true){ throw new Error("x"); }'), isNull);
  });

  test('for (;;) 没有出口 → 报错', () {
    expect(check('for (;;) { i++; }'), isNotNull);
    expect(check('for (; ; i++) { i++; }'), isNotNull);
    expect(check('for (;;) { if (i > 3) break; }'), isNull);
  });

  test('do { } while (true) 没有出口 → 报错', () {
    expect(check('do { i++; } while (true);'), isNotNull);
  });

  test('字符串/注释/正则里的 while (true) 不算', () {
    expect(check('var s = "while (true) {}";'), isNull);
    expect(check('// while (true) {}\nvar a = 1;'), isNull);
    expect(check('/* while(true){} */ var a = 1;'), isNull);
    expect(check('var re = /while \\(true\\)/;'), isNull);
  });

  test('普通 for / while 循环不受影响', () {
    expect(check('for (var i = 0; i < 10; i++) { s += i; }'), isNull);
    expect(check('while (i < 10) { i++; }'), isNull);
    expect(check('do { i++; } while (i < 10);'), isNull);
  });

  test('嵌套：内层有出口、外层死循环仍然报', () {
    final msg = check('while (true) { while (true) { break; } }');
    expect(msg, isNotNull);
  });

  test('空脚本 / 只有表达式不报', () {
    expect(check(''), isNull);
    expect(check('1 + 1'), isNull);
  });
}
