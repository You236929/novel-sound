import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/services/legado_js_asyncify.dart';
import 'package:fqapp/services/legado_lenient_json.dart';

void main() {
  group('LegadoLenientJson', () {
    test('严格 JSON 直接解析', () {
      expect(LegadoLenientJson.tryDecode('{"a":1}'), {'a': 1});
    });

    test('单引号键与值', () {
      final v = LegadoLenientJson.tryDecode("{'name':'登录','type':'button'}");
      expect(v, {'name': '登录', 'type': 'button'});
    });

    test('裸键（Gson lenient 风格）', () {
      final v = LegadoLenientJson.tryDecode('{name: "登录", type: "button"}');
      expect(v, {'name': '登录', 'type': 'button'});
    });

    test('尾逗号', () {
      final v = LegadoLenientJson.tryDecode('[{"name":"a"},]');
      expect(v, [
        {'name': 'a'},
      ]);
    });

    test('混用单双引号、字符串内不误伤', () {
      final v = LegadoLenientJson.tryDecode(
        """[{"name": '它说"你好"', 'type': "text"}]""",
      );
      expect(v, [
        {'name': '它说"你好"', 'type': 'text'},
      ]);
    });

    test('彻底非法时返回 fallback', () {
      expect(LegadoLenientJson.tryDecode('not json at all', fallback: 0), 0);
    });
  });

  group('LegadoJsAsyncify.processCode', () {
    test('脚本内调用 jsLib 异步函数的函数也要变成 async', () {
      const code = '''function login() {
  _login(result)
}

function _login(info) {
  var data = requestApiUrl('/console/login', info, this)
  source.put('account_id', data.id)
}''';
      final out = LegadoJsAsyncify.processCode(code, const {'requestApiUrl'});
      expect(out, contains('async function _login('));
      expect(out, contains('async function login('));
      expect(out, contains('(await _login('));
      expect(out, contains('(await requestApiUrl('));
      // 声明处不能出现 await
      expect(out, isNot(contains('async function (await')));
    });

    test('纯同步脚本保持原样（不引入 async）', () {
      const code = 'var a = 1\nfunction f() { return a }\nf()';
      final out = LegadoJsAsyncify.processCode(code, const {});
      expect(out.contains('async '), isFalse);
    });
  });
}