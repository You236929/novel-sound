import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_asyncify.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_rule_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late LegadoJsEngine js;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    js = LegadoJsEngine(
      httpClient: LegadoHttpClient(
        client: MockClient(
          (request) async => http.Response('', 200),
        ),
      ),
    );
    LegadoRuleEngine(jsEngine: js);
  });

  const source = LegadoBookSource(
    bookSourceUrl: 'https://api.example.test',
    bookSourceName: 'Java 桥测试源',
  );

  Future<dynamic> run(String code) => js.eval(
    code,
    LegadoJsContext(source: source, baseUrl: source.bookSourceUrl),
  );

  group('关键字后紧跟正则字面量', () {
    test('else /re/ 会被补一层括号', () {
      final out = LegadoJsAsyncify.parenthesizeRegexAfterKeyword(
        r"if (a) b = 1; else /\.heic(\?|$)/i.test(u) && (u = '');",
      );
      expect(out, contains(r'else( /\.heic(\?|$)/i )'));
    });

    test('字符串与注释里的内容不动', () {
      const code = 'var s = "else /x/"; // else /y/\nvar t = 1;';
      expect(LegadoJsAsyncify.parenthesizeRegexAfterKeyword(code), code);
    });

    test('运行时确实能执行 else 后接正则', () async {
      final value = await run(r'''
        (function () {
          var u = 'a.HEIC';
          var hit = false;
          if (u === 'zzz') { hit = false; } else /\.heic$/i.test(u) && (hit = true);
          return hit;
        })()
      ''');
      expect(value, isTrue);
    });
  });

  group('java.math.BigInteger', () {
    test('modPow 与 Java 一致', () async {
      final value = await run(r'''
        String(new Packages.java.math.BigInteger('5', 10).modPow(
          new Packages.java.math.BigInteger('117', 10),
          new Packages.java.math.BigInteger('19', 10)))
      ''');
      expect(value, '1');
    });

    test('toByteArray 走大端补码', () async {
      final value = await run(r'''
        (function () {
          var bytes = new Packages.java.math.BigInteger('4660', 10).toByteArray();
          var out = '';
          for (var i = 0; i < bytes.length; i++) {
            out += String(Number(255 & bytes[i])) + ',';
          }
          return out;
        })()
      ''');
      // 4660 = 0x1234，正数高位为 0x12（最高位为 0），不需要补符号位。
      expect(value, '18,52,');
    });

    test('valueOf 与十进制字符串等价', () async {
      final value = await run(
        "String(Packages.java.math.BigInteger.valueOf(2))",
      );
      expect(value, '2');
    });
  });

  group('java.util / java.security', () {
    test('UUID.randomUUID 返回 36 位带连字符的 id', () async {
      final value = await run(
        "String(Packages.java.util.UUID.randomUUID())",
      );
      expect(value, matches(RegExp(r'^[0-9a-f-]{36}$')));
    });

    test('Arrays.copyOfRange 支持 latin1 字节串', () async {
      final value = await run(r'''
        (function () {
          var bytes = String(new Packages.java.lang.String('abcdef').getBytes());
          var cut = Packages.java.util.Arrays.copyOfRange(bytes, 1, 4);
          return String(cut);
        })()
      ''');
      expect(value, 'bcd');
    });

    test('SecureRandom.generateSeed 返回指定长度的字节', () async {
      final value = await run(
        'String((new Packages.java.security.SecureRandom).generateSeed(16).length)',
      );
      expect(value, '16');
    });

    test('Charset.forName + new String(bytes, charset) 能解码 UTF-8', () async {
      final value = await run(r'''
        (function () {
          var bytes = [];
          var raw = String(new Packages.java.lang.String('中文').getBytes());
          for (var i = 0; i < raw.length; i++) bytes.push(raw.charCodeAt(i));
          return String(new Packages.java.lang.String(
            bytes, Packages.java.nio.charset.Charset.forName('UTF-8')));
        })()
      ''');
      expect(value, '中文');
    });
  });

  group('java.util.zip', () {
    test('GZIP 写出后能被 GZIP 读回', () async {
      final value = await run(r'''
        (function () {
          var baos = new Packages.java.io.ByteArrayOutputStream();
          var gz = new Packages.java.util.zip.GZIPOutputStream(baos);
          var data = new Packages.java.lang.String('番茄').getBytes(
            Packages.java.nio.charset.Charset.forName('UTF-8'));
          gz.write(data, 0, data.length);
          gz.close();
          var packed = baos.toByteArray();
          var plain = new Packages.java.util.zip.GZIPInputStream(packed);
          var bytes = [];
          var raw = String(plain);
          for (var i = 0; i < raw.length; i++) bytes.push(raw.charCodeAt(i));
          return String(new Packages.java.lang.String(
            bytes, Packages.java.nio.charset.Charset.forName('UTF-8')));
        })()
      ''');
      expect(value, '番茄');
    });
  });

  group('String.fromCharCode 容错', () {
    test('NaN 按规范落成 0，不再抛异常', () async {
      final value = await run(
        "String(String.fromCharCode('x'.charCodeAt(5)).length)",
      );
      expect(value, '1');
    });
  });
}