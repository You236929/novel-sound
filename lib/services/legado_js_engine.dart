import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:charset/charset.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:js_interpreter/js_interpreter.dart';

import 'legado_js_runtime.dart';
import 'legado_js_runtime_quickjs.dart';
import 'package:path_provider/path_provider.dart';
import 'package:pointycastle/export.dart' as pc;
import 'package:url_launcher/url_launcher.dart';

import '../models/legado_book_source.dart';
import 'legado_asymmetric_crypto.dart';
import 'legado_http_client.dart';
import 'legado_js_asyncify.dart';
import 'legado_js_graphics.dart';
import 'legado_js_loop_guard.dart';
import 'legado_fq_senc.dart';
import 'legado_js_java_shim.dart';
import 'legado_js_last_value.dart';
import 'legado_js_bootstrap.dart';
import 'legado_source_store.dart';
import 'legado_webview_client.dart';

/// Callback wired by [LegadoRuleEngine] so JS rules can call `java.getString`,
/// `java.getStringList`, `java.getElements` and `element.select()` against the
/// active document.
typedef LegadoRuleQueryString =
    String Function(String rule, String content, String baseUrl, bool isUrl);
typedef LegadoRuleQueryList =
    List<String> Function(
      String rule,
      String content,
      String baseUrl,
      bool isUrl,
    );
typedef LegadoRuleQueryElements =
    List<String> Function(String rule, String content, String baseUrl);

/// Mutable execution context shared across chained rules & JS invocations
/// during a single search / explore / bookInfo / toc / content / login flow.
class LegadoJsContext {
  LegadoJsContext({
    required this.source,
    required this.baseUrl,
    this.result = '',
    this.key = '',
    this.page = 1,
    this.content = '',
    this.title = '',
    this.nextChapterUrl = '',
    this.fromBookInfo = false,
    this.isLongClick = false,
    Map<String, String>? variables,
    Map<String, dynamic>? book,
    Map<String, dynamic>? chapter,
    this.onToast,
    this.onLoginData,
    this.onReLoginView,
    this.onBrowserRequest,
  }) : variables = variables ?? <String, String>{},
       book = book ?? <String, dynamic>{},
       chapter = chapter ?? <String, dynamic>{};

  final LegadoBookSource source;
  String baseUrl;
  dynamic result;
  String key;
  int page;
  String content;

  /// `java.setContent(...)` 显式设置的解析内容。
  ///
  /// 与 [content]（规则正在解析的页面/元素）分开存：`java.getString('x')`
  /// 在书源列表循环里要解析当前元素（[result]），而目录脚本自己
  /// `java.setContent(目录页)` 之后要解析那份新内容。两者都靠一个字段会互相盖。
  String explicitContent = '';

  /// `result` 是否要以 InputStream 的形态暴露（Legado 里 `coverDecodeJs`
  /// 拿到的是图片流，书源会用 `result.read(buf)` 分块读）。
  bool resultAsStream = false;

  /// `result` 里的 HTML 片段是否要包成元素对象。
  ///
  /// 只在规则链 `选择器段 → JS 段` 里为 true（`evalElementsTyped` 设置）：
  /// Legado 那段传下来的是 Jsoup Element，脚本会 `item.text()` /
  /// `item.attr('href')`。普通列表解析（书单 20 条 × 字段规则）必须保持
  /// 字符串，否则 `result[i]` 的类型就变了。
  bool wrapElementList = false;
  String title;
  String nextChapterUrl;
  bool fromBookInfo;
  bool isLongClick;

  /// 图片解密专用：字节以 latin1 字符串承载。加解密与 base64 通道在置位后
  /// 不再把结果当 UTF-8 文本解，否则二进制会被替换成 U+FFFD。
  bool binaryBytes = false;
  final Map<String, String> variables;
  final Map<String, dynamic> book;
  final Map<String, dynamic> chapter;
  final List<String> logs = <String>[];

  /// `source.put/get` in-memory variables, isolated from rule `@put:` values.
  final Map<String, String> sourceVariables = <String, String>{};

  /// `book.variable` / `chapter.variable` decoded maps.
  final Map<String, String> bookVariables = <String, String>{};
  final Map<String, String> chapterVariables = <String, String>{};

  /// Login-dialog hooks (`java.toast`, `java.upLoginData`, ...).
  void Function(String message)? onToast;
  void Function(Map<String, dynamic> data)? onLoginData;
  void Function(bool deltaUp)? onReLoginView;
  void Function(String url, String html)? onBrowserRequest;
}

/// 单次求值的时间预算。
///
/// 书源的轮询循环（`while (true) { r = java.ajax(...); if (ok) break; }`）里
/// 每圈都会走一次宿主通道，Dart 事件循环能拿到控制权，所以按截止时间打断是
/// 可行的；纯计算循环另有静态拦截（见 `LegadoJsLoopGuard`）。
const Duration kLegadoJsEvalTimeout = Duration(seconds: 20);

/// 书源脚本执行失败。`message` 是翻译过的错误原因，`rule` 便于定位是哪条规则，
/// `logs` 里通常有书源自己 `java.log` / `java.longToast` 打印的接口错误。
class LegadoJsRuleException implements Exception {
  LegadoJsRuleException(this.message, {this.rule = '', this.logs = const []});

  final String message;
  final String rule;
  final List<String> logs;

  /// 规则的首行（`@js:` 之类的标记去掉），最多 60 字。
  String get _ruleHint {
    final line = rule
        .split('\n')
        .map((l) => l.trim())
        .firstWhere((l) => l.isNotEmpty, orElse: () => '');
    final clean = line.replaceFirst(RegExp(r'^@?js:'), '').trim();
    if (clean.isEmpty) return '';
    return clean.length <= 60 ? clean : '${clean.substring(0, 60)}…';
  }

  /// 书源接口报的错（`java.longToast` 打印的内容），比 JS 的 TypeError 有用。
  String? get apiMessage {
    for (final line in logs.reversed) {
      if (line.startsWith('[toast] ')) {
        final text = line.substring('[toast] '.length).trim();
        if (text.isNotEmpty) return text;
      }
    }
    return null;
  }

  bool get _looksLikeAuthError {
    final text = '$message ${apiMessage ?? ''}'.toLowerCase();
    return text.contains('token') ||
        text.contains('登录') ||
        text.contains('403') ||
        text.contains('401');
  }

  @override
  String toString() {
    final api = apiMessage?.trim().replaceAll(RegExp(r'\s+'), ' ');
    // 接口自己报的错（「no token provided」）比脚本层的 TypeError 有用，放最前面。
    final buffer = StringBuffer(api ?? message);
    if (api != null && api != message) {
      buffer.write('\n脚本报错：$message');
    }
    final hint = _ruleHint;
    if (hint.isNotEmpty) buffer.write('\n规则：$hint');
    if (_looksLikeAuthError) {
      buffer.write('\n提示：书源接口鉴权失败，Token 可能已过期，请到书源登录界面重新获取 Token。');
    }
    return buffer.toString();
  }
}

/// `js_interpreter` (ES6+), implementing Legado's `java.*`, `cookie.*`,
/// `cache.*`, `source.*`, `book.*`, `chapter.*` and `result` host APIs with no
/// sandbox restrictions.
class LegadoJsEngine {
  LegadoJsEngine({
    required LegadoHttpClient httpClient,
    LegadoSourceStore? store,
    LegadoRuleQueryString? queryString,
    LegadoRuleQueryList? queryList,
  }) : _http = httpClient,
       _store = store ?? LegadoSourceStore.instance {
    _queryString = queryString;
    _queryList = queryList;
  }

  final LegadoHttpClient _http;
  final LegadoSourceStore _store;

  /// 每个书源复用一个 [LegadoJsRuntime]（默认 `js_interpreter`，可切 QuickJS）。
  ///
  /// 以前每条规则都新建解释器并重跑一遍 bootstrap：空脚本一次就要 43ms，
  /// 一条书 8 个字段规则、搜索 20 本、目录 300 章叠起来就是好几秒。解释器
  /// 本身没有 per-call 状态（宿主通道每次求值都会覆盖注册，参数从 ctx 读），
  /// 所以按书源复用即可，bootstrap 与 jsLib 只执行一次。
  final Map<String, _JsSession> _sessions = <String, _JsSession>{};

  /// 每次求值都会重设的全局量，清理时保留。
  static const Set<String> _reservedGlobals = <String>{
    'baseUrl',
    'key',
    'page',
    'title',
    'nextChapterUrl',
    'fromBookInfo',
    'speakText',
    'speakSpeed',
    'isLongClick',
    'src',
    'result',
    '__legadoResultRaw',
  };

  @visibleForTesting
  void resetSessionsForTest() => _sessions.clear();

  _JsSession _sessionFor(LegadoBookSource source) {
    // 同一个 bookSourceUrl 可能有多个版本（社区源常见），只按 sourceKey 复用
    // 解释器会让后跑的版本顶掉前一个的 jsLib，所以键里带上规则指纹。
    final key = source.sessionKey;
    final existing = _sessions[key];
    if (existing != null) return existing;
    final created = _JsSession(_createRuntime());
    _sessions[key] = created;
    return created;
  }

  /// `globalThis` 上当前的所有属性名。复用解释器时要靠它把上一次脚本留下的
  /// 全局变量清掉，保持「每次求值都是干净作用域」这个 Legado 语义。
  /// 造运行时。QuickJS 的原生产物没编好（`flutter test` 没设
  /// `FLUTTER_QJS_NEXT_LIBRARY`、或者跑在不支持的平台）时退回解释器，
  /// 书源不能因为引擎装载失败整条不可用。
  /// 原生库装载失败只该影响第一次：`flutter test` 没配
  /// `FLUTTER_QJS_NEXT_LIBRARY` 时每个书源都去试一次，会把整轮用例拖慢。
  static bool? _quickJsAvailable;

  static LegadoJsRuntime _createRuntime() {
    if (!LegadoJsRuntime.preferQuickJs) return InterpreterJsRuntime();
    if (_quickJsAvailable == false) return InterpreterJsRuntime();
    try {
      final runtime = QuickJsJsRuntime();
      _quickJsAvailable = true;
      return runtime;
    } catch (error) {
      _quickJsAvailable = false;
      return InterpreterJsRuntime();
    }
  }

  Set<String> _globalNames(LegadoJsRuntime interpreter) {
    try {
      final joined = interpreter.eval(
        'Object.keys(globalThis).join("\\u0001")',
      );
      final text = joined is JSString ? joined.value : joined.toString();
      if (text.isEmpty) return <String>{};
      return text.split('\u0001').toSet();
    } catch (_) {
      return <String>{};
    }
  }

  void _resetGlobals(LegadoJsRuntime interpreter, _JsSession session) {
    final names = _globalNames(interpreter);
    final extra = names
        .where(
          (n) => !session.baseline.contains(n) && !_reservedGlobals.contains(n),
        )
        .toList(growable: false);
    if (extra.isEmpty) return;
    final script = extra
        .map((n) => 'try{delete globalThis[${jsonEncode(n)}]}catch(e){}')
        .join('\n');
    try {
      interpreter.eval(script);
    } catch (_) {}
  }

  LegadoRuleQueryString? _queryString;
  LegadoRuleQueryList? _queryList;

  /// `java.importScript` 拉回来的脚本必须和 jsLib 一样做过异步改写，
  /// 否则脚本里的 `html = java.ajax(url)` 拿到的是空串（同步通道拿不到
  /// 网络结果），起点这类「脚本自己 ajax 目录页」的源会直接返回空目录。
  final Map<String, String> _scriptPatches = {};

  /// 把脚本注入全局作用域。
  ///
  /// `js_interpreter` 的 eval 不会把顶层的 `function foo(){}` 落到 globalThis
  /// 上（Legado 的 Rhino 会），书源里 `eval(String(java.importScript(u))); foo()`
  /// 就会 `foo is not defined`。这里包一层 IIFE，再把顶层函数名显式挂到
  /// globalThis，等价于 Rhino 的全局脚本行为。
  /// 注入失败只记日志：脚本坏掉不该让整条规则一起挂掉。
  void _safeInject(
    dynamic interpreter,
    String key,
    String code,
    LegadoJsContext ctx,
  ) {
    try {
      _injectGlobal(interpreter, code);
    } catch (error) {
      ctx.logs.add('[importScript] 注入失败 $key：$error');
    }
  }

  void _injectGlobal(dynamic interpreter, String code) {
    if (code.trim().isEmpty) return;
    final names = <String>[];
    void add(String? n) {
      if (n == null || n.isEmpty) return;
      if (!names.contains(n)) names.add(n);
    }

    // `async function foo()` 也算——jsLib/域探脚本被异步化后全是这种写法，
    // 漏掉它们就等于函数没落到全局（`get_domain is not defined`）。
    for (final m in RegExp(
      r'^\s*(?:async\s+)?function\s+([A-Za-z_$][\w$]*)',
      multiLine: true,
    ).allMatches(code)) {
      add(m.group(1));
    }
    // 顶层 `var/let/const` 同样要挂到 globalThis：注释脚本里
    // `let exclude_domain_key_list = [...]` 之后规则直接用这个名字，而
    // 包进 IIFE 后词法声明出不了函数作用域（`x is not defined`）。
    for (final m in RegExp(
      r'^\s*(?:var|let|const)\s+([A-Za-z_$][\w$]*)',
      multiLine: true,
    ).allMatches(code)) {
      add(m.group(1));
    }
    if (names.isEmpty) {
      interpreter.eval(code);
      return;
    }
    final buf = StringBuffer('(function () {\n')
      ..writeln(code)
      ..writeln();
    for (final n in names) {
      // 走到这里是 `<js>` / jsLib 里声明的名字，typeof 兜一层是因为上面的
      // 正则会从嵌套作用域里也捞到名字（跨作用域访问会抛未定义错误）。
      buf.writeln('if (typeof $n !== "undefined") globalThis.$n = $n;');
    }
    buf.write('})()');
    interpreter.eval(buf.toString());
  }

  String _patchedScript(String key, String source) {
    final cached = _scriptPatches[key];
    if (cached != null) return cached;
    String patched;
    try {
      patched = _processedLibrary(source).code;
    } catch (_) {
      patched = source;
    }
    _scriptPatches[key] = patched;
    return patched;
  }

  /// `processLibrary` 的记忆化结果（按源码文本哈希）。
  ///
  /// 98KB 的 jsLib 处理一次 194ms，而它是**每次会话**都要用的：切源、冷启动、
  /// 换一本书都会重算。这里做两层缓存——内存 LRU 给同一进程内的重复调用，
  /// 磁盘给下次冷启动（实测 194ms → 3ms）。
  static final Map<String, ({String code, Set<String> asyncFunctions})>
  _libMemo = <String, ({String code, Set<String> asyncFunctions})>{};
  static const int _libMemoMax = 24;

  static ({String code, Set<String> asyncFunctions}) _processedLibrary(
    String source,
  ) {
    if (source.trim().isEmpty) {
      return (code: '', asyncFunctions: const <String>{});
    }
    final digest = sha256.convert(utf8.encode(source)).toString();
    final hit = _libMemo[digest];
    if (hit != null) return hit;
    final disk = _readLibraryCache(digest);
    if (disk != null) {
      _libMemo[digest] = disk;
      _trimLibMemo();
      return disk;
    }
    final processed = LegadoJsAsyncify.processLibrary(source);
    final entry = (
      code: processed.code,
      asyncFunctions: processed.asyncFunctions,
    );
    _libMemo[digest] = entry;
    _trimLibMemo();
    _writeLibraryCache(digest, entry);
    return entry;
  }

  static void _trimLibMemo() {
    while (_libMemo.length > _libMemoMax) {
      _libMemo.remove(_libMemo.keys.first);
    }
  }

  /// 改写算法的版本号。它是**磁盘缓存的一部分**，不是给人看的注释：
  /// 覆盖安装会保留 cache 目录里上一版算好的 jsLib，旧结果和新解释器/新
  /// shim 不兼容时（`java.ajax` 仍是同步语义），现象就是「发现、搜索全是
  /// 空的，但同一个包全新安装却正常」。改 `LegadoJsAsyncify` 或宿主 shim
  /// 的语义后必须 +1，让旧缓存自然失效。
  static const int libraryCacheVersion = 3;

  static File? _libraryCacheFile(String digest) {
    final root = _sandboxRoot;
    if (root.isEmpty) return null;
    return File('$root/library/v$libraryCacheVersion/$digest.json');
  }

  static ({String code, Set<String> asyncFunctions})? _readLibraryCache(
    String digest,
  ) {
    final f = _libraryCacheFile(digest);
    if (f == null || !f.existsSync()) return null;
    try {
      final map = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
      if (map['v'] != libraryCacheVersion) return null;
      final code = map['code'] as String? ?? '';
      if (code.isEmpty) return null;
      return (
        code: code,
        asyncFunctions:
            (map['async'] as List?)?.map((e) => e.toString()).toSet() ??
            <String>{},
      );
    } catch (_) {
      // 半截写入（进程被杀）：删掉重算，别让坏缓存永久生效。
      try {
        f.deleteSync();
      } catch (_) {}
      return null;
    }
  }

  static void _writeLibraryCache(
    String digest,
    ({String code, Set<String> asyncFunctions}) entry,
  ) {
    final f = _libraryCacheFile(digest);
    if (f == null) return;
    try {
      f.parent.createSync(recursive: true);
      // 先写临时文件再改名，避免读到写了一半的缓存。
      final tmp = File('${f.path}.tmp');
      tmp.writeAsStringSync(
        jsonEncode({
          'v': libraryCacheVersion,
          'code': entry.code,
          'async': entry.asyncFunctions.toList(),
        }),
      );
      tmp.renameSync(f.path);
    } catch (_) {}
  }

  /// 按书源隔离的 `java.put` 变量（对应 Legado AnalyzeRule.variables 的
  /// 跨阶段共享语义）。清空时机由 [clearSourceVariables] 决定。
  final Map<String, Map<String, String>> _sourceVars = {};

  String _sourceVarKey(LegadoJsContext ctx) => ctx.source.sessionKey;

  /// 清空某个书源的共享变量（换书/换源时调用，避免 bookid 串到别的书）。
  void clearSourceVariables(String bookSourceUrl) {
    final digest = sha256
        .convert(utf8.encode(bookSourceUrl.trim()))
        .toString()
        .substring(0, 16);
    final prefix = 'legado_${digest}_';
    _sourceVars.removeWhere((key, _) => key.startsWith(prefix));
  }

  LegadoRuleQueryElements? _queryElements;

  static final Map<String, ({String value, int? expiresAtMs})> _memCache = {};

  /// Book variables survive across `bookInfo -> toc -> content`, mirroring
  /// Legado's persisted `book.variable` column.
  static bool _isCsrfKey(String key) {
    final lower = key.toLowerCase();
    return lower.contains('csrf') || lower.contains('xsrf');
  }

  /// RFC 4122 v4，够 csrf 用（服务端只比对两组字符串是否相同）。
  static String _uuid4() {
    final random = Random.secure();
    final bytes = List<int>.generate(16, (_) => random.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    final hex = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
  }

  static final Map<String, Map<String, String>> _bookVariableStore = {};

  /// Sandbox root for `java.getFile` / `java.readTxtFile` / `java.importScript`.
  /// Resolved once so the file host functions stay synchronous like Legado's.
  static String _sandboxRoot = '';

  Future<void> _ensureSandbox() async {
    if (_sandboxRoot.isNotEmpty) return;
    String base;
    try {
      final dir = await getApplicationCacheDirectory();
      base = dir.path;
    } catch (_) {
      // Unit tests / platforms without the path_provider plugin.
      base = Directory.systemTemp.path;
    }
    final root = Directory('$base/legado_files');
    if (!root.existsSync()) root.createSync(recursive: true);
    _sandboxRoot = root.path;
  }

  static String _sandboxPath(String raw) {
    final root = _sandboxRoot;
    if (root.isEmpty) return '';
    var path = raw.trim();
    if (path.toLowerCase().startsWith('file://')) path = path.substring(7);
    if (path.isEmpty) return root;
    final normalized = path.replaceAll(r'\', '/');
    final relative = normalized.startsWith('/')
        ? normalized.substring(1)
        : normalized;
    final resolved = '$root/$relative';
    if (!resolved.startsWith(root)) return root;
    return resolved;
  }

  void attachRuleCallbacks({
    required LegadoRuleQueryString queryString,
    required LegadoRuleQueryList queryList,
    LegadoRuleQueryElements? queryElements,
  }) {
    _queryString = queryString;
    _queryList = queryList;
    _queryElements = queryElements;
  }

  static const _alwaysAsyncJavaMethods = <String>{
    'ajax',
    'ajaxAll',
    'ajaxTestAll',
    'connect',
    'post',
    'head',
    'webView',
    'webViewGetSource',
    'webViewGetOverrideUrl',
    'startBrowser',
    'startBrowserAwait',
    'getVerificationCode',
    'cacheFile',
    'downloadFile',
  };

  /// Lift Legado's synchronous network/WebView calls into parenthesized
  /// `(await java.<fn>(...))` so chained calls like `java.ajax(u).match(...)`
  /// and `java.startBrowserAwait(u, t).body()` work natively without rewriting
  /// community scripts.
  /// 除了字面量 `java.ajax(...)`，社区源还会把 `java` 先存进变量再调用：
  /// 七猫系的 jsLib 全部走 `qmC_JavaOf.call(this).ajax(url)`，腾讯/起点系
  /// 常见 `var j = java; j.ajax(...)`。这些「别名接收者」如果不一起提升成
  /// `await`，`ajax` 会落到宿主的同步占位实现（直接返回 `{}`），表现为
  /// 「登录拿不到 token、正文接口拿不到内容」，但搜索/详情（同样走 jsLib
  /// 但调用的是字面量 `java.ajax`）却一切正常，极难定位。
  ///
  /// 因此这里把「任意标识符（含 `xxx.call(...)` 形式）`.ajax/.connect/...`」
  /// 也一并提升。`get` 不在其中：`source.get()`、`Map.get()` 等同步取值语义
  /// 必须保留，网络版 `java.get` 仍由下面的字面量分支单独处理。
  static String liftAsyncHostCalls(String code) {
    var out = _liftCalls(
      code,
      RegExp(
        r'(?:(?<![\w$.])(?:java)|(?<![\w$.])[A-Za-z_$][\w$]*(?:\.call\([^()]*\))?)\.(ajax|ajaxAll|ajaxTestAll|connect|post|head|webView|webViewGetSource|webViewGetOverrideUrl|startBrowser|startBrowserAwait|getVerificationCode|cacheFile|downloadFile)\s*\(',
      ),
    );
    out = _liftCalls(
      out,
      RegExp(
        r'\bjava\.(ajax|ajaxAll|ajaxTestAll|connect|get|post|head|webView|webViewGetSource|webViewGetOverrideUrl|startBrowser|startBrowserAwait|getVerificationCode|cacheFile|downloadFile)\s*\(',
      ),
    );
    return out;
  }

  static String _liftCalls(String code, RegExp callRe) {
    if (!callRe.hasMatch(code)) return code;

    final sb = StringBuffer();
    var pos = 0;
    while (pos < code.length) {
      final m = callRe.firstMatch(code.substring(pos));
      if (m == null) {
        sb.write(code.substring(pos));
        break;
      }
      final matchStart = pos + m.start;
      final openParen = pos + m.end - 1;
      final method = m.group(1)!;

      // Find matching closing paren (respecting strings and nested parens).
      var depth = 0;
      var inSingle = false;
      var inDouble = false;
      var inTick = false;
      var escaped = false;
      var closeParen = -1;
      for (var i = openParen; i < code.length; i++) {
        final ch = code[i];
        if (escaped) {
          escaped = false;
          continue;
        }
        if (ch == r'\' && (inSingle || inDouble || inTick)) {
          escaped = true;
          continue;
        }
        if (ch == "'" && !inDouble && !inTick) {
          inSingle = !inSingle;
          continue;
        }
        if (ch == '"' && !inSingle && !inTick) {
          inDouble = !inDouble;
          continue;
        }
        if (ch == '`' && !inSingle && !inDouble) {
          inTick = !inTick;
          continue;
        }
        if (inSingle || inDouble || inTick) continue;
        if (ch == '(') depth++;
        if (ch == ')') {
          depth--;
          if (depth == 0) {
            closeParen = i;
            break;
          }
        }
      }
      if (closeParen < 0) {
        sb.write(code.substring(pos));
        break;
      }

      final prefixBefore = code.substring(0, matchStart);
      final alreadyAwaited = RegExp(r'\bawait\s+$').hasMatch(prefixBefore);
      final args = code.substring(openParen + 1, closeParen);

      sb.write(code.substring(pos, matchStart));
      if (alreadyAwaited) {
        sb.write(code.substring(matchStart, closeParen + 1));
      } else if (_alwaysAsyncJavaMethods.contains(method)) {
        final liftedArgs = liftAsyncHostCalls(args);
        sb.write('(await java.$method($liftedArgs))');
      } else if (method == 'get') {
        final looksNetwork =
            args.contains(',') ||
            args.contains('http://') ||
            args.contains('https://');
        if (looksNetwork) {
          final liftedArgs = liftAsyncHostCalls(args);
          sb.write('(await java.__httpGet($liftedArgs))');
        } else {
          sb.write(code.substring(matchStart, closeParen + 1));
        }
      } else {
        sb.write(code.substring(matchStart, closeParen + 1));
      }
      pos = closeParen + 1;
    }

    var rewritten = sb.toString();
    // Promote any declared helper function or object method whose body now contains `await`.
    rewritten = rewritten.replaceAllMapped(
      RegExp(r'(?<!async\s)\bfunction\s+([a-zA-Z_$][\w$]*)\s*\(([^)]*)\)\s*\{'),
      (m) => 'async function ${m.group(1)}(${m.group(2)}){',
    );
    return rewritten;
  }

  /// 去掉脚本**末尾的整行注释与空行**。
  ///
  /// `_scriptValue` 把「最后一行」当脚本值包成 `return (...)`，而快读谷这类
  /// 源会在 `get_page();` 后面再留一行 `//java.getString("text.下一页@href");`
  /// 调试注释——注释被当成表达式后，`return (//…)` 里的 `)`/`;` 全被注释吃掉，
  /// 整段脚本直接 `SyntaxError: unexpected token '}'`，正文/下一页全线失败。
  static String _trimTrailingComments(String code) {
    if (code.isEmpty) return code;
    final lines = code.split('\n');
    var cut = lines.length;
    while (cut > 0) {
      final l = lines[cut - 1].trim();
      if (l.isEmpty || l.startsWith('//')) {
        cut--;
        continue;
      }
      break;
    }
    if (cut == lines.length) return code;
    if (cut == 0) return '';
    return lines.sublist(0, cut).join('\n');
  }

  static String _wrapForAsyncReturn(String script) {
    final trimmed = _trimTrailingComments(script.trim());
    if (trimmed.isEmpty) {
      return '(async function(){ return ""; }).call(globalThis)';
    }
    final lines = trimmed
        .split('\n')
        .map((l) => l.trimRight())
        .where((l) => l.trim().isNotEmpty && !l.trimLeft().startsWith('//'))
        .toList();
    if (lines.isEmpty) return '(async () => "")()';
    final last = lines.last.trim();
    // 「整段就是一个 IIFE 表达式」（`(function(){…})()`，社区源里几乎所有
    // `@js:` 规则都是这种写法）必须**先**判：它的最后一行常常是
    // `return f_kind(result);})()`，如果先走下面「最后一行以 return 开头」的
    // 快捷分支，整段会被原样塞进函数体而不带 `return`，脚本值恒为 undefined
    // （详情页所有字段都变空）。
    if (trimmed.startsWith('(') &&
        _isBalancedExpression(trimmed) &&
        !_hasTopLevelSemicolon(trimmed)) {
      return '(async function(){\nreturn ($trimmed);\n}).call(globalThis)';
    }
    if (last.startsWith('return ') || last == 'return' || last == 'return;') {
      return '(async function(){\n$trimmed\n}).call(globalThis)';
    }
    // Handle single-line scripts ending with `...; result;` (e.g. `if(...){...};result;`).
    if (lines.length == 1) {
      final trailingIdent = RegExp(
        r'([\s\S]*;\s*)([a-zA-Z_$][\w$.]*)\s*;?\s*$',
      ).firstMatch(trimmed);
      if (trailingIdent != null) {
        final before = trailingIdent.group(1)!;
        final expr = trailingIdent.group(2)!;
        return '(async function(){\n${before}return ($expr);\n}).call(globalThis)';
      }
    }
    final isControl =
        last.startsWith('var ') ||
        last.startsWith('let ') ||
        last.startsWith('const ') ||
        last.startsWith('if ') ||
        last.startsWith('if(') ||
        last.startsWith('for ') ||
        last.startsWith('for(') ||
        last.startsWith('while ') ||
        last.startsWith('while(') ||
        last.startsWith('function ') ||
        last.startsWith('async function ') ||
        last.startsWith('try') ||
        last.endsWith('}');
    if (isControl) {
      // Rhino 里脚本的值就是最后一个被求值的表达式；当脚本以 `if/else` 块结尾
      // 时（书源正文规则常见写法），需要把各分支末尾的表达式改成 `return`，
      // 否则整个脚本求值为 undefined，正文/目录结果都是空。
      final injected = LegadoJsLastValue.injectReturn(trimmed);
      return '(async function(){\n$injected\n}).call(globalThis)';
    }
    // 脚本以字面量结尾时（典型是跨行模板串：`u=\`\n/search.html,{...}\n\``），
    // 掩码后整段末尾只剩空白。此时把最后一行当成表达式塞进 `return (…)`，
    // 会把模板串的收尾反引号拆成两半，直接语法错误。
    var maskedTail = LegadoJsAsyncify.maskLiterals(trimmed).trimRight();
    // 末尾的分号只是语句结束符：`JSON.stringify(out);` 的脚本值仍是表达式。
    while (maskedTail.endsWith(';')) {
      maskedTail = maskedTail.substring(0, maskedTail.length - 1).trimRight();
    }
    // 末尾是赋值号 / 运算符 / 开括号时，右侧内容被掩码吃掉了（字面量），
    // 同样说明脚本没有可返回的表达式。
    if (maskedTail.isEmpty) {
      // 整段就是一个字面量（正文规则常见 `'<div>…</div>'`），它就是脚本值。
      return '(async function(){\nreturn ($trimmed);\n}).call(globalThis)';
    }
    final tailChar = maskedTail.substring(maskedTail.length - 1);
    // 三元表达式的最后一个分支是字面量时（`cond ? '连载' : ''`），掩码会把字面量
    // 吃掉，剩下的末尾字符是 `:` 或 `?`。它仍然是完整表达式，不能当成
    // 「脚本没有返回值」，否则整段求值为 undefined。
    final ternaryTail =
        (tailChar == '?' || tailChar == ':') && maskedTail.contains('?');
    // 末尾是赋值号，说明最后一条语句是 `变量=字面量`（典型写法是
    // ``s_url1=`\n/search.html,{...}\n` ``）。赋值表达式的值就是那条语句的
    // 值，而书源的 `<js>` 块里往往只有这一条语句，直接 `return (整段)` 即可。
    if (tailChar == '=') {
      final split = _splitTrailingStatement(trimmed);
      final exprSrc = split == null ? trimmed : split.tail;
      final prefix0 = split == null ? '' : '${split.head}\n';
      return '(async function(){\n${prefix0}return ($exprSrc);\n}).call(globalThis)';
    }
    // 掩码会吃掉行尾的字面量，于是 `get_domain() + '/search?q={{key}}'` 这种
    // 「运算符 + 字符串」收尾的表达式在掩码后以运算符结尾。看真实代码的末尾
    // 字符：以引号/反引号/标识符收尾说明值还在，继续走 `_scriptValue`。
    var realTail = trimmed.trimRight();
    while (realTail.endsWith(';')) {
      realTail = realTail.substring(0, realTail.length - 1).trimRight();
    }
    final realTailChar = realTail.isEmpty
        ? ''
        : realTail.substring(realTail.length - 1);
    final literalTail =
        realTailChar == "'" ||
        realTailChar == '"' ||
        realTailChar == '`' ||
        RegExp(r'[A-Za-z0-9_$\]]').hasMatch(realTailChar);
    const noExprTail = '+-*/%&|^!<>?:,{([';
    if (!ternaryTail && !literalTail && noExprTail.contains(tailChar)) {
      return '(async function(){\n$trimmed\n}).call(globalThis)';
    }
    // 脚本值 = 最后一个被求值的表达式。见 `_scriptValue` 的说明。
    final value = _scriptValue(trimmed);
    if (value == null) {
      return '(async function(){\n$trimmed\n}).call(globalThis)';
    }
    return '(async function(){\n${value.prefix}return (${value.expr});\n})'
        '.call(globalThis)';
  }

  /// 把一段脚本拆成「前面的语句」和「最后一个被求值的表达式」。
  ///
  /// 书源里的写法混杂，这几种都要认：
  /// 1. 整段就是一个表达式（含跨行模板串、以 IIFE 收尾）→ 整段当值；
  /// 2. 一行一句、不带分号（主流写法）→ 最后一行就是表达式；
  /// 3. 前面是语句、后面是 IIFE（`var a=[]; ... (function(){})()`）→
  ///    从那个 IIFE 的 `(` 起才是值；
  /// 4. 单行/多行多语句（`a(); b()`、`eval(...);\n// 注释\nget_url(...)`）→
  ///    按深度 0 的分号切出最后一句再递归，避免把行注释也塞进 `return (…)`
  ///    把收尾括号注释掉。
  ///
  /// 返回 null 表示末尾没有值（末尾只剩一个孤立分号）。
  static ({String prefix, String expr})? _scriptValue(String code) {
    // 整行注释永远不是值，也会污染 `return (…)`，先摘掉（用掩码后的文本判断，
    // 免得把多行模板串里以 `//` 开头的内容当成注释）。
    final trimmed = _stripLineComments(code).trim();
    if (trimmed.isEmpty) return null;

    final lines = trimmed.split('\n');
    var lastIndex = lines.length - 1;
    while (lastIndex > 0 && lines[lastIndex].trim().isEmpty) {
      lastIndex--;
    }
    var last = lines[lastIndex].trim();
    if (last.isEmpty) return null;
    // 成员调用/下标可以换行续写：`result\n.replace(/x/, 'y')` 里的值仍然是
    // `result.replace(...)`。只取最后一行会得到 `return (.replace(…))`，
    // 直接语法错误（该源封面/正文的 JS 后处理正是这种写法）。
    while (lastIndex > 0 && (last.startsWith('.') || last.startsWith('['))) {
      final prev = lines[lastIndex - 1].trim();
      // `[` 只在上一行是纯引用表达式（`result` / `a.b[0]`）时才算续行；
      // 否则 `book.type = 64\n[{t: n}]` 会被拼成 `book.type = 64[{t: n}]`
      // ——一条语句被 ASI 接成下标访问，末尾的数组字面量整段丢失。
      if (last.startsWith('[') && !_isPlainRefExpr(prev)) break;
      lastIndex--;
      last = '$prev\n$last';
    }
    final prefix = lines.sublist(0, lastIndex).join('\n');
    final prefixWithNewline = prefix.trim().isEmpty ? '' : '$prefix\n';

    // 2. 最后一行自成表达式（末尾分号只是语句结束符）。
    final bare = last.endsWith(';')
        ? last.substring(0, last.length - 1).trimRight()
        : last;
    if (_isBalancedExpression(bare) && !_hasTopLevelSemicolon(bare)) {
      return (prefix: prefixWithNewline, expr: bare);
    }

    // 1'. 最后一行不成对（典型是以 IIFE / 跨行模板收尾）→ 整段就是一个表达式。
    if (_isBalancedExpression(trimmed) && !_hasTopLevelSemicolon(trimmed)) {
      return (prefix: '', expr: trimmed);
    }

    // 3. 结尾是「语句 + IIFE」：从 IIFE 的开括号起到末尾就是一个表达式。
    final iifeStart = _trailingCallStart(trimmed);
    if (iifeStart >= 0) {
      final head = trimmed.substring(0, iifeStart);
      final expr = trimmed.substring(iifeStart).trim();
      final headWithNewline = head.trim().isEmpty ? '' : '${head.trim()}\n';
      return (prefix: headWithNewline, expr: expr);
    }

    // 4. 多语句：切出最后一个顶层语句再递归。
    final whole = _splitTrailingStatement(trimmed);
    if (whole == null) {
      return (prefix: prefixWithNewline, expr: trimmed);
    }
    final tail = whole.tail.trim();
    if (tail.isEmpty) return null;
    final inner = _scriptValue(tail);
    if (inner == null) return null;
    final head = whole.head.trim();
    final headPart = head.isEmpty ? '' : '$head\n';
    return (prefix: '$headPart${inner.prefix}', expr: inner.expr);
  }

  /// 纯引用表达式：`result`、`a.b`、`list`（不含赋值、分号、调用）。
  static bool _isPlainRefExpr(String s) {
    if (s.isEmpty) return false;
    if (s.contains('=') || s.contains(';')) return false;
    return RegExp(r'^[A-Za-z_$][\w$]*(\.[A-Za-z_$][\w$]*)*$').hasMatch(s) ||
        s.endsWith(')') ||
        s.endsWith(']');
  }

  /// 找出「落在语句开头、且括号一直配平到末尾」的那个 `(`，即尾部 IIFE 的起点。
  static int _trailingCallStart(String code) {
    final masked = LegadoJsAsyncify.maskLiterals(code);
    for (var i = masked.length - 1; i >= 0; i--) {
      if (masked[i] != '(') continue;
      var j = i - 1;
      while (j >= 0 && ' \t\r\n'.contains(masked[j])) {
        j--;
      }
      if (j >= 0 && !';{}'.contains(masked[j])) continue;
      var depth = 0;
      var balanced = true;
      for (var k = i; k < masked.length; k++) {
        final ch = masked[k];
        if (ch == '(' || ch == '[' || ch == '{') {
          depth++;
        } else if (ch == ')' || ch == ']' || ch == '}') {
          depth--;
          if (depth == 0) {
            // 表达式在这里收尾：后面只允许跟 `()`、`.`、运算符之类的尾巴。
            final rest = masked.substring(k + 1).trim();
            if (rest.isNotEmpty &&
                !RegExp(r'^[)\].=+\-*/%?:&|!<>,\[]').hasMatch(rest)) {
              balanced = false;
            }
            break;
          }
          if (depth < 0) {
            balanced = false;
            break;
          }
        }
      }
      if (balanced && depth == 0) return i;
    }
    return -1;
  }

  /// 摘掉整行注释。用掩码后的文本判断，避免误伤模板串里的 `//`。
  static String _stripLineComments(String code) {
    final masked = LegadoJsAsyncify.maskLiterals(code);
    final maskedLines = masked.split('\n');
    final lines = code.split('\n');
    if (maskedLines.length != lines.length) return code;
    final out = <String>[];
    for (var i = 0; i < lines.length; i++) {
      if (maskedLines[i].trimLeft().startsWith('//')) continue;
      out.add(lines[i]);
    }
    return out.join('\n');
  }

  /// 是否含有深度 0 的分号（说明是多条语句，不能整体塞进 `return (…)`）。
  ///
  /// 扫描前先用 [LegadoJsAsyncify.maskLiterals] 把字符串 / 模板串 / 注释 /
  /// **正则字面量**都替换成等长空白。自己按字符判引号是不够的：书源里的正则
  /// 常带引号（`/<h3>\s*<a\s+href="[^"]*"/`、`/[^"]+/`），会把「字符串模式」
  /// 一直打开，后面的括号深度全错乱——以 IIFE 收尾的规则因此被误判成
  /// 「括号不配平 / 有顶层分号」，最后整段塞进 `return (})())` 直接语法错误。
  static bool _hasTopLevelSemicolon(String code) {
    final masked = LegadoJsAsyncify.maskLiterals(code);
    var depth = 0;
    for (var i = 0; i < masked.length; i++) {
      final ch = masked[i];
      if (ch == '(' || ch == '[' || ch == '{') {
        depth++;
      } else if (ch == ')' || ch == ']' || ch == '}') {
        if (depth > 0) depth--;
      } else if (ch == ';' && depth == 0) {
        return true;
      }
    }
    return false;
  }

  /// 某一行能否单独当作表达式：括号（含 `{}`）成对，且不是控制流/声明语句。
  static bool _isBalancedExpression(String code) {
    final trimmed = code.trim();
    if (trimmed.isEmpty) return false;
    for (final prefix in const [
      'if',
      'for',
      'while',
      'switch',
      'try',
      'function',
      'return',
      'var ',
      'let ',
      'const ',
      'else',
      '{',
      '}',
      'throw ',
    ]) {
      if (trimmed == prefix || trimmed.startsWith(prefix)) {
        if (trimmed.startsWith('{') && !trimmed.startsWith('[{')) {
          continue;
        }
        if (trimmed.startsWith(prefix)) return false;
      }
    }
    // 同样先掩码再数括号：字符串/注释/正则里的括号不算数（正则里的引号
    // 会让按字符判引号的写法把深度算错，见 [_hasTopLevelSemicolon]）。
    final masked = LegadoJsAsyncify.maskLiterals(trimmed).trim();
    if (masked.isEmpty) return true; // 整段就是一个（多行）字面量
    var depth = 0;
    for (var i = 0; i < masked.length; i++) {
      final ch = masked[i];
      if (ch == '(' || ch == '[' || ch == '{') {
        depth++;
      } else if (ch == ')' || ch == ']' || ch == '}') {
        depth--;
        if (depth < 0) return false;
      }
    }
    return depth == 0;
  }

  /// 把 `a(); b()` 拆成 (`a();`, `b`)：只认代码位置上的分号，跳过字符串
  /// 与注释里的分号。没有分号时返回 null。
  static ({String head, String tail})? _splitTrailingStatement(String code) {
    var mode = 0; // 0 code, 1 single, 2 double, 3 template, 4 line, 5 block
    var lastSemi = -1;
    // 只有在括号/花括号深度为 0 的分号才是「语句分隔符」。否则
    // `(function(){ a(); return o; })()` 会被从函数体里那句 `return o;`
    // 断开，尾部 `})()` 塞进 `return (…)` 直接语法错误。
    var depth = 0;
    for (var i = 0; i < code.length; i++) {
      final ch = code[i];
      switch (mode) {
        case 0:
          if (ch == '(' || ch == '[' || ch == '{') {
            depth++;
          } else if (ch == ')' || ch == ']' || ch == '}') {
            if (depth > 0) depth--;
          } else if (ch == "'") {
            mode = 1;
          } else if (ch == '"') {
            mode = 2;
          } else if (ch == '`') {
            mode = 3;
          } else if (ch == '/' && i + 1 < code.length && code[i + 1] == '/') {
            mode = 4;
            i++;
          } else if (ch == '/' && i + 1 < code.length && code[i + 1] == '*') {
            mode = 5;
            i++;
          } else if (ch == ';' && depth == 0) {
            lastSemi = i;
          }
        case 1:
        case 2:
        case 3:
          if (ch == '\\') {
            i++;
          } else if ((mode == 1 && ch == "'") ||
              (mode == 2 && ch == '"') ||
              (mode == 3 && ch == '`')) {
            mode = 0;
          }
        case 4:
          if (ch == '\n') mode = 0;
        case 5:
          if (ch == '*' && i + 1 < code.length && code[i + 1] == '/') {
            mode = 0;
            i++;
          }
      }
    }
    if (lastSemi < 0 || lastSemi >= code.length - 1) return null;
    final tail = code.substring(lastSemi + 1).trim();
    if (tail.isEmpty) return null;
    return (head: code.substring(0, lastSemi + 1), tail: tail);
  }

  /// 是否存在「顶层」`return`（函数体里的 return 不算）。
  ///
  /// 书源脚本的 `return` 大多在内部函数里，用正则粗略判断会把普通脚本误判成
  /// 「有顶层 return」，从而走不带返回值包装的分支，最终 eval 结果变成 null。
  static bool _hasTopLevelReturn(String code) {
    var depth = 0;
    var mode =
        0; // 0 code, 1 single, 2 double, 3 template, 4 line comment, 5 block
    for (var i = 0; i < code.length; i++) {
      final ch = code[i];
      switch (mode) {
        case 0:
          if (ch == "'") {
            mode = 1;
          } else if (ch == '"') {
            mode = 2;
          } else if (ch == '`') {
            mode = 3;
          } else if (ch == '/' && i + 1 < code.length && code[i + 1] == '/') {
            mode = 4;
            i++;
          } else if (ch == '/' && i + 1 < code.length && code[i + 1] == '*') {
            mode = 5;
            i++;
          } else if (ch == '{') {
            depth++;
          } else if (ch == '}') {
            depth--;
          } else if (depth == 0 &&
              (ch == 'r' || ch == 'R') &&
              code.startsWith('return', i) &&
              (i == 0 || !RegExp(r'[\w$.]').hasMatch(code[i - 1]))) {
            return true;
          }
        case 1:
        case 2:
        case 3:
          if (ch == r'\') {
            i++;
          } else if ((mode == 1 && ch == "'") ||
              (mode == 2 && ch == '"') ||
              (mode == 3 && ch == '`')) {
            mode = 0;
          }
        case 4:
          if (ch == '\n') mode = 0;
        case 5:
          if (ch == '*' && i + 1 < code.length && code[i + 1] == '/') {
            mode = 0;
            i++;
          }
      }
    }
    return false;
  }

  /// 与 [_wrapForAsyncReturn] 同构，但用于不含 `await` 的同步脚本。
  static String _wrapForSyncReturn(String script) => _wrapForAsyncReturn(
    script,
  ).replaceFirst('(async function(){', '(function(){');

  @visibleForTesting
  static String debugWrapSync(String script) => _wrapForSyncReturn(script);

  @visibleForTesting
  static ({String prefix, String expr})? debugScriptValue(String code) =>
      _scriptValue(code);

  static final RegExp _importScriptPattern = RegExp(
    r'''importScript\(\s*['"](https?://[^'"]+)['"]''',
  );

  /// 远程脚本缓存的寿命：书源作者的补丁脚本改得很随意，一天一抓足够。
  static const _scriptTtl = Duration(days: 1);

  /// 规则里 `importScript('https://…')` 写死的地址：执行前先取回来。
  ///
  /// 起点系源的目录规则依赖 GitHub 上的补丁脚本（有的还套一层 gh-proxy 前缀），
  /// 拿不到就直接 `get_qd_chapter_list is not defined`。
  Future<({Map<String, String> sources, Set<String> asyncFunctions})>
  _prefetchImportScripts(String code, LegadoJsContext ctx) async {
    final urls = <String>{};
    for (final match in _importScriptPattern.allMatches(code)) {
      final url = match.group(1)?.trim() ?? '';
      if (url.isNotEmpty) urls.add(url);
    }
    // `bookSourceComment` 里的 `<js>` 块也常写 `java.importScript('https://…')`
    // （域名探测类补丁脚本）：那段代码由官方 `eval_comment_self_js_code.js` 在
    // 运行期 eval，URL 不出现在规则正文里，不一起预取就会 `get_domain is not
    // defined` 这类报错。
    final comment = ctx.source.bookSourceComment;
    if (comment.isNotEmpty) {
      for (final match in _importScriptPattern.allMatches(comment)) {
        final url = match.group(1)?.trim() ?? '';
        if (url.isNotEmpty) urls.add(url);
      }
    }
    if (urls.isEmpty) {
      return (
        sources: const <String, String>{},
        asyncFunctions: const <String>{},
      );
    }
    ctx.logs.add('[importScript] 预取 ${urls.length} 个远程脚本');
    final out = <String, String>{};
    final asyncFunctions = <String>{};
    // 补丁脚本里还会再 `importScript()` 下一层（域探脚本 → 多线程探测脚本），
    // 运行期那句 `eval(String(java.importScript(url)))` 只能读预取结果，
    // 所以这里必须把整条依赖链一次抓齐（深度限制防环）。
    final queue = <String>[...urls];
    final seen = <String>{...urls};
    var depth = 0;
    while (queue.isNotEmpty && depth < 4) {
      final batch = List<String>.from(queue);
      queue.clear();
      for (final url in batch) {
        final text = await _loadRemoteScript(url, ctx);
        if (text.isEmpty) continue;
        // 脚本要跟 jsLib 一样异步化：宿主通道是异步的，`java.ajax` 不加 await
        // 就只有 Promise，`java.setContent(html)` 拿到的是一串 "[object Promise]"。
        // 这里保存的是改写后的源码，`java.importScript` 返回值与全局注入都用它，
        // 书源里那句 `eval(String(java.importScript(url)))` 定义的也就是 async 版本。
        final lib = _processedLibrary(text);
        out[url] = lib.code;
        asyncFunctions.addAll(lib.asyncFunctions);
        for (final match in _importScriptPattern.allMatches(text)) {
          final next = match.group(1)?.trim() ?? '';
          if (next.isEmpty || !seen.add(next)) continue;
          queue.add(next);
        }
      }
      depth++;
    }
    return (sources: out, asyncFunctions: asyncFunctions);
  }

  File? _scriptCacheFile(String url) {
    final root = _sandboxRoot;
    if (root.isEmpty) return null;
    final digest = md5.convert(utf8.encode(url)).toString();
    return File('$root/downloads/import_$digest.js');
  }

  /// 把现拉到的脚本写进「进程内 + 落盘」两级缓存，供 `java.importScript` 的
  /// 同步通道在重跑时读到。
  void _rememberScriptSource(String url, String text) {
    if (text.trim().isEmpty || _looksLikeNonScript(text)) return;
    _scriptMemory[url] = text;
    final file = _scriptCacheFile(url);
    if (file == null) return;
    try {
      if (!file.parent.existsSync()) file.parent.createSync(recursive: true);
      file.writeAsStringSync(text);
    } catch (_) {
      // 落盘失败不影响本轮：进程内缓存已经存住了。
    }
  }

  String? _readCachedScript(String url) {
    final file = _scriptCacheFile(url);
    if (file == null || !file.existsSync()) return null;
    try {
      final text = file.readAsStringSync();
      // 早期版本把镜像站返回的 HTML/JSON 错误页也落了盘，读出来当脚本注入
      // 就是 SyntaxError。发现脏缓存直接删掉，按未命中处理。
      if (_looksLikeNonScript(text)) {
        try {
          file.deleteSync();
        } catch (_) {}
        return null;
      }
      return text;
    } catch (_) {
      return null;
    }
  }

  /// 本次运行已经拉到的远程脚本（URL → 源码）。
  ///
  /// 同一份脚本会被好几条规则各 `importScript` 一次（搜索、详情、目录、正文
  /// 各一次），镜像站对连续请求经常直接掐掉、回空包。落盘缓存要等
  /// `_sandboxRoot` 就绪（有些场景根本拿不到），只靠它就会「第一次成功、
  /// 第二次拿到空脚本」，`eval('')` 直接报 `Unexpected end of input`。
  /// 这里再加一层进程内缓存：一次进程内同一 URL 只取一次。
  static final Map<String, String> _scriptMemory = <String, String>{};

  @visibleForTesting
  static void clearScriptMemoryCache() => _scriptMemory.clear();

  Future<String> _loadRemoteScript(String url, LegadoJsContext ctx) async {
    final memo = _scriptMemory[url];
    if (memo != null && memo.isNotEmpty) return memo;
    final file = _scriptCacheFile(url);
    var stale = '';
    if (file != null && file.existsSync()) {
      final age = DateTime.now().difference(file.statSync().modified);
      try {
        final cached = file.readAsStringSync();
        if (age < _scriptTtl) {
          _scriptMemory[url] = cached;
          return cached;
        }
        stale = cached;
      } catch (_) {}
    }
    final headers = <String, String>{
      'User-Agent': LegadoHttpClient.defaultUserAgent,
      ...LegadoHttpClient.parseHeaderString(ctx.source.header),
    };
    for (final candidate in _scriptCandidates(url)) {
      try {
        final resp = await _http.send(
          LegadoRequestSpec(url: candidate, method: 'GET', headers: headers),
          source: ctx.source,
          timeout: const Duration(seconds: 12),
        );
        if (resp.statusCode < 200 || resp.statusCode >= 300) continue;
        final body = resp.body.trim();
        if (body.isEmpty) continue;
        // 镜像前缀失效时常回一整页 HTML / 一段 JSON 错误体，当成脚本抽进来
        // 就是「注入失败：SyntaxError」。这类响应直接换下一个候选。
        if (_looksLikeNonScript(body)) {
          ctx.logs.add('[importScript] $candidate 返回的不是脚本，跳过');
          continue;
        }
        if (file != null) {
          try {
            if (!file.parent.existsSync()) {
              file.parent.createSync(recursive: true);
            }
            file.writeAsStringSync(body);
          } catch (_) {}
        }
        _scriptMemory[url] = body;
        return body;
      } catch (error) {
        // 换下一个候选（例如代理前缀不可达时直连原站）。
        ctx.logs.add('[importScript] $candidate 失败：$error');
      }
    }
    // 全都拿不到时退回过期的落盘副本：脚本一般只是书源作者改了小地方，
    // 旧的也比「没有」强，至少不会让整条规则挂在 SyntaxError 上。
    if (stale.isNotEmpty) {
      ctx.logs.add('[importScript] 全部候选失败，用过期缓存：$url');
      _scriptMemory[url] = stale;
      return stale;
    }
    ctx.logs.add('[importScript] 全部候选失败：$url');
    return '';
  }

  /// 从 `bookSourceComment` 这种「说明文字 + `<js>` 块」的文本里只取脚本块。
  /// 没有任何 `<js>` 标记时返回 null（说明本来就是纯脚本）。
  static String? _extractJsBlocks(String text) {
    if (!text.contains('<js>')) return null;
    // 只认「行首的 `<js>`」：注释里的脚本块都是独占一行的标签，而脚本代码自己
    // 也可能出现 `'<js>'` 这样的字符串字面量（官方
    // `eval_comment_self_js_code.js` 就是 `c.indexOf('<js>')`）。按子串粗暴
    // 截取会把这类脚本截成一片碎片，evaluating 时报
    // `Invalid or unexpected token`。
    final open = RegExp(r'^[ \t]*<js>[ \t]*$', multiLine: true);
    final close = RegExp(r'^[ \t]*</js>[ \t]*$', multiLine: true);
    final opens = open.allMatches(text).toList();
    if (opens.isEmpty) return null;
    final out = <String>[];
    for (var i = 0; i < opens.length; i++) {
      final start = opens[i].end;
      final endMatch = close.firstMatch(text.substring(start));
      if (endMatch == null) {
        out.add(text.substring(start));
        break;
      }
      out.add(text.substring(start, start + endMatch.start));
    }
    if (out.isEmpty) return null;
    return out.join('\n');
  }

  /// 粗略判断响应体是不是「脚本」：镜像/网关的错误页会是 HTML 或 JSON。
  static bool _looksLikeNonScript(String body) {
    final head = body.length > 400 ? body.substring(0, 400) : body;
    final lower = head.toLowerCase();
    if (lower.contains('<!doctype') || lower.contains('<html')) return true;
    if (lower.startsWith('<')) return true;
    if (lower.startsWith('{') || lower.startsWith('[')) return true;
    return false;
  }

  /// `https://ghfast.top/https://raw.githubusercontent.com/…` 这类镜像前缀
  /// 经常整站失效。第一个失败就退到内层原始地址再试一次。
  List<String> _scriptCandidates(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return [url];
    final path = uri.path;
    if (path.startsWith('/https://') || path.startsWith('/http://')) {
      return [url, path.substring(1)];
    }
    return [url];
  }

  /// Execute a Legado JS snippet against [ctx] and return the resulting value.
  ///
  /// 脚本抛出的错误一律包装成 [LegadoJsRuleException]：`js_interpreter` 在
  /// Promise 被 reject 时把 JS 的值原样当作 Dart 异常抛出，`toString()` 只有
  /// `[object Object]`，书源作者与用户都看不出问题在哪。
  Future<dynamic> eval(String rawCode, LegadoJsContext ctx) async {
    try {
      return await _eval(rawCode, ctx);
    } catch (error) {
      if (debugTap != null) debugTap!('[FAIL] $error\n[SRC]\n$rawCode');
      throw LegadoJsRuleException(
        _describeError(error),
        rule: rawCode,
        logs: ctx.logs,
      );
    }
  }

  /// 一次会话准备、多条规则求值（详情页/目录的多字段规则）。
  Future<List<dynamic>> evalMany(
    List<String> codes,
    LegadoJsContext ctx,
  ) async {
    try {
      return await _evalBatch(codes, ctx);
    } catch (error) {
      if (debugTap != null) {
        debugTap!('[FAIL] $error\n[SRC]\n${codes.join('\n')}');
      }
      throw LegadoJsRuleException(
        _describeError(error),
        rule: codes.join('\n'),
        logs: ctx.logs,
      );
    }
  }

  /// 图片解密：把 [input] 的原始字节交给 [rule] 求值，返回脚本产出的原始值。
  ///
  /// Legado 的约定是 `result` 为待解密的 `ByteArray`、`src` 为图片地址，脚本
  /// 返回解密后的 `ByteArray`。这里整条链路用 latin1 承载字节（一个字节一个
  /// 码点），因此 `result.length`、逐字节异或、`createSymmetricCrypto().decrypt`
  /// 都和 Rhino 下的行为一致。返回值可能仍是 latin1 字符串或数字数组，交给
  /// 调用方按图片字节去还原。
  Future<dynamic> evalImageRule(
    String rule, {
    required Uint8List input,
    required String src,
    required LegadoJsContext ctx,
    bool asStream = false,
  }) async {
    final previousBinary = ctx.binaryBytes;
    final previousAsStream = ctx.resultAsStream;
    ctx.resultAsStream = asStream;
    final previousResult = ctx.result;
    final previousContent = ctx.content;
    ctx.binaryBytes = true;
    ctx.result = latin1.decode(input, allowInvalid: true);
    // `_eval` 会把 ctx.content 挂到全局 `src`，图片规则要的是图片地址。
    ctx.content = src;
    try {
      return await _eval(rule, ctx);
    } catch (error) {
      ctx.logs.add('[imageDecode] $error');
      return null;
    } finally {
      ctx.resultAsStream = previousAsStream;
      ctx.binaryBytes = previousBinary;
      ctx.result = previousResult;
      ctx.content = previousContent;
    }
  }

  /// 把 `js_interpreter` 抛出的各种对象翻译成人能看懂的一句话。
  String _describeError(Object error) {
    if (error is JSObject) {
      final name = error.getProperty('name');
      final message = error.getProperty('message');
      final hasName = !name.isUndefined;
      final hasMessage = !message.isUndefined;
      if (hasMessage) {
        final text = message.toString();
        return hasName ? '$name: $text' : text;
      }
      try {
        final json = jsonEncode(_jsToDart(error));
        if (json.length > 2 && json != '{}') return '脚本抛出对象 $json';
      } catch (_) {}
      return '脚本抛出了无法识别的对象';
    }
    if (error is JSString) return error.value;
    if (error is JSError) return error.toString();
    return error.toString();
  }

  /// 调试用：非空时把每段准备执行的脚本交给它（线上保持 null，零开销）。
  static void Function(String script)? debugTap;

  /// 已经注入过全局的脚本 key（防「脚本里再 importScript 自己」递归）。
  final Set<String> _injectedScriptKeys = <String>{};

  /// 性能埋点（默认关闭，`null` 时零开销）：每次求值的分段耗时写进这里。
  /// 只在测试/调试脚本里打开，用来量「哪一段慢」。
  static List<String>? debugTimings;

  Future<dynamic> _eval(String rawCode, LegadoJsContext ctx) async =>
      (await _evalBatch(<String>[rawCode], ctx)).first;

  /// 同一解释器上的求值必须串行（见 [_JsSession.serializeEval]）。批量求值
  /// 是多条规则共用一次会话准备，整批一起排队，不能只锁单条规则。
  Future<List<dynamic>> _evalBatch(
    List<String> rawCodes,
    LegadoJsContext ctx,
  ) {
    final session = _sessionFor(ctx.source);
    return session.serializeEval(
      () => _evalBatchLocked(session, rawCodes, ctx),
    );
  }

  /// 批量求值：一段书源里的多条规则（详情页 9 个字段、目录 8 个字段）只做
  /// 一次会话准备（hydrate、importScript 预取、通道绑定、全局注入、jsLib），
  /// 逐条执行。单条规则 7.7ms 里有约 4ms 是这份准备工作，8 次串行就是 30ms。
  Future<List<dynamic>> _evalBatchLocked(
    _JsSession session,
    List<String> rawCodes,
    LegadoJsContext ctx,
  ) async {
    final timing = debugTimings;
    final sw = Stopwatch()..start();
    void mark(String label) {
      if (timing == null) return;
      timing.add('$label=${sw.elapsedMicroseconds}us');
      sw.reset();
    }

    final codes = rawCodes.map((c) => c.trim()).toList(growable: false);
    final results = <dynamic>[];
    if (codes.every((c) => c.isEmpty)) {
      for (var i = 0; i < codes.length; i++) {
        results.add(ctx.result);
      }
      return results;
    }
    // `importScript` 的地址在任意一条规则里都可能出现，按全部规则一起扫。
    final joined = codes.join('\n');

    // 预取缓存只服务本次求值（响应有时效，跨规则复用会拿到过期数据）。
    _prefetchedResponses.clear();
    _prefetchedByRoute.clear();

    await _store.hydrateSourceSession(ctx.source.sourceKey);
    await _ensureSandbox();
    _hydrateVariables(ctx);
    mark('hydrate');

    // `java.importScript('https://...')` 在 Legado 里会先 cacheFile 再返回源码，
    // 而宿主通道是同步的。所以这里在执行脚本前把规则里写死的远程脚本先抓下来
    // （磁盘缓存一天），handler 直接命中缓存。
    final prefetched = await _prefetchImportScripts(joined, ctx);
    mark('prefetch');
    final importedScripts = prefetched.sources;
    final interpreter = session.interpreter;
    // 宿主通道只注册一次：一次注册要建 100 多个闭包（实测 1.6ms），而一条
    // 详情页规则要串行求值十几次。通道读的是 binding 上的「当前 ctx」，每次
    // 求值前刷新即可——同一会话的求值由 `_JsSession.serializeEval` 排队，
    // 不会交叉（见那个方法的说明：并发取正文/段评曾互相串结果）。
    session.binding ??= _HostBinding(ctx, importedScripts);
    session.binding!.update(ctx, importedScripts);
    if (!session.channelsRegistered) {
      _registerHostChannels(interpreter, session.binding!);
      session.channelsRegistered = true;
    }
    mark('register');

    for (final code in codes) {
      if (code.isEmpty) {
        results.add(ctx.result);
        continue;
      }
      // 纯 CPU 死循环没法从 Dart 侧打断（JS 同步跑在 UI isolate 上），只能跑
      // 之前静态判一次：条件恒真又没有出口的循环直接报错。
      final runaway = LegadoJsLoopGuard.findRunawayLoop(code);
      if (runaway != null) {
        throw LegadoJsRuleException('脚本死循环：$runaway', rule: code);
      }
      session.binding!.deadline = DateTime.now().add(kLegadoJsEvalTimeout);

      // Primitives only: complex values cross the bridge as JSON so `result`
      // behaves like Legado's parsed content (`result.title`, `result[0].name`).
      //
      // 大字段（`src` / `speakText` / `result`）只在脚本真的用到时才注入：
      // 注入一个 1.2MB 字符串等于让 QuickJS 解析一个 1.2MB 的源码字面量，
      // 实测单次 80~120ms，比 `JSON.parse` 同样的回包（10ms）贵一个数量级。
      // 番茄这种「目录脚本自己发请求」的源两个字段都用不到，白付 200ms。
      final codeText = code;
      final usesSrc = _mentions(codeText, 'src');
      final usesSpeakText = _mentions(codeText, 'speakText');
      final usesResult = _mentions(codeText, 'result');
      interpreter.setGlobal('baseUrl', ctx.baseUrl);
      interpreter.setGlobal('key', ctx.key);
      interpreter.setGlobal('page', ctx.page);
      interpreter.setGlobal('title', ctx.title);
      interpreter.setGlobal('nextChapterUrl', ctx.nextChapterUrl);
      interpreter.setGlobal('fromBookInfo', ctx.fromBookInfo);
      interpreter.setGlobal('speakText', usesSpeakText ? ctx.content : '');
      interpreter.setGlobal('speakSpeed', 0);
      interpreter.setGlobal('isLongClick', ctx.isLongClick);
      interpreter.setGlobal('__legadoWrapResult', ctx.wrapElementList);
      interpreter.setGlobal('src', usesSrc ? ctx.content : '');
      interpreter.setGlobal(
        '__legadoResultRaw',
        usesResult ? _resultToRaw(ctx.result) : '',
      );
      // 规则变量也要能在 `@js:` 里直接当标识符用。段评详情地址规则写的是
      // `'…&cosPlayIndexId=' + paraData`，而 `paraData` 只存在于
      // `ctx.variables`（`paraIndex`/`paraData`/`page` 由服务层塞进去）。
      // 不导出成全局，地址里就是字面量 `undefined`，服务端回空列表，
      // 表现成「段评摘要有几条、点开却一条都没有」。
      for (final entry in ctx.variables.entries) {
        if (!RegExp(r'^[A-Za-z_$][\w$]*$').hasMatch(entry.key)) continue;
        if (_reservedGlobals.contains(entry.key)) continue;
        interpreter.setGlobal(entry.key, entry.value);
      }
      // 预取重跑时会被钉在第一次那一毫秒（见 shim 的 Date 冻结说明）。
      interpreter.setGlobal('__legadoNowMs', 0);
      mark('setGlobals');

      if (!session.bootstrapped) {
        interpreter.eval(legadoJsBootstrap);
        // Rhino 专属的 Packages / JavaImporter / Java 加密类，供
        // bookSourceComment 里那些 `<js>` 脚本使用。
        try {
          interpreter.eval(legadoJsJavaShim);
        } catch (e) {
          ctx.logs.add('[java shim error] $e');
        }
        if (interpreter.isQuickJs) {
          // QuickJS 里这两个原生通道反而是负优化：`FQ_sEnc` 纯 JS 20 块 3ms、
          // `FQ_sm3` 400B×10 6.7ms，而走通道要额外做字符串/字节来回转换
          // （原生实现 39ms / 20ms）。删掉入口，jsLib 自然回落到自带 JS。
          try {
            interpreter.eval(
              'try{delete globalThis.__legadoFqSEnc;'
              'delete globalThis.__legadoSm3Hex;}catch(e){}',
            );
          } catch (_) {}
        }
        session.bootstrapped = true;
        // bootstrap 之后、业务脚本之前的所有内置名字都算基线，清理时不动它们。
        session.baseline = _globalNames(interpreter);
      }
      // `this.result` 也要可取（jsLib 里常见 `_ || this` 后访问 result）。
      if (ctx.resultAsStream) {
        // 图片解密（coverDecodeJs）：result 是字节流，用 ByteArrayInputStream
        // 的等价实现包一层，书源的 `result.read(buf)` 才能拿到分块。
        interpreter.eval(
          'var result = __LegadoByteStream(__legadoResultRaw);\n'
          'try { globalThis.result = result; } catch (e) {}',
        );
      } else {
        interpreter.eval(
          'var result = _jsonOrString(__legadoResultRaw);\n'
          'try { globalThis.result = result; } catch (e) {}',
        );
      }

      // Legado 的 `java.importScript(url)` 等价于「把脚本内容当全局代码执行」。
      // 书源里典型写法是 `eval(String(java.importScript(url))); foo();`——靠的
      // 就是脚本里定义的函数落到全局。间接 eval 在部分 JS 引擎里只会落在子作用域
      // （函数取不到，表现为 `foo is not defined`），所以主代码执行前直接把预取到的
      // 源码注入全局；规则里那次 eval 再执行一遍是幂等的。
      for (final entry in importedScripts.entries) {
        if (!session.injectedScripts.add(entry.key)) continue;
        try {
          // entry.value 已经是 `processLibrary` 处理过的源码（预取阶段做的），
          // 这里再处理一遍会把 `await` 套两遍、把 async 函数声明拧坏，
          // 注入时直接 SyntaxError（表现为整条规则「Expected expression」）。
          _injectGlobal(interpreter, entry.value);
          // 脚本自己定义的名字要留下来，否则同一规则链的后续求值取不到。
          session.baseline.addAll(_globalNames(interpreter));
        } catch (e) {
          ctx.logs.add('[importScript] 注入失败 ${entry.key}：$e');
        }
      }

      // `bookSourceComment` 里的 `<js>` 在 Rhino 里就是一段全局脚本：规则直接
      // 依赖它定义的变量（`allow_day` / `options` / `exclude_domain_key_list` /
      // `get_domain`…）。只靠运行期 `eval(comment)` 不行——解释器里 eval 的作用域
      // 是隔离的，脚本声明随 eval 结束就丢（社区源报的 `S is not defined`、
      // `get_domain is not defined` 都是这个）。和 jsLib 一样按顶层脚本注入，
      // 注入后再把新名字并入 baseline，跨规则可见。
      final commentScript =
          _extractJsBlocks(ctx.source.bookSourceComment) ?? '';
      if (commentScript.trim().isNotEmpty) {
        try {
          final lib = _processedLibrary(commentScript);
          if (lib.code.trim().isNotEmpty && lib.code != session.commentCode) {
            _injectGlobal(interpreter, lib.code);
            session.commentCode = lib.code;
            session.baseline.addAll(_globalNames(interpreter));
          }
        } catch (e) {
          ctx.logs.add('[comment js error] $e');
        }
      }

      // jsLib 里的 `java.ajax` 是「同步返回响应体」的语义，需要在这里改写成
      // await（并把相关函数整体异步化），否则 `JSON.parse(java.ajax(url))` 会
      // 拿到 Promise 直接抛错。按 jsLib 文本哈希记忆化 + 落盘，冷启动不再
      // 每条书源重付一次 194ms。
      final library = _processedLibrary(ctx.source.jsLib);
      if (library.code.trim().isNotEmpty &&
          library.code != session.libraryCode) {
        try {
          interpreter.eval(library.code);
          session.libraryCode = library.code;
          session.baseline.addAll(_globalNames(interpreter));
        } catch (e) {
          ctx.logs.add('[jsLib error] $e');
                  }
      }

      final lifted = LegadoJsAsyncify.processCode(code, {
        ...library.asyncFunctions,
        ...prefetched.asyncFunctions,
      });
      final usesAsync =
          lifted.contains('await ') ||
          code.contains('sendMessageAsync') ||
          code.contains('async ');
      // Legado sources frequently use a top-level `return` inside rule / login /
      // `loginUi` scripts. That is a syntax error in plain script mode, so the
      // snippet is wrapped in an async IIFE and awaited.
      final hasTopLevelReturn = _hasTopLevelReturn(code);

      if (debugTap != null) {
        debugTap!(
          '[script] async=$usesAsync topReturn=$hasTopLevelReturn\n'
          '${hasTopLevelReturn ? lifted : (usesAsync ? _wrapForAsyncReturn(lifted) : _wrapForSyncReturn(code))}',
        );
      }

      Future<dynamic> runOnce() async {
        // 同步脚本里的 `java.ajaxAll` 必须当场返回数组（Legado 语义），异步
        // 脚本才让它返回 Promise 交给 `await`。运行期 `eval` 体内会临时置 true，
        // 见 legado_js_java_shim 的 `__legadoEval` 包装。
        interpreter.setGlobal(
          '__legadoSyncHost',
          !(hasTopLevelReturn || usesAsync),
        );
        if (hasTopLevelReturn) {
          final jsVal = await interpreter.evalAsync(
            'await (async function(){\n$lifted\n}).call(globalThis)',
          );
          return _jsToDart(jsVal);
        }
        if (usesAsync) {
          final jsVal = await interpreter.evalAsync(
            _wrapForAsyncReturn(lifted),
          );
          return _jsToDart(jsVal);
        }
        // 同步脚本也要有 `this`（Rhino 下顶层 `this` 即全局对象，书源普遍依赖
        // `xxx(..., this)` 后在 jsLib 里读 `_.java` / `_.source`），因此包一层
        // 普通函数并显式绑定 globalThis；同时保留「最后一个表达式即返回值」。
        // 必须用 `lifted`（processCode 的结果）而不是 `code`：`eval(...)` 到
        // `__legadoEval(...)` 的改写、续行合并都在里面，用原文会让运行期
        // `eval(comment)` 走解释器的内建 eval，注释里的说明文字直接 ParseError。
        // 同步路径不能直接用 `lifted`（processCode 的完整改写里有 async 化 /
        // 宿主调用重排，对纯同步脚本是多余的风险面），但必须带上两件
        // processCode 里的必要改写：`eval(...)` → `__legadoEval(...)`，以及
        // 续行合并（见 LegadoJsAsyncify.joinContinuationLines 的说明）。
        final syncCode = LegadoJsAsyncify.rewriteDirectEval(
          LegadoJsAsyncify.joinContinuationLines(
            LegadoJsAsyncify.parenthesizeRegexAfterKeyword(code),
          ),
        );
        final jsVal = interpreter.eval(_wrapForSyncReturn(syncCode));
        return _jsToDart(jsVal);
      }

      // `new Packages.java.net.URL(u).openConnection()` 是阻塞调用，Dart 侧没有
      // 同步 HTTP：脚本第一次撞上它时会抛「预取标记」并记下请求参数，宿主真发一次
      // 请求放进缓存，再整段重跑。
      //
      // 注意书源自己的 `try { ... } catch (e) { return {code:-1} }` 会把这个标记
      // 吞掉（`mwHttpGetRaw` 就包了一层），所以不能只靠异常：凡本轮记录过待补
      // 请求，即使脚本「正常」跑完也要补完再重跑。
      dynamic out;
      var attempt = 0;
      _evalRandomSeed = Random.secure().nextInt(1 << 32);
      _resetScriptRandom();
      while (true) {
        if (session.binding!.expired) {
          throw LegadoJsRuleException(
            '脚本执行超过 ${kLegadoJsEvalTimeout.inSeconds} 秒，已中止',
            rule: code,
            logs: ctx.logs,
          );
        }
        _pendingPrefetch.clear();
        // 重跑要复现上一轮的随机序列，缓存响应才和新一轮的 DH 公钥配套。
        _resetScriptRandom();
        mark('round');
        Object? failure;
        try {
          out = await runOnce();
        } catch (error) {
          failure = error;
        }
        final pending = <String>[..._pendingPrefetch];
        if (failure != null) {
          final marker = _pendingHttpRequest(failure);
          if (marker != null && !pending.contains(marker)) pending.add(marker);
          if (pending.isEmpty) throw failure;
        }
        if (pending.isEmpty) break;
        // 域名探测这类脚本把十几个请求塞进 `java.lang.Thread` 里批量跑，每个
        // 未命中都要补一次再重跑，轮数远多于普通规则；同时防死循环：这一轮
        // 没有补到任何新 payload 就收手。
        var progressed = false;
        for (final payload in pending) {
          if (!_fetchedPrefetchKeys.contains(payload)) {
            progressed = true;
            break;
          }
        }
        if (!progressed) {
          if (failure != null) throw failure;
          break;
        }
        if (attempt++ >= 48) {
          if (failure != null) throw failure;
          break;
        }
        for (final payload in pending) {
          await _prefetchHttp(payload, ctx);
          _fetchedPrefetchKeys.add(payload);
        }
        // 书源拿时间当签名（Devid），重跑必须是同一毫秒，否则缓存键对不上。
        final frozen = _payloadNow(pending.first);
        if (frozen > 0) interpreter.setGlobal('__legadoNowMs', frozen);
      }

      mark('runOnce');
      _resetGlobals(interpreter, session);
      mark('resetGlobals');
      results.add(out);
    }

    // Sync mutated globals back to context.
    final updatedBase = interpreter.getGlobal('baseUrl');
    if (updatedBase is String && updatedBase.isNotEmpty) {
      ctx.baseUrl = updatedBase;
    } else if (updatedBase is JSValue &&
        !updatedBase.isUndefined &&
        !updatedBase.isNull) {
      ctx.baseUrl = updatedBase.toString();
    }
    _flushVariables(ctx);
    return results;
  }

  /// 脚本里是否出现了某个全局名（保守：注释/字符串里出现也算用过，
  /// 宁可多重注入一次，也不要漏注入让规则静默拿到空串）。
  static bool _mentions(String code, String name) =>
      code.contains(name);

  static String _resultToRaw(dynamic result) {
    if (result == null) return '';
    if (result is String) return result;
    try {
      return jsonEncode(result);
    } catch (_) {
      return result.toString();
    }
  }

  dynamic _jsToDart(dynamic val) {
    // QuickJS 直接把结果转成 Dart 原生值（num/String/bool/List/Map），
    // 只有 `js_interpreter` 才需要走下面的 JSValue 拆解。
    if (!isInterpreterValue(val)) {
      if (val is Map) {
        // `new Packages.java.util.ArrayList()` 在 JS 侧是带 `__legadoList` 标记
        // 的对象（元素在 `items` 里），`__legadoMap` 同理——`js_interpreter`
        // 走下面的 JSObject 分支，QuickJS 直接给了 Map，这里要还原。
        if (val['__legadoList'] == true) {
          final items = val['items'];
          return items is List
              ? items.map(_jsToDart).toList(growable: false)
              : const <dynamic>[];
        }
        if (val['__legadoMap'] == true) {
          final inner = val['map'];
          return inner is Map
              ? {
                  for (final entry in inner.entries)
                    entry.key.toString(): _jsToDart(entry.value),
                }
              : <String, dynamic>{};
        }
        return {
          for (final entry in val.entries)
            entry.key.toString(): _jsToDart(entry.value),
        };
      }
      if (val is List) return val.map(_jsToDart).toList(growable: false);
      return val;
    }
    final jsVal = val as JSValue;
    if (jsVal.isUndefined || jsVal.isNull) return null;
    if (jsVal.isPrimitive) return jsVal.primitiveValue;
    if (val is JSArray) {
      return val.elements.map(_jsToDart).toList(growable: false);
    }
    if (val is JSObject) {
      // `new Packages.java.util.ArrayList()` 在 JS 侧是带 `__legadoList` 标记的
      // 对象（真的元素在 `items` 数组里）——书源的发现/搜索/目录规则普遍
      // `return list`，这里必须还原成 List，否则整块结果是空。
      final listFlag = val.getProperty('__legadoList');
      if (listFlag.isPrimitive && listFlag.primitiveValue == true) {
        final items = val.getProperty('items');
        if (items is JSArray) {
          return items.elements.map(_jsToDart).toList(growable: false);
        }
        return const <dynamic>[];
      }
      final mapFlag = val.getProperty('__legadoMap');
      if (mapFlag.isPrimitive && mapFlag.primitiveValue == true) {
        final inner = val.getProperty('map');
        if (inner is JSObject) {
          final map = <String, dynamic>{};
          for (final key in inner.getPropertyNames()) {
            map[key] = _jsToDart(inner.getProperty(key));
          }
          return map;
        }
        return <String, dynamic>{};
      }
      final map = <String, dynamic>{};
      for (final key in val.getPropertyNames()) {
        map[key] = _jsToDart(val.getProperty(key));
      }
      return map;
    }
    return jsVal.toString();
  }

  // ── Host channel plumbing ─────────────────────────────────────────────────

  static List<dynamic> _args(dynamic msg) =>
      msg is List ? msg.toList(growable: false) : <dynamic>[msg];

  static String _str(dynamic v) {
    if (v == null) return '';
    if (v is String) return v;
    // `sendMessage(channel, arg)` always delivers `[arg]`, so single-argument
    // channels must not stringify the wrapper list.
    if (v is List && v.length == 1) return _str(v.first);
    return v.toString();
  }

  /// JS 侧按 latin1 约定传回来的字节串 → 字节。非 latin1 字符按 `& 0xFF` 收，
  /// 避免书源里混进一个高码点就整段失败。
  static Uint8List _latin1Bytes(String text) {
    final out = Uint8List(text.length);
    for (var i = 0; i < text.length; i++) {
      out[i] = text.codeUnitAt(i) & 0xFF;
    }
    return out;
  }

  /// Java `BigInteger.toByteArray()`：大端二进制补码，最短长度。
  static Uint8List _bigIntToBytes(BigInt value) {
    if (value == BigInt.zero) return Uint8List.fromList(<int>[0]);
    final negative = value.isNegative;
    var rest = negative ? -value - BigInt.one : value;
    final body = <int>[];
    while (rest > BigInt.zero) {
      body.insert(0, (rest & BigInt.from(0xFF)).toInt());
      rest = rest >> 8;
    }
    if (negative) {
      for (var i = 0; i < body.length; i++) {
        body[i] = (~body[i]) & 0xFF;
      }
      if ((body.first & 0x80) == 0) body.insert(0, 0xFF);
      return Uint8List.fromList(body);
    }
    if ((body.first & 0x80) != 0) body.insert(0, 0);
    return Uint8List.fromList(body);
  }

  static String _argStr(List<dynamic> args, int index) =>
      index < args.length ? _str(args[index]) : '';

  static int _argInt(List<dynamic> args, int index) {
    if (index >= args.length) return 0;
    final v = args[index];
    if (v is num) return v.toInt();
    return int.tryParse(_str(v)) ?? 0;
  }

  static Map<String, String> _headersFrom(dynamic raw) {
    if (raw == null) return const {};
    if (raw is Map) {
      return {for (final e in raw.entries) e.key.toString(): _str(e.value)};
    }
    return LegadoHttpClient.parseHeaderString(_str(raw));
  }

  void _hydrateVariables(LegadoJsContext ctx) {
    final storedSourceValues = _store.getSourceValuesSync(ctx.source.sourceKey);
    if (storedSourceValues.isNotEmpty) {
      ctx.sourceVariables.addAll(storedSourceValues);
    }
    final bookUrl = _str(ctx.book['bookUrl']);
    if (bookUrl.isNotEmpty) {
      final stored = _bookVariableStore[bookUrl];
      if (stored != null) {
        ctx.bookVariables.addAll(stored);
        ctx.book['variable'] = jsonEncode(stored);
      } else {
        _decodeVariableJson(_str(ctx.book['variable']), ctx.bookVariables);
      }
    }
    final chapterUrl = _str(ctx.chapter['url']);
    if (chapterUrl.isNotEmpty) {
      _decodeVariableJson(_str(ctx.chapter['variable']), ctx.chapterVariables);
    }
  }

  static void _decodeVariableJson(String raw, Map<String, String> target) {
    if (raw.isEmpty) return;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        decoded.forEach((k, v) {
          target[k.toString()] = _str(v);
        });
      }
    } catch (_) {}
  }

  void _flushVariables(LegadoJsContext ctx) {
    final bookUrl = _str(ctx.book['bookUrl']);
    if (bookUrl.isNotEmpty && ctx.bookVariables.isNotEmpty) {
      _bookVariableStore[bookUrl] = Map<String, String>.from(ctx.bookVariables);
      ctx.book['variable'] = jsonEncode(ctx.bookVariables);
    }
    if (ctx.chapterVariables.isNotEmpty) {
      ctx.chapter['variable'] = jsonEncode(ctx.chapterVariables);
    }
  }

  /// 一次求值里已经预取到的 HTTP 响应（key = JS 侧传来的请求 JSON）。
  /// 一次 eval 内的随机源。脚本因「预取重跑」被整段重放时，必须复现同一组
  /// 随机数：番茄的 DH 每次重跑都会重新生成私钥、重算 `y` 请求头，而重跑拿到的
  /// 是上一轮公钥协商出来的那份响应体，密钥对不上，正文就只能是乱码。
  late int _evalRandomSeed;
  Random? _scriptRandom;

  Random get _rng => _scriptRandom ?? Random.secure();

  void _resetScriptRandom() {
    _scriptRandom = Random(_evalRandomSeed);
  }

  final Map<String, String> _prefetchedResponses = <String, String>{};

  /// 同一次求值里，同一个「方法 + scheme://host/path」只真发一次请求。
  ///
  /// 书源的签名接口每次调用都会生成新的 `ts` / `_rticket` / `cdid`，payload 天然
  /// 不同：预取补一次、整段重跑、脚本又用新随机数请求同一路由，payload 键永远
  /// 对不上，就会一直循环到 48 轮上限然后整条规则失败（番茄源的
  /// `device_register` 就是这样）。按路由缓存一份响应，重跑时直接命中。
  final Map<String, String> _prefetchedByRoute = <String, String>{};

  /// 已经真发过请求的预取 payload（跨重跑保留），用于判断「这一轮有没有进展」。
  final Set<String> _fetchedPrefetchKeys = <String>{};

  /// 本轮求值里被脚本请求、但缓存里还没有的阻塞请求。
  final List<String> _pendingPrefetch = <String>[];

  static const String _prefetchMarker = '__LEGADO_HTTP_PREFETCH__';

  /// 从脚本抛出的异常里认出「有个阻塞请求需要宿主先发一次」。
  String? _pendingHttpRequest(Object error) {
    String text;
    try {
      text = error is JSValue ? error.toString() : error.toString();
    } catch (_) {
      return null;
    }
    final at = text.indexOf(_prefetchMarker);
    if (at < 0) return null;
    var rest = text.substring(at + _prefetchMarker.length).trim();
    // 去掉可能追加的栈信息：从末尾往前找能解析成 JSON 前缀。
    for (var end = rest.length; end > 1; end--) {
      final head = rest.substring(0, end);
      if (!head.endsWith('}')) continue;
      try {
        jsonDecode(head);
        return head;
      } catch (_) {
        // 解释器的 JSON.stringify 不转义 0x00~0x1F 这些控制字符，POST 二进制体
        // （番茄的 `device_register` 就是 protobuf 字节）直接内联进 payload，
        // 解析必然失败，预取就永远补不上、整条规则抛 `__LEGADO_HTTP_PREFETCH__`。
        final fixed = _escapeJsonControlChars(head);
        if (fixed == head) continue;
        try {
          jsonDecode(fixed);
          return fixed;
        } catch (_) {
          continue;
        }
      }
    }
    return null;
  }

  /// 把裸控制字符转成 `\uXXXX`，让 jsonDecode 能吃下二进制请求体。
  static String _escapeJsonControlChars(String text) {
    if (!text.codeUnits.any((c) => c < 0x20 || c == 0x7F)) return text;
    final sb = StringBuffer();
    for (final c in text.codeUnits) {
      if (c < 0x20 || c == 0x7F) {
        sb.write('\\u');
        sb.write(c.toRadixString(16).padLeft(4, '0'));
      } else {
        sb.writeCharCode(c);
      }
    }
    return sb.toString();
  }

  /// 从预取 payload 里取「方法 + scheme://host/path」，用于同路由去重。
  static String? _routeKeyOf(String payload) {
    try {
      final map = jsonDecode(payload);
      if (map is! Map) return null;
      final url = (map['url'] ?? '').toString().trim();
      if (url.isEmpty) return null;
      final uri = Uri.tryParse(url);
      if (uri == null) return null;
      final method = (map['method'] ?? 'GET').toString().toUpperCase();
      // 只把「资源标识」类参数带进键：正文/目录接口的章节号都在 query 里，
      // 全丢掉会让第一章的响应被后面每一章复用（串章）；但时间戳、随机数、
      // 设备指纹这类参数每次重跑都不一样，带上会让重跑永远命中不了缓存，
      // 脚本被反复执行（番茄的设备注册就是典型）。
      const idKeys = {
        'item_id',
        'itemid',
        'book_id',
        'bookid',
        'novel_id',
        'chapter_id',
        'chapterid',
        'cid',
        'bid',
        'id',
      };
      final ids = uri.queryParameters.entries
          .where((e) => idKeys.contains(e.key.toLowerCase()))
          .toList()
        ..sort((a, b) => a.key.compareTo(b.key));
      final qs = ids.map((e) => '${e.key}=${e.value}').join('&');
      return '$method ${uri.scheme}://${uri.host}${uri.path}${qs.isEmpty ? '' : '?$qs'}';
    } catch (_) {
      return null;
    }
  }

  static int _payloadNow(String payload) {
    try {
      final map = jsonDecode(payload);
      final now = map is Map ? map['now'] : null;
      if (now is num) return now.toInt();
      if (now is String) return int.tryParse(now) ?? 0;
    } catch (_) {}
    return 0;
  }

  Future<void> _prefetchHttp(String payload, LegadoJsContext ctx) async {
    final map = jsonDecode(payload) as Map<String, dynamic>;
    final url = (map['url'] ?? '').toString().trim();
    if (url.isEmpty) return;
    final headers = <String, String>{};
    final rawHeaders = map['headers'];
    if (rawHeaders is Map) {
      rawHeaders.forEach((k, v) => headers['$k'] = '$v');
    }
    final base = LegadoHttpClient.buildRequestSpec(
      url,
      baseUrl: ctx.baseUrl,
      sourceHeaders: headers,
    );
    // `HttpURLConnection.setRequestMethod('POST') + getOutputStream().write(...)`
    // 也是书源读接口的标准写法（番茄系签名接口都是 POST），这里把方法体和
    // 请求体一并带上，否则一律按 GET 发出去，服务端只会返回 405/空体。
    final method = (map['method'] ?? 'GET').toString().trim().toUpperCase();
    final rawBody = map['body'];
    final body = rawBody?.toString();
    final binary = map['binary'] == true;
    final spec =
        (method.isEmpty || method == 'GET' && (body == null || body.isEmpty))
        ? base
        : LegadoRequestSpec(
            url: base.url,
            method: method.isEmpty ? 'GET' : method,
            body: binary ? null : body,
            bodyBytes: binary && body != null ? _latin1Bytes(body) : null,
            headers: base.headers,
            charsetName: base.charsetName,
            useWebView: base.useWebView,
            webJs: base.webJs,
            sourceRegex: base.sourceRegex,
            js: base.js,
          );
    try {
      final resp = await _http.send(spec, source: ctx.source);
      // Java 的 HttpURLConnection 不会自动解压：书源（番茄系设备注册就是典型）
      // 拿到的是 Content-Encoding 头 + 原始 gzip 字节，自己套 GZIPInputStream。
      // Dart 侧客户端已经解压过一遍，若这里还回解压后的文本，脚本再解一次只会
      // 得到空串（响应体看着成功，内容全丢）。所以这种响应用 latin1 承载原始
      // 字节回给脚本，让它按 Java 语义自己解。
      final encoding = resp.headers.entries
          .where((e) => e.key.toLowerCase() == 'content-encoding')
          .map((e) => e.value.toLowerCase())
          .join(',');
      final headers = Map<String, String>.from(resp.headers);
      var body = resp.body;
      if (encoding.contains('gzip')) {
        final gz = resp.bodyBytes.length >= 2 &&
            resp.bodyBytes[0] == 0x1F &&
            resp.bodyBytes[1] == 0x8B;
        if (gz) {
          // 还是原始 gzip 字节：按 latin1 交给脚本，由它自己解。
          body = latin1.decode(resp.bodyBytes, allowInvalid: true);
        } else {
          // Dart 客户端已经解压过了：头里再说 gzip，脚本会再解一次得空串。
          headers.removeWhere((k, _) => k.toLowerCase() == 'content-encoding');
        }
      }
      final encoded = jsonEncode({
        'code': resp.statusCode,
        'body': body,
        'headers': headers,
      });
      _prefetchedResponses[payload] = encoded;
      // `importScript` 的同步预取标记：脚本不是「响应体」，重跑时要从
      // 脚本缓存里读（`_readCachedScript`），所以顺手落一份。
      if (map['script'] == true && resp.statusCode >= 200 && resp.statusCode < 400) {
        _rememberScriptSource(url, resp.body);
      }
      final route = _routeKeyOf(payload);
      if (route != null) _prefetchedByRoute[route] = encoded;
    } catch (error) {
      // Legado 的 `java.ajax` 请求失败时只返回空字符串，不会把异常抛回脚本。
      // 预取也必须这样：否则一个 DNS 挂掉的镜像域名（域名探测脚本里很常见）
      // 会让整段脚本失败，后面的候选域名根本没机会试。
      ctx.logs.add('[prefetch] $url 失败：$error');
      _prefetchedResponses[payload] = jsonEncode({
        'code': 0,
        'body': '',
        'headers': <String, String>{},
      });
    }
  }

  void _registerHostChannels(LegadoJsRuntime interpreter, _HostBinding binding) {
    // 所有宿主通道都过这一层：脚本跑超预算就在下一次通道调用时把它打断。
    // 纯计算死循环打不进来（另有 LegadoJsLoopGuard 静态拦截），但带网络/变量
    // 读写的轮询循环每个都是靠这里收住的。
    dynamic onChannel(String name, dynamic Function(dynamic) handler) {
      return interpreter.onMessage(name, (dynamic msg) {
        if (binding.expired) {
          throw JSError('脚本执行超过 ${kLegadoJsEvalTimeout.inSeconds} 秒，已中止');
        }
        return handler(msg);
      });
    }

    void log(String line) => binding.ctx.logs.add(line);
    // ── Network helpers ────────────────────────────────────────────────────
    Future<Map<String, dynamic>> sendRawRequest({
      required String url,
      String method = 'GET',
      String? body,
      Map<String, String> extraHeaders = const {},
      int timeoutSeconds = 15,
    }) async {
      final spec = LegadoRequestSpec(
        url: LegadoHttpClient.resolveUrl(binding.ctx.baseUrl, url),
        method: method,
        body: body,
        headers: {
          'User-Agent': LegadoHttpClient.defaultUserAgent,
          ...binding.srcHeaders,
          ...extraHeaders,
        },
      );
      final resp = await _http.send(
        spec,
        source: binding.ctx.source,
        timeout: Duration(seconds: timeoutSeconds <= 0 ? 15 : timeoutSeconds),
      );
      return {
        'url': resp.url,
        'code': resp.statusCode,
        'body': resp.body,
        'headers': resp.headers,
        'message': '',
      };
    }

    Future<Map<String, dynamic>> specRequest(
      String urlExpr,
      Map<String, String> extraHeaders,
      int timeoutSeconds,
    ) async {
      final spec = LegadoHttpClient.buildRequestSpec(
        urlExpr,
        baseUrl: binding.ctx.baseUrl,
        key: binding.ctx.key,
        page: binding.ctx.page,
        variables: binding.ctx.variables,
        sourceHeaders: {...binding.srcHeaders, ...extraHeaders},
      );
      final sw = Stopwatch()..start();
      final resp = await _http.send(
        spec,
        source: binding.ctx.source,
        timeout: Duration(seconds: timeoutSeconds <= 0 ? 15 : timeoutSeconds),
      );
      sw.stop();
      var body = resp.body;
      if (spec.js.trim().isNotEmpty) {
        // 参数里的 `"js"`：把响应体当 `result` 跑一遍，返回值就是内容。
        // 补丁脚本靠它把「取页 + 抽取」揉成一次 ajaxAll（见 LegadoRequestSpec.js）。
        try {
          final jsCtx = binding.ctx;
          final saved = jsCtx.result;
          jsCtx.result = body;
          try {
            final out = await _eval(spec.js, jsCtx);
            if (out != null) body = '$out';
          } finally {
            jsCtx.result = saved;
          }
        } catch (error) {
          log('[api] 请求参数 js 执行失败：$error');
        }
      }
      return {
        'url': resp.url,
        'code': resp.statusCode,
        'body': body,
        'headers': resp.headers,
        'message': '',
        // 对应 Legado 的 `StrResponse.callTime()`，书源测速按它排序。
        'time': sw.elapsedMilliseconds,
      };
    }

    onChannel('legado_ajax', (dynamic msg) async {
      final args = _args(msg);
      try {
        final res = await specRequest(
          _argStr(args, 0),
          const {},
          _argInt(args, 1),
        );
        return _str(res['body']);
      } catch (error) {
        // Legado 的 `java.ajax` 只是「返回空字符串」，不会把异常抛回脚本：
        // 书源的 `try { ... } catch (e) { e.message }` 拿不到 Dart 错误，
        // 一旦抛出就会以 Promise reject 的形式变成不可读的 `[object Object]`。
        log('[api] ajax 失败：$error');
        return '';
      }
    });

    onChannel('legado_ajax_all', (dynamic msg) async {
      final args = _args(msg);
      final urls = args.isEmpty
          ? const <dynamic>[]
          : (args[0] is List ? (args[0] as List) : <dynamic>[args[0]]);
      // 并发发请求：Legado 的 `ajaxAll` 就是并发（OkHttp 各自一条连接），
      // 书源拿它当「多线程取页」用——域探脚本一次测十几个候选域名、拼页脚本
      // 一次抓多页。串行跑十几个 8s 超时的探测，直接超过单次求值 20s 的预算，
      // 整条规则被中止，表现成「发现/搜索永远没数据」。
      const int parallel = 8;
      final results = List<Map<String, dynamic>?>.filled(urls.length, null);
      var next = 0;
      Future<void> worker() async {
        while (true) {
          final index = next++;
          if (index >= urls.length) return;
          final u = urls[index];
          try {
            results[index] = await specRequest(_str(u), const {}, 0);
          } catch (error) {
            log('[api] ajaxAll 失败：$error');
            results[index] = {
              'url': _str(u),
              'code': 0,
              'body': '',
              'headers': const <String, String>{},
              'message': '$error',
              'time': 0,
            };
          }
        }
      }

      await Future.wait([
        for (
          var i = 0;
          i < (urls.length < parallel ? urls.length : parallel);
          i++
        )
          worker(),
      ]);
      return results.whereType<Map<String, dynamic>>().toList(growable: false);
    });

    /// `java.ajaxTestAll` 的单次测速。
    ///
    /// 这个 API 的语义是「只测连通性和耗时，不抛异常」：网络错误的类型由
    /// `StrResponse.callTime()` 以错误码给回脚本，书源拿它排序候选域名。
    /// 失败时的码值与 Legado 一致：
    /// -1 超过设定时间、-2 超时、-3 域名错误、-4 连接被拒绝、
    /// -5 连接被重置、-6 SSL 证书错误、-7 其它错误；成功时是响应耗时（ms）。
    Future<Map<String, dynamic>> testAllRequest(
      String url,
      int timeoutMs,
    ) async {
      final sw = Stopwatch()..start();
      final limit = timeoutMs > 0 ? timeoutMs : 15000;
      Map<String, dynamic> failed(int code) => <String, dynamic>{
        'url': url,
        'code': 0,
        'body': '',
        'headers': const <String, String>{},
        'message': '',
        'time': code,
      };
      int classify(Object error) {
        if (error is HandshakeException || error is TlsException) return -6;
        final text = error is SocketException
            ? '${error.message} ${error.osError?.message ?? ''}'.toLowerCase()
            : '$error'.toLowerCase();
        if (text.contains('failed host lookup') ||
            text.contains('nodename nor servname') ||
            text.contains('no address associated') ||
            text.contains('name or service not known') ||
            text.contains('temporary failure in name resolution')) {
          return -3;
        }
        if (text.contains('connection refused') ||
            text.contains('errno = 111')) {
          return -4;
        }
        if (text.contains('reset') ||
            text.contains('broken pipe') ||
            text.contains('connection closed')) {
          return -5;
        }
        return -7;
      }

      try {
        final spec = LegadoHttpClient.buildRequestSpec(
          url,
          baseUrl: binding.ctx.baseUrl,
          key: binding.ctx.key,
          page: binding.ctx.page,
          variables: binding.ctx.variables,
          sourceHeaders: binding.srcHeaders,
        );
        final future = _http.send(
          spec,
          source: binding.ctx.source,
          timeout: Duration(milliseconds: limit),
        );
        // 自己再套一层闸门：`timeout` 参数是「我最多等多久」，到点就算 -1，
        // 不管底层 socket 是不是还挂着。
        final resp = await future.timeout(
          Duration(milliseconds: limit),
          onTimeout: () => throw const _AjaxTestDeadline(),
        );
        return <String, dynamic>{
          'url': resp.url,
          'code': resp.statusCode,
          'body': resp.body,
          'headers': resp.headers,
          'message': '',
          'time': sw.elapsedMilliseconds,
        };
      } on _AjaxTestDeadline {
        return failed(-1);
      } on TimeoutException {
        return failed(-2);
      } catch (error) {
        return failed(classify(error));
      }
    }

    onChannel('legado_ajax_test_all', (dynamic msg) async {
      final args = _args(msg);
      final urls = args.isEmpty
          ? const <dynamic>[]
          : (args[0] is List ? (args[0] as List) : <dynamic>[args[0]]);
      final timeout = _argInt(args, 1);
      // 并行测速：这个 API 天生是「一次问十几个候选域名谁最快」，串行跑
      // 十几个 1s 的探测就超过单次求值预算了。
      const int parallel = 8;
      final results = List<Map<String, dynamic>?>.filled(urls.length, null);
      var next = 0;
      Future<void> worker() async {
        while (true) {
          final index = next++;
          if (index >= urls.length) return;
          results[index] = await testAllRequest(_str(urls[index]), timeout);
        }
      }

      await Future.wait([
        for (
          var i = 0;
          i < (urls.length < parallel ? urls.length : parallel);
          i++
        )
          worker(),
      ]);
      return results.whereType<Map<String, dynamic>>().toList(growable: false);
    });

    onChannel('legado_connect', (dynamic msg) async {
      final args = _args(msg);
      return specRequest(
        _argStr(args, 0),
        _headersFrom(args.length > 1 ? args[1] : null),
        _argInt(args, 2),
      );
    });

    onChannel('legado_http_get', (dynamic msg) async {
      final args = _args(msg);
      return specRequest(
        _argStr(args, 0),
        _headersFrom(args.length > 1 ? args[1] : null),
        _argInt(args, 2),
      );
    });

    onChannel('legado_post', (dynamic msg) async {
      final args = _args(msg);
      return sendRawRequest(
        url: _argStr(args, 0),
        method: 'POST',
        body: _argStr(args, 1),
        extraHeaders: _headersFrom(args.length > 2 ? args[2] : null),
        timeoutSeconds: _argInt(args, 3),
      );
    });

    onChannel('legado_head', (dynamic msg) async {
      final args = _args(msg);
      return sendRawRequest(
        url: _argStr(args, 0),
        method: 'HEAD',
        extraHeaders: _headersFrom(args.length > 1 ? args[1] : null),
        timeoutSeconds: _argInt(args, 2),
      );
    });

    Future<LegadoWebViewResult> fetchWebView({
      required String html,
      required String rawUrl,
      required String js,
      String sourceRegex = '',
      bool interactive = false,
      String title = '',
    }) {
      final resolvedUrl = rawUrl.isEmpty
          ? binding.ctx.baseUrl
          : LegadoHttpClient.resolveUrl(binding.ctx.baseUrl, rawUrl);
      return LegadoWebViewClient.fetch(
        source: binding.ctx.source,
        url: resolvedUrl,
        html: html.isEmpty ? null : html,
        js: js.isEmpty ? null : js,
        title: title,
        sourceRegex: sourceRegex.isEmpty ? null : sourceRegex,
        headers: binding.srcHeaders,
        interactive: interactive,
        store: _store,
      );
    }

    onChannel('legado_webview', (dynamic msg) async {
      final args = _args(msg);
      final wv = await fetchWebView(
        html: _argStr(args, 0),
        rawUrl: _argStr(args, 1),
        js: _argStr(args, 2),
      );
      return wv.jsResult.isNotEmpty ? wv.jsResult : wv.html;
    });

    onChannel('legado_webview_source', (dynamic msg) async {
      final args = _args(msg);
      final wv = await fetchWebView(
        html: _argStr(args, 0),
        rawUrl: _argStr(args, 1),
        js: _argStr(args, 2),
        sourceRegex: _argStr(args, 3),
      );
      return wv.html;
    });

    onChannel('legado_webview_override', (dynamic msg) async {
      final args = _args(msg);
      // `overrideUrlRegex` decides whether the client should surface the
      // intercepted URL; sources that pass it as the `js` argument keep working.
      final regex = _argStr(args, 3).isNotEmpty
          ? _argStr(args, 3)
          : _argStr(args, 2);
      final wv = await fetchWebView(
        html: _argStr(args, 0),
        rawUrl: _argStr(args, 1),
        js: _argStr(args, 2),
        sourceRegex: regex,
      );
      return wv.overrideUrl.isNotEmpty ? wv.overrideUrl : wv.url;
    });

    onChannel('legado_start_browser', (dynamic msg) async {
      final args = _args(msg);
      final wv = await fetchWebView(
        html: _argStr(args, 2),
        rawUrl: _argStr(args, 0),
        js: '',
        interactive: true,
        title: _argStr(args, 1),
      );
      return {
        'url': wv.url,
        'code': wv.statusCode,
        'body': wv.html,
        'headers': wv.cookieHeader.isEmpty
            ? const <String, String>{}
            : {'set-cookie': wv.cookieHeader},
      };
    });

    onChannel('legado_start_browser_await', (dynamic msg) async {
      final args = _args(msg);
      final wv = await fetchWebView(
        html: _argStr(args, 3),
        rawUrl: _argStr(args, 0),
        js: '',
        interactive: true,
        title: _argStr(args, 1),
      );
      if (wv.cookieHeader.isNotEmpty) {
        await _store.replaceCookies(binding.sourceKey, wv.cookieHeader);
      }
      return {
        'url': wv.url,
        'code': wv.statusCode,
        'body': wv.html,
        'headers': wv.cookieHeader.isEmpty
            ? const <String, String>{}
            : {'set-cookie': wv.cookieHeader},
      };
    });

    onChannel('legado_verification_code', (dynamic msg) async {
      log('[getVerificationCode] 本地未集成验证码 OCR，返回空字符串：${_str(msg)}');
      return '';
    });

    onChannel('legado_show_browser', (dynamic msg) {
      final args = _args(msg);
      final url = _argStr(args, 0);
      final html = _argStr(args, 1);
      binding.ctx.onBrowserRequest?.call(url, html);
      unawaited(() async {
        final wv = await fetchWebView(
          html: html,
          rawUrl: url,
          js: _argStr(args, 2),
          interactive: true,
          title: binding.ctx.source.bookSourceName,
        );
        log('[showBrowser] ${wv.url} 加载完成 ${wv.html.length} 字符');
      }());
      return '';
    });

    // ── Files (sandboxed to the app cache directory) ───────────────────────
    onChannel('legado_file_resolve', (dynamic msg) {
      return _sandboxPath(_str(msg));
    });

    onChannel('legado_file_exists', (dynamic msg) {
      return File(_sandboxPath(_str(msg))).existsSync();
    });

    onChannel('legado_file_length', (dynamic msg) {
      final f = File(_sandboxPath(_str(msg)));
      return f.existsSync() ? f.lengthSync() : 0;
    });

    onChannel('legado_file_read_text', (dynamic msg) {
      final args = _args(msg);
      final f = File(_sandboxPath(_argStr(args, 0)));
      if (!f.existsSync()) return '';
      return _decodeBytes(f.readAsBytesSync(), _argStr(args, 1));
    });

    onChannel('legado_file_read_hex', (dynamic msg) {
      final f = File(_sandboxPath(_str(msg)));
      if (!f.existsSync()) return '';
      return _bytesToHex(f.readAsBytesSync());
    });

    onChannel('legado_file_write_text', (dynamic msg) {
      final args = _args(msg);
      final f = File(_sandboxPath(_argStr(args, 0)));
      if (f.path.isEmpty) return false;
      if (!f.parent.existsSync()) f.parent.createSync(recursive: true);
      f.writeAsStringSync(_argStr(args, 1));
      return true;
    });

    onChannel('legado_file_delete', (dynamic msg) {
      final f = File(_sandboxPath(_str(msg)));
      if (f.existsSync()) {
        f.deleteSync();
        return true;
      }
      return false;
    });

    onChannel('legado_import_script', (dynamic msg) {
      final raw = _str(msg).trim();
      if (raw.isEmpty) return '';
      final prefetched = binding.imports[raw];
      if (prefetched != null) {
        // 脚本自己也可能在顶层 `importScript()`（域探脚本 → 多线程补丁），
        // 注入时再触发一次就无限递归。同一个 key 只注入一次。
        if (!_injectedScriptKeys.add(raw)) return prefetched;
        // 预取阶段已经 `processLibrary` 过，这里不能再处理一遍（`await` 会套两层）。
        _safeInject(interpreter, raw, prefetched, binding.ctx);
        return prefetched;
      }
      if (raw.toLowerCase().startsWith('http')) {
        // 动态拼出来的地址（执行期才确定）：只能读上次落盘的缓存。
        final cached = _readCachedScript(raw);
        if (cached == null) return '';
        final patched = _patchedScript(raw, cached);
        _safeInject(interpreter, raw, patched, binding.ctx);
        return patched;
      }
      final f = File(_sandboxPath(raw));
      if (!f.existsSync()) return '';
      final patched = _patchedScript(raw, f.readAsStringSync());
      _safeInject(interpreter, raw, patched, binding.ctx);
      return patched;
    });

    Future<String> downloadToCache(String url) async {
      final resolved = LegadoHttpClient.resolveUrl(binding.ctx.baseUrl, url);
      final resp = await _http.send(
        LegadoRequestSpec(
          url: resolved,
          method: 'GET',
          headers: {
            'User-Agent': LegadoHttpClient.defaultUserAgent,
            ...binding.srcHeaders,
          },
        ),
        source: binding.ctx.source,
      );
      final digest = md5.convert(utf8.encode(resolved)).toString();
      final dot = resolved.lastIndexOf('.');
      final slash = resolved.lastIndexOf('/');
      final suffix = dot > slash && dot >= 0
          ? resolved.substring(dot).split('?').first
          : '.bin';
      final f = File(_sandboxPath('downloads/$digest$suffix'));
      if (!f.parent.existsSync()) f.parent.createSync(recursive: true);
      f.writeAsBytesSync(resp.bodyBytes);
      return f.path;
    }

    // `java.cacheFile(url[, saveTime])`：Legado 的语义是「把文本文件缓存到
    // 私有目录，返回**文件内容**」，缓存键是 `md5Encode16(url)`，`saveTime`
    // （秒，0 表示永久）。之前这里直接返回落盘路径，脚本拿它当脚本正文去
    // `eval()` 就只会得到一句语法错误。
    onChannel('legado_cache_file', (dynamic msg) async {
      final args = _args(msg);
      final url = _argStr(args, 0);
      if (url.isEmpty) return '';
      final saveTime = _argInt(args, 1);
      final resolved = LegadoHttpClient.resolveUrl(binding.ctx.baseUrl, url);
      final key = md5
          .convert(utf8.encode(resolved))
          .toString()
          .substring(8, 24);
      final cached = File(_sandboxPath('cache/$key.txt'));
      if (cached.existsSync()) {
        final ageSeconds = DateTime.now()
            .difference(cached.lastModifiedSync())
            .inSeconds;
        if (saveTime <= 0 || ageSeconds < saveTime) {
          return utf8.decode(cached.readAsBytesSync(), allowMalformed: true);
        }
      }
      final path = await downloadToCache(url);
      if (path.isEmpty) return '';
      final text = utf8.decode(
        File(path).readAsBytesSync(),
        allowMalformed: true,
      );
      try {
        if (!cached.parent.existsSync()) {
          cached.parent.createSync(recursive: true);
        }
        cached.writeAsStringSync(text);
      } catch (error) {
        log('[api] cacheFile 落盘失败：$error');
      }
      return text;
    });

    onChannel('legado_download_file', (dynamic msg) async {
      return downloadToCache(_str(msg));
    });

    // ── Parsing, variables & elements ──────────────────────────────────────
    // `java.getString(rule)` / `java.getStringList(rule)` 不传内容时，Legado
    // 用的是「当前解析内容」（规则里的 result），而不是整篇响应，否则
    // `java.getString('finished')` 这类按字段取值的写法会取不到。
    String docText() {
      // 优先级：`java.setContent` 显式设过的内容 > 当前解析结果 result >
      // 页面 content。前者是目录脚本「先抓一份新页面再解析」的用法，
      // 后者是书源 bookList 循环里「在当前元素上取字段」的用法。
      final explicit = binding.ctx.explicitContent;
      if (explicit.trim().isNotEmpty) return explicit;
      final r = binding.ctx.result;
      if (r != null) {
        final text = r is String
            ? r
            : (r is Map || r is List ? jsonEncode(r) : r.toString());
        final t = text.trim();
        if (t.isNotEmpty) {
          // result 是「纯文本字段值」（`连载中`、`开始阅读`）时不能当解析基底：
          // `class.btn-toolbar.0@tag.a@text` 在一段纯文本上必然落空。
          // Legado 的 java.getString 本来就绑在当前页面内容上，result 只是
          // 另一个可读变量（某漫画源的 wordCount JS 正是 `result` 取完再回页面查）。
          final looksLikeMarkup =
              t.contains('<') || t.startsWith('{') || t.startsWith('[');
          final page = binding.ctx.content.trim();
          if (!looksLikeMarkup && page.isNotEmpty) return page;
          return text;
        }
      }
      return binding.ctx.content;
    }

    onChannel('legado_put_var', (dynamic msg) {
      final args = _args(msg);
      final v = _argStr(args, 1);
      final k = _argStr(args, 0);
      binding.ctx.variables[k] = v;
      // Legado 里 `java.put` 落在 AnalyzeRule 的 variables 上，详情页和
      // 目录用的是同一个实例，所以 `tocUrl` 里 put 的 bookid 在
      // `chapterList` 里能 get 到。我们的详情页和目录是两个 ctx，这里
      // 按书源再存一份，让跨阶段的 put/get 也能串起来。
      _sourceVars.putIfAbsent(_sourceVarKey(binding.ctx), () => {})[k] = v;
      return v;
    });

    // `android.graphics` 的位图只活在一次求值里（解密脚本内部：解码→重排→
    // 编码），所以随求值建实例即可，不需要跨规则持有。
    final graphics = LegadoJsGraphics();

    onChannel('legado_get_var', (dynamic msg) {
      final k = _str(msg);
      if (k == 'bookName') return _str(binding.ctx.book['name']);
      if (k == 'title') {
        return binding.ctx.chapter.isNotEmpty
            ? _str(binding.ctx.chapter['title'])
            : binding.ctx.title;
      }
      return binding.ctx.variables[k] ??
          _sourceVars[_sourceVarKey(binding.ctx)]?[k] ??
          '';
    });

    onChannel('legado_set_content', (dynamic msg) {
      final args = _args(msg);
      binding.ctx.content = _argStr(args, 0);
      binding.ctx.explicitContent = binding.ctx.content;
      final url = _argStr(args, 1);
      if (url.isNotEmpty) binding.ctx.baseUrl = url;
      return true;
    });

    onChannel('legado_get_string', (dynamic msg) {
      final args = _args(msg);
      final rule = _argStr(args, 0);
      final provided = _argStr(args, 1);
      final isUrl = args.length > 2 && args[2] == true;
      final doc = provided.isNotEmpty ? provided : docText();
      return _queryString?.call(rule, doc, binding.ctx.baseUrl, isUrl) ?? '';
    });

    onChannel('legado_get_string_list', (dynamic msg) {
      final args = _args(msg);
      final rule = _argStr(args, 0);
      final provided = _argStr(args, 1);
      final isUrl = args.length > 2 && args[2] == true;
      final doc = provided.isNotEmpty ? provided : docText();
      return _queryList?.call(rule, doc, binding.ctx.baseUrl, isUrl) ??
          const [];
    });

    onChannel('legado_get_elements', (dynamic msg) {
      final args = _args(msg);
      var rule = _argStr(args, 0).trim();
      if (rule.startsWith('@@')) rule = rule.substring(2).trim();
      final provided = _argStr(args, 1);
      final doc = provided.isNotEmpty ? provided : docText();
      return _queryElements?.call(rule, doc, binding.ctx.baseUrl) ?? const [];
    });

    onChannel('legado_select_in', (dynamic msg) {
      final args = _args(msg);
      final html = _argStr(args, 0);
      final rule = _argStr(args, 1).trim();
      if (html.isEmpty || rule.isEmpty) return const <String>[];
      return _queryElements?.call(rule, html, binding.ctx.baseUrl) ??
          const <String>[];
    });

    onChannel('legado_elem_text', (dynamic msg) {
      return _htmlToText(_str(msg));
    });

    onChannel('legado_elem_attr', (dynamic msg) {
      final args = _args(msg);
      return _htmlAttr(_argStr(args, 0), _argStr(args, 1));
    });

    onChannel('legado_elem_attrs', (dynamic msg) {
      return _htmlAttrs(_str(msg));
    });

    // ── Encoding / crypto ─────────────────────────────────────────────────
    onChannel('legado_str_to_bytes', (dynamic msg) {
      final args = _args(msg);
      return _bytesToHex(_encodeCharset(_argStr(args, 0), _argStr(args, 1)));
    });

    onChannel('legado_bytes_to_str', (dynamic msg) {
      final args = _args(msg);
      final raw = _argStr(args, 0);
      final bytes = _looksHex(raw) ? _hexToBytes(raw) : utf8.encode(raw);
      return _decodeBytes(bytes, _argStr(args, 1));
    });

    onChannel('legado_base64_encode', (dynamic msg) {
      final args = _args(msg);
      return base64Encode(_encodeCharset(_argStr(args, 0), ''));
    });

    onChannel('legado_base64_decode', (dynamic msg) {
      final args = _args(msg);
      final bytes = _safeBase64Decode(_argStr(args, 0));
      if (binding.ctx.binaryBytes) {
        return latin1.decode(bytes, allowInvalid: true);
      }
      return _decodeBytes(bytes, _argStr(args, 1));
    });

    onChannel('legado_base64_decode_bytes', (dynamic msg) {
      return _bytesToHex(_safeBase64Decode(_str(msg)));
    });

    onChannel('legado_hex_decode', (dynamic msg) {
      final args = _args(msg);
      return _decodeBytes(
        _hexToBytes(_argStr(args, 0).trim()),
        _argStr(args, 1),
      );
    });

    onChannel('legado_hex_decode_bytes', (dynamic msg) {
      return _bytesToHex(_hexToBytes(_str(msg).trim()));
    });

    onChannel('legado_hex_encode', (dynamic msg) {
      return _bytesToHex(utf8.encode(_str(msg)));
    });

    // ── android.graphics：拼图类书源的 imageDecode 靠它重排图片分块 ──────
    onChannel('legado_bitmap_decode', (dynamic msg) {
      final bytes = _latin1Bytes(_str(msg));
      return graphics.decode(Uint8List.fromList(bytes));
    });

    onChannel('legado_bitmap_create', (dynamic msg) {
      final args = _args(msg);
      final width = int.tryParse(_argStr(args, 0).trim()) ?? 0;
      final height = int.tryParse(_argStr(args, 1).trim()) ?? 0;
      return graphics.create(width, height);
    });

    onChannel('legado_bitmap_size', (dynamic msg) {
      return graphics.size(_str(msg));
    });

    onChannel('legado_bitmap_release', (dynamic msg) {
      graphics.release(_str(msg));
      return true;
    });

    onChannel('legado_canvas_draw', (dynamic msg) {
      final args = _args(msg);
      final canvasId = _argStr(args, 0);
      final sourceId = _argStr(args, 1);
      List<int> rect(String raw) => [
        for (final part in raw.split(',')) int.tryParse(part.trim()) ?? 0,
      ];
      return graphics.drawBitmap(
        canvasId: canvasId,
        sourceId: sourceId,
        sourceRect: rect(_argStr(args, 2)),
        destRect: rect(_argStr(args, 3)),
      );
    });

    onChannel('legado_bitmap_compress', (dynamic msg) {
      final args = _args(msg);
      final id = _argStr(args, 0);
      final format = _argStr(args, 1).toUpperCase();
      final quality = int.tryParse(_argStr(args, 2).trim()) ?? 100;
      final bytes = graphics.compress(
        id,
        webp: format.contains('WEBP'),
        quality: quality,
      );
      if (bytes == null) return '';
      // 与图片解密通道一致：字节以 latin1 字符串回传（一个字节一个码点）。
      return latin1.decode(bytes, allowInvalid: true);
    });

    onChannel('legado_md5', (dynamic msg) {
      final args = _args(msg);
      final hex = md5.convert(_encodeCharset(_argStr(args, 0), '')).toString();
      final is16 = args.length > 1 && args[1] == true;
      return is16 ? hex.substring(8, 24) : hex;
    });

    onChannel('legado_digest_hex', (dynamic msg) {
      final args = _args(msg);
      final data = _encodeCharset(_argStr(args, 0), '');
      return _digest(_normalizeAlgorithm(_argStr(args, 1)), data).toString();
    });

    // 番茄源的 `x-argus` / `x-ladon` 签名用纯 JS 实现的 SM3：解释器算 400
    // 字节要 150ms，而每个请求要算两次，正文一章光签名就吃掉 ~300ms。SM3 没有
    // 对应的 crypto 包实现，这里用 pointycastle 的原生摘要接一条通道。
    // 番茄 `x-argus` 里的分组加密（书源的 `FQ_srk` / `FQ_sEnc`，非标准 SM4）。
    // 书源的纯 JS 版一块 16 字节要 21ms，一个签名 20 块就是 400ms；这里换成
    // 逐位对齐的原生实现，输入输出都是 latin1 承载的字节。
    onChannel('legado_fq_senc', (dynamic msg) {
      final args = _args(msg);
      final block = _argStr(args, 0);
      final keyHex = _argStr(args, 1).trim();
      final key = StringBuffer();
      for (var i = 0; i + 1 < keyHex.length; i += 2) {
        final v = int.tryParse(keyHex.substring(i, i + 2), radix: 16);
        key.writeCharCode(v ?? 0);
      }
      return LegadoFqSenc.encryptBlock(block, key.toString());
    });

    onChannel('legado_sm3_hex', (dynamic msg) {
      final text = _str(msg);
      final bytes = Uint8List(text.length);
      for (var i = 0; i < text.length; i++) {
        bytes[i] = text.codeUnitAt(i) & 0xFF;
      }
      final d = pc.SM3Digest();
      d.update(bytes, 0, bytes.length);
      final out = Uint8List(d.digestSize);
      d.doFinal(out, 0);
      return out.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    });

    onChannel('legado_digest_base64', (dynamic msg) {
      final args = _args(msg);
      final data = _encodeCharset(_argStr(args, 0), '');
      return base64Encode(
        _digest(_normalizeAlgorithm(_argStr(args, 1)), data).bytes,
      );
    });

    // ── Rhino 兼容：android.util.Base64 / javax.crypto.Cipher ─────────────
    //
    // 字节在这条通道上以 latin1 字符串承载（JS 字符串是 UTF-16，0xFF 以内的
    // 字节不会丢），解密结果按 UTF-8 还原成文本。
    // 运行期 `eval(...)`（bookSourceComment 里的 `<js>` 脚本）在 async 严格
    // 模式下不能出现 `with`，执行前先让 Dart 侧拆掉。
    onChannel('legado_prepare_eval', (dynamic msg) {
      // 书源会在运行期 `eval()` 自己拼的脚本（`bookSourceComment` 里的
      // `<js>` 域名探测、登录脚本）。Rhino 不区分 `let`/`var` 的作用域，社区
      // 脚本因此常写「脚本 A 里 `let exclude_domain_key_list = [...]`，
      // 被 A 里 `eval()` 进来的脚本 B 直接赋值」。在标准 JS 里这会让 B 撞上
      // A 的 TDZ（`Cannot access 'x' before initialization`），整条规则直接挂掉。
      // 顶层声明放宽成 `var` 后行为与 Rhino 一致。
      var code = _str(msg);
      // `eval(String(source.bookSourceComment))` 是这类源的常规写法：comment
      // 里既有给人看的说明文字（`发布页：http://…`），又有 `<js>…</js>` 脚本块。
      // 整段丢给解释器必然语法错，Legado 的语义是「只执行 `<js>` 块」。
      final blocks = _extractJsBlocks(code);
      if (blocks != null) code = blocks;
      // 续行合并：运行期脚本常是「解释器分号插入 → 下一行以 `+` 开头」的写法，
      // 不合并会 ParseError: Expected expression（注释里的域探脚本尤其常见）。
      return LegadoJsAsyncify.relaxDeclarations(
        LegadoJsAsyncify.rewriteGetBytes(
          LegadoJsAsyncify.joinContinuationLines(
            LegadoJsAsyncify.stripWithStatements(code),
          ),
        ),
        allDepths: true,
      );
    });

    onChannel('legado_base64_decode_text', (dynamic msg) {
      final raw = _str(msg);
      final bytes = _safeBase64Decode(raw);
      // 字节必须用 latin1 承载（一个字节一个码点）：用 utf8 解会把二进制
      // 变成 U+FFFD，回到 Dart 侧再 latin1.encode 就直接抛「non-latin1」。
      return latin1.decode(bytes, allowInvalid: true);
    });

    onChannel('legado_digest', (dynamic msg) {
      final args = _args(msg);
      final alg = _argStr(args, 0).toUpperCase();
      final input = latin1.encode(_argStr(args, 1));
      final Hash digest;
      switch (alg) {
        case 'SHA-1':
        case 'SHA1':
          digest = sha1;
        case 'SHA-256':
        case 'SHA256':
          digest = sha256;
        case 'SHA-512':
        case 'SHA512':
          digest = sha512;
        default:
          digest = md5;
      }
      final bytes = digest.convert(input).bytes;
      // 十六进制交给 JS 侧转 byte[]（`getInstance('MD5').digest(...)` 的用法）。
      return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    });

    onChannel('legado_hex_to_bytes', (dynamic msg) {
      final hex = _str(msg).trim();
      final out = <int>[];
      for (var i = 0; i + 1 < hex.length; i += 2) {
        final v = int.tryParse(hex.substring(i, i + 2), radix: 16);
        if (v != null) out.add(v);
      }
      return latin1.decode(out);
    });

    // 书源 jsLib 里 `new java.net.URL(u).openConnection()` 是阻塞调用，Dart
    // 没有同步 HTTP。第一次查不到就抛预取标记，宿主发完请求重跑脚本再命中。
    onChannel('legado_http_prefetch_lookup', (dynamic msg) {
      final key = _str(msg);
      final cached = _prefetchedResponses[key];
      if (cached != null) return cached;
      final route = _routeKeyOf(key);
      if (route != null) {
        final byRoute = _prefetchedByRoute[route];
        if (byRoute != null) {
          _prefetchedResponses[key] = byRoute;
          return byRoute;
        }
      }
      if (!_pendingPrefetch.contains(key)) _pendingPrefetch.add(key);
      return '';
    });

    // ── java.math.BigInteger / java.security.SecureRandom ─────────────────
    // 番茄系 jsLib 用 DH + 大数模幂解正文（`new BigInteger(256, SecureRandom)`
    // → `modPow(i, n)`），JS 侧没有大数运算也没有密码学随机，统一交给 Dart 的
    // BigInt / Random.secure。数值以十进制字符串传递，字节以 latin1 字符串传递。
    onChannel('legado_bigint', (dynamic msg) {
      final args = _args(msg);
      final op = _argStr(args, 0);
      String arg(int i) => _argStr(args, i).trim();
      BigInt parse(String text) {
        try {
          return BigInt.parse(text.isEmpty ? '0' : text);
        } catch (_) {
          final v = double.tryParse(text);
          return v == null || !v.isFinite
              ? BigInt.zero
              : BigInt.from(v.truncate());
        }
      }

      switch (op) {
        case 'str':
          final radix = int.tryParse(arg(2)) ?? 10;
          try {
            return BigInt.parse(arg(1), radix: radix).toString();
          } catch (_) {
            return '0';
          }
        case 'num':
          return parse(arg(1)).toString();
        case 'random':
          final bits = int.tryParse(arg(1)) ?? 0;
          if (bits <= 0) return '0';
          final rng = _rng;
          final count = (bits + 7) ~/ 8;
          final bytes = List<int>.generate(count, (_) => rng.nextInt(256));
          bytes[0] &= 0xFF >> (count * 8 - bits);
          bytes[0] |= 1 << (bits - count * 8 + 7);
          var v = BigInt.zero;
          for (final b in bytes) {
            v = (v << 8) | BigInt.from(b);
          }
          return v.toString();
        case 'bytes':
          final signum = int.tryParse(arg(1)) ?? 1;
          var v = BigInt.zero;
          for (final b in _latin1Bytes(arg(2))) {
            v = (v << 8) | BigInt.from(b);
          }
          return (signum < 0 ? -v : v).toString();
        case 'modpow':
          final mod = parse(arg(3));
          if (mod == BigInt.zero) return '0';
          return parse(arg(1)).modPow(parse(arg(2)), mod).toString();
        case 'add':
          return (parse(arg(1)) + parse(arg(2))).toString();
        case 'subtract':
          return (parse(arg(1)) - parse(arg(2))).toString();
        case 'multiply':
          return (parse(arg(1)) * parse(arg(2))).toString();
        case 'divide':
          final d = parse(arg(2));
          return d == BigInt.zero ? '0' : (parse(arg(1)) ~/ d).toString();
        case 'mod':
          final d = parse(arg(2));
          return d == BigInt.zero ? '0' : (parse(arg(1)) % d).toString();
        case 'negate':
          return (-parse(arg(1))).toString();
        case 'bitLength':
          return parse(arg(1)).bitLength.toString();
        case 'signum':
          return parse(arg(1)).sign.toString();
        case 'cmp':
          return parse(arg(1)).compareTo(parse(arg(2))).toString();
        case 'toRadix':
          final radix = int.tryParse(arg(2)) ?? 10;
          if (radix < 2 || radix > 36) return '0';
          return parse(arg(1)).toRadixString(radix);
        case 'toBytes':
          return latin1.decode(
            _bigIntToBytes(parse(arg(1))),
            allowInvalid: true,
          );
        default:
          return '0';
      }
    });

    onChannel('legado_random_bytes', (dynamic msg) {
      final args = _args(msg);
      final n = int.tryParse(_argStr(args, 0).trim()) ?? 0;
      if (n <= 0) return '';
      final rng = _rng;
      return latin1.decode(
        List<int>.generate(n, (_) => rng.nextInt(256)),
        allowInvalid: true,
      );
    });

    // 字节（latin1 承载）按指定 charset 解码成文本：`new String(bytes,'UTF-8')`。
    onChannel('legado_decode_bytes', (dynamic msg) {
      final args = _args(msg);
      return _decodeBytes(_latin1Bytes(_argStr(args, 0)), _argStr(args, 1));
    });

    onChannel('legado_string_to_bytes', (dynamic msg) {
      final args = _args(msg);
      final text = _str(args.isEmpty ? null : args.first);
      final charset = args.length > 1 ? _argStr(args, 1).toLowerCase() : '';
      // Java 的 `String.getBytes()` 默认 UTF-8；显式指定 ISO-8859-1 / Latin-1
      // 时是一字符一字节。加密类书源（TTEncrypt 等）靠这条路径把二进制串
      // 变成字节，按 UTF-8 处理会让长度翻倍、密钥位移，密文直接算错。
      if (charset.contains('8859') || charset.contains('latin')) {
        final buf = BytesBuilder(copy: false);
        for (final unit in text.codeUnits) {
          // Java 的 ISO-8859-1 编码器把不可表示的字符写成 '?'。
          buf.addByte(unit <= 0xFF ? unit : 0x3F);
        }
        return latin1.decode(buf.takeBytes(), allowInvalid: true);
      }
      return latin1.decode(utf8.encode(text), allowInvalid: true);
    });

    onChannel('legado_base64_encode_text', (dynamic msg) {
      final text = _str(msg);
      return base64Encode(latin1.encode(text));
    });

    onChannel('legado_cipher_text', (dynamic msg) {
      final args = _args(msg);
      return _runJavaCipher(
        mode: _argInt(args, 0),
        transformation: _argStr(args, 1),
        keyText: _argStr(args, 2),
        ivText: _argStr(args, 3),
        inputText: _argStr(args, 4),
        // 图片解密场景下 doFinal 返回的是二进制（ByteArray），必须按字节
        // 原样回传；按 UTF-8 解码会把每个非 ASCII 字节替换成 U+FFFD，图片
        // 直接报废。
        binary: binding.ctx.binaryBytes,
      );
    });

    onChannel('legado_hmac_hex', (dynamic msg) {
      final args = _args(msg);
      return _hmacHex(_argStr(args, 0), _argStr(args, 1), _argStr(args, 2));
    });

    onChannel('legado_hmac_base64', (dynamic msg) {
      final args = _args(msg);
      return base64Encode(
        _hmacBytes(_argStr(args, 0), _argStr(args, 1), _argStr(args, 2)),
      );
    });

    onChannel('legado_symmetric_crypto', (dynamic msg) {
      final args = _args(msg);
      return _runSymmetricCryptoBytes(
        op: _argStr(args, 0),
        transformation: _argStr(args, 1),
        keyBytes: Uint8List.fromList(utf8.encode(_argStr(args, 2))),
        ivBytes: Uint8List.fromList(utf8.encode(_argStr(args, 3))),
        input: _argStr(args, 4),
        binary: binding.ctx.binaryBytes,
      );
    });

    onChannel('legado_symmetric_crypto_args', (dynamic msg) {
      final args = _args(msg);
      final transformation =
          '${_argStr(args, 1)}/${_argStr(args, 2)}/${_argStr(args, 3)}';
      return _runSymmetricCryptoBytes(
        op: _argStr(args, 0),
        transformation: transformation,
        keyBytes: _safeBase64Decode(_argStr(args, 6)),
        ivBytes: _safeBase64Decode(_argStr(args, 7)),
        input: _argStr(args, 5),
        binary: binding.ctx.binaryBytes,
      );
    });

    // ── Asymmetric crypto & signature (java.createAsymmetricCrypto/Sign) ──
    onChannel('legado_rsa_new', (dynamic msg) {
      return LegadoAsymmetricCrypto.create(_str(msg));
    });

    onChannel('legado_rsa_set_key', (dynamic msg) {
      final args = _args(msg);
      final error = LegadoAsymmetricCrypto.setKey(
        _argStr(args, 0),
        _argStr(args, 1).isEmpty ? 'public' : _argStr(args, 1),
        _argStr(args, 2),
      );
      if (error != null) {
        throw FormatException('设置 RSA 密钥失败：$error');
      }
      return true;
    });

    onChannel('legado_rsa_op', (dynamic msg) {
      final args = _args(msg);
      return LegadoAsymmetricCrypto.crypto(
        _argStr(args, 0),
        _argStr(args, 1),
        _argStr(args, 2),
        usePublicKey: args.length > 3 ? args[3] != false : true,
      );
    });

    onChannel('legado_sign_new', (dynamic msg) {
      return LegadoAsymmetricCrypto.create(_str(msg));
    });

    onChannel('legado_sign_set_key', (dynamic msg) {
      final args = _args(msg);
      final error = LegadoAsymmetricCrypto.setKey(
        _argStr(args, 0),
        _argStr(args, 1).isEmpty ? 'public' : _argStr(args, 1),
        _argStr(args, 2),
      );
      if (error != null) {
        throw FormatException('设置签名密钥失败：$error');
      }
      return true;
    });

    onChannel('legado_sign_op', (dynamic msg) {
      final args = _args(msg);
      return LegadoAsymmetricCrypto.sign(
        _argStr(args, 0),
        _argStr(args, 1),
        _argStr(args, 2),
        signature: _argStr(args, 3),
      );
    });

    onChannel('legado_encode_uri', (dynamic msg) {
      final args = _args(msg);
      return LegadoHttpClient.encodeQueryComponent(
        _argStr(args, 0),
        charsetName: _argStr(args, 1),
      );
    });

    onChannel('legado_time_format', (dynamic msg) {
      final args = _args(msg);
      final ts = _argInt(args, 0);
      final custom = _argStr(args, 1);
      final tzShift = _argInt(args, 2);
      final dt = DateTime.fromMillisecondsSinceEpoch(
        ts,
        isUtc: tzShift != 0,
      ).add(Duration(minutes: tzShift));
      if (custom.isNotEmpty) return _formatDateTime(dt, custom);
      String p2(int n) => n.toString().padLeft(2, '0');
      return '${dt.year}-${p2(dt.month)}-${p2(dt.day)} '
          '${p2(dt.hour)}:${p2(dt.minute)}:${p2(dt.second)}';
    });

    onChannel('legado_html_format', (dynamic msg) {
      // Legado re-formats the document with Jsoup; without Jsoup the markup is
      // returned unchanged, which is enough for rules that only re-read it.
      return _str(msg);
    });

    onChannel('legado_t2s', (dynamic msg) {
      return chineseConverter('t2s', _str(msg));
    });

    onChannel('legado_s2t', (dynamic msg) {
      return chineseConverter('s2t', _str(msg));
    });

    onChannel('legado_to_num_chapter', (dynamic msg) {
      return _toNumChapter(_str(msg));
    });

    onChannel('legado_to_url', (dynamic msg) {
      final args = _args(msg);
      return _parseUrl(_argStr(args, 0), _argStr(args, 1), binding.ctx.baseUrl);
    });

    onChannel('legado_random_uuid', (dynamic _) => _uuid());

    onChannel(
      'legado_now_ms',
      (dynamic _) => DateTime.now().millisecondsSinceEpoch,
    );

    // ── java.util.zip：`GZIPOutputStream` / `GZIPInputStream` ───────────────
    // 番茄系 jsLib 的请求体要 gzip 后再发（`FQ_gz`），响应也要 gunzip（
    // `FQ_readResp` 看到 `Content-Encoding: gzip` 就套一层）。缺这两个类时
    // 详情页直接抛 `Cannot read properties of undefined (reading 'GZIPOutputStream')`。
    // 字节仍按 latin1 约定承载（一个字节一个码点）。
    onChannel('legado_gzip', (dynamic msg) {
      final args = _args(msg);
      final mode = _argStr(args, 0);
      final bytes = _latin1Bytes(_argStr(args, 1));
      try {
        final out = mode == 'd' ? gzip.decode(bytes) : gzip.encode(bytes);
        return latin1.decode(out, allowInvalid: true);
      } catch (_) {
        return mode == 'd' ? '' : '';
      }
    });

    onChannel('legado_android_id', (dynamic _) {
      return _store.deviceId;
    });

    onChannel('legado_webview_ua', (dynamic _) {
      return LegadoHttpClient.defaultUserAgent;
    });

    onChannel('legado_log', (dynamic msg) {
      final line = _str(msg);
      log(line);
      return line;
    });

    onChannel('legado_toast', (dynamic msg) {
      // `java.toast(msg, isLong)` 是双参调用，桥接后是 List，不能整体 _str。
      final args = _args(msg);
      final text = _argStr(args, 0);
      log('[toast] $text');
      binding.ctx.onToast?.call(text);
      return text;
    });

    onChannel('legado_copy_text', (dynamic msg) {
      final text = _str(msg);
      unawaited(Clipboard.setData(ClipboardData(text: text)));
      return true;
    });

    onChannel('legado_open_url', (dynamic msg) {
      final url = _str(msg);
      unawaited(() async {
        try {
          await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication);
        } catch (e) {
          log('[openUrl] $url 打开失败：$e');
        }
      }());
      return true;
    });

    onChannel('legado_get_cookie', (dynamic msg) {
      final args = _args(msg);
      final key = args.length > 1 && args[1] != null ? _argStr(args, 1) : null;
      return _store.getCookieHeaderSync(binding.sourceKey, key: key);
    });

    onChannel('legado_get_read_config', (dynamic _) {
      return '{"theme":0,"fontSize":18,"lineSpacing":1.5}';
    });

    onChannel('legado_get_read_config_map', (dynamic _) {
      return {'theme': 0, 'fontSize': 18, 'lineSpacing': 1.5};
    });

    onChannel('legado_get_theme_mode', (dynamic _) => 'auto');

    onChannel('legado_get_theme_config', (dynamic _) {
      return '{"background":"@color/background"}';
    });

    onChannel('legado_get_theme_config_map', (dynamic _) {
      return {'background': '@color/background'};
    });

    onChannel('legado_unsupported', (dynamic msg) {
      final name = _str(msg);
      log('[unsupported] java.$name 在当前客户端尚未实现');
      return '';
    });

    // ── Cookie & cache ─────────────────────────────────────────────────────
    onChannel('legado_cookie_get', (dynamic msg) {
      final args = _args(msg);
      final key = args.length > 1 && args[1] != null ? _argStr(args, 1) : null;
      final value = _store.getCookieHeaderSync(binding.sourceKey, key: key);
      if (value.isNotEmpty || key == null || key.isEmpty) return value;
      // CSRF token 是「客户端随机数 + 服务端比对 cookie 与参数是否一致」的
      // 那一类 cookie（起点 `_csrfToken` 就是）。书源只想在 URL 里带上它，
      // 但没访问过站点时 jar 里没有 → 请求一律 `{"code":1,"msg":"失败"}`。
      // 这里补一个随机值并写回 jar，下一次同名请求复用同一个值。
      if (!_isCsrfKey(key)) return value;
      final token = _uuid4();
      _store.setCookieSync(binding.sourceKey, '$key=$token');
      return token;
    });

    onChannel('legado_cookie_set', (dynamic msg) {
      final args = _args(msg);
      _store.setCookieSync(binding.sourceKey, _argStr(args, 1));
      return true;
    });

    onChannel('legado_cookie_replace', (dynamic msg) {
      final args = _args(msg);
      _store.replaceCookiesSync(binding.sourceKey, _argStr(args, 1));
      return true;
    });

    onChannel('legado_cookie_remove', (dynamic msg) {
      _store.removeCookiesSync(binding.sourceKey);
      return true;
    });

    onChannel('legado_cookie_header', (dynamic _) {
      return _store.getCookieHeaderSync(binding.sourceKey);
    });

    onChannel('legado_cache_get', (dynamic msg) {
      final k = '$binding.sourceKey::${_str(msg)}';
      final entry = _memCache[k];
      if (entry == null) return null;
      if (entry.expiresAtMs != null &&
          DateTime.now().millisecondsSinceEpoch > entry.expiresAtMs!) {
        _memCache.remove(k);
        return null;
      }
      return entry.value;
    });

    onChannel('legado_cache_put', (dynamic msg) {
      final args = _args(msg);
      final ttlSec = _argInt(args, 2);
      _memCache['$binding.sourceKey::${_argStr(args, 0)}'] = (
        value: _argStr(args, 1),
        expiresAtMs: ttlSec > 0
            ? DateTime.now().millisecondsSinceEpoch + ttlSec * 1000
            : null,
      );
      return true;
    });

    onChannel('legado_cache_delete', (dynamic msg) {
      _memCache.remove('$binding.sourceKey::${_str(msg)}');
      return true;
    });

    // ── Source (BaseSource) ────────────────────────────────────────────────
    onChannel('legado_source_op', (dynamic msg) {
      final args = _args(msg);
      final op = _argStr(args, 0);
      switch (op) {
        // Legado 的 `BaseSource.getKey()` 就是 `bookSourceUrl`（书源里常见
        // `` `${source.key}/discover.php` `` 这种拼地址的写法）。
        case 'getKey':
          return binding.ctx.source.bookSourceUrl;
        case 'getTag':
          return binding.sourceKey;
        case 'getName':
          return binding.ctx.source.bookSourceName;
        // 腾讯漫画这类源的 `decrypt` / `get_url_with_post` 全写在
        // `bookSourceComment` 的 `<js>` 块里，靠官方 `eval_comment_self_js_code.js`
        // 从 `source.bookSourceComment` 取出来再 eval。没有这个字段，脚本里
        // 的 encrypt/签名函数全是 undefined。
        case 'getComment':
          // comment 里的 `<js>` 会由官方 eval_comment 脚本再 `eval()` 一次，
          // 而运行期 eval 绕不过严格模式：`with (javaImport) {...}` 直接报
          // SyntaxError。这里先把 `with` 拆掉再交给脚本（宿主已把
          // SecretKeySpec / Cipher / Base64 挂到全局，语义不变）。
          //
          // 再把顶层 `let`/`const` 放宽成 `var`：域名探测脚本普遍是「评论里的
          // `<js>` 写 `let exclude_domain_key_list = [...]`，里面 `eval()` 进来
          // 的探测脚本再给同名变量赋值」。Rhino 不分作用域，标准 JS 下这个
          // 赋值会撞上 `let` 的 TDZ（Cannot access 'x' before initialization），
          // 发现和搜索就都没有数据了。
          return LegadoJsAsyncify.relaxDeclarations(
            LegadoJsAsyncify.rewriteGetBytes(
              LegadoJsAsyncify.stripWithStatements(
                binding.ctx.source.bookSourceComment,
              ),
            ),
            allDepths: true,
          );
        // 书源脚本普遍直接读规则对象：目录清洗脚本用
        // `java.getString(source.ruleContent.content)` 判断某章正文是否为空
        // （示例源B的 `skip_chapter_html.js` 就是），段评脚本用
        // `source.ruleReview.*`。Legado 的 `source.ruleXxx` 是规则对象本身，
        // 不导出就只有 `undefined`，脚本里一句 `source.ruleContent.content`
        // 就抛错、整段目录被吞成 1 章。
        case 'getRuleJson':
          try {
            final json = binding.ctx.source.toJson();
            return jsonEncode(<String, dynamic>{
              'ruleExplore': json['ruleExplore'] ?? const {},
              'ruleSearch': json['ruleSearch'] ?? const {},
              'ruleBookInfo': json['ruleBookInfo'] ?? const {},
              'ruleToc': json['ruleToc'] ?? const {},
              'ruleContent': json['ruleContent'] ?? const {},
              'ruleReview': json['ruleReview'] ?? const {},
            });
          } catch (_) {
            return '{}';
          }
        case 'getType':
          return binding.ctx.source.bookSourceType;
        case 'getGroup':
          return binding.ctx.source.bookSourceGroup;
        case 'getLoginJs':
          return stripJsPrefix(binding.ctx.source.loginUrl);
        case 'login':
          unawaited(_runSourceLogin(binding.ctx));
          return true;
        case 'getHeaderMap':
          final headers = <String, String>{...binding.srcHeaders};
          if (args.length > 1 && args[1] == true) {
            headers.addAll(
              LegadoHttpClient.parseHeaderString(
                _store.getLoginHeaderSync(binding.sourceKey),
              ),
            );
          }
          return headers;
        case 'getVariable':
          return _store.getSourceVariableSync(binding.sourceKey);
        case 'setVariable':
          final v = _argStr(args, 1);
          _store.setSourceVariableSync(binding.sourceKey, v);
          return v;
        case 'getLoginHeader':
          return _store.getLoginHeaderSync(binding.sourceKey);
        case 'getLoginHeaderMap':
          return LegadoHttpClient.parseHeaderString(
            _store.getLoginHeaderSync(binding.sourceKey),
          );
        case 'putLoginHeader':
          final raw = _argStr(args, 1);
          _store.putLoginHeaderSync(binding.sourceKey, raw);
          final cookie = _loginHeaderCookie(raw);
          if (cookie.isNotEmpty) {
            _store.replaceCookiesSync(binding.sourceKey, cookie);
          }
          return true;
        case 'removeLoginHeader':
          _store.putLoginHeaderSync(binding.sourceKey, '');
          _store.removeCookiesSync(binding.sourceKey);
          return true;
        case 'getLoginInfo':
          return _store.getLoginInfoSync(binding.sourceKey);
        case 'getLoginInfoMap':
          return _store.getLoginInfoMapSync(binding.sourceKey);
        case 'putLoginInfo':
          return _store.putLoginInfoSync(binding.sourceKey, _argStr(args, 1));
        case 'removeLoginInfo':
          _store.removeLoginInfoSync(binding.sourceKey);
          return true;
        case 'put':
          final value = _argStr(args, 2);
          final key = _argStr(args, 1);
          binding.ctx.sourceVariables[key] = value;
          // Legado 的 `source.put` 是持久化的书源变量（登录状态、发现页模式、
          // androidId、hostIndex 都靠它跨规则传递），不能只留在本次执行的上下文里。
          _store.putSourceValueSync(binding.sourceKey, key, value);
          return value;
        case 'get':
          return binding.ctx.sourceVariables[_argStr(args, 1)] ??
              _store.getSourceValuesSync(binding.sourceKey)[_argStr(args, 1)] ??
              '';
        case 'evalJS':
          _evalSourceInline(binding.ctx, _argStr(args, 1));
          return '';
        case 'putConcurrent':
          return true;
        default:
          return '';
      }
    });

    // ── Book / chapter ─────────────────────────────────────────────────────
    onChannel('legado_book_op', (dynamic msg) {
      final args = _args(msg);
      final op = _argStr(args, 0);
      switch (op) {
        case 'get':
          final field = _argStr(args, 1);
          if (field == 'origin') return binding.sourceKey;
          if (field == 'originName') return binding.ctx.source.bookSourceName;
          if (field == 'variable' && binding.ctx.bookVariables.isNotEmpty) {
            return jsonEncode(binding.ctx.bookVariables);
          }
          return binding.ctx.book[field] ?? '';
        case 'set':
          binding.ctx.book[_argStr(args, 1)] = _argStr(args, 2);
          return true;
        case 'putVar':
          final value = _argStr(args, 2);
          binding.ctx.bookVariables[_argStr(args, 1)] = value;
          _flushVariables(binding.ctx);
          return value;
        case 'getVar':
          return binding.ctx.bookVariables[_argStr(args, 1)] ?? '';
        default:
          return '';
      }
    });

    onChannel('legado_chapter_op', (dynamic msg) {
      final args = _args(msg);
      final op = _argStr(args, 0);
      switch (op) {
        case 'get':
          final field = _argStr(args, 1);
          if (field == 'baseUrl' && binding.ctx.chapter[field] == null) {
            return binding.ctx.baseUrl;
          }
          if (field == 'bookUrl' && binding.ctx.chapter[field] == null) {
            return _str(binding.ctx.book['bookUrl']);
          }
          if (field == 'variable' && binding.ctx.chapterVariables.isNotEmpty) {
            return jsonEncode(binding.ctx.chapterVariables);
          }
          return binding.ctx.chapter[field] ?? '';
        case 'set':
          binding.ctx.chapter[_argStr(args, 1)] = _argStr(args, 2);
          return true;
        case 'putVar':
          final value = _argStr(args, 2);
          binding.ctx.chapterVariables[_argStr(args, 1)] = value;
          return value;
        case 'getVar':
          return binding.ctx.chapterVariables[_argStr(args, 1)] ?? '';
        default:
          return '';
      }
    });

    // ── Login UI hooks ─────────────────────────────────────────────────────
    onChannel('legado_login_up_data', (dynamic msg) {
      if (msg is Map) {
        binding.ctx.onLoginData?.call({
          for (final e in msg.entries) e.key.toString(): e.value,
        });
      }
      return true;
    });

    onChannel('legado_login_re_view', (dynamic msg) {
      binding.ctx.onReLoginView?.call(msg == true);
      return true;
    });
  }

  /// `source.login()` — runs the `login()` function declared in `loginUrl`.
  Future<dynamic> _runSourceLogin(LegadoJsContext ctx) {
    final loginJs = stripJsPrefix(ctx.source.loginUrl);
    if (loginJs.trim().isEmpty) return Future.value(false);
    return eval(
      '$loginJs\n'
      'if (typeof login == "function") { login.apply(this); } '
      'else { throw "Function login not implements!!!"; }',
      ctx,
    );
  }

  /// `source.evalJS()` — evaluated asynchronously in the source session; the
  /// return value is not observable from synchronous JS, matching the legacy
  /// limitation they hit with `source.evalJS`.
  void _evalSourceInline(LegadoJsContext ctx, String code) {
    if (code.trim().isEmpty) return;
    unawaited(eval(code, ctx));
  }

  static String stripJsPrefix(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    final lower = trimmed.toLowerCase();
    if (lower.startsWith('@js:')) return trimmed.substring(4);
    if (lower.startsWith('<js>')) {
      final end = lower.lastIndexOf('</js>');
      if (end > 4) return trimmed.substring(4, end);
      final lastLt = lower.lastIndexOf('<');
      if (lastLt > 4) return trimmed.substring(4, lastLt);
      return trimmed.substring(4);
    }
    return trimmed;
  }

  static String _loginHeaderCookie(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        for (final e in decoded.entries) {
          if (e.key.toString().toLowerCase() == 'cookie') {
            return _str(e.value);
          }
        }
      }
    } catch (_) {}
    return '';
  }

  // ── Charset / crypto helpers ─────────────────────────────────────────────

  static bool _isGbk(String charset) {
    final c = charset.toLowerCase().replaceAll('-', '').replaceAll('_', '');
    return c == 'gbk' || c == 'gb2312' || c == 'gb18030';
  }

  static Uint8List _encodeCharset(String text, String charset) {
    if (_isGbk(charset)) {
      try {
        return Uint8List.fromList(gbk.encode(text));
      } catch (_) {}
    }
    return Uint8List.fromList(utf8.encode(text));
  }

  static String _decodeBytes(List<int> bytes, String charset) {
    final cs = charset.toLowerCase();
    if (cs.contains('8859') || cs.contains('latin1')) {
      return latin1.decode(bytes, allowInvalid: true);
    }
    if (_isGbk(charset)) {
      try {
        return gbk.decode(bytes);
      } catch (_) {}
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  static Uint8List _safeBase64Decode(String raw) {
    final cleaned = raw
        .replaceAll(RegExp(r'\s+'), '')
        .replaceAll('-', '+')
        .replaceAll('_', '/');
    if (cleaned.isEmpty) return Uint8List(0);
    final padded = cleaned.padRight((cleaned.length + 3) ~/ 4 * 4, '=');
    try {
      return base64Decode(padded);
    } catch (_) {
      return Uint8List(0);
    }
  }

  static bool _looksHex(String s) {
    final t = s.trim();
    if (t.isEmpty || t.length.isOdd) return false;
    return RegExp(r'^[0-9a-fA-F]+$').hasMatch(t);
  }

  static String _normalizeAlgorithm(String alg) {
    return alg
        .toLowerCase()
        .replaceAll('-', '')
        .replaceAll('_', '')
        .replaceAll('hmac', '')
        .trim();
  }

  static Digest _digest(String alg, List<int> data) {
    switch (alg) {
      case 'md5':
        return md5.convert(data);
      case 'sha1':
        return sha1.convert(data);
      case 'sha224':
        return sha224.convert(data);
      case 'sha384':
        return sha384.convert(data);
      case 'sha512':
      case 'sha512256':
        return sha512.convert(data);
      default:
        return sha256.convert(data);
    }
  }

  static Hash _hmacAlgorithm(String alg) {
    switch (_normalizeAlgorithm(alg)) {
      case 'md5':
        return md5;
      case 'sha1':
        return sha1;
      case 'sha512':
        return sha512;
      case 'sha384':
        return sha384;
      default:
        return sha256;
    }
  }

  static String _hmacHex(String data, String alg, String key) {
    return Hmac(
      _hmacAlgorithm(alg),
      _encodeCharset(key, ''),
    ).convert(_encodeCharset(data, '')).toString();
  }

  static List<int> _hmacBytes(String data, String alg, String key) {
    return Hmac(
      _hmacAlgorithm(alg),
      _encodeCharset(key, ''),
    ).convert(_encodeCharset(data, '')).bytes;
  }

  static String _formatDateTime(DateTime dt, String pattern) {
    String p2(int n) => n.toString().padLeft(2, '0');
    var out = pattern;
    out = out.replaceAll('yyyy', dt.year.toString());
    out = out.replaceAll('MM', p2(dt.month));
    out = out.replaceAll('dd', p2(dt.day));
    out = out.replaceAll('HH', p2(dt.hour));
    out = out.replaceAll('mm', p2(dt.minute));
    out = out.replaceAll('ss', p2(dt.second));
    out = out.replaceAll('M', dt.month.toString());
    out = out.replaceAll('d', dt.day.toString());
    out = out.replaceAll('H', dt.hour.toString());
    out = out.replaceAll('m', dt.minute.toString());
    out = out.replaceAll('s', dt.second.toString());
    return out;
  }

  static const _cnDigits = <String, int>{
    '零': 0,
    '〇': 0,
    '一': 1,
    '二': 2,
    '两': 2,
    '三': 3,
    '四': 4,
    '五': 5,
    '六': 6,
    '七': 7,
    '八': 8,
    '九': 9,
  };

  static String _toNumChapter(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return '';
    if (RegExp(r'^\d+$').hasMatch(text)) return text;
    var total = 0;
    var section = 0;
    var number = 0;
    var found = false;
    for (final ch in text.split('')) {
      final digit = _cnDigits[ch];
      if (digit != null) {
        number = digit;
        found = true;
        continue;
      }
      if (ch == '十') {
        section += (number == 0 ? 1 : number) * 10;
        number = 0;
        found = true;
      } else if (ch == '百') {
        section += (number == 0 ? 1 : number) * 100;
        number = 0;
        found = true;
      } else if (ch == '千') {
        section += (number == 0 ? 1 : number) * 1000;
        number = 0;
        found = true;
      } else if (ch == '万') {
        total += (section + number) * 10000;
        section = 0;
        number = 0;
        found = true;
      } else if (found) {
        break;
      }
    }
    if (!found) return text;
    return (total + section + number).toString();
  }

  static Map<String, dynamic> _parseUrl(
    String raw,
    String base,
    String fallbackBase,
  ) {
    Uri? uri;
    try {
      final resolvedBase = base.isNotEmpty ? base : fallbackBase;
      uri = resolvedBase.isNotEmpty
          ? Uri.parse(resolvedBase).resolve(raw)
          : Uri.parse(raw);
    } catch (_) {
      uri = null;
    }
    if (uri == null) {
      return <String, dynamic>{
        'protocol': '',
        'host': '',
        'origin': '',
        'pathname': '',
        'searchParams': <String, String>{},
        'href': raw,
      };
    }
    final origin = uri.hasPort
        ? '${uri.scheme}://${uri.host}:${uri.port}'
        : '${uri.scheme}://${uri.host}';
    return <String, dynamic>{
      'protocol': uri.scheme,
      'host': uri.host,
      'origin': origin,
      'pathname': uri.path,
      'searchParams': uri.queryParameters,
      'href': uri.toString(),
    };
  }

  static String _uuid() {
    final rng = Random.secure();
    final bytes = List<int>.generate(16, (_) => rng.nextInt(256));
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    final hex = _bytesToHex(bytes);
    return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
  }

  static Uint8List _hexToBytes(String hex) {
    final cleaned = hex.replaceAll(RegExp(r'[^0-9a-fA-F]'), '');
    final normalized = cleaned.length.isOdd ? '0$cleaned' : cleaned;
    final out = Uint8List(normalized.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(normalized.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }

  static String _bytesToHex(List<int> bytes) {
    final sb = StringBuffer();
    for (final b in bytes) {
      sb.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }

  static String _htmlToText(String html) {
    return html
        .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'</p>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'</div>', caseSensitive: false), '\n')
        .replaceAll(RegExp(r'<[^>]+>'), '')
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .trim();
  }

  static String _htmlAttr(String html, String name) {
    if (name.isEmpty) return '';
    final pattern = RegExp(
      '\\b${RegExp.escape(name)}\\s*=\\s*("([^"]*)"|\'([^\']*)\'|([^\\s>]+))',
      caseSensitive: false,
    );
    final m = pattern.firstMatch(html);
    if (m == null) return '';
    return m.group(2) ?? m.group(3) ?? m.group(4) ?? '';
  }

  static Map<String, String> _htmlAttrs(String html) {
    final out = <String, String>{};
    final tagMatch = RegExp(r'<[a-zA-Z][^>]*>').firstMatch(html);
    if (tagMatch == null) return out;
    final attrRe = RegExp(
      '([a-zA-Z_:][-a-zA-Z0-9_:.]*)\\s*=\\s*("([^"]*)"|\'([^\']*)\'|([^\\s>]+))',
    );
    for (final m in attrRe.allMatches(tagMatch.group(0)!)) {
      final key = m.group(1);
      if (key == null) continue;
      out[key] = m.group(3) ?? m.group(4) ?? m.group(5) ?? '';
    }
    return out;
  }

  /// Wired by the app layer so `java.t2s` / `java.s2t` reuse the bundled
  /// dictionaries shipped in `assets/reader/chinese`.
  static String Function(String channel, String text) chineseConverter =
      (channel, text) => text;

  // ── Symmetric crypto ─────────────────────────────────────────────────────

  /// `javax.crypto.Cipher` 的 Java 语义：`mode` 1 加密 / 2 解密，
  /// transformation 形如 `DESede/ECB/PKCS5Padding`，输入输出都是「字节串」。
  static String _runJavaCipher({
    required int mode,
    required String transformation,
    required String keyText,
    required String ivText,
    required String inputText,
    bool binary = false,
  }) {
    final parts = transformation.trim().toUpperCase().split('/');
    final algorithm = parts.isNotEmpty && parts[0].isNotEmpty
        ? parts[0]
        : 'AES';
    final cipherMode = parts.length > 1 && parts[1].isNotEmpty
        ? parts[1]
        : 'ECB';
    final padding = parts.length > 2 && parts[2].isNotEmpty
        ? parts[2]
        : 'PKCS5PADDING';
    final encrypt = mode == 1;
    final noPadding = padding.contains('NOPADDING');

    final engine = _blockCipherFor(algorithm);
    if (engine == null) return '';

    var keyBytes = Uint8List.fromList(latin1.encode(keyText));
    // DES 用 3DES + 重复密钥等价实现；DESede 的密钥长度按算法要求补齐。
    if (algorithm == 'DES') {
      final k = Uint8List(8);
      for (var i = 0; i < 8 && i < keyBytes.length; i++) {
        k[i] = keyBytes[i];
      }
      keyBytes = Uint8List.fromList([...k, ...k, ...k]);
    } else if (algorithm == 'DESEDE' || algorithm == '3DES') {
      if (keyBytes.length == 16) {
        keyBytes = Uint8List.fromList([...keyBytes, ...keyBytes.sublist(0, 8)]);
      } else if (keyBytes.length != 24) {
        final k = Uint8List(24);
        for (var i = 0; i < 24 && i < keyBytes.length; i++) {
          k[i] = keyBytes[i];
        }
        keyBytes = k;
      }
    }

    final blockSize = engine.blockSize;
    final ivBytes = Uint8List(blockSize);
    final rawIv = latin1.encode(ivText);
    for (var i = 0; i < blockSize && i < rawIv.length; i++) {
      ivBytes[i] = rawIv[i];
    }

    pc.BlockCipher cipher;
    switch (cipherMode) {
      case 'CBC':
        cipher = pc.CBCBlockCipher(engine);
        break;
      case 'CFB':
        cipher = pc.CFBBlockCipher(engine, blockSize);
        break;
      case 'OFB':
        cipher = pc.OFBBlockCipher(engine, blockSize);
        break;
      default:
        cipher = pc.ECBBlockCipher(engine);
        break;
    }

    final usesIv = cipherMode != 'ECB';
    final params = usesIv
        ? pc.ParametersWithIV<pc.KeyParameter>(
            pc.KeyParameter(keyBytes),
            ivBytes,
          )
        : pc.KeyParameter(keyBytes);

    try {
      final input = Uint8List.fromList(latin1.encode(inputText));
      if (encrypt) {
        if (noPadding) {
          cipher.init(true, params);
          final out = _processBlocks(cipher, input, blockSize, true);
          return latin1.decode(out);
        }
        final padded = pc.PaddedBlockCipherImpl(pc.PKCS7Padding(), cipher);
        padded.init(
          true,
          pc.PaddedBlockCipherParameters<
            pc.CipherParameters,
            pc.CipherParameters
          >(params, null),
        );
        final out = padded.process(input);
        return latin1.decode(out);
      }
      if (noPadding) {
        cipher.init(false, params);
        final out = _processBlocks(cipher, input, blockSize, false);
        return binary
            ? latin1.decode(out)
            : utf8.decode(out, allowMalformed: true);
      }
      final padded = pc.PaddedBlockCipherImpl(pc.PKCS7Padding(), cipher);
      padded.init(
        false,
        pc.PaddedBlockCipherParameters<
          pc.CipherParameters,
          pc.CipherParameters
        >(params, null),
      );
      final out = padded.process(input);
      if (binary) return latin1.decode(out);
      // Java 的 `new String(byte[])` 按 UTF-8 解码，书源拿到的就是这段 JSON。
      return utf8.decode(out, allowMalformed: true);
    } catch (error) {
      debugTap?.call('[cipher] $transformation 失败：$error');
      return '';
    }
  }

  static String _runSymmetricCryptoBytes({
    required String op,
    required String transformation,
    required Uint8List keyBytes,
    required Uint8List ivBytes,
    required String input,
    bool binary = false,
  }) {
    final parts = transformation.trim().toUpperCase().split('/');
    final algorithm = parts.isNotEmpty ? parts[0] : 'AES';
    final mode = parts.length > 1 ? parts[1] : 'ECB';
    final padding = parts.length > 2 ? parts[2] : 'PKCS5PADDING';
    final isEncrypt = op.startsWith('encrypt');
    final noPadding = padding.contains('NOPADDING');

    final engine = _blockCipherFor(algorithm);
    if (engine == null) return '';

    // Single DES is emulated with 3DES using three identical keys, which is
    // mathematically identical to DES (E_K(D_K(E_K(x))) == E_K(x)).
    var effectiveKey = keyBytes;
    if (algorithm == 'DES') {
      final k = Uint8List(8);
      for (var i = 0; i < 8 && i < keyBytes.length; i++) {
        k[i] = keyBytes[i];
      }
      effectiveKey = Uint8List.fromList([...k, ...k, ...k]);
    }

    final blockSize = engine.blockSize;
    final iv = Uint8List(blockSize);
    for (var i = 0; i < blockSize && i < ivBytes.length; i++) {
      iv[i] = ivBytes[i];
    }

    pc.BlockCipher cipher;
    switch (mode) {
      case 'CBC':
        cipher = pc.CBCBlockCipher(engine);
        break;
      case 'CFB':
        cipher = pc.CFBBlockCipher(engine, blockSize);
        break;
      case 'OFB':
        cipher = pc.OFBBlockCipher(engine, blockSize);
        break;
      case 'CTR':
        cipher = pc.CTRBlockCipher(blockSize, pc.CTRStreamCipher(engine));
        break;
      default:
        cipher = pc.ECBBlockCipher(engine);
        break;
    }

    final usesIv = mode != 'ECB';
    final params = usesIv
        ? pc.ParametersWithIV<pc.KeyParameter>(
            pc.KeyParameter(effectiveKey),
            iv,
          )
        : pc.KeyParameter(effectiveKey);
    final streamMode = mode == 'CFB' || mode == 'OFB' || mode == 'CTR';

    try {
      if (isEncrypt) {
        final data = _encodeCharset(input, '');
        if (noPadding || streamMode) {
          cipher.init(true, params);
          final out = _processBlocks(cipher, data, blockSize, true);
          return op.contains('Base64') ? base64Encode(out) : _bytesToHex(out);
        }
        final padded = pc.PaddedBlockCipherImpl(pc.PKCS7Padding(), cipher);
        padded.init(
          true,
          pc.PaddedBlockCipherParameters<
            pc.CipherParameters,
            pc.CipherParameters
          >(params, null),
        );
        final out = padded.process(data);
        return op.contains('Base64') ? base64Encode(out) : _bytesToHex(out);
      }
      final cipherBytes = _decodeCipherInput(op, input, binary: binary);
      if (noPadding || streamMode) {
        cipher.init(false, params);
        final out = _processBlocks(cipher, cipherBytes, blockSize, false);
        return binary
            ? latin1.decode(out, allowInvalid: true)
            : _decodeBytes(out, '');
      }
      final padded = pc.PaddedBlockCipherImpl(pc.PKCS7Padding(), cipher);
      padded.init(
        false,
        pc.PaddedBlockCipherParameters<
          pc.CipherParameters,
          pc.CipherParameters
        >(params, null),
      );
      final out = padded.process(cipherBytes);
      return binary
          ? latin1.decode(out, allowInvalid: true)
          : _decodeBytes(out, '');
    } catch (_) {
      return '';
    }
  }

  static Uint8List _processBlocks(
    pc.BlockCipher cipher,
    List<int> data,
    int blockSize,
    bool padTail,
  ) {
    final total = padTail
        ? ((data.length + blockSize - 1) ~/ blockSize) * blockSize
        : data.length;
    final buffer = Uint8List(total);
    buffer.setRange(0, data.length, data);
    final out = Uint8List(total);
    for (var offset = 0; offset + blockSize <= total; offset += blockSize) {
      cipher.processBlock(buffer, offset, out, offset);
    }
    return padTail ? out : Uint8List.sublistView(out, 0, data.length);
  }

  static Uint8List _decodeCipherInput(
    String op,
    String input, {
    bool binary = false,
  }) {
    if (op.contains('Hex')) return _hexToBytes(input);
    if (op.contains('Base64')) return _safeBase64Decode(input);
    // 图片解密：输入是 latin1 承载的原始字节，既不是 hex 也不是 base64。
    if (binary) return Uint8List.fromList(latin1.encode(input));
    if (_looksHex(input)) return _hexToBytes(input);
    return _safeBase64Decode(input);
  }

  static pc.BlockCipher? _blockCipherFor(String algorithm) {
    switch (algorithm) {
      case 'AES':
        return pc.AESEngine();
      case 'DES':
      case 'DESEDE':
      case '3DES':
      case 'TRIPLEDES':
        return pc.DESedeEngine();
      default:
        return null;
    }
  }
}

/// 一个书源的 JS 运行时：解释器 + bootstrap/jsLib/importScript 的注入记录。
class _JsSession {
  _JsSession(this.interpreter);

  final LegadoJsRuntime interpreter;
  bool bootstrapped = false;
  Set<String> baseline = <String>{};
  final Set<String> injectedScripts = <String>{};
  String libraryCode = '';
  String commentCode = '';

  /// 宿主通道只注册一次（一次求值注册 100 多个通道要 1.6ms，一条详情页要
  /// 求值十几次）。通道读的是这里的「当前求值上下文」，每次求值前刷新。
  _HostBinding? binding;
  bool channelsRegistered = false;

  /// `规则文本 hash → importScript 地址` 的记忆化结果。
  final Map<String, List<String>> importUrlsByCode = <String, List<String>>{};

  /// 求值排队：一次求值期间「当前 ctx」写在 [binding] 上，`baseUrl` /
  /// `chapter` / `result` 写在解释器全局上，QuickJS 的 async 结果槽
  /// （`__legadoQjsAsyncDone/Value/Error`）也是单份的。
  ///
  /// 阅读器取一章时会同时拉正文和段评，两条链路各自 `await` 求值：以前它们
  /// 交叉跑，后结束的脚本把结果写进共享槽，先结束的那条读到别人的正文——
  /// 实测表现为「第 3 章显示第 6 章内容」，且只在网络抖动、两个请求先后
  /// 错开时才出现（`flutter test` 里 6 章并发 6 轮 100% 复现）。
  /// 这里把同一解释器上的求值排成 FIFO，每条脚本从注入全局到取回结果独占。
  Future<void> _evalTail = Future<void>.value();

  static final Object _evalZoneKey = Object();

  /// [action] 在同一解释器上独占执行。同一段求值内部的重入（URL 里的
  /// `"js"` 参数会借道 `java.ajax` 再跑一次短脚本）不再排队，否则死锁。
  Future<T> serializeEval<T>(Future<T> Function() action) {
    if (identical(Zone.current[_evalZoneKey], this)) return action();
    final previous = _evalTail;
    final gate = Completer<void>();
    _evalTail = gate.future;
    return previous
        .then(
          (_) => runZoned(
            () => action(),
            zoneValues: {_evalZoneKey: this},
          ),
        )
        .whenComplete(gate.complete);
  }
}

/// 一次求值期间宿主通道要用到的全部上下文。
class _HostBinding {
  _HostBinding(this.ctx, this.imports) {
    sourceKey = ctx.source.sourceKey;
    srcHeaders = LegadoHttpClient.parseHeaderString(ctx.source.header);
  }

  LegadoJsContext ctx;
  Map<String, String> imports;
  late String sourceKey;
  late Map<String, String> srcHeaders;

  /// 本轮求值的截止时间。宿主通道（`java.ajax` 等）每次被调用都看一眼，
  /// 超了就抛错把脚本打断——纯计算死循环拦不住，但「带网络请求的重试循环」
  /// 这种最常见的死法能在这里收住。
  DateTime? deadline;

  bool get expired => deadline != null && DateTime.now().isAfter(deadline!);

  void update(LegadoJsContext next, Map<String, String> nextImports) {
    ctx = next;
    imports = nextImports;
    sourceKey = next.source.sourceKey;
    srcHeaders = LegadoHttpClient.parseHeaderString(next.source.header);
  }
}

/// `ajaxTestAll` 自己那道闸门的标记：到点算「超过设定时间（-1）」，
/// 要和底层 socket 的 `TimeoutException`（-2 超时）区分开。
class _AjaxTestDeadline implements Exception {
  const _AjaxTestDeadline();
}
