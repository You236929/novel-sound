import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_fanqie.dart';
import 'package:fqapp/services/legado_rule_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 某站（按钮筛选）源暴露的四处规则引擎缺口：`<head>` 里的 meta 查不到、
/// `[attr~=正则]` 不支持、`##` 替换串的 `$n` / `\#` 不生效、`@text` 缺块级空格。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late LegadoRuleEngine rules;
  late LegadoJsContext ctx;

  const page = '''
<html><head>
<meta property="og:title" content="请勿高考时渡劫"/>
<meta property="og:novel:status" content="连载"/>
<meta property="og:novel:update_time" content="2026-12-16 19:00:11"/>
</head><body>
<div class="detail__header-detail__line">都市·都市异能</div>
<div class="novelbook__honorinfo">
<p>No.1 男生月票榜</p>
<p>76.09万字 总字数</p>
<p>186.23万 书友</p>
</div>
<div class="tags-wrapper"><span class="tag">都市修仙</span><span class="tag">搞笑</span></div>
</body></html>
''';

  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    final source = LegadoBookSource.tryFromJson({
      'bookSourceUrl': 'https://m.site22.test',
      'bookSourceName': 'probe',
    })!;
    final js = LegadoJsEngine(
      httpClient: LegadoHttpClient(store: LegadoSourceStore.instance),
      store: LegadoSourceStore.instance,
    );
    rules = LegadoRuleEngine(jsEngine: js);
    ctx = LegadoJsContext(source: source, baseUrl: 'https://m.site22.test/book/1/');
  });

  test('head 里的 meta 能被选择器查到', () async {
    expect(
      await rules.evalString('[property="og:title"]@content', content: page, ctx: ctx),
      '请勿高考时渡劫',
    );
    expect(
      await rules.evalString('[property\$=update_time]@content', content: page, ctx: ctx),
      '2026-12-16 19:00:11',
    );
  });

  test('属性正则 ~= 支持多值并集', () async {
    expect(
      await rules.evalString(
        '[property~=category|status|update_time]@content##\\s.*',
        content: page,
        ctx: ctx,
      ),
      '连载',
    );
  });

  test('替换串支持 \$n 分组', () async {
    final out = await rules.evalString(
      r'[class="novelbook__honorinfo"]@text##(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(\S+)\s*##\n$2:$1\n$4:$3\n$6:$5',
      content: page,
      ctx: ctx,
    );
    // 模板是 `👁 榜单信息：{{规则}}`，替换串开头的 \n 正好换行。
    expect(out, '\n男生月票榜:No.1\n总字数:76.09万字\n书友:186.23万');
  });

  test('替换串里的 \\# 输出字面 #', () async {
    expect(
      await rules.evalString('.tag@text##\\n##\\#', content: page, ctx: ctx),
      '都市修仙#搞笑',
    );
  });

  test('@text 保留块级元素之间的空格', () async {
    // 期望是「都市·都市异能」本身，不应与后面的兄弟节点黏在一起。
    expect(
      await rules.evalString('.detail__header-detail__line@text', content: page, ctx: ctx),
      '都市·都市异能',
    );
  });

  test('多条 Set-Cookie 用逗号连接时不会被污染', () async {
    final store = LegadoSourceStore.instance;
    const key = 'https://m.site22.test#按钮筛选';
    await store.mergeCookiesFromHeader(
      key,
      'fu=1553634957; Path=/; Domain=.example.com; Expires=Fri, 17 Dec 2027 00:00:00 GMT, '
      '_csrfToken=abc-123; Path=/; Domain=site22.test, newstatisticUUID=x_y',
    );
    final header = await store.getCookieHeader(key);
    expect(header.contains('_csrfToken=abc-123'), isTrue);
    expect(header.contains(','), isFalse);
    expect(header.contains('newstatisticUUID=x_y'), isTrue);
    expect(header.contains('Path'), isFalse);
    expect(header.contains('Expires'), isFalse);
    expect(await store.getCookieHeader(key, key: '_csrfToken'), 'abc-123');
  });


  test('JS 段返回数组时按换行合并，正文不被压成一段', () async {
    // `.content@p@text` 得到一组段落，源码再 `<js>result</js>` 一次；
    // 这里 JS 返回的正是数组，必须还原成多行而不是 `[a, b, c]`。
    final js2 = LegadoJsEngine(
      httpClient: LegadoHttpClient(store: LegadoSourceStore.instance),
      store: LegadoSourceStore.instance,
    );
    final rules2 = LegadoRuleEngine(jsEngine: js2);
    final out = await rules2.evalString(
      r'<js>["第一段","第二段","第三段"]</js>',
      content: '<html><body>x</body></html>',
      ctx: LegadoJsContext(source: ctx.source, baseUrl: 'https://m.site22.test/'),
    );
    expect(out.split('\n').length, 3);
    expect(out.contains('['), isFalse);
  });

  test('简介模板拆成结构化字段，正文只留简介', () {
    const intro = '''
　　📖 书名：请勿高考时渡劫
　　👤 作者：最白的乌鸦
　　📜 状态：连载
　　✏  分类：都市·都市异能
　　🔖 标签：多女主#都市修仙#轻松#搞笑
　　🕰 最新：第二百九十七章 一掷千金
　　🗿 更新时间：2026-12-16 19:00:11
　　👁 榜单信息：
　　男生月票榜:No.1
　　总字数:76.09万字
　　书友:186.23万
　　🏷 简介：
　　妖魔鬼怪与修士藏在现代社会，享受科技带来的便利。''';
    final parsed = LegadoFanqie.parseIntroTemplate(intro);
    expect(parsed.name, '请勿高考时渡劫');
    expect(parsed.author, '最白的乌鸦');
    expect(parsed.status, 1);
    expect(parsed.category, '都市');
    expect(parsed.tags, contains('搞笑'));
    expect(parsed.lastChapter, '第二百九十七章 一掷千金');
    expect(parsed.words, 760900);
    expect(parsed.reads, 1862300);
    expect(parsed.intro.startsWith('妖魔鬼怪'), isTrue);
    expect(parsed.intro.contains('书名'), isFalse);
  });

  test('普通简介（无模板字段）原样作为正文', () {
    final parsed = LegadoFanqie.parseIntroTemplate('一个普通的故事，没有模板字段。');
    expect(parsed.intro, '一个普通的故事，没有模板字段。');
    expect(parsed.name, '');
    expect(parsed.tags, isEmpty);
  });

  tearDownAll(() {
    expect(Directory.current.existsSync(), isTrue);
  });
}