import 'dart:convert';

import 'package:url_launcher/url_launcher.dart';

import '../models/legado_book_source.dart';
import '../models/legado_login_ui.dart';
import 'legado_book_service.dart';
import 'legado_js_engine.dart';
import 'legado_source_store.dart';

/// Outcome of one login / button / check script run.
class LegadoLoginRunResult {
  const LegadoLoginRunResult({
    required this.ok,
    this.message = '',
    this.logs = const [],
    this.value = '',
  });

  final bool ok;
  final String message;
  final List<String> logs;
  final String value;
}

/// Drives Legado's login flow: `loginUi` rendering (v1 & v2), `login()`
/// execution, per-button `action` scripts, `loginCheckJs` and login info
/// persistence. All network/cookie state stays inside the isolated per-source
/// session managed by [LegadoSourceStore].
class LegadoLoginService {
  LegadoLoginService({LegadoBookService? books, LegadoSourceStore? store})
    : _books = books ?? LegadoBookService.instance,
      _store = store ?? LegadoSourceStore.instance;

  final LegadoBookService _books;
  final LegadoSourceStore _store;

  LegadoJsEngine get _js => _books.jsEngine;

  /// Whether the source declares any login entry at all.
  static bool sourceHasLogin(LegadoBookSource source) =>
      source.loginUrl.trim().isNotEmpty || source.loginUi.trim().isNotEmpty;

  /// Saved login info (form values) for [source].
  Future<Map<String, String>> storedForm(LegadoBookSource source) {
    return _store.getLoginInfoMap(source.sourceKey);
  }

  /// Renders the login form.
  ///
  /// - v1 (`loginUi` is a JSON array, `@js:` / `<js>` script, or empty while
  ///   `loginUrl` provides the JS) → parsed rows.
  /// - v2 (`loginUi` is `{"version":2}`) → rows returned by `loginUi(state)`.
  Future<({List<LegadoLoginField>? rows, String error, List<String> logs})>
  loadUi(
    LegadoBookSource source, {
    String stateJson = '{}',
    Map<String, String> form = const {},
    List<String> initialLogs = const [],
  }) async {
    final raw = source.loginUi.trim();
    final logs = <String>[...initialLogs];

    if (LegadoLoginUi.detectV2(raw)) {
      final code =
          '${LegadoJsEngine.stripJsPrefix(source.loginUrl)}\n'
          '${source.jsLib.trim()}\n'
          'return (typeof loginUi === "function") ? loginUi(JSON.parse(${_jsLiteral(stateJson.isEmpty ? '{}' : stateJson)})) : "";';
      final rendered = await _eval(
        source,
        code,
        result: form,
        logs: logs,
        allowAsync: true,
      );
      final rows = LegadoLoginUi.parseRows(_stringify(rendered));
      if (rows == null) {
        return (
          rows: null,
          error: 'loginUi(state) 返回值不是有效的 rows 结构',
          logs: logs,
        );
      }
      return (rows: rows, error: '', logs: logs);
    }

    if (raw.isEmpty) {
      // No form declared: login() still works through `loginUrl`.
      return (rows: const <LegadoLoginField>[], error: '', logs: logs);
    }

    if (raw.toLowerCase().startsWith('@js:') ||
        raw.toLowerCase().startsWith('<js>')) {
      final body = LegadoJsEngine.stripJsPrefix(raw);
      final code =
          '${LegadoJsEngine.stripJsPrefix(source.loginUrl)}\n'
          '${source.jsLib.trim()}\n'
          '$body';
      final rendered = await _eval(
        source,
        code,
        result: form,
        logs: logs,
        allowAsync: true,
      );
      final rows = LegadoLoginUi.parseRows(_stringify(rendered));
      if (rows == null) {
        return (rows: null, error: '登录界面脚本未返回合法 JSON 数组', logs: logs);
      }
      return (rows: rows, error: '', logs: logs);
    }

    final rows = LegadoLoginUi.parseRows(raw);
    if (rows == null) {
      return (rows: null, error: 'loginUi 不是合法的 JSON 数组', logs: logs);
    }
    return (rows: rows, error: '', logs: logs);
  }

  /// 求值一行的 `viewName`（Legado 用它做按钮 / 开关的动态显示名）。
  ///
  /// 书源里常见两种写法：
  /// * `'固定文案'` —— 带单引号的静态文案，Legado 直接去引号显示；
  /// * `FQ_siteName(0)` —— JS 表达式，在 `loginUrl` 的函数作用域里求值。
  Future<String> evaluateLabel(
    LegadoBookSource source,
    String expr, {
    Map<String, String> form = const {},
    List<String> initialLogs = const [],
  }) async {
    final raw = expr.trim();
    if (raw.isEmpty) return '';
    if (raw.length >= 3 &&
        raw.length <= 21 &&
        raw.startsWith("'") &&
        raw.endsWith("'")) {
      return raw.substring(1, raw.length - 1);
    }
    final logs = <String>[...initialLogs];
    try {
      final value = await _eval(
        source,
        '${LegadoJsEngine.stripJsPrefix(source.loginUrl)}\n$raw',
        result: form,
        logs: logs,
      );
      return value == null ? '' : _stringify(value).trim();
    } catch (_) {
      // 表达式依赖的网络/变量还没准备好时不显示错误，退回 name 即可。
      return '';
    }
  }

  /// Saves [form] as login info, then runs the source's `login()` function.
  Future<LegadoLoginRunResult> submit(
    LegadoBookSource source,
    Map<String, String> form, {
    List<String> initialLogs = const [],
  }) async {
    final logs = <String>[...initialLogs];
    if (form.isNotEmpty) {
      final saved = await _store.putLoginInfo(
        source.sourceKey,
        jsonEncode(form),
      );
      if (!saved) {
        return const LegadoLoginRunResult(ok: false, message: '登录信息保存失败');
      }
    }
    final loginJs = LegadoJsEngine.stripJsPrefix(source.loginUrl);
    if (loginJs.isEmpty) {
      // Sources without JS only need the stored form / cookies.
      return LegadoLoginRunResult(
        ok: true,
        message: form.isEmpty ? '已清除登录信息' : '已保存登录信息',
        logs: logs,
      );
    }
    // `loginUrl` 里的 `login()` 可能被异步化（内部有网络请求），这里必须 await，
    // 否则登录流程会在请求返回前就结束，登录态写不进去。
    final code =
        '$loginJs\n'
        'if (typeof login === "function") { await login.apply(this); } '
        'else { throw "Function login not implements!!!"; }';
    return _run(source, code, result: form, logs: logs);
  }

  /// Runs a v1 button `action` (absolute URL opens externally, otherwise JS).
  Future<LegadoLoginRunResult> runAction(
    LegadoBookSource source,
    String action,
    Map<String, String> form, {
    bool isLongClick = false,
    List<String> initialLogs = const [],
  }) async {
    final logs = <String>[...initialLogs];
    final trimmed = action.trim();
    if (trimmed.isEmpty) {
      return const LegadoLoginRunResult(ok: true);
    }
    if (_isAbsoluteUrl(trimmed)) {
      try {
        await launchUrl(
          Uri.parse(trimmed),
          mode: LaunchMode.externalApplication,
        );
        return LegadoLoginRunResult(ok: true, logs: logs);
      } catch (e) {
        return LegadoLoginRunResult(
          ok: false,
          message: '打开链接失败：$e',
          logs: logs,
        );
      }
    }
    final code =
        '${LegadoJsEngine.stripJsPrefix(source.loginUrl)}\n'
        'var isLongClick = $isLongClick;\n'
        '$trimmed';
    return _run(
      source,
      code,
      result: form,
      logs: logs,
      isLongClick: isLongClick,
    );
  }

  /// Runs a v2 `loginAction(action, state, form)` and parses its commands.
  Future<({LegadoLoginActionResult result, List<String> logs})> runActionV2(
    LegadoBookSource source,
    String action,
    String stateJson,
    Map<String, String> form, {
    List<String> initialLogs = const [],
  }) async {
    final logs = <String>[...initialLogs];
    final code =
        '${LegadoJsEngine.stripJsPrefix(source.loginUrl)}\n'
        '${source.jsLib.trim()}\n'
        'return (typeof loginAction === "function") '
        '? loginAction(${_jsLiteral(action)}, '
        'JSON.parse(${_jsLiteral(stateJson.isEmpty ? '{}' : stateJson)}), '
        'JSON.parse(${_jsLiteral(jsonEncode(form))})) '
        ': "";';
    final out = await _eval(
      source,
      code,
      result: form,
      logs: logs,
      allowAsync: true,
    );
    return (result: LegadoLoginActionResult.parse(_stringify(out)), logs: logs);
  }

  /// Runs `loginCheckJs` and returns the raw result (`true`/`false`/text).
  Future<LegadoLoginRunResult> checkLogin(
    LegadoBookSource source, {
    String content = '',
    List<String> initialLogs = const [],
  }) async {
    final check = source.loginCheckJs.trim();
    if (check.isEmpty) {
      return const LegadoLoginRunResult(ok: true, value: '');
    }
    final logs = <String>[...initialLogs];
    final result = await _run(
      source,
      check,
      result: const <String, String>{},
      content: content,
      logs: logs,
      allowAsync: true,
    );
    if (!result.ok) return result;
    return LegadoLoginRunResult(
      ok: result.value.trim().toLowerCase() != 'false',
      message: result.message,
      logs: logs,
      value: result.value,
    );
  }

  /// Removes stored login info plus the isolated cookie jar.
  Future<void> logout(LegadoBookSource source) async {
    await _store.removeLoginInfo(source.sourceKey);
    await _store.putLoginHeader(source.sourceKey, '');
    await _store.removeCookies(source.sourceKey);
  }

  Future<LegadoLoginRunResult> _run(
    LegadoBookSource source,
    String code, {
    required Map<String, String> result,
    String content = '',
    required List<String> logs,
    bool allowAsync = false,
    bool isLongClick = false,
  }) async {
    try {
      final value = await _eval(
        source,
        code,
        result: result,
        content: content,
        logs: logs,
        allowAsync: allowAsync,
        isLongClick: isLongClick,
      );
      return LegadoLoginRunResult(
        ok: true,
        logs: logs,
        value: _stringify(value),
      );
    } catch (e) {
      return LegadoLoginRunResult(
        ok: false,
        message: '执行登录脚本出错：$e',
        logs: logs,
      );
    }
  }

  Future<dynamic> _eval(
    LegadoBookSource source,
    String code, {
    required dynamic result,
    String content = '',
    required List<String> logs,
    bool allowAsync = false,
    bool isLongClick = false,
  }) async {
    final ctx = LegadoJsContext(
      source: source,
      baseUrl: source.bookSourceUrl,
      result: result,
      content: content,
      isLongClick: isLongClick,
      onToast: logs.add,
      onLoginData: (data) {
        logs.add('[upLoginData] ${jsonEncode(data)}');
      },
      onReLoginView: (deltaUp) {
        logs.add('[reLoginView] deltaUp=$deltaUp');
      },
    );
    ctx.logs.addAll(logs);
    try {
      // The engine lifts `await`-style host calls automatically; `allowAsync`
      // only documents intent for callers.
      return await _js.eval(code, ctx);
    } finally {
      for (final line in ctx.logs) {
        if (!logs.contains(line)) logs.add(line);
      }
    }
  }

  static String _jsLiteral(String raw) => jsonEncode(raw);

  static String _stringify(dynamic value) {
    if (value == null) return '';
    if (value is String) return value;
    try {
      return jsonEncode(value);
    } catch (_) {
      return value.toString();
    }
  }

  static bool _isAbsoluteUrl(String value) {
    final lower = value.toLowerCase();
    return lower.startsWith('http://') ||
        lower.startsWith('https://') ||
        lower.startsWith('alipays://') ||
        lower.startsWith('weixin://');
  }
}
