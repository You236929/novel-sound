import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 「发布页 + 域名探测 + `<js>` 评论脚本」这类源的回归。
///
/// 用户反馈「发现、搜索都没有数据」，一个请求都发不出去。根因全部在 JS 求值
/// 阶段，四条互相独立、任何一条踩中都会让整条链路挂掉：
///
/// 1. `bookSourceComment` 里的 `<js>` 写 `let exclude_domain_key_list = [...]`，
///    里面 `eval()` 进来的探测脚本又给同名变量裸赋值。Rhino 不分作用域，
///    标准 JS 会撞 TDZ（`Cannot access 'x' before initialization`）；
/// 2. `eval(String(source.bookSourceComment))` 把「说明文字 + `<js>` 块」整段
///    当代码执行，必然 ParseError；
/// 3. 探测脚本自己还会 `importScript()` 下一层（多线程助手）。不递归预取就
///    `multi_xxx is not defined`；镜像站回一整页 HTML 时当成脚本注入是语法错；
///    脚本里再 importScript 自己还会无限递归；被异步化的 `async function`
///    没有导出到全局同样等于没定义；
/// 4. 规则里 `@js:` 跟在选择器后面（`<js>…</js>.column-2@js:` 再跨多行脚本），
///    按行切规则会把它切碎。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late List<String> requests;

  const probeUrl = 'https://cdn1.test/https://raw.test/domain_probe.js';
  const multiUrl = 'https://cdn2.test/https://raw.test/multi.js';
  const dirtyUrl = 'https://cdn3.test/https://raw.test/broken.js';

  // 探测脚本：顶层裸赋值（和第 1 条里的 `let` 同名）+ 再 importScript 一层。
  const probeScript = '''
exclude_domain_key_list = ["apk", "cdn-cgi"];
f = java.importScript('$multiUrl');
eval(String(f));
function get_domain() {
  base_host = java.get('base_host');
  if (base_host != '') return base_host;
  let hosts = ['https://site1.test', 'https://site2.test'];
  return multi_thread_pick(hosts);
}
''';

  const multiScript = '''
function multi_thread_pick(list) {
  if (!list || list.length < 1) return '';
  return list[0];
}
''';

  setUp(() async {
    requests = <String>[];
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    await LegadoSourceStore.instance.init();
    final cache = Directory(
      '${Directory.systemTemp.path}/legado_files/downloads',
    );
    if (cache.existsSync()) cache.deleteSync(recursive: true);
  });

  LegadoBookSource source() => LegadoBookSource.parseJsonText(
    File('test/fixtures/legado/comment_js_source.json').readAsStringSync(),
  ).first;

  LegadoJsEngine buildEngine() => LegadoJsEngine(
    httpClient: LegadoHttpClient(
      store: LegadoSourceStore.instance,
      client: MockClient((request) async {
        final url = request.url.toString();
        requests.add(url);
        if (url == probeUrl) {
          return http.Response.bytes(utf8Bytes(probeScript), 200, headers: {
            'content-type': 'application/javascript; charset=utf-8',
          });
        }
        if (url == multiUrl) {
          return http.Response.bytes(utf8Bytes(multiScript), 200, headers: {
            'content-type': 'application/javascript; charset=utf-8',
          });
        }
        if (url == dirtyUrl) {
          // 镜像前缀失效时的典型响应：一整页 HTML。
          return http.Response.bytes(
            utf8Bytes('<!DOCTYPE html><html><body>404</body></html>'),
            200,
            headers: {'content-type': 'text/html; charset=utf-8'},
          );
        }
        // 站点页面：搜索页里塞一条书，供 `.column-2@js:` 之后的解析用。
        final html = '''
<html><body><div class="column-2">
  <div class="bookbox">
    <div class="name"><a href="/43/43765/">示例书籍</a></div>
    <div class="author">示例作者</div>
    <div class="update"><a href="/43/43765/">第一章</a></div>
    <div class="words">字数.12万</div>
  </div>
</div></body></html>
''';
        return http.Response.bytes(utf8Bytes(html), 200, headers: {
          'content-type': 'text/html; charset=utf-8',
        });
      }),
    ),
    store: LegadoSourceStore.instance,
  );

  test('评论里的 let + 探测脚本裸赋值不再撞 TDZ', () async {
    final s = source();
    final engine = buildEngine();
    final ctx = LegadoJsContext(source: s, baseUrl: s.bookSourceUrl, page: 1);
    final out = await engine.eval('''
var c = String(source.bookSourceComment);
var i = c.indexOf('<js>') + 4;
var j = c.indexOf('</js>', i);
eval(String(c.substring(i, j)));
return String(get_domain());
''', ctx);
    expect(out, 'https://site1.test');
    // 探测脚本里再 importScript 的那一层也被预取并注入。
    expect(requests, contains(multiUrl));
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('eval(整段评论) 只执行 <js> 块，说明文字不参与解析', () async {
    final s = source();
    final engine = buildEngine();
    final ctx = LegadoJsContext(source: s, baseUrl: s.bookSourceUrl, page: 1);
    final out = await engine.eval('''
eval(String(source.bookSourceComment));
return 'gd=' + (typeof get_domain) + ' pk=' + (typeof multi_thread_pick);
''', ctx);
    expect(out, 'gd=function pk=function');
  }, timeout: const Timeout(Duration(minutes: 1)));

  test('镜像回一整页 HTML 的「脚本」不会被注入', () async {
    final s = source();
    final engine = buildEngine();
    final ctx = LegadoJsContext(source: s, baseUrl: s.bookSourceUrl, page: 1);
    Object? error;
    try {
      await engine.eval('''
var body = String(java.importScript('$dirtyUrl'));
return 'len=' + body.length;
''', ctx);
    } catch (e) {
      error = e;
    }
    // 镜像用 HTML 顶替脚本时按「内容获取失败」处理：Legado 的 importScript
    // 拿不到有效脚本是抛错，不是把空串交给 eval。
    expect(error, isNotNull);
    expect(error.toString(), contains('内容获取失败或者为空'));
  });

  test('搜索：整条规则能跑通并解析出书籍', () async {
    final s = source();
    final service = LegadoBookService(
      store: LegadoSourceStore.instance,
      client: MockClient((request) async {
        final url = request.url.toString();
        requests.add(url);
        if (url == probeUrl) {
          return http.Response.bytes(utf8Bytes(probeScript), 200, headers: {
            'content-type': 'application/javascript; charset=utf-8',
          });
        }
        if (url == multiUrl) {
          return http.Response.bytes(utf8Bytes(multiScript), 200, headers: {
            'content-type': 'application/javascript; charset=utf-8',
          });
        }
        final html = '''
<html><body><div class="column-2">
  <div class="bookbox">
    <div class="name"><a href="/43/43765/">示例书籍</a></div>
    <div class="author">示例作者</div>
    <div class="update"><a href="/43/43765/">第一章</a></div>
    <div class="words">字数.12万</div>
  </div>
</div></body></html>
''';
        return http.Response.bytes(utf8Bytes(html), 200, headers: {
          'content-type': 'text/html; charset=utf-8',
        });
      }),
    );
    // 修复前这里会在 JS 求值阶段直接抛错、一个请求都发不出去。
    await service.search(s, '测试');
    expect(
      requests.any((u) => u.contains('site1.test') && u.contains('/s.php')),
      isTrue,
      reason: '搜索必须真的打到站点，而不是在求值阶段就挂掉',
    );
  });
}

List<int> utf8Bytes(String text) => utf8.encode(text);

// dart:convert 的别名，避免测试文件顶部和现有约定冲突。
// ignore: avoid_classes_with_only_static_members
class Utf8Encoder {
  const Utf8Encoder();
  List<int> convert(String input) => const SystemEncoding().encode(input);
}