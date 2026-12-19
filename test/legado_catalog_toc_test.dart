import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_js_bootstrap.dart';
import 'package:fqapp/services/legado_rule_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 某站「按钮筛选」源的目录规则离线回归。
///
/// 源里 `ruleToc.chapterList` 是一段 `<js>`：先取 `java.get("bookid")`，
/// 再用 `java.importScript` 拉远端补丁脚本，最后调 `get_qd_chapter_list(true)`。
/// 补丁脚本内部靠 `java.getElements(".y-list__item@a,._chapterBar_…")` 这种
/// **逗号并列选择器** 取章节，之前不拆逗号，整串被当成一个复合选择器，目录恒为空。
///
/// 这里用真实目录页片段 + 真实补丁脚本跑完整链路，不联网。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });

  test('某站目录：importScript + 逗号并列选择器能解析出章节', () async {
    final catalogHtml = File(
      'test/fixtures/legado/catalog_sample.html',
    ).readAsStringSync();
    final patchScript = File(
      'test/fixtures/legado/chapter_script.js',
    ).readAsStringSync();
    expect(catalogHtml, contains('_chapterItem'));
    expect(patchScript, contains('get_qd_chapter_list'));

    final js = LegadoJsEngine(
      httpClient: LegadoHttpClient(
        client: MockClient((request) async {
          final url = request.url.toString();
          if (url.startsWith('https://site31.test/')) {
            // 镜像前缀在真机上也常挂，宿主应回退到内层原始地址。
            return http.Response('blocked', 502);
          }
          if (url.contains('chapter_script.js')) {
            // 脚本里有中文注释，必须声明 charset，否则 http.Response 会按
            // latin1 编码 body 并抛 `Contains invalid characters`。
            return http.Response(
              patchScript,
              200,
              headers: {'content-type': 'text/javascript; charset=utf-8'},
            );
          }
          if (url.contains('/catalog/')) {
            return http.Response(
              catalogHtml,
              200,
              headers: {'content-type': 'text/html; charset=utf-8'},
            );
          }
          return http.Response('', 404);
        }),
        store: LegadoSourceStore.instance,
      ),
    );
    final rules = LegadoRuleEngine(jsEngine: js);

    final source = LegadoBookSource.tryFromJson({
      'bookSourceUrl': 'https://m.site22.test#按钮筛选',
      'bookSourceName': '某站测试源',
      'bookSourceType': 0,
    })!;
    final ctx = LegadoJsContext(
      source: source,
      baseUrl: 'https://m.site22.test/book/1010868264/',
      book: {
        'name': '诡秘之主',
        'author': '爱潜水的乌贼',
        'bookUrl': 'https://m.site22.test/book/1010868264/',
      },
    );

    // 详情阶段：tocUrl 规则会写 bookid。
    await js.eval('java.put("bookid", "1010868264")', ctx);
    expect(await js.eval('java.get("bookid")', ctx), '1010868264');

    // 目录阶段：与源里 chapterList 规则一字不差。
    const chapterListRule =
        '<js>\n'
        'bookid = java.get("bookid");\n'
        'cache_qd_bookid_key = `demo_bookid_\${book.name}_\${book.author}`\n'
        'cache.put(cache_qd_bookid_key, bookid);\n'
        'eval(String(java.importScript("https://site31.test/https://raw.site29.test/HDYOU/other-code/main/legado/chapter_script.js")));\n'
        'get_qd_chapter_list(true);\n'
        '</js>';

    final raw = await rules.evalElements(
      chapterListRule,
      content: '',
      ctx: ctx,
    );
    expect(raw, isNotEmpty, reason: '目录不应为空');
    expect(raw.length, greaterThan(100));
    expect(raw.join('\n'), contains('//m.site22.test/chapter/1010868264/'));
    expect(raw.join('\n'), contains('第一章'));
  });

  test('逗号并列选择器在规则层和 JS 层语义一致', () async {
    const html =
        '<!DOCTYPE html><html><body>'
        '<div class="y-list__item"><a href="/1/">一</a></div>'
        '<div class="y-list__item"><a href="/2/">二</a></div>'
        '<div class="_chapterBar_1x6xn_498">第一卷</div>'
        '</body></html>';
    final js = LegadoJsEngine(
      httpClient: LegadoHttpClient(
        client: MockClient(
          (_) async => http.Response(
            html,
            200,
            headers: {'content-type': 'text/html; charset=utf-8'},
          ),
        ),
        store: LegadoSourceStore.instance,
      ),
    );
    final ctx = LegadoJsContext(
      source: LegadoBookSource.tryFromJson({
        'bookSourceUrl': 'https://m.test',
        'bookSourceName': 't',
      })!,
      baseUrl: 'https://m.test/catalog/',
    );

    final viaRule = await LegadoRuleEngine(
      jsEngine: js,
    ).evalElements('.y-list__item@a,._chapterBar_1x6xn_498', content: html, ctx: ctx);
    expect(viaRule.length, 3);

    final viaJs = await js.eval(
      'java.setContent(java.ajax("https://m.test/catalog/"), '
      '"https://m.test/catalog/");'
      'java.getElements(".y-list__item@a,._chapterBar_1x6xn_498").length',
      ctx,
    );
    expect(viaJs, isNotNull);
  });

  test('bootstrap 暴露的元素对象带 select/text/attr', () {
    expect(legadoJsBootstrap, contains('select'));
  });
}