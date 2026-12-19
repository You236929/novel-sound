import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/models/legado_login_ui.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_rule_engine.dart';
import 'package:fqapp/services/legado_login_service.dart';
import 'package:fqapp/services/legado_source_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late LegadoJsEngine js;
  late List<String> requestedUrls;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    requestedUrls = <String>[];
    final httpClient = LegadoHttpClient(
      client: MockClient((request) async {
        requestedUrls.add(request.url.toString());
        if (request.url.path.contains('json')) {
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'code': 0,
                'data': {'name': '接口书名', 'list': ['a', 'b']},
              }),
            ),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }
        return http.Response.bytes(
          utf8.encode(
            '<html><body>'
            '<div id="main"><a class="link" href="/book/1" data-id="9">第一章</a>'
            '<a class="link" href="/book/2">第二章</a></div>'
            '</body></html>',
          ),
          200,
          headers: {
            'content-type': 'text/html; charset=utf-8',
            'set-cookie': 'token=xyz; Path=/',
          },
        );
      }),
    );
    js = LegadoJsEngine(httpClient: httpClient);
    // Wires java.getString / java.getElements to the rule engine.
    LegadoRuleEngine(jsEngine: js);
  });

  const source = LegadoBookSource(
    bookSourceUrl: 'https://novel.example.test',
    bookSourceName: '宿主 API 测试源',
  );

  Future<dynamic> run(
    String code, {
    String baseUrl = 'https://novel.example.test',
    String content = '',
    dynamic result = '',
    String key = '',
    Map<String, dynamic>? book,
    Map<String, dynamic>? chapter,
  }) {
    return js.eval(
      code,
      LegadoJsContext(
        source: source,
        baseUrl: baseUrl,
        content: content,
        result: result,
        key: key,
        book: book,
        chapter: chapter,
      ),
    );
  }

  group('java 内置函数', () {
    test('md5 / digest / hmac 与 Dart 实现一致', () async {
      expect(await run('return java.md5Encode("abc");'),
          '900150983cd24fb0d6963f7d28e17f72');
      expect(await run('return java.md5Encode16("abc");'), '3cd24fb0d6963f7d');
      expect(
        await run('return java.digestHex("abc", "SHA-256");'),
        sha256.convert(utf8.encode('abc')).toString(),
      );
      expect(
        await run('return java.HMacHex("abc", "HmacMD5", "key");'),
        Hmac(md5, utf8.encode('key')).convert(utf8.encode('abc')).toString(),
      );
      expect(
        await run('return java.digestBase64Str("abc", "SHA-1");'),
        base64Encode(sha1.convert(utf8.encode('abc')).bytes),
      );
    });

    test('base64 / hex / URI 编解码', () async {
      expect(await run('return java.base64Encode("什锦铺");'), '5LuA6ZSm6ZO6');
      expect(await run('return java.base64Decode("5LuA6ZSm6ZO6");'), '什锦铺');
      expect(await run('return java.hexEncodeToString("abc");'), '616263');
      expect(await run('return java.hexDecodeToString("616263");'), 'abc');
      expect(await run('return java.encodeURI("中 文");'), '%E4%B8%AD%20%E6%96%87');
      expect(
        await run('return java.htmlFormat("<div>a</div>");'),
        contains('<div>'),
      );
      expect(await run('return java.randomUUID().length;'), 36);
      expect(await run('return java.androidId().length > 0;'), isTrue);
      expect(await run('return java.timeFormat(1700000000000);'),
          contains('2023'));
    });

    test('对称加密与 Legado 便捷函数可往返', () async {
      const key = '0123456789abcdef';
      final encrypted = await run(
        'return java.aesEncodeToBase64String("hello", "$key", '
        '"AES/ECB/PKCS5Padding", "");',
      );
      expect(encrypted, isNotEmpty);
      expect(
        await run(
          'return java.aesDecodeToString("$encrypted", "$key", '
          '"AES/ECB/PKCS5Padding", "");',
        ),
        'hello',
      );

      final cbc = await run(
        'return java.aesEncodeToBase64String("hello", "$key", '
        '"AES/CBC/PKCS5Padding", "$key");',
      );
      expect(
        await run(
          'return java.aesDecodeToString("$cbc", "$key", '
          '"AES/CBC/PKCS5Padding", "$key");',
        ),
        'hello',
      );

      // DES 便捷函数（内部用 3DES 同键等价实现）
      final des = await run(
        'return java.desEncodeToString("hello", "$key", '
        '"DES/ECB/PKCS5Padding", "");',
      );
      expect(
        await run(
          'return java.desDecodeToString("$des", "$key", '
          '"DES/ECB/PKCS5Padding", "");',
        ),
        'hello',
      );
    });

    test('网络请求：java.get / java.post / java.ajax / java.connect', () async {
      expect(
        await run('return java.ajax("https://novel.example.test/api.json");'),
        contains('接口书名'),
      );
      expect(
        await run('''
        var body = java.ajax("https://novel.example.test/api.json");
        return JSON.parse(body).data.name;
      '''),
        '接口书名',
      );

      expect(await run('''
        var r = java.connect("https://novel.example.test/api.json");
        return r.code();
      '''), 200);
      expect(await run('''
        var r = java.connect("https://novel.example.test/api.json");
        return r.body().length > 0;
      '''), isTrue);

      // java.ajax 是异步的，异步分支经 sendMessageAsync 完成
      expect(
        await run('var body = await java.ajax('
            '"https://novel.example.test/api.json");'
            'return JSON.parse(body).data.name;'),
        '接口书名',
      );
      expect(
        await run(
          'return java.post("https://novel.example.test/api", "a=1").body();',
        ),
        contains('第一章'),
      );
      expect(
        await run(
          'return java.head("https://novel.example.test/api").statusCode();',
        ),
        200,
      );
    });

    test('元素与文本解析辅助函数', () async {
      const html =
          '<div id="main"><a class="link" data-id="9">第一章</a>'
          '<a class="link">第二章</a></div>';
      expect(
        await run('return java.getString("a.link@text");', content: html),
        '第一章\n第二章',
      );
      expect(
        await run('return java.getStringList("a.link@text").join("|");',
            content: html),
        '第一章|第二章',
      );
      expect(
        await run('return java.getElements("a.link").size();', content: html),
        2,
      );
      expect(
        await run('return java.getElement("a.link").attr("data-id");',
            content: html),
        '9',
      );
      // jsoup 语义：元素 select 包含自身
      expect(
        await run('return java.getElement("a.link").select("a").size();',
            content: html),
        1,
      );
    });
  });

  group('内置变量与源对象', () {
    test('result / baseUrl / key / page / title 可见', () async {
      expect(
        await run('return result.title;', result: {'title': '结果标题'}),
        '结果标题',
      );
      expect(
        await run('return baseUrl;', baseUrl: 'https://novel.example.test/list'),
        'https://novel.example.test/list',
      );
      expect(
        await run('return key + "|" + page;', key: '搜索词'),
        '搜索词|1',
      );
      expect(await run('return title;', baseUrl: 'https://x.test'), '');
    });

    test('source 变量与请求头读写', () async {
      // Legado 的 `BaseSource.getKey()` 是 bookSourceUrl（书源里
      // `` `${source.key}/discover.php` `` 依赖它）。
      expect(await run('return source.getKey();'), source.bookSourceUrl);
      expect(await run('return source.key;'), source.bookSourceUrl);
      expect(await run('return source.getName();'), '宿主 API 测试源');
      expect(await run('source.setVariable("t1"); return true;'), isTrue);
      expect(
        await LegadoSourceStore.instance.getSourceVariable(source.sourceKey),
        't1',
      );
      expect(await run('return source.getVariable();'), 't1');
      expect(
        await run('''
        source.putLoginHeader(JSON.stringify({"Cookie": "a=b"}));
        return source.getLoginHeaderMap()["Cookie"];
      '''),
        'a=b',
      );
      expect(
        await run('return source.getHeaderMap(true)["Cookie"];'),
        'a=b',
      );
    });

    test('book 与 chapter 对象', () async {
      expect(
        await run(
          'return book.name + "/" + book.author;',
          book: {'name': '书名', 'author': '作者'},
        ),
        '书名/作者',
      );
      expect(
        await run('book.putVariable("k", "v"); return book.getVariable("k");',
            book: {'name': '书名'}),
        'v',
      );
      expect(
        await run(
          'return chapter.title + "#" + chapter.index;',
          chapter: {'title': '第 1 章', 'index': 1},
        ),
        '第 1 章#1',
      );
    });

    test('cookie 与 cache 宿主对象', () async {
      expect(
        await run('java.ajax("https://novel.example.test/api"); return cookie.getCookie("");'),
        isNotNull,
      );
      expect(await run('''
        cache.put("k", "v");
        return cache.get("k");
      '''), 'v');
    });

    test('java.put / java.get 支持变量与 HTTP GET 双语义', () async {
      expect(await run('java.put("k", "v"); return java.get("k");'), 'v');
      expect(
        await run('return java.get("https://novel.example.test/api.json");'),
        isNotNull,
      );
    });
  });

  group('登录 UI 与登录流程', () {
    test('v1 loginUi 解析为表单行', () {
      final rows = LegadoLoginUi.parseRows('''
      [
        {"name":"账号","type":"text","default":"demo"},
        {"name":"密码","type":"password"},
        {"name":"记住","type":"toggle","default":"true"},
        {"name":"线路","type":"select","chars":["A","B"]},
        {"name":"登录","type":"button","action":"login()"}
      ]
      ''');
      expect(rows, isNotNull);
      expect(rows!.length, 5);
      expect(rows[0].isInput, isTrue);
      expect(rows[0].initialValue, 'demo');
      expect(rows[1].isInput, isTrue);
      expect(rows[2].type, 'toggle');
      expect(rows[3].choices, ['A', 'B']);
      expect(rows[4].isButton, isTrue);
      expect(rows[4].action, 'login()');
    });

    test('v2 协议标记与动作结果解析', () {
      expect(LegadoLoginUi.detectV2('{"version":2}'), isTrue);
      expect(LegadoLoginUi.detectV2('[{"name":"a"}]'), isFalse);

      final rows = LegadoLoginUi.parseRows(
        '{"rows":[{"name":"a","type":"text","hint":"请输入"}]}',
      );
      expect(rows!.single.hint, '请输入');

      final next = LegadoLoginActionResult.parse(
        '{"state":{"step":2},"login":{"token":"t"}}',
      );
      expect(jsonDecode(next.stateJson!)['step'], 2);
      expect(jsonDecode(next.loginJson!)['token'], 't');
      expect(next.close, isFalse);
      expect(LegadoLoginActionResult.parse('{"close":true}').close, isTrue);
      expect(
        LegadoLoginActionResult.parse('{"error":{"message":"失败"}}').error,
        isNotEmpty,
      );
    });

    test('submit 会保存表单并执行 login()', () async {
      const loginSource = LegadoBookSource(
        bookSourceUrl: 'https://novel.example.test',
        bookSourceName: '登录源',
        loginUrl:
            '@js:function login(){ source.putLoginHeader(JSON.stringify({"Cookie": "sid=" + result.user})); }',
        loginUi: '[{"name":"user","type":"text"}]',
      );
      final service = LegadoLoginService();

      final ui = await service.loadUi(loginSource);
      expect(ui.error, isEmpty);
      expect(ui.rows, hasLength(1));

      final submitted = await service.submit(loginSource, {'user': 'u123'});
      expect(submitted.ok, isTrue, reason: submitted.message);
      expect(
        LegadoSourceStore.instance.getLoginHeaderSync(loginSource.sourceKey),
        contains('sid=u123'),
      );
      expect(
        await LegadoSourceStore.instance.getLoginInfo(loginSource.sourceKey),
        contains('u123'),
      );
    });

    test('v2 loginUi(state) 与 loginAction 可用', () async {
      const v2Source = LegadoBookSource(
        bookSourceUrl: 'https://novel.example.test',
        bookSourceName: 'v2 登录源',
        loginUrl: '''
@js:
function loginUi(state) {
  var step = state.step || 1;
  if (step === 1) return { rows: [{ name: "phone", type: "text", hint: "手机号" }] };
  return { rows: [{ name: "code", type: "text", hint: "验证码" }] };
}
function loginAction(action, state, form) {
  return { state: { step: 2 }, toast: "下一步" };
}
''',
        loginUi: '{"version":2}',
      );
      final service = LegadoLoginService();
      final ui = await service.loadUi(v2Source);
      expect(ui.error, isEmpty, reason: ui.error);
      expect(ui.rows!.single.hint, '手机号');

      final action = await service.runActionV2(v2Source, 'next', '{}', {});
      expect(jsonDecode(action.result.stateJson!)['step'], 2);

      final step2 = await service.loadUi(
        v2Source,
        stateJson: '{"step":2}',
      );
      expect(step2.rows!.single.hint, '验证码');
    });
  });
}