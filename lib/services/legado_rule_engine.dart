import 'dart:collection';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;
import 'package:json_path/json_path.dart';
import 'package:xpath_selector_html_parser/xpath_selector_html_parser.dart';

import 'legado_http_client.dart';
import 'legado_js_engine.dart';
import 'legado_regex_guard.dart';

/// Complete Legado rule engine supporting CSS, Legado shorthand
/// (`class.`/`tag.`/`id.`/`!idx`), XPath (`//` / `@XPath:`), JSONPath
/// (`$.` / `@Json:`), Regex (`##pat##rep` / `:regex`), combinators
/// (`&&` / `||` / `%%`), variables (`@put:` / `@get:` / `{{...}}`), and
/// full-capability chained JS (`@js:` / `<js>...</js>`).
class LegadoRuleEngine {
  LegadoRuleEngine({required LegadoJsEngine jsEngine}) : _js = jsEngine {
    _js.attachRuleCallbacks(
      queryString: (rule, content, baseUrl, isUrl) => evalStringSync(
        rule,
        content: content,
        baseUrl: baseUrl,
        isUrl: isUrl,
      ),
      queryList: (rule, content, baseUrl, isUrl) => evalStringListSync(
        rule,
        content: content,
        baseUrl: baseUrl,
        isUrl: isUrl,
      ),
      queryElements: (rule, content, baseUrl) =>
          _evalElementsNoJs(rule, content, baseUrl),
    );
  }

  final LegadoJsEngine _js;

  static final RegExp _pureJsRule = RegExp(r'^<js>([\s\S]*)</js>$');

  /// `(function(){ try{ return String(JSON.parse(result).f); }catch(e){ return ''; } })()`
  /// 这一类「从条目里取一个顶层字段」的规则，形状固定到可以直接在 Dart 里读，
  /// 不必为每条目、每个字段各起一次 JS 会话。
  static final RegExp _jsonFieldBody = RegExp(
    r"^(?:try\s*\{\s*)?(?:return\s+)?(?:String\(\s*)?JSON\.parse\(\s*result\s*\)\s*\.\s*"
    r"([A-Za-z_$][\w$]*)\s*\)?\s*;?\s*"
    r"(?:\}\s*catch\s*\([^)]*\)\s*\{\s*return\s*'[^']*'\s*;?\s*\})?$",
  );

  static final RegExp _jsonPathField = RegExp(
    r'^\$\s*\.\s*([A-Za-z_][\w]*)$',
  );

  /// 规则是不是「取 JSON 顶层字段」的 `$.field`（可带 `@json:` 前缀），是就
  /// 返回字段名。只认单层字段，别的（`$.a.b`、`$[*]`、带转换的后缀）返回 null。
  static String? jsonFieldPath(String rule) {
    var text = rule.trim();
    if (text.startsWith('@json:')) text = text.substring(6).trim();
    if (text.endsWith('!0') || text.contains('##')) return null;
    return _jsonPathField.firstMatch(text)?.group(1);
  }

  /// 从已解码的元素里按 Legado 的语义取一个字段。
  static String fieldOf(Object? element, String field) {
    if (element is Map) {
      final value = element[field];
      if (value == null) return '';
      if (value is double && value == value.truncateToDouble()) {
        return '${value.toInt()}';
      }
      return '$value';
    }
    return '';
  }

  /// 规则是不是「取 `JSON.parse(result).<字段>`」，是就返回字段名。
  ///
  /// 只认这一种最保守的形状（整条规则就是一个取字段表达式，允许 IIFE 与
  /// try/catch 包裹）；认不出返回 null，调用方照旧走完整规则求值。
  static String? jsonFieldName(String rule) {
    var text = rule.trim();
    if (text.startsWith('@js:')) {
      text = text.substring(4).trim();
    } else {
      final js = _pureJsRule.firstMatch(text);
      if (js == null) return null;
      text = (js.group(1) ?? '').trim();
    }
    final iife = RegExp(
      r'^\(\s*function\s*\(\s*\)\s*\{([\s\S]*)\}\s*\)\s*\(\s*\)$',
    ).firstMatch(text);
    if (iife != null) text = iife.group(1)!.trim();
    return _jsonFieldBody.firstMatch(text)?.group(1);
  }

  /// 整条规则就是一个 `<js>…</js>` 块时取出脚本体，否则返回 null。
  ///
  /// 只有这种规则能「多字段合并求值」：它的输入只有整页内容，不经过选择器，
  /// 合并后每个字段仍是独立函数调用，语义不变。
  static String? _pureJsBody(String rule) {
    final m = _pureJsRule.firstMatch(rule.trim());
    if (m == null) return null;
    final body = (m.group(1) ?? '').trim();
    if (body.isEmpty) return null;
    if (body.contains('</js>')) return null;
    return body;
  }

  /// 一条书源规则页里多个**互相独立**的字段一起求值。
  ///
  /// 纯 `<js>` 字段合并成一次引擎求值（详情页 7 个字段串行 7.7ms×7 里，会话
  /// 准备占了约 4ms×7），其余规则照旧逐条走完整规则解释。合并失败（脚本互相
  /// 依赖、语法问题）时整体回退到逐条求值，行为与 [evalString] 一致。
  Future<Map<String, String>> evalStringBatch(
    Map<String, String> rules, {
    required dynamic content,
    required LegadoJsContext ctx,
    Set<String> urlKeys = const {},
  }) async {
    final out = <String, String>{};
    final jsKeys = <String>[];
    final jsBodies = <String>[];
    for (final entry in rules.entries) {
      final body = _pureJsBody(entry.value);
      if (body == null) {
        out[entry.key] = await evalString(
          entry.value,
          content: content,
          ctx: ctx,
          isUrl: urlKeys.contains(entry.key),
        );
      } else {
        jsKeys.add(entry.key);
        jsBodies.add(body);
      }
    }
    if (jsKeys.isEmpty) return out;

    final merged = await _evalPureJsGroup(jsBodies, content, ctx);
    for (var i = 0; i < jsKeys.length; i++) {
      final key = jsKeys[i];
      String value;
      if (merged != null) {
        value = _stringify(merged[i]);
      } else {
        value = await evalString(
          rules[key] ?? '',
          content: content,
          ctx: ctx,
        );
      }
      if (urlKeys.contains(key) && value.isNotEmpty) {
        value = LegadoHttpClient.resolveUrl(ctx.baseUrl, value);
      }
      out[key] = value;
    }
    return out;
  }

  /// 把多段 `<js>` 脚本体交给一次求值，返回与输入顺序一致的结果。
  ///
  /// 走引擎的 `evalMany`：会话准备（hydrate / importScript 预取 / 通道绑定 /
  /// jsLib）只做一次，每段脚本仍按单段语义执行（`processCode`、末表达式取值、
  /// 预取重跑都在引擎里），所以不会改变任何一条规则的行为。
  Future<List<dynamic>?> _evalPureJsGroup(
    List<String> bodies,
    dynamic content,
    LegadoJsContext ctx,
  ) async {
    final previous = ctx.result;
    ctx.result = content;
    try {
      return await _js.evalMany(bodies, ctx);
    } catch (_) {
      // 合并失败（脚本之间互相依赖、某一段抛错）就退回逐条，行为不变。
      return null;
    } finally {
      ctx.result = previous;
    }
  }

  /// Evaluate a Legado rule returning a list of raw element/JSON item strings
  /// (used for `bookList`, `chapterList`, etc.).
  Future<List<String>> evalElements(
    String rawRule, {
    required dynamic content,
    required LegadoJsContext ctx,
    bool tolerant = false,
  }) async {
    final elements = await evalElementsTyped(
      rawRule,
      content: content,
      ctx: ctx,
      tolerant: tolerant,
    );
    return elements
        .map((e) {
          if (e is Map || e is List) {
            // 段落链里元素对象带方法（`_JSFunction`），jsonEncode 会抛；
            // 退回 toString（元素对象的 toString 就是它自己的 HTML）。
            try {
              return jsonEncode(e);
            } catch (_) {
              return _contentToString(e);
            }
          }
          return e?.toString() ?? '';
        })
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
  }

  /// 与 [evalElements] 同源，但保留原始元素（JSON 对象就是 Map，不再
  /// `jsonEncode` 成字符串）。
  ///
  /// 几千章的目录里，每一章都要靠 `jsonEncode` 一遍再让 jsonpath 重新
  /// `jsonDecode` 一遍才能取到 `name`/`url`；拿到原始 Map 就能直接读字段。
  Future<List<dynamic>> evalElementsTyped(
    String rawRule, {
    required dynamic content,
    required LegadoJsContext ctx,
    bool tolerant = false,
  }) async {
    final trimmed = rawRule.trim();
    if (trimmed.isEmpty) return const [];

    var (ruleBody, putMap) = _extractPutRules(trimmed);
    if (putMap.isNotEmpty) {
      for (final e in putMap.entries) {
        final v = await evalString(e.value, content: content, ctx: ctx);
        ctx.variables[e.key] = v;
      }
    }
    if (ruleBody.isEmpty) return const [];

    // Handle leading/chained `<js>...</js>` or `@js:`
    final segments = _splitJsSegments(ruleBody);
    dynamic current = content;

    for (var i = 0; i < segments.length; i++) {
      final seg = segments[i];
      if (seg.isJs) {
        ctx.result = current;
        // 上一段是选择器（返回 HTML 片段数组）时，Legado 传下来的是 Jsoup
        // Element，脚本按 `item.text()` / `item.attr('href')` 用。开着这个
        // 开关，引擎把字符串数组包成元素对象；普通字符串数组不受影响。
        final wrapElements = current is List &&
            current.isNotEmpty &&
            current.every((e) => e is String && e.trimLeft().startsWith('<')) &&
            _wantsElementApi(seg.text);
        ctx.wrapElementList = wrapElements;
        try {
          current = await _js.eval(await _expandBraces(seg.text, ctx), ctx);
        } catch (error) {
          // [tolerant] 只在书籍列表层（搜索 / 发现）打开，对齐 Legado 的
          // `BookList.analyzeBookList`：那边把整个列表解析包在 try 里，出错
          // 就记日志、给空列表，让「这个源暂时用不了」表现成「没搜到」，
          // 而不是一条红色报错。这些源的书单规则里塞满了兜底脚本（跳发布页、
          // 自动删接口），本身常年是坏的，一抛就整页失败。
          //
          // 目录层不吞：`analyzeChapterList` 在 Legado 里是往上抛的，吞掉会
          // 把「Token 过期」这种可操作信息退化成「目录为空」，排查成本高得多。
          if (!tolerant) rethrow;
          ctx.logs.add('[rule] 列表规则 JS 出错，按空列表处理：$error');
          current = '';
        } finally {
          ctx.wrapElementList = false;
        }
      } else {
        final isLast = i == segments.length - 1;
        final items = _evalElementsNoJs(seg.text, current, ctx.baseUrl);
        current = isLast ? items : (items.length == 1 ? items.first : items);
      }
    }

    if (current is List) {
      return current
          .where((e) => e != null && e.toString().isNotEmpty)
          .toList(growable: false);
    }
    if (current == null) return const [];
    final s = current.toString();
    // 脚本直接 `return '["a","b"]'` 时，Legado 侧规则列表拿到的是 2 个元素，
    // 不是一个字符串。段评摘要（`summaryListRule` 返回 JSON 数组文本）就
    // 依赖这个语义：不拆的话整章只有 1 条、字段全取不到，气泡一片空白。
    final trimmedResult = s.trim();
    if (trimmedResult.length > 1 && trimmedResult.startsWith('[')) {
      try {
        final decoded = jsonDecode(trimmedResult);
        if (decoded is List) {
          return decoded
              .where((e) => e != null && e.toString().isNotEmpty)
              .toList(growable: false);
        }
      } catch (_) {
        // 不是合法 JSON，按普通字符串处理。
      }
    }
    return s.isEmpty ? const [] : [s];
  }

  /// 列表条目的多个字段**一次求值**算完（段评详情/回复这类「20 条 × 5 字段」）。
  ///
  /// 逐条求值时每个字段都要重走一遍会话准备（hydrate / jsLib 预取 / 通道绑定
  /// / 脚本编译，实测约 2.2ms），而字段本身只花约 0.2ms。这里把「取字段」的
  /// 纯 JS 表达式搬进一个循环脚本里跑：会话只准备一次，`result` 按条目逐个
  /// 覆盖（与逐条求值时引擎设置的全局同名同义），返回值仍按条目顺序。
  ///
  /// 只有全部字段都是「自包含 IIFE 表达式」的 `@js:` / `<js>` 才走快路；
  /// 有任何一条不是、或者脚本抛错，都返回 null 让调用方逐条求值，行为不变。
  Future<List<Map<String, String>>?> evalFieldsOnElements(
    List<String> rules,
    List<String> items,
    LegadoJsContext ctx,
  ) async {
    if (rules.isEmpty || items.isEmpty) return null;
    final bodies = <String>[];
    for (final rule in rules) {
      final body = _batchableJsBody(rule);
      if (body == null) return null;
      bodies.add(body);
    }
    // 每个字段包一层 `function(result){...}`：条目从参数进来，和逐条求值时
    // 引擎设置的全局 `result` 同名同义；整段脚本只编译一次，之后每条每字段
    // 都是一次普通函数调用（微秒级），不再为每个字段重走会话准备。
    final functions = StringBuffer();
    for (var i = 0; i < bodies.length; i++) {
      if (i > 0) functions.write(',');
      functions.write('function(result){return String(\n${bodies[i]}\n);}');
    }
    final script =
        '(function(){\n'
        'var __items=${jsonEncode(items)};\n'
        'var __fs=[$functions];\n'
        'var __out=[];\n'
        'for(var i=0;i<__items.length;i++){\n'
        '  var __row=[];\n'
        '  for(var j=0;j<__fs.length;j++){\n'
        "    var __v='';\n"
        '    try{__v=__fs[j](__items[i]);}catch(e){__v=\'\';}\n'
        '    __row.push(__v);\n'
        '  }\n'
        '  __out.push(__row);\n'
        '}\n'
        'return JSON.stringify(__out);\n'
        '})()';
    dynamic raw;
    final previous = ctx.result;
    try {
      raw = await _js.eval(script, ctx);
    } catch (_) {
      return null;
    } finally {
      ctx.result = previous;
    }
    if (raw == null) return null;
    try {
      final decoded = jsonDecode(raw.toString());
      if (decoded is! List || decoded.length != items.length) return null;
      final out = <Map<String, String>>[];
      for (final row in decoded) {
        if (row is! List || row.length != rules.length) return null;
        out.add(<String, String>{
          for (var j = 0; j < rules.length; j++)
            rules[j]: row[j] == null ? '' : row[j].toString(),
        });
      }
      return out;
    } catch (_) {
      return null;
    }
  }

  /// 能进批量脚本的规则形状：`@js:` / `<js>` 包着的、以 `(function` 开头的
  /// 自包含表达式。其余（选择器、jsonpath、带 `@put`、裸表达式）一律返回 null。
  static String? _batchableJsBody(String rule) {
    var text = rule.trim();
    if (text.startsWith('@js:')) {
      text = text.substring(4).trim();
    } else {
      final js = _pureJsRule.firstMatch(text);
      if (js == null) return null;
      text = (js.group(1) ?? '').trim();
    }
    if (text.contains('</js>')) return null;
    if (!text.startsWith('(function')) return null;
    // `java.ajax` 之类会被 asyncify 改写成 Promise，eval 出来恒是 "{}"，
    // 那类脚本留在逐条路径上（引擎的预取重跑逻辑只在那里生效）。
    if (text.contains('java.')) return null;
    return text;
  }

  /// Evaluate a Legado rule returning a single resolved string (or URL if
  /// [isUrl] is true).
  Future<String> evalString(
    String rawRule, {
    required dynamic content,
    required LegadoJsContext ctx,
    bool isUrl = false,
  }) async {
    final trimmed = rawRule.trim();
    if (trimmed.isEmpty) return '';

    var (ruleBody, putMap) = _extractPutRules(trimmed);
    if (putMap.isNotEmpty) {
      for (final e in putMap.entries) {
        final v = await evalString(e.value, content: content, ctx: ctx);
        ctx.variables[e.key] = v;
      }
    }
    if (ruleBody.isEmpty) return '';

    // `选择器1||\n选择器2||\n选择器3`：书源把 `||`（或）/`&&`（与）/`%%`
    // 的备选写成多行，Legado 把它们当一个整体求值。按行切开后每行只剩
    // `id.txt@p@text||` 这种「空备选」，第一条落空整行就是空串，后面的
    // 备用选择器再也不会试——示例源B的正文规则正是这个形状（`id.content`
    // 明明有内容，取出来是 0 字）。
    ruleBody = ruleBody.replaceAllMapped(
      RegExp(r'(\|\||&&|%%)\s*\n\s*'),
      (m) => m.group(1)!,
    );

    // Legado 的 `##` 是「正则替换」语义：`规则##正则##替换串[###]`。
    // 不能当普通文本拼接，否则 `{{baseUrl}}/catalog/\n##//catalog/##...`
    // 这类 tocUrl 会把整段（含 `##`）当成 URL 内容返回。
    // 带 `<js>` 块的规则交给下面的分段处理：否则 `class.x@src\n##_3x4|\?.*\n<js>…`
    // 里的 `##正则` 会一路吞到 `</js>`，编译成非法正则（`(` 不配对），落到
    // catch 里原样返回——封面/正文的 JS 后处理就整段失效了。
    // 多行规则里有「以 `##` 开头的行」或「以 `@js:` 开头的行」时，必须按行依次
    // 作用：Legado 的 inner rule 模型就是「第 N 行拿第 N-1 行的结果再算一次」。
    // 典型写法（某社区源的详情页）：
    //   `##类型：(.*)<br##$1###`          ← 对整页 HTML 做正则替换
    //   `@js:result+'，'+{{@@.status@text}}` ← 再拿上一步结果拼一个字段
    // 整条当 `##正则##替换串` 处理会把后面的 `@js:` 行也算进替换串里。
    // `选择器@js:代码`：`@js:` 跟在选择器后面（`<js>…</js>.column-2@js:`、
    // `.title@js:result+'！'`），后面还可能跟多行脚本。Legado 的语义是
    // 「先把选择器求值，再把结果交给这段 JS」。按行切会把选择器、`@js:` 和
    // 脚本body切碎（表现为 ParseError），这里先单独处理掉。
    final midJs = _splitMidAtJs(ruleBody);
    if (midJs != null) {
      final headValue = await evalString(
        midJs.head,
        content: content,
        ctx: ctx,
        isUrl: false,
      );
      ctx.result = headValue;
      final out = await _evalJsSegment(midJs.tail, headValue, ctx);
      final str = _stringify(out);
      if (isUrl && str.isNotEmpty) {
        return LegadoHttpClient.resolveUrl(ctx.baseUrl, str);
      }
      return str;
    }

    final lineParts = _splitRuleLines(ruleBody);
    if (lineParts.length > 1 &&
        lineParts.any((l) {
          final t = l.trim();
          return t.startsWith('##') || t.startsWith('@js:');
        })) {
      // `@js:` 之后的所有行都属于这段脚本（书源里 JS 是跨行的：
      // `id\n@js:\nlet type = ...\ngetApiUrl(...)`），不能只取 `@js:` 那一行。
      final jsAt = lineParts.indexWhere((l) => l.trim().startsWith('@js:'));
      final headParts = jsAt < 0
          ? lineParts
          : lineParts.sublist(0, jsAt);
      final tailJs = jsAt < 0
          ? null
          : [
              lineParts[jsAt].trim().substring(4),
              ...lineParts.sublist(jsAt + 1),
            ].join('\n');
      dynamic lineCurrent = content;
      for (var i = 0; i < headParts.length; i++) {
        final t = headParts[i].trim();
        if (t.isEmpty) continue;
        final lower = t.toLowerCase();
        if (lower.startsWith('<js>') && lower.endsWith('</js>')) {
          ctx.result = lineCurrent;
          final body = t.substring(4, t.length - 5);
          lineCurrent = await _evalJsSegment(body, lineCurrent, ctx);
        } else if (t.startsWith('##')) {
          lineCurrent = await _applyLineRegex(t, lineCurrent, ctx);
        } else {
          // 用「字符串取值」而不是「元素列表」：`class.x@src` 这类带终止符的
          // 规则在元素口径下会整条落空。
          final list = _evalStringListNoJs(
            t,
            lineCurrent,
            ctx.baseUrl,
            ctx.variables,
            isUrl: false,
          );
          final isLast = i == headParts.length - 1 && tailJs == null;
          lineCurrent = isLast
              ? (_scalarAttributeRule(t) && list.isNotEmpty ? list.first : list)
              : (_scalarAttributeRule(t) && list.isNotEmpty
                    ? list.first
                    : list.join('\n'));
        }
      }
      if (tailJs != null) {
        ctx.result = lineCurrent;
        lineCurrent = await _evalJsSegment(tailJs, lineCurrent, ctx);
      }
      final lineOut = _stringify(lineCurrent);
      if (isUrl && lineOut.isNotEmpty) {
        return LegadoHttpClient.resolveUrl(ctx.baseUrl, lineOut);
      }
      return lineOut;
    }

    // `##` 是**行内**语法：Legado 先把规则按行切成 inner rules 依次作用于上一步
    // 结果，`##正则##替换串` 只在同一行内成立。所以 `##` 出现在第一行之后时
    // （`class.x@src\n##_3x4|\?.*\n<js>…</js>`、`{{baseUrl}}/catalog/\n##//catalog/##…`）
    // 必须交给下面的分段处理：否则正则会把后面几行一路吞掉，JS 后处理整段失效。
    final firstNewline = ruleBody.indexOf('\n');
    final firstHash = ruleBody.indexOf('##');
    final inlineDoubleHash = firstHash >= 0 &&
        (firstNewline < 0 || firstHash < firstNewline);
    final dh = inlineDoubleHash ? _splitTopLevelDoubleHash(ruleBody) : null;
    if (dh != null && dh.$1.trim().isEmpty) {
      // `##正则##替换串` 开头（没有前置规则）：就是对**整段内容**做替换。
      final replaced = await _applyLineRegex(
        '##${dh.$2}##${dh.$3}',
        content,
        ctx,
      );
      if (isUrl && replaced.isNotEmpty) {
        return LegadoHttpClient.resolveUrl(ctx.baseUrl, replaced);
      }
      return replaced;
    }
    if (dh != null) {
      final main = await evalString(
        dh.$1,
        content: content,
        ctx: ctx,
        isUrl: isUrl,
      );
      final pattern = dh.$2.trim();
      if (pattern.isEmpty) return main;
      try {
        final replRaw = dh.$3.trim();
        final repl = replRaw.isEmpty
            ? ''
            : await _evalReplaceLiteral(replRaw, main, ctx);
        final replaced = _applyReplacement(main, pattern, repl);
        // `##不匹配的正则##<js>…</js>`：Legado 的 `##` 只在命中时替换，
        // 但社区源把 `<js>` 当「整串后处理管道」用（某漫画源：`##_3x4|\?.*`
        // 后面接一段把全部 CDN 域名改写成 `i2.wp.com` 代理的 JS，封面 URL
        // 里既没有 `_3x4` 也没有 `?` 时正则一个都不命中，Legado 会原样返回，
        // 代理就永远不生效，图片全部 403）。这类「一个都没命中 + 替换串是
        // JS」的写法按整串求值一次，输出非空就采纳。
        if (replaced == main &&
            RegExp(
              r'<js>',
              caseSensitive: false,
            ).hasMatch(replRaw)) {
          final piped = (await _evalReplaceLiteral(
            replRaw,
            main,
            ctx,
          )).trim();
          if (piped.isNotEmpty) return piped;
        }
        return replaced;
      } catch (_) {
        return main;
      }
    }

    final segments = _splitJsSegments(ruleBody);
    dynamic current = content;

    for (var i = 0; i < segments.length; i++) {
      final seg = segments[i];
      if (seg.isJs) {
        ctx.result = current;
        var jsCode = seg.text;
        if (jsCode.contains('{{@@') && jsCode.contains('}}')) {
          jsCode = jsCode.replaceAllMapped(RegExp(r'\{\{@@([^}]+)\}\}'), (m) {
            final rule = (m.group(1) ?? '').trim();
            final val = evalStringSync(
              rule,
              content: current?.toString() ?? '',
              baseUrl: ctx.baseUrl,
              variables: ctx.variables,
            );
            return val.replaceAll(r'\', r'\\').replaceAll('"', r'\"');
          });
        }
        // 只有「这条规则整体是地址」时才预展开 `{{}}`：Legado 的 `{{}}`
        // 替换发生在 AnalyzeUrl（拼请求地址）里，不在 evalJS 里。
        //
        // 书源会拿这个差别做文章：发现脚本 `@js:` 里拼出
        // `"{{qmTag(1,123,page)}}"` 这种**字符串**，当 JSON 的 item.url 输出，
        // 等用户点进栏目时再当规则求值。我们若无条件预展开，正则会把
        // `"{{qmSpecial('''" + t[1] + "''',"` 这种拼接串一路吃到最近的 `}}`，
        // 替换后整段脚本语法就废了（SyntaxError: Invalid or unexpected token）。
        // URL 里 `{{}}` 是完整的地址模板，可以整段替换；普通 `@js:` 只替换
        // 纯占位符，把「用字符串拼接生成的模板」留给 JS 自己处理。
        jsCode = await _expandBraces(jsCode, ctx, simpleOnly: !isUrl);
        current = await _js.eval(jsCode, ctx);
      } else if (seg.text.contains('{{') && seg.text.contains('}}')) {
        current = await _resolveTemplateBraces(
          seg.text,
          content: current,
          ctx: ctx,
        );
      } else {
        final list = _evalStringListNoJs(
          seg.text,
          current,
          ctx.baseUrl,
          ctx.variables,
          isUrl: isUrl && i == segments.length - 1,
        );
        final nextIsJs = i + 1 < segments.length && segments[i + 1].isJs;
        if (list.isEmpty) {
          current = '';
        } else if (!nextIsJs && _scalarAttributeRule(seg.text)) {
          current = list.first;
        } else if (nextIsJs && (list.length > 1 || seg.text.contains('&&'))) {
          current = list;
        } else {
          current = list.join('\n');
        }
      }
    }

    final out = _stringify(current);
    if (isUrl && out.isNotEmpty) {
      return LegadoHttpClient.resolveUrl(ctx.baseUrl, out);
    }
    return out;
  }

  /// Legado 的 `getString` 对多值结果是「逐项换行拼接」。
  ///
  /// `.content@p@text` 这类规则会得到一组段落，JS 段再 `result` 一次时拿到的
  /// 是数组；直接 `List.toString()` 会变成 `[a, b, c]` 的一行文本，整章正文被
  /// 压成一个段落，所以统一在这里按换行合并。
  static String _stringify(dynamic value) {
    if (value == null) return '';
    if (value is String) return value.trim();
    if (value is List) {
      return value.map(_stringify).where((s) => s.isNotEmpty).join('\n').trim();
    }
    if (value is Map) {
      try {
        return jsonEncode(value);
      } catch (_) {
        return value.toString();
      }
    }
    return value.toString().trim();
  }

  /// Legado 里 `##` 的第 3 段是**替换串字面量**，不是规则：纯文本原样保留，
  /// 只有 `<js>` 段会被执行（起点 tocUrl 就是靠 `<js>` 把目录页包成 data URI）。
  Future<String> _evalReplaceLiteral(
    String raw,
    String mainValue,
    LegadoJsContext ctx,
  ) async {
    final segments = _splitJsSegments(raw);
    final buf = StringBuffer();
    for (final seg in segments) {
      if (seg.isJs) {
        ctx.result = mainValue;
        final code = await _expandBraces(seg.text, ctx);
        final v = await _js.eval(code, ctx);
        buf.write(v ?? '');
      } else {
        buf.write(
          await _resolveTemplateBraces(seg.text, content: mainValue, ctx: ctx),
        );
      }
    }
    return buf.toString();
  }

  /// 展开 JS 段里的 `{{...}}`。
  ///
  /// Legado 的 `@js:` / `<js>` 规则里经常内嵌模板：`params={'id':{{$.id}}, ...}`
  /// 或 `` `{{baseUrl}}/api?p={{page}}` ``。这些 `{{}}` 必须在脚本执行**前**
  /// 就替换成真实值，否则 `{{` 会被 JS 当成嵌套块，报
  /// `Expected property name` 这类看不懂的语法错误。
  /// [simpleOnly] 为真时只替换「纯占位符」（`{{key}}` / `{{$.id}}` /
  /// `{{source.key}}`），跳过带引号、括号、运算符的片段。
  ///
  /// `@js:` 规则里书源会用字符串拼接拼出模板：`""{{qmSpecial('" + t[1] + …`，
  /// 这时 `{{…}}` 是**待输出的字面量**，正则从第一个 `{{` 吃到最近的 `}}` 会
  /// 把整段 JS 表达式替换掉，脚本直接 `SyntaxError`（七猫系发现的整页为空）。
  static final RegExp _simplePlaceholder = RegExp(r'^[\w$.\[\]\-]+$');

  /// `{{ }}` 里求值出的数字要按整数输出：`{{ (page - 1) * 10 }}` 这类偏移量
  /// 在 JS 里是 double，直接 `toString()` 会得到 `0.0`，拼进 URL 变成
  /// `offset=0.0&`，服务端分页偏移就跟着漂。
  static String _braceValueToString(dynamic v) {
    if (v == null) return '';
    if (v is double && v.isFinite && v == v.roundToDouble()) {
      return v.toInt().toString();
    }
    return v.toString();
  }

  Future<String> _expandBraces(
    String code,
    LegadoJsContext ctx, {
    bool simpleOnly = false,
  }) async {
    if (!code.contains('{{') || !code.contains('}}')) return code;
    final re = RegExp(r'\{\{([\s\S]*?)\}\}');
    final out = StringBuffer();
    var last = 0;
    for (final m in re.allMatches(code)) {
      out.write(code.substring(last, m.start));
      final inner = (m.group(1) ?? '').trim();
      if (inner.isEmpty) {
        out.write(m.group(0));
      } else if (simpleOnly && !_simplePlaceholder.hasMatch(inner)) {
        out.write(m.group(0));
      } else if (inner.contains('"') || inner.contains("'")) {
        // 书源会故意把 `{{page}}` 拆成 `{{` + `"page"` + `}}` 来躲开模板替换
        // （某社区源的频道 URL 就是这么拼的），引号出现在 `{{}}` 里说明
        // 这是 JS 字符串片段而不是规则，原样保留。
        out.write(m.group(0));
      } else if (inner == 'key') {
        out.write(ctx.key);
      } else if (inner == 'page') {
        out.write('${ctx.page}');
      } else if (inner == 'baseUrl') {
        out.write(ctx.baseUrl);
      } else if (inner.startsWith('@get:')) {
        out.write(ctx.variables[inner.substring(5).trim()] ?? '');
      } else if (inner.startsWith(r'$')) {
        // `$` 是 JSONPath 根，不是 JS 标识符：交给规则引擎按 JSONPath 求值。
        out.write(await evalString(inner, content: ctx.result, ctx: ctx));
      } else {
        final v = await _js.eval(inner, ctx);
        out.write(_braceValueToString(v));
      }
      last = m.end;
    }
    out.write(code.substring(last));
    return out.toString();
  }

  /// Evaluate a Legado rule returning a list of strings (used for
  /// `nextTocUrl`, `nextContentUrl`, `java.getStringList`, etc.).
  Future<List<String>> evalStringList(
    String rawRule, {
    required dynamic content,
    required LegadoJsContext ctx,
    bool isUrl = false,
  }) async {
    final trimmed = rawRule.trim();
    if (trimmed.isEmpty) return const [];

    final (ruleBody, putMap) = _extractPutRules(trimmed);
    if (putMap.isNotEmpty) {
      for (final e in putMap.entries) {
        final v = await evalString(e.value, content: content, ctx: ctx);
        ctx.variables[e.key] = v;
      }
    }
    if (ruleBody.isEmpty) return const [];

    final segments = _splitJsSegments(ruleBody);
    dynamic current = content;

    for (var i = 0; i < segments.length; i++) {
      final seg = segments[i];
      if (seg.isJs) {
        ctx.result = current;
        current = await _js.eval(await _expandBraces(seg.text, ctx), ctx);
      } else {
        final list = _evalStringListNoJs(
          seg.text,
          current,
          ctx.baseUrl,
          ctx.variables,
          isUrl: isUrl && i == segments.length - 1,
        );
        current = list;
      }
    }

    List<String> out;
    if (current is List) {
      out = current
          .map((e) => e.toString().trim())
          .where((s) => s.isNotEmpty)
          .toList();
    } else if (current == null) {
      out = const [];
    } else {
      out = current
          .toString()
          .split('\n')
          .map((e) => e.trim())
          .where((s) => s.isNotEmpty)
          .toList();
    }

    if (isUrl) {
      return out
          .map((u) => LegadoHttpClient.resolveUrl(ctx.baseUrl, u))
          .where((u) => u.isNotEmpty)
          .toList(growable: false);
    }
    return out;
  }

  /// Synchronous rule evaluation used inside JS `java.getString(...)`.
  String evalStringSync(
    String rawRule, {
    required String content,
    required String baseUrl,
    Map<String, String> variables = const {},
    bool isUrl = false,
  }) {
    final list = evalStringListSync(
      rawRule,
      content: content,
      baseUrl: baseUrl,
      variables: variables,
      isUrl: isUrl,
    );
    final joined = (list.isNotEmpty && _scalarAttributeRule(rawRule))
        ? list.first.trim()
        : list.join('\n').trim();
    return isUrl && joined.isNotEmpty
        ? LegadoHttpClient.resolveUrl(baseUrl, joined)
        : joined;
  }

  /// Synchronous list evaluation used inside JS `java.getStringList(...)`.
  List<String> evalStringListSync(
    String rawRule, {
    required String content,
    required String baseUrl,
    Map<String, String> variables = const {},
    bool isUrl = false,
  }) {
    return _evalStringListNoJs(
      rawRule.trim(),
      content,
      baseUrl,
      variables,
      isUrl: isUrl,
    );
  }

  // ── Internal template / @put / JS splitting ───────────────────────────────

  Future<String> _resolveTemplateBraces(
    String template, {
    required dynamic content,
    required LegadoJsContext ctx,
  }) async {
    final matches = RegExp(r'\{\{([\s\S]*?)\}\}').allMatches(template).toList();
    if (matches.isEmpty) return template;
    final sb = StringBuffer();
    var last = 0;
    for (final m in matches) {
      sb.write(template.substring(last, m.start));
      final inner = (m.group(1) ?? '').trim();
      String replacement;
      if (inner.startsWith('@get:')) {
        final key = inner
            .substring(5)
            .trim()
            .replaceAll('{', '')
            .replaceAll('}', '');
        replacement = ctx.variables[key] ?? '';
      } else if (inner.startsWith('@@')) {
        replacement = await evalString(
          inner.substring(2),
          content: content,
          ctx: ctx,
        );
      } else if (inner.startsWith(r'$.') ||
          inner.startsWith('@Json:') ||
          inner.startsWith('//') ||
          inner.startsWith('@XPath:') ||
          inner.startsWith('@css:')) {
        replacement = await evalString(inner, content: content, ctx: ctx);
      } else if (inner == 'key') {
        replacement = ctx.key;
      } else if (inner == 'page') {
        replacement = '${ctx.page}';
      } else if (inner == 'baseUrl') {
        replacement = ctx.baseUrl;
      } else if (ctx.variables.containsKey(inner)) {
        replacement = ctx.variables[inner]!;
      } else {
        ctx.result = content;
        final val = await _js.eval(inner, ctx);
        replacement = val?.toString() ?? '';
      }
      sb.write(replacement);
      last = m.end;
    }
    sb.write(template.substring(last));
    return sb.toString();
  }

  /// `规则##正则##替换串` 的替换串：Legado 里支持 `$1` 取分组、`\#` 转义出
  /// 字面 `#`（因为 `##` 已经是分隔符）。Dart 的 `replaceAll` 两者都不认。
  static String _applyReplacement(String input, String pattern, String repl) {
    final re = LegadoRegexGuard.compile(pattern, input.length);
    if (re == null) return input;
    return input.replaceAllMapped(re, (m) {
      final out = StringBuffer();
      for (var i = 0; i < repl.length; i++) {
        final c = repl[i];
        if (c == r'\' && i + 1 < repl.length) {
          final next = repl[++i];
          out.write(switch (next) {
            'n' => '\n',
            't' => '\t',
            'r' => '\r',
            '#' => '#',
            '\$' => '\$',
            _ => '\\$next',
          });
          continue;
        }
        if (c == r'$' && i + 1 < repl.length && _isDigit(repl[i + 1])) {
          var j = i + 1;
          var num = '';
          while (j < repl.length && _isDigit(repl[j])) {
            num += repl[j];
            j++;
          }
          final index = int.tryParse(num) ?? -1;
          if (index >= 0 && index <= m.groupCount) {
            out.write(m.group(index) ?? '');
          }
          i = j - 1;
          continue;
        }
        out.write(c);
      }
      return out.toString();
    });
  }

  static bool _isDigit(String ch) {
    final code = ch.codeUnitAt(0);
    return code >= 0x30 && code <= 0x39;
  }

  /// Extract `@put:{key1:rule1, key2:rule2}` prefix/inline directives.
  static (String remaining, Map<String, String> puts) _extractPutRules(
    String rule,
  ) {
    final puts = <String, String>{};
    final out = rule.replaceAllMapped(RegExp(r'@put:\{([^}]*)\}'), (m) {
      final body = m.group(1) ?? '';
      for (final part in body.split(',')) {
        final idx = part.indexOf(':');
        if (idx > 0) {
          final k = part.substring(0, idx).trim().replaceAll('"', '');
          final v = part.substring(idx + 1).trim().replaceAll('"', '');
          if (k.isNotEmpty) puts[k] = v;
        }
      }
      return '';
    });
    return (out.trim(), puts);
  }

  static List<({bool isJs, String text})> _splitJsSegments(String rule) {
    final segments = <({bool isJs, String text})>[];
    var rest = rule.trim();

    // First split any `<js>...</js>` blocks in order.
    final tagRe = RegExp(r'<js>([\s\S]*?)</js>', caseSensitive: false);
    if (tagRe.hasMatch(rest)) {
      var cursor = 0;
      for (final m in tagRe.allMatches(rest)) {
        final before = rest.substring(cursor, m.start).trim();
        if (before.isNotEmpty) {
          segments.addAll(_splitAtJs(before));
        }
        final jsBody = (m.group(1) ?? '').trim();
        if (jsBody.isNotEmpty) {
          segments.add((isJs: true, text: jsBody));
        }
        cursor = m.end;
      }
      final tail = rest.substring(cursor).trim();
      if (tail.isNotEmpty) {
        segments.addAll(_splitAtJs(tail));
      }
      return segments;
    }

    return _splitAtJs(rest);
  }

  static List<({bool isJs, String text})> _splitAtJs(String rule) {
    final idx = rule.indexOf('@js:');
    if (idx < 0) return [(isJs: false, text: rule)];
    final out = <({bool isJs, String text})>[];
    final before = rule.substring(0, idx).trim();
    if (before.isNotEmpty) out.add((isJs: false, text: before));
    final jsCode = rule.substring(idx + 4).trim();
    if (jsCode.isNotEmpty) out.add((isJs: true, text: jsCode));
    return out;
  }

  // ── Non-JS core rule evaluation (combinators, XPath, JSONPath, CSS, Regex) ─

  List<String> _evalElementsNoJs(String rule, dynamic content, String baseUrl) {
    final r = rule.trim();
    if (r.isEmpty) return const [];

    // Reverse list prefix `-`
    final reverse = r.startsWith('-') && !r.startsWith('--');
    final body = reverse ? r.substring(1).trim() : r;

    List<String> result;
    if (_containsTopLevel(body, '&&')) {
      result = [];
      for (final part in _splitTopLevel(body, '&&')) {
        result.addAll(_evalElementsSingle(part, content, baseUrl));
      }
    } else if (_containsTopLevel(body, '||')) {
      result = [];
      for (final part in _splitTopLevel(body, '||')) {
        final candidate = _evalElementsSingle(part, content, baseUrl);
        if (candidate.isNotEmpty) {
          result = candidate;
          break;
        }
      }
    } else if (_containsTopLevel(body, '%%')) {
      final lists = _splitTopLevel(
        body,
        '%%',
      ).map((p) => _evalElementsSingle(p, content, baseUrl)).toList();
      result = _interleave(lists);
    } else {
      result = _evalElementsSingle(body, content, baseUrl);
    }

    return reverse ? result.reversed.toList(growable: false) : result;
  }

  /// 把上一段的结果当「HTML/文本」喂给选择器与 JSONPath。
  ///
  /// 段落链 `选择器 → JS → 选择器` 时，JS 段返回的是元素对象数组（方法都在），
  /// 直接 `jsonEncode` 会抛「Converting object to an encodable object failed:
  /// Instance of '_JSFunction'」。这里退回按 `toString()` 拼接（元素对象的
  /// `toString()` 就是它自己的 HTML）。
  /// 脚本是否在用 Jsoup Element 的方法（`.text()` / `.attr()` / `.select()`）。
  ///
  /// 只有这种脚本才需要把上一段选出来的 HTML 片段包成元素对象。普通脚本
  /// （把 `result` 当字符串数组或直接丢给正则）包装后行为会变——例如发布页
  /// 源的 `@js:` 段用 `/^\s*$/.test(result)` 判断空页，元素对象的
  /// `toString()` 是 `[object Object]`，判断立刻跑偏。
  static bool _wantsElementApi(String code) {
    final lower = code.toLowerCase();
    // 在元素内部**再选一次**（`.select(...)`）的脚本，原有字符串语义已经
    // 被别的源依赖（发布页源就是 `doc = result[i]; doc.select('a').text()`），
    // 换成元素对象会改变结果，保守起见不包装。
    if (lower.contains('.select(')) return false;
    const marks = ['.text(', '.owntext(', '.attr(', '.html(',
      '.outerhtml(', '.textnodes('];
    for (final m in marks) {
      if (lower.contains(m)) return true;
    }
    return false;
  }

  static String _contentToString(dynamic content) {
    if (content is String) return content;
    try {
      return jsonEncode(content);
    } catch (_) {}
    if (content is List) {
      return content.map((e) => e?.toString() ?? '').join('\n');
    }
    return content?.toString() ?? '';
  }

  List<String> _evalElementsSingle(
    String rule,
    dynamic content,
    String baseUrl,
  ) {
    final r = rule.trim();
    if (r.isEmpty) return const [];
    final rawStr = _contentToString(content);

    // 1. JSONPath (`$.` / `@Json:`)
    if (r.startsWith(r'$.') || r.startsWith(r'$[') || r.startsWith('@Json:')) {
      final expr = r.startsWith('@Json:') ? r.substring(6).trim() : r;
      final normalized = expr.startsWith(r'$') ? expr : '\$.$expr';
      return _evalJsonPath(rawStr, normalized, asElements: true);
    }

    // 1b. 没有 `$.` 前缀的 JSON 路径（书源里很常见：`data.data[*]`）。
    // Legado 会按响应内容自动判定 JSON/HTML，这里做同样的事。
    if (_contentLooksJson(rawStr) &&
        !r.startsWith('@css:') &&
        !r.startsWith('class.') &&
        !r.startsWith('tag.') &&
        !r.startsWith('id.')) {
      final jsonExpr = RegExp(r'^[\w$.]').hasMatch(r) ? '\$.$r' : r;
      final asJson = _evalJsonPath(rawStr, jsonExpr, asElements: true);
      if (asJson.isNotEmpty) return asJson;
    }

    // 2. XPath (`//` / `@XPath:`)
    if (r.startsWith('//') || r.startsWith('@XPath:')) {
      final expr = r.startsWith('@XPath:') ? r.substring(7).trim() : r;
      return _evalXPath(rawStr, expr, asElements: true);
    }

    // 3. AllInOne regex (`:pattern`)
    if (r.startsWith(':')) {
      final pattern = r.substring(1);
      final re = LegadoRegexGuard.compile(
        pattern,
        rawStr.length,
        dotAll: true,
      );
      if (re == null) return const <String>[];
      final matches = re.allMatches(rawStr);
      return matches.map((m) => m.group(0) ?? '').toList(growable: false);
    }

    // 3b. 顶层逗号并列选择器（jsoup 语义：命中任意一个都算）。
    // 书源里常见 `class.y-list__item@a,._chapterBar_592` 这种写法，
    // 不拆开的话整串会被当成一个复合选择器，结果为空。
    if (_containsTopLevel(r, ',')) {
      final merged = <String>[];
      for (final part in _splitTopLevel(r, ',')) {
        if (part.isEmpty) continue;
        for (final v in _evalElementsSingle(part, content, baseUrl)) {
          if (!merged.contains(v)) merged.add(v);
        }
      }
      return merged;
    }

    // 4. CSS (`@css:`) or Legado default shorthand
    final cssRule = r.startsWith('@css:') ? r.substring(5).trim() : r;
    final (selPart, regexOp) = _splitRegexSuffix(cssRule);
    final doc = _parseDocument(rawStr);
    final nodes = _selectNodesByLegadoChain(doc, selPart);
    var out = nodes.map((n) => n.outerHtml).toList(growable: false);
    if (regexOp != null) {
      out = out
          .map((s) => _applyRegexOp(s, regexOp))
          .where((s) => s.isNotEmpty)
          .toList(growable: false);
    }
    return out;
  }

  List<String> _evalStringListNoJs(
    String rule,
    dynamic content,
    String baseUrl,
    Map<String, String> variables, {
    bool isUrl = false,
  }) {
    final r = rule.trim();
    if (r.isEmpty) return const [];

    if (r.startsWith('@get:')) {
      final key = r.substring(5).trim().replaceAll('{', '').replaceAll('}', '');
      final val = variables[key] ?? '';
      return val.isEmpty ? const [] : [val];
    }

    // Top-level combinators (`&&`, `||`, `%%`)
    if (_containsTopLevel(r, '&&')) {
      final out = <String>[];
      for (final part in _splitTopLevel(r, '&&')) {
        out.addAll(
          _evalStringListSingle(
            part,
            content,
            baseUrl,
            variables,
            isUrl: isUrl,
          ),
        );
      }
      return out;
    }
    if (_containsTopLevel(r, '||')) {
      for (final part in _splitTopLevel(r, '||')) {
        final candidate = _evalStringListSingle(
          part,
          content,
          baseUrl,
          variables,
          isUrl: isUrl,
        );
        if (candidate.any((e) => e.trim().isNotEmpty)) {
          return candidate;
        }
      }
      return const [];
    }
    if (_containsTopLevel(r, '%%')) {
      final lists = _splitTopLevel(r, '%%')
          .map(
            (p) => _evalStringListSingle(
              p,
              content,
              baseUrl,
              variables,
              isUrl: isUrl,
            ),
          )
          .toList();
      return _interleave(lists);
    }

    return _evalStringListSingle(r, content, baseUrl, variables, isUrl: isUrl);
  }

  List<String> _evalStringListSingle(
    String rule,
    dynamic content,
    String baseUrl,
    Map<String, String> variables, {
    bool isUrl = false,
  }) {
    final r = rule.trim();
    if (r.isEmpty) return const [];

    // 顶层逗号并列选择器：命中任意一个都算（与元素提取同一套语义）。
    if (_containsTopLevel(r, ',')) {
      final merged = <String>[];
      for (final part in _splitTopLevel(r, ',')) {
        if (part.isEmpty) continue;
        for (final v in _evalStringListSingle(
          part,
          content,
          baseUrl,
          variables,
          isUrl: isUrl,
        )) {
          if (!merged.contains(v)) merged.add(v);
        }
      }
      return merged;
    }

    final (mainRule, regexOp) = _splitRegexSuffix(r);
    final rawStr = content is String ? content : jsonEncode(content);

    List<String> rawValues;
    if (mainRule.isEmpty) {
      rawValues = [rawStr];
    } else if (mainRule.startsWith(r'$.') ||
        mainRule.startsWith(r'$[') ||
        mainRule.startsWith('@Json:')) {
      final expr = mainRule.startsWith('@Json:')
          ? mainRule.substring(6).trim()
          : mainRule;
      final normalized = expr.startsWith(r'$') ? expr : '\$.$expr';
      rawValues = _evalJsonPath(rawStr, normalized, asElements: false);
    } else if (mainRule.startsWith('//') || mainRule.startsWith('@XPath:')) {
      final expr = mainRule.startsWith('@XPath:')
          ? mainRule.substring(7).trim()
          : mainRule;
      rawValues = _evalXPath(rawStr, expr, asElements: false);
    } else if (_looksLikeJsonKey(rawStr, mainRule)) {
      rawValues = _evalJsonPath(rawStr, '\$.$mainRule', asElements: false);
    } else {
      final cssBody = mainRule.startsWith('@css:')
          ? mainRule.substring(5).trim()
          : mainRule;
      rawValues = _evalCssOrShorthandValue(rawStr, cssBody);
    }

    if (regexOp != null) {
      rawValues = rawValues
          .map((s) => _applyRegexOp(s, regexOp))
          .where((s) => s.isNotEmpty)
          .toList(growable: false);
    }

    if (isUrl) {
      return rawValues
          .map((u) => LegadoHttpClient.resolveUrl(baseUrl, u))
          .where((u) => u.isNotEmpty)
          .toList(growable: false);
    }
    return rawValues;
  }

  static bool _contentLooksJson(String rawStr) {
    final t = rawStr.trimLeft();
    return t.startsWith('{') || t.startsWith('[');
  }

  static bool _looksLikeJsonKey(String rawStr, String rule) {
    final t = rawStr.trimLeft();
    if (!t.startsWith('{') && !t.startsWith('[')) return false;
    return RegExp(r'^[a-zA-Z0-9_.\[\]]+$').hasMatch(rule) &&
        !rule.startsWith('class.') &&
        !rule.startsWith('tag.') &&
        !rule.startsWith('id.');
  }

  // ── JSONPath ─────────────────────────────────────────────────────────────

  List<String> _evalJsonPath(
    String rawJson,
    String expr, {
    required bool asElements,
  }) {
    dynamic decoded;
    try {
      decoded = jsonDecode(rawJson);
    } catch (_) {
      return const [];
    }
    try {
      final jp = JsonPath(expr);
      final matches = jp.read(decoded);
      final out = <String>[];
      for (final m in matches) {
        final v = m.value;
        if (v == null) continue;
        if (asElements && v is List) {
          for (final item in v) {
            if (item == null) continue;
            out.add(item is Map || item is List ? jsonEncode(item) : '$item');
          }
        } else if (v is List) {
          // Legado：JSONPath 取到数组时按换行拼接（`authors` 这类字段常见）。
          out.add(
            v
                .map((e) => e is Map || e is List ? jsonEncode(e) : '$e')
                .join('\n'),
          );
        } else if (v is Map) {
          out.add(jsonEncode(v));
        } else {
          out.add(v.toString());
        }
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  // ── XPath ────────────────────────────────────────────────────────────────

  List<String> _evalXPath(
    String rawHtml,
    String expr, {
    required bool asElements,
  }) {
    try {
      final xp = HtmlXPath.html(rawHtml);
      final query = xp.query(expr);
      if (asElements) {
        return query.nodes
            .map(
              (n) => n.node is dom.Element
                  ? (n.node as dom.Element).outerHtml
                  : (n.text ?? ''),
            )
            .where((s) => s.isNotEmpty)
            .toList(growable: false);
      }
      final attrs = query.attrs
          .whereType<String>()
          .map((s) => s.trim())
          .where((s) => s.isNotEmpty)
          .toList(growable: false);
      if (attrs.isNotEmpty) return attrs;
      return query.nodes
          .map((n) => (n.text ?? '').trim())
          .where((s) => s.isNotEmpty)
          .toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  // ── CSS & Legado Shorthand (`class.foo.0@tag.a.0@text`) ──────────────────

  /// 取「元素属性」的终止符：这些在 Legado 里走 `Elements.attr(name)`，
  /// jsoup 的 `Elements#attr` 只返回**第一个**元素的值。
  static const _attributeExtractors = <String>{
    'href',
    'src',
    'data-src',
    'data-original',
    'content',
    'title',
    'alt',
    'value',
  };

  /// 规则最后一步是「取属性」（`a@href`、`.item@tag.img@src`）时，Legado 的
  /// 标量取值只拿第一个命中元素：`Elements.attr()` 就是 jsoup 的 first-only。
  /// 我们以前把所有命中的属性按 `\n` 拼起来，`.item` 里有 5 个 `<a>` 就会把
  /// `bookUrl` / `tocUrl` / 封面拼成一串多行 URL，请求直接 400（目录为空）。
  static bool _scalarAttributeRule(String rule) {
    final main = _splitRegexSuffix(rule.trim()).$1.trim();
    if (main.isEmpty) return false;
    final parts = main
        .split('@')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (parts.isEmpty) return false;
    final last = parts.last.toLowerCase();
    if (!_attributeExtractors.contains(last)) return false;
    // 单段 `href` 这种「对当前元素取属性」也属于同一口径。
    return true;
  }

  static const _terminalExtractors = <String>{
    'text',
    'textnodes',
    'owntext',
    'html',
    'all',
    'href',
    'src',
    'data-src',
    'data-original',
    'content',
    'title',
    'alt',
    'value',
  };

  /// Parsed-document LRU.
  ///
  /// 一条规则里每个选择器、书源里每条字段规则都要 `html.parse` 一次，而
  /// HTML 解析是纯 CPU 的重复劳动：起点详情页 100KB 一次约 40ms，一条书的
  /// 8 个字段规则就是 8 次。同一份 content 只解析一次，查询照旧在树上跑。
  static final LinkedHashMap<String, dom.Document> _docCache =
      LinkedHashMap<String, dom.Document>();
  static const int _docCacheLimit = 6;

  /// Fragments shorter than this are cheap to parse; caching them only costs
  /// memory (and the pipeline parses thousands of tiny chapter rows).
  static const int _docCacheMinLength = 2048;

  static dom.Document _parseDocument(String raw) {
    if (raw.length < _docCacheMinLength) return html_parser.parse(raw);
    final hit = _docCache.remove(raw);
    if (hit != null) {
      _docCache[raw] = hit; // LRU touch
      return hit;
    }
    final doc = html_parser.parse(raw);
    _docCache[raw] = doc;
    if (_docCache.length > _docCacheLimit) {
      _docCache.remove(_docCache.keys.first);
    }
    return doc;
  }

  @visibleForTesting
  static void clearDocumentCache() => _docCache.clear();

  List<String> _evalCssOrShorthandValue(String rawHtml, String rule) {
    final doc = _parseDocument(rawHtml);
    final parts = rule
        .split('@')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (parts.isEmpty) return const [];

    String extractor = 'text';
    List<String> selectorSteps;
    if (parts.length == 1 &&
        _terminalExtractors.contains(parts[0].toLowerCase())) {
      extractor = parts[0];
      selectorSteps = const [];
    } else if (parts.length >= 2 &&
        (_terminalExtractors.contains(parts.last.toLowerCase()) ||
            !parts.last.contains('.') &&
                !parts.last.contains('#') &&
                !parts.last.contains(' ') &&
                !parts.last.contains('[') &&
                !parts.last.contains(':'))) {
      extractor = parts.last;
      selectorSteps = parts.sublist(0, parts.length - 1);
    } else {
      selectorSteps = parts;
    }

    final nodes = selectorSteps.isEmpty
        ? _rootContentElements(doc)
        : _selectNodesByLegadoSteps(doc, selectorSteps);

    return nodes
        .map((el) => _extractFromElement(el, extractor))
        .where((s) => s.isNotEmpty)
        .toList(growable: false);
  }

  List<dom.Element> _rootContentElements(dom.Document doc) {
    final body = doc.body;
    if (body == null) return const [];
    if (body.children.length == 1) return [body.children.first];
    return [body];
  }

  List<dom.Element> _selectNodesByLegadoChain(dom.Document doc, String chain) {
    final steps = chain
        .split('@')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (steps.isEmpty) return _rootContentElements(doc);
    final primary = _selectNodesByLegadoSteps(doc, steps);
    if (primary.isNotEmpty) return primary;
    // CSS Modules / Vue scoped 的类名带构建哈希（`_chapterBar_fps9g_592`），
    // 站点重新构建后哈希就变了，书源里写死的类名会全部落空。
    // 只在一次都没命中时（不会误伤正常选择器）按类名前缀重试一次。
    final relaxed = steps.map(_relaxHashedClassNames).toList(growable: false);
    if (relaxed.every((e) => e.isEmpty) ||
        relaxed.join('@') == steps.join('@')) {
      return primary;
    }
    return _selectNodesByLegadoSteps(doc, relaxed);
  }

  /// 把带哈希的类名（`.foo_bar_123`）放宽成前缀属性选择器 `[class*="foo_bar_"]`。
  static String _relaxHashedClassNames(String step) {
    final asShorthand = RegExp(
      r'^class\.([A-Za-z_][\w-]*?)_[A-Za-z0-9]{4,}_\d+$',
    ).firstMatch(step);
    if (asShorthand != null) return '[class*="${asShorthand.group(1)}_"]';
    return step.replaceAllMapped(
      RegExp(r'\.([A-Za-z_][\w-]*?)_[A-Za-z0-9]{4,}_\d+\b'),
      (m) => '[class*="${m.group(1)}_"]',
    );
  }

  List<dom.Element> _selectNodesByLegadoSteps(
    dom.Document doc,
    List<String> steps,
  ) {
    // 从 `<html>` 起查，而不是 body：书源大量用 `<head>` 里的
    // `<meta property="og:...">` 取书名、作者、封面、最新章节（起点就是），
    // 从 body 起查会让这些规则全部落空。
    List<dom.Element> current = doc.documentElement != null
        ? [doc.documentElement!]
        : _rootContentElements(doc);
    for (var i = 0; i < steps.length; i++) {
      final step = steps[i];
      if (i == 0 &&
          (step == 'body' || step == 'tag.body' || step == 'tag.body.0')) {
        current = doc.body != null ? [doc.body!] : const [];
        continue;
      }
      if (i == 0 &&
          (step == 'html' || step == 'tag.html' || step == 'tag.html.0')) {
        current = doc.documentElement != null
            ? [doc.documentElement!]
            : const [];
        continue;
      }
      final next = <dom.Element>[];
      for (final root in current) {
        next.addAll(_selectStepFromRoot(root, step));
      }
      current = next;
      if (current.isEmpty) break;
    }
    return current;
  }

  List<dom.Element> _selectStepFromRoot(dom.Element root, String rawStep) {
    // Handle index exclusions (`!0:1`) and index slices (`.0`, `.-1`, `[0:5]`).
    var step = rawStep.trim();
    Set<int>? excludeIdx;
    int? singleIndex;
    (int start, int end)? sliceRange;

    final sliceMatch = RegExp(r'\[(-?\d*):(-?\d*)\]$').firstMatch(step);
    if (sliceMatch != null) {
      step = step.substring(0, sliceMatch.start).trim();
      final s = int.tryParse(sliceMatch.group(1) ?? '') ?? 0;
      final e = int.tryParse(sliceMatch.group(2) ?? '') ?? 999999;
      sliceRange = (s, e);
    }

    final exclMatch = RegExp(r'!([0-9:,-]+)$').firstMatch(step);
    if (exclMatch != null) {
      step = step.substring(0, exclMatch.start).trim();
      excludeIdx = exclMatch
          .group(1)!
          .split(RegExp(r'[:,]'))
          .map(int.tryParse)
          .whereType<int>()
          .toSet();
    }

    // Legado shorthand prefixes: `class.foo.0`, `tag.div.0`, `id.main`, `children`, `text.xxx`
    List<dom.Element> matched;
    if (step == 'children') {
      matched = root.children;
    } else if (step.startsWith('class.')) {
      final rest = step.substring(6);
      final (name, idx) = _splitTrailingIndex(rest);
      singleIndex = idx;
      final clsSelector = name
          .trim()
          .split(RegExp(r'\s+'))
          .where((c) => c.isNotEmpty)
          .map((c) => '.$c')
          .join();
      matched = _queryAllIncludingSelf(root, clsSelector);
    } else if (step.startsWith('tag.')) {
      final rest = step.substring(4);
      final (name, idx) = _splitTrailingIndex(rest);
      singleIndex = idx;
      matched = _queryAllIncludingSelf(root, name.trim());
    } else if (step.startsWith('id.')) {
      final rest = step.substring(3);
      final (name, idx) = _splitTrailingIndex(rest);
      singleIndex = idx;
      matched = _queryAllIncludingSelf(root, '#${name.trim()}');
    } else if (step.startsWith('text.')) {
      final needle = step.substring(5);
      matched = root
          .querySelectorAll('*')
          .where((e) => e.text.contains(needle))
          .toList(growable: false);
    } else {
      // Standard CSS selector with optional trailing `.0` / `.-1` Legado index
      final (cssSel, idx) = _splitTrailingNumericIndex(step);
      singleIndex = idx;
      try {
        matched = _queryAllIncludingSelf(root, cssSel);
        if (matched.isEmpty) {
          matched = _queryRegexAttribute(root, cssSel);
        }
      } catch (_) {
        matched = _queryRegexAttribute(root, cssSel);
      }
    }

    if (excludeIdx != null && excludeIdx.isNotEmpty) {
      final len = matched.length;
      final normalizedExcl = excludeIdx.map((i) => i < 0 ? len + i : i).toSet();
      matched = [
        for (var i = 0; i < len; i++)
          if (!normalizedExcl.contains(i)) matched[i],
      ];
    }

    if (sliceRange != null && matched.isNotEmpty) {
      final len = matched.length;
      final s = (sliceRange.$1 < 0 ? len + sliceRange.$1 : sliceRange.$1).clamp(
        0,
        len,
      );
      final e = (sliceRange.$2 < 0 ? len + sliceRange.$2 : sliceRange.$2 + 1)
          .clamp(s, len);
      matched = matched.sublist(s, e);
    }

    if (singleIndex != null) {
      final idx = singleIndex < 0 ? matched.length + singleIndex : singleIndex;
      if (idx >= 0 && idx < matched.length) {
        return [matched[idx]];
      }
      return const [];
    }
    return matched;
  }

  /// `[attr~=正则]`：Jsoup 的 `~=` 是**正则匹配**属性值，标准 CSS 里 `~=` 只是
  /// 「按空白分词的整词匹配」。`package:html` 走标准语义，像
  /// `[property~=category|status|update_time]` 这种书源常见写法会一个都匹配不到。
  /// 只有值里带正则元字符时才走这条旁路，普通整词匹配仍交给 CSS 引擎。
  List<dom.Element> _queryRegexAttribute(dom.Element root, String selector) {
    final match = RegExp(
      r'^(.*?)\[([\w:-]+)~=(.+)\]$',
    ).firstMatch(selector.trim());
    if (match == null) return const [];
    final value = match.group(3) ?? '';
    if (!RegExp(r'[|^$\\()\[\]{}*+?]').hasMatch(value)) return const [];
    final re = LegadoRegexGuard.compile(value, 4096);
    if (re == null) return const [];
    final attr = match.group(2)!;
    final base = (match.group(1) ?? '').trim();
    final pool = base.isEmpty
        ? root.querySelectorAll('*')
        : root.querySelectorAll('$base[$attr]');
    final out = <dom.Element>[
      for (final el in pool)
        if (re.hasMatch(el.attributes[attr] ?? '')) el,
    ];
    if (base.isEmpty && re.hasMatch(root.attributes[attr] ?? '')) {
      out.insert(0, root);
    }
    return out;
  }

  List<dom.Element> _queryAllIncludingSelf(dom.Element root, String selector) {
    final s = selector.trim();
    if (s.isEmpty) return const [];
    final found = root.querySelectorAll(s);
    if (found.isNotEmpty) return found;
    // Also check if `root` itself matches (important when parsing an element
    // fragment like `<a href="/1">Ch1</a>` with `tag.a@href` or `a@href`).
    final wrapper = html_parser.parse('<div>${root.outerHtml}</div>');
    final selfMatch = wrapper.body?.firstChild is dom.Element
        ? (wrapper.body!.firstChild! as dom.Element).querySelectorAll(s)
        : const <dom.Element>[];
    return selfMatch;
  }

  static (String name, int? index) _splitTrailingIndex(String input) {
    final m = RegExp(r'^(.+?)\.(-?\d+)$').firstMatch(input.trim());
    if (m != null) {
      return (m.group(1)!, int.tryParse(m.group(2)!));
    }
    return (input.trim(), null);
  }

  static (String selector, int? index) _splitTrailingNumericIndex(
    String input,
  ) {
    final m = RegExp(r'^(.+?)\.(-?\d+)$').firstMatch(input.trim());
    if (m != null) {
      return (m.group(1)!, int.tryParse(m.group(2)!));
    }
    return (input.trim(), null);
  }

  /// Jsoup 的 `Element.text()` 语义：块级元素之间补空格，行内元素直接拼接。
  /// 书源正则常年按这个输出写（`(\S+)\s+(\S+)`），而 `package:html` 的
  /// `element.text` 会把所有文本节点直接连起来，`No.1`/`男生月票榜` 就贴成
  /// 一个串，规则整条匹配不上。
  static const _blockTags = {
    'address',
    'article',
    'aside',
    'blockquote',
    'br',
    'dd',
    'div',
    'dl',
    'dt',
    'fieldset',
    'figcaption',
    'figure',
    'footer',
    'form',
    'h1',
    'h2',
    'h3',
    'h4',
    'h5',
    'h6',
    'header',
    'hr',
    'li',
    'main',
    'nav',
    'ol',
    'p',
    'pre',
    'section',
    'table',
    'tbody',
    'td',
    'tfoot',
    'th',
    'thead',
    'tr',
    'ul',
  };

  static String _jsoupText(dom.Element el) {
    final buffer = StringBuffer();
    void walk(dom.Node node) {
      if (node is dom.Text) {
        buffer.write(node.text);
        return;
      }
      if (node is dom.Element) {
        final block = _blockTags.contains(node.localName);
        if (block) buffer.write(' ');
        for (final child in node.nodes) {
          walk(child);
        }
        if (block) buffer.write(' ');
      }
    }

    for (final child in el.nodes) {
      walk(child);
    }
    return buffer.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  String _extractFromElement(dom.Element el, String extractor) {
    final lower = extractor.toLowerCase();
    switch (lower) {
      case 'text':
        return _jsoupText(el);
      case 'owntext':
        return el.nodes
            .where((n) => n.nodeType == dom.Node.TEXT_NODE)
            .map((n) => n.text ?? '')
            .join('\n')
            .trim();
      case 'textnodes':
        return el.nodes
            .where((n) => n.nodeType == dom.Node.TEXT_NODE)
            .map((n) => (n.text ?? '').trim())
            .where((s) => s.isNotEmpty)
            .join('\n');
      // Legado 的 `@html` 是 `Element.outerHtml()`（带自身标签），不是
      // innerHTML。示例源A 靠它把 `<a href="/1/2.html">第1章 …</a>`
      // 整条拼进目录页，返回 innerHTML 就只剩章节名、href 全丢，后面
      // 再 `a` 选一次直接 0 章节。
      case 'html':
        return el.outerHtml.trim();
      case 'all':
        return el.outerHtml.trim();
      default:
        return (el.attributes[extractor] ?? el.attributes[lower] ?? '').trim();
    }
  }

  // ── Regex post-processing (`##pattern##replacement[###]`) ─────────────────

  static (String mainRule, _RegexOp? op) _splitRegexSuffix(String rule) {
    final idx = rule.indexOf('##');
    if (idx < 0) return (rule, null);
    final main = rule.substring(0, idx).trim();
    final rest = rule.substring(idx + 2);
    final replaceFirst = rest.endsWith('###');
    final body = replaceFirst ? rest.substring(0, rest.length - 3) : rest;
    final sep = body.indexOf('##');
    if (sep < 0) {
      return (
        main,
        _RegexOp(pattern: body, replacement: '', firstOnly: replaceFirst),
      );
    }
    return (
      main,
      _RegexOp(
        pattern: body.substring(0, sep),
        replacement: body.substring(sep + 2),
        firstOnly: replaceFirst,
      ),
    );
  }

  static String _applyRegexOp(String input, _RegexOp op) {
    if (op.pattern.isEmpty) return input;
    try {
      final re = LegadoRegexGuard.compile(
        op.pattern,
        input.length,
        multiLine: true,
        dotAll: true,
      );
      // 高危正则 + 超大正文：不跑，按「没替换」降级（宁可字段空着，也别卡死）。
      if (re == null) return input;
      if (op.firstOnly) {
        final m = re.firstMatch(input);
        if (m == null) return '';
        return _expandBackrefs(op.replacement, m);
      }
      return input.replaceAllMapped(
        re,
        (m) => _expandBackrefs(op.replacement, m),
      );
    } catch (_) {
      return input;
    }
  }

  static String _expandBackrefs(String replacement, Match m) {
    return replacement.replaceAllMapped(RegExp(r'\$(\d+)'), (ref) {
      final idx = int.tryParse(ref.group(1) ?? '') ?? 0;
      if (idx <= m.groupCount) {
        return m.group(idx) ?? '';
      }
      return '';
    });
  }

  // ── Top-level combinator splitting (ignores inside quotes/braces) ─────────

  static bool _containsTopLevel(String s, String op) =>
      _splitTopLevel(s, op).length > 1;

  /// 按顶层 `##` 拆成 `(主规则, 正则, 替换串)`。
  ///
  /// `<js>…</js>` 块内和 `{{…}}` 内的 `##` 不算分隔符；`@js:` / `:` / `@css:`
  /// 这类整段规则也不参与拆分（它们本身就是代码或正则）。
  /// 找规则中间（不在开头）的 `@js:`，拆成「选择器」和「脚本」两段。
  ///
  /// `<js>…</js>.column-2@js:` 这种写法里 `@js:` 前面是选择器，后面到规则末尾
  /// 全是 JS（可跨行）。`@js:` 出现在开头时返回 null，交给原有整段 JS 分支。
  static ({String head, String tail})? _splitMidAtJs(String rule) {
    var i = 0;
    var brace = 0;
    var inJs = false;
    while (i < rule.length) {
      if (!inJs && rule.startsWith('<js>', i)) {
        inJs = true;
        i += 4;
        continue;
      }
      if (inJs && rule.startsWith('</js>', i)) {
        inJs = false;
        i += 5;
        continue;
      }
      if (!inJs && rule.startsWith('{{', i)) {
        brace++;
        i += 2;
        continue;
      }
      if (!inJs && brace > 0 && rule.startsWith('}}', i)) {
        brace--;
        i += 2;
        continue;
      }
      if (!inJs &&
          brace == 0 &&
          rule.startsWith('@js:', i) &&
          rule.substring(0, i).trim().isNotEmpty) {
        return (
          head: rule.substring(0, i),
          tail: rule.substring(i + 4),
        );
      }
      i++;
    }
    return null;
  }

  /// 按顶层换行切规则：`<js>…</js>` 块和 `{{…}}` 内部不切。
  static List<String> _splitRuleLines(String rule) {
    final out = <String>[];
    final buf = StringBuffer();
    var i = 0;
    var brace = 0;
    var inJs = false;
    while (i < rule.length) {
      if (!inJs && rule.startsWith('<js>', i)) {
        inJs = true;
        buf.write('<js>');
        i += 4;
        continue;
      }
      if (inJs && rule.startsWith('</js>', i)) {
        inJs = false;
        buf.write('</js>');
        i += 5;
        continue;
      }
      if (!inJs && rule.startsWith('{{', i)) {
        brace++;
        buf.write('{{');
        i += 2;
        continue;
      }
      if (!inJs && brace > 0 && rule.startsWith('}}', i)) {
        brace--;
        buf.write('}}');
        i += 2;
        continue;
      }
      final ch = rule[i];
      if (ch == '\n' && !inJs && brace == 0) {
        out.add(buf.toString());
        buf.clear();
        i++;
        continue;
      }
      buf.write(ch);
      i++;
    }
    if (buf.isNotEmpty) out.add(buf.toString());
    return out;
  }

  /// 行内 `##正则##替换串[###]`：替换串里的 `###` 是 Legado 的「替换全部」标记。
  Future<String> _applyLineRegex(
    String line,
    dynamic current,
    LegadoJsContext ctx,
  ) async {
    final base = current is List
        ? (current.length == 1 ? current.first.toString() : current.join('\n'))
        : (current?.toString() ?? '');
    final rest = line.substring(2);
    final sep = rest.indexOf('##');
    final pattern = (sep < 0 ? rest : rest.substring(0, sep)).trim();
    if (pattern.isEmpty) return base;
    var replRaw = sep < 0 ? '' : rest.substring(sep + 2).trim();
    if (replRaw.endsWith('###')) {
      replRaw = replRaw.substring(0, replRaw.length - 3);
    }
    // `##正则##$1###` 这种「替换串只由分组引用组成」的写法，社区源是当**取值**
    // 用的（该源的 author / wordCount / kind 全是 `##作者：(.*)<br##$1###`）：
    // 拿整页 HTML 做一次替换，结果还是整页，字段就变成整页了。按分组抽出来才对。
    if (sep >= 0 && RegExp(r'\$\d').hasMatch(replRaw)) {
      final re = LegadoRegexGuard.compile(pattern, base.length);
      if (re == null) return base;
      final picked = <String>[];
      for (final m in re.allMatches(base)) {
        final g = m.groupCount >= 1 ? (m.group(1) ?? '') : m.group(0) ?? '';
        if (g.isNotEmpty) picked.add(g);
      }
      return picked.isEmpty ? base : picked.join('\n');
    }
    try {
      final repl = replRaw.isEmpty
          ? ''
          : await _evalReplaceLiteral(replRaw, base, ctx);
      return _applyReplacement(base, pattern, repl);
    } catch (_) {
      return base;
    }
  }

  Future<String> _evalJsSegment(
    String code,
    dynamic current,
    LegadoJsContext ctx,
  ) async {
    var jsCode = code;
    if (jsCode.contains('{{@@') && jsCode.contains('}}')) {
      jsCode = jsCode.replaceAllMapped(RegExp(r'\{\{@@([^}]+)\}\}'), (m) {
        final rule = (m.group(1) ?? '').trim();
        final val = evalStringSync(
          rule,
          content: current?.toString() ?? '',
          baseUrl: ctx.baseUrl,
          variables: ctx.variables,
        );
        return val.replaceAll(r'\', r'\\').replaceAll('"', r'\"');
      });
    }
    jsCode = await _expandBraces(jsCode, ctx);
    final v = await _js.eval(jsCode, ctx);
    // JS 规则返回对象/数组时必须按 JSON 输出：`Map.toString()` 给的是
    // `{id: 531040.0, title: 书名}` 这种 Dart 字面量，后面的字段规则
    // （`title` / `desc` / `chapter_url` 这些 JSON 路径）一条都取不到，
    // 详情页就只剩书名——腾讯漫画这类「init 返回一个对象」的接口源全中。
    return _stringify(v);
  }

  static (String, String, String)? _splitTopLevelDoubleHash(String rule) {
    final head = rule.trimLeft();
    if (head.startsWith('@js:') ||
        head.startsWith('@css:') ||
        head.startsWith(':') ||
        head.startsWith('//') ||
        head.startsWith(r'$.') ||
        head.startsWith(r'$[')) {
      return null;
    }
    final cuts = <int>[];
    var i = 0;
    var inJs = false;
    var brace = 0;
    while (i < rule.length) {
      if (!inJs && brace == 0 && rule.startsWith('<js>', i)) {
        inJs = true;
        i += 4;
        continue;
      }
      if (inJs && rule.startsWith('</js>', i)) {
        inJs = false;
        i += 5;
        continue;
      }
      if (inJs) {
        i++;
        continue;
      }
      if (rule.startsWith('{{', i)) {
        brace++;
        i += 2;
        continue;
      }
      if (brace > 0 && rule.startsWith('}}', i)) {
        brace--;
        i += 2;
        continue;
      }
      if (brace == 0 && rule.startsWith('##', i)) {
        cuts.add(i);
        i += 2;
        continue;
      }
      i++;
    }
    if (cuts.isEmpty) return null;
    final main = rule.substring(0, cuts[0]);
    final pattern = rule.substring(
      cuts[0] + 2,
      cuts.length > 1 ? cuts[1] : rule.length,
    );
    final repl = cuts.length > 1 ? rule.substring(cuts[1] + 2) : '';
    return (main, pattern, repl);
  }

  static List<String> _splitTopLevel(String s, String op) {
    final out = <String>[];
    var depthBrace = 0;
    var depthBracket = 0;
    var depthParen = 0;
    var start = 0;
    for (var i = 0; i <= s.length - op.length; i++) {
      final ch = s[i];
      if (ch == '{') depthBrace++;
      if (ch == '}' && depthBrace > 0) depthBrace--;
      if (ch == '[') depthBracket++;
      if (ch == ']' && depthBracket > 0) depthBracket--;
      if (ch == '(') depthParen++;
      if (ch == ')' && depthParen > 0) depthParen--;
      if (depthBrace == 0 &&
          depthBracket == 0 &&
          depthParen == 0 &&
          s.substring(i, i + op.length) == op) {
        out.add(s.substring(start, i).trim());
        start = i + op.length;
        i += op.length - 1;
      }
    }
    out.add(s.substring(start).trim());
    return out;
  }

  static List<String> _interleave(List<List<String>> lists) {
    final maxLen = lists.fold<int>(0, (m, l) => l.length > m ? l.length : m);
    final out = <String>[];
    for (var i = 0; i < maxLen; i++) {
      for (final l in lists) {
        if (i < l.length) out.add(l[i]);
      }
    }
    return out;
  }
}

class _RegexOp {
  const _RegexOp({
    required this.pattern,
    required this.replacement,
    required this.firstOnly,
  });

  final String pattern;
  final String replacement;
  final bool firstOnly;
}
