import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/legado_book_source.dart';
import 'legado_explore_cache.dart';

/// Persistent store for Legado JSON book sources plus per-source isolated
/// cookies, login headers, and custom variables.
///
/// Completely isolated from the host app's Fanqie account login state,
/// bookshelf, reading history, and chapter cache.
class LegadoSourceStore extends ChangeNotifier {
  LegadoSourceStore._();

  static final LegadoSourceStore instance = LegadoSourceStore._();

  /// 后台 isolate 模式：那里没有平台通道，SharedPreferences 用不了。
  /// 置位后所有同步写只留在内存里，由主 isolate 拿到结果后自己落盘。
  static bool isolateMode = false;

  /// 把主 isolate 里的书源变量灌进来（worker 每次求值前调用）。
  void seedSourceValues(String sourceKey, Map<String, String> values) {
    _sourceValuesCache[sourceKey] = <String, String>{...values};
  }

  static const _sourcesPrefsKey = 'fq_legado_book_sources_v1';
  static const _activeSourcePrefsKey = 'fq_legado_active_source_url_v1';
  static const _cookiesPrefsPrefix = 'fq_legado_cookies_v1_';
  static const _loginHeaderPrefsPrefix = 'fq_legado_login_header_v1_';
  static const _variablePrefsPrefix = 'fq_legado_variable_v1_';
  static const _loginInfoPrefsPrefix = 'fq_legado_login_info_v1_';
  static const _sourceValuesPrefsPrefix = 'fq_legado_source_values_v1_';
  static const _deviceIdPrefsKey = 'fq_legado_device_id_v1';

  final List<LegadoBookSource> _sources = [];
  final Map<String, LegadoSourceCheckResult> _checkResults = {};
  final Map<String, Map<String, String>> _cookieCache = {};
  final Map<String, String> _loginHeaderCache = {};
  final Map<String, String> _variableCache = {};
  final Map<String, String> _loginInfoCache = {};

  String _deviceId = '';

  String? _activeSourceUrl;
  bool _initialized = false;
  Future<void>? _initFuture;

  @visibleForTesting
  Future<SharedPreferences> Function()? preferencesProviderForTest;

  Future<SharedPreferences> _getPrefs() =>
      (preferencesProviderForTest ?? SharedPreferences.getInstance)();

  List<LegadoBookSource> get sources => List.unmodifiable(_sources);

  List<LegadoBookSource> get enabledSources =>
      _sources.where((s) => s.enabled).toList(growable: false);

  String? get activeSourceUrl => _activeSourceUrl;

  LegadoBookSource? get activeSource {
    final url = _activeSourceUrl;
    if (url == null || url.isEmpty) return null;
    for (final s in _sources) {
      if (s.bookSourceUrl == url && s.enabled) return s;
    }
    return null;
  }

  /// All distinct group names across imported sources, sorted alphabetically.
  List<String> get allGroups {
    final set = <String>{};
    for (final s in _sources) {
      set.addAll(s.groups);
    }
    final list = set.toList()..sort();
    return list;
  }

  LegadoSourceCheckResult? checkResultOf(String sourceUrl) =>
      _checkResults[sourceUrl];

  LegadoBookSource? findByUrl(String sourceUrl) {
    for (final s in _sources) {
      if (s.bookSourceUrl == sourceUrl) return s;
    }
    return null;
  }

  LegadoBookSource? findByKey(String sourceKey) {
    for (final s in _sources) {
      if (s.sourceKey == sourceKey) return s;
    }
    return null;
  }

  Future<void> init() {
    if (_initialized) return Future<void>.value();
    return _initFuture ??= _init().whenComplete(() => _initFuture = null);
  }

  Future<void> _init() async {
    final prefs = await _getPrefs();
    final raw = prefs.getString(_sourcesPrefsKey);
    _activeSourceUrl = prefs.getString(_activeSourcePrefsKey);
    _deviceId = prefs.getString(_deviceIdPrefsKey) ?? '';
    if (_deviceId.isEmpty) {
      _deviceId =
          'legado-${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}';
      await prefs.setString(_deviceIdPrefsKey, _deviceId);
    }
    if (raw != null && raw.isNotEmpty) {
      try {
        final parsed = LegadoBookSource.parseJsonText(raw);
        _sources
          ..clear()
          ..addAll(parsed);
      } catch (_) {
        // Keep empty list if corrupt rather than crashing startup.
      }
    }
    _initialized = true;
    notifyListeners();
  }

  /// Stable pseudo device id used by `java.androidId()` and login info storage.
  String get deviceId => _deviceId.isEmpty ? 'legado-device' : _deviceId;

  Future<void> _saveSources() async {
    final prefs = await _getPrefs();
    final encoded = jsonEncode(
      _sources.map((s) => s.toJson()).toList(growable: false),
    );
    await prefs.setString(_sourcesPrefsKey, encoded);
  }

  /// Insert or update sources keyed by [LegadoBookSource.bookSourceUrl].
  /// Returns `(addedCount, updatedCount)`.
  Future<({int added, int updated})> upsertAll(
    List<LegadoBookSource> incoming,
  ) async {
    await init();
    var added = 0;
    var updated = 0;
    for (final src in incoming) {
      final idx = _sources.indexWhere(
        (e) => e.bookSourceUrl == src.bookSourceUrl,
      );
      if (idx >= 0) {
        _sources[idx] = src;
        updated++;
      } else {
        _sources.add(src);
        added++;
      }
    }
    await _saveSources();
    notifyListeners();
    return (added: added, updated: updated);
  }

  Future<void> setEnabled(String sourceUrl, bool enabled) async {
    await init();
    final idx = _sources.indexWhere((e) => e.bookSourceUrl == sourceUrl);
    if (idx < 0) return;
    _sources[idx] = _sources[idx].copyWith(enabled: enabled);
    if (!enabled && _activeSourceUrl == sourceUrl) {
      _activeSourceUrl = null;
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_activeSourcePrefsKey);
    }
    await _saveSources();
    notifyListeners();
  }

  Future<void> setGroup(String sourceUrl, String group) async {
    await init();
    final idx = _sources.indexWhere((e) => e.bookSourceUrl == sourceUrl);
    if (idx < 0) return;
    _sources[idx] = _sources[idx].copyWith(bookSourceGroup: group.trim());
    await _saveSources();
    notifyListeners();
  }

  Future<void> remove(String sourceUrl) async {
    await init();
    final existing = findByUrl(sourceUrl);
    _sources.removeWhere((e) => e.bookSourceUrl == sourceUrl);
    _checkResults.remove(sourceUrl);
    if (_activeSourceUrl == sourceUrl) {
      _activeSourceUrl = null;
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_activeSourcePrefsKey);
    }
    if (existing != null) {
      await clearSourceSession(existing.sourceKey);
      // 书源删了，缓存好的发现页也该跟着走，不然重装同名源会先闪一批旧数据。
      await LegadoExploreCache.instance.invalidate(existing);
    }
    await _saveSources();
    notifyListeners();
  }

  Future<int> removeAll(Iterable<String> sourceUrls) async {
    await init();
    final set = sourceUrls.toSet();
    final targets = _sources
        .where((s) => set.contains(s.bookSourceUrl))
        .toList(growable: false);
    if (targets.isEmpty) return 0;
    _sources.removeWhere((s) => set.contains(s.bookSourceUrl));
    for (final s in targets) {
      _checkResults.remove(s.bookSourceUrl);
      await clearSourceSession(s.sourceKey);
      await LegadoExploreCache.instance.invalidate(s);
    }
    if (_activeSourceUrl != null && set.contains(_activeSourceUrl)) {
      _activeSourceUrl = null;
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_activeSourcePrefsKey);
    }
    await _saveSources();
    notifyListeners();
    return targets.length;
  }

  Future<void> setActiveSource(String? sourceUrl) async {
    await init();
    final norm = (sourceUrl == null || sourceUrl.trim().isEmpty)
        ? null
        : sourceUrl.trim();
    if (norm != null) {
      final found = findByUrl(norm);
      if (found == null || !found.enabled) {
        throw StateError('该 Legado 书源未安装或未启用');
      }
    }
    if (_activeSourceUrl == norm) return;
    _activeSourceUrl = norm;
    final prefs = await SharedPreferences.getInstance();
    if (norm == null) {
      await prefs.remove(_activeSourcePrefsKey);
    } else {
      await prefs.setString(_activeSourcePrefsKey, norm);
    }
    notifyListeners();
  }

  Future<void> recordCheckResult(LegadoSourceCheckResult result) async {
    _checkResults[result.sourceUrl] = result;
    final idx = _sources.indexWhere((s) => s.bookSourceUrl == result.sourceUrl);
    if (idx >= 0) {
      _sources[idx] = _sources[idx].copyWith(
        respondTime: result.ok ? result.elapsedMs : 180000,
      );
      await _saveSources();
    }
    notifyListeners();
  }

  /// Disable all sources whose latest check result failed, appending `失效`
  /// group tag so the user can inspect or batch-remove them cleanly.
  Future<int> disableFailedSources() async {
    await init();
    var count = 0;
    for (var i = 0; i < _sources.length; i++) {
      final src = _sources[i];
      final res = _checkResults[src.bookSourceUrl];
      if (res != null && !res.ok && src.enabled) {
        final groups = src.groups.toList();
        if (!groups.contains('失效')) groups.add('失效');
        _sources[i] = src.copyWith(
          enabled: false,
          bookSourceGroup: groups.join(','),
        );
        if (_activeSourceUrl == src.bookSourceUrl) {
          _activeSourceUrl = null;
        }
        count++;
      }
    }
    if (count > 0) {
      final prefs = await SharedPreferences.getInstance();
      if (_activeSourceUrl == null) {
        await prefs.remove(_activeSourcePrefsKey);
      }
      await _saveSources();
      notifyListeners();
    }
    return count;
  }

  // ── Per-source isolated cookie jar, login headers, and variables ───────────

  Future<Map<String, String>> _loadCookies(String sourceKey) async {
    final cached = _cookieCache[sourceKey];
    if (cached != null) return cached;
    try {
      final prefs = await _getPrefs();
      final raw = prefs.getString('$_cookiesPrefsPrefix$sourceKey');
      final map = <String, String>{};
      if (raw != null && raw.isNotEmpty) {
        try {
          final decoded = jsonDecode(raw);
          if (decoded is Map) {
            decoded.forEach((k, v) => map[k.toString()] = v.toString());
          }
        } catch (_) {}
      }
      _cookieCache[sourceKey] = map;
      return map;
    } catch (_) {
      // Optional per-source cookie state failure must degrade to empty instead
      // of crashing source requests or poisoning the in-memory cache.
      return <String, String>{};
    }
  }

  Future<String> getCookieHeader(String sourceKey, {String? key}) async {
    final cookies = await _loadCookies(sourceKey);
    if (key != null && key.isNotEmpty) {
      return cookies[key] ?? '';
    }
    return cookies.entries.map((e) => '${e.key}=${e.value}').join('; ');
  }

  /// Synchronous snapshot of loaded cookies for JS `cookie.getCookie(...)`.
  String getCookieHeaderSync(String sourceKey, {String? key}) {
    final cookies = _cookieCache[sourceKey] ?? const <String, String>{};
    if (key != null && key.isNotEmpty) {
      return cookies[key] ?? '';
    }
    return cookies.entries.map((e) => '${e.key}=${e.value}').join('; ');
  }

  Future<void> mergeCookiesFromHeader(
    String sourceKey,
    String cookieHeader,
  ) async {
    final cookies = await _loadCookies(sourceKey);
    _parseCookiePairs(cookieHeader, cookies);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      '$_cookiesPrefsPrefix$sourceKey',
      jsonEncode(cookies),
    );
  }

  void setCookieSync(String sourceKey, String cookieHeader) {
    final cookies = _cookieCache.putIfAbsent(sourceKey, () => {});
    _parseCookiePairs(cookieHeader, cookies);
    SharedPreferences.getInstance().then((prefs) {
      prefs.setString('$_cookiesPrefsPrefix$sourceKey', jsonEncode(cookies));
    });
  }

  /// set-cookie 属性名，不是真的 cookie。
  static const _cookieAttributes = {
    'path',
    'domain',
    'expires',
    'max-age',
    'samesite',
    'secure',
    'httponly',
    'version',
    'comment',
    'priority',
  };

  /// 解析 `set-cookie` 头写成 cookie 表。
  ///
  /// `package:http` 把多条 `Set-Cookie` 用 `, ` 连成一个字符串，而 `Expires`
  /// 的值本身带逗号（`Expires=Fri, 17 Dec 2027 …`），所以不能简单按 `;` 或 `,`
  /// 切分——按 `name=value` 正则扫描，再丢掉属性名。之前按 `;` 切分会把第二条
  /// 之后的 cookie 名连上前面的 `, `（存成 `, _csrfToken`），Cookie 头因此非法，
  /// 起点这类需要 `_csrfToken` 的源目录就整个拿不到。
  static void _parseCookiePairs(
    String cookieHeader,
    Map<String, String> target,
  ) {
    if (cookieHeader.trim().isEmpty) return;
    for (final match in RegExp(
      r'([A-Za-z0-9_.\-]+)=([^;,\n]*)',
    ).allMatches(cookieHeader)) {
      final key = (match.group(1) ?? '').trim();
      if (key.isEmpty) continue;
      if (_cookieAttributes.contains(key.toLowerCase())) continue;
      target[key] = (match.group(2) ?? '').trim();
    }
  }

  Future<void> removeCookies(String sourceKey) async {
    _cookieCache.remove(sourceKey);
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('$_cookiesPrefsPrefix$sourceKey');
  }

  /// Replace the whole jar (Legado's `CookieStore.replaceCookie` /
  /// `putLoginHeader` semantics) instead of merging single cookies.
  Future<void> replaceCookies(String sourceKey, String cookieHeader) async {
    final cookies = <String, String>{};
    _parseCookiePairs(cookieHeader, cookies);
    if (cookies.isEmpty) return;
    _cookieCache[sourceKey] = cookies;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      '$_cookiesPrefsPrefix$sourceKey',
      jsonEncode(cookies),
    );
  }

  void replaceCookiesSync(String sourceKey, String cookieHeader) {
    final cookies = <String, String>{};
    for (final part in cookieHeader.split(';')) {
      final eq = part.indexOf('=');
      if (eq <= 0) continue;
      final k = part.substring(0, eq).trim();
      final v = part.substring(eq + 1).trim();
      if (k.isNotEmpty) cookies[k] = v;
    }
    if (cookies.isEmpty) return;
    _cookieCache[sourceKey] = cookies;
    SharedPreferences.getInstance().then((prefs) {
      prefs.setString('$_cookiesPrefsPrefix$sourceKey', jsonEncode(cookies));
    });
  }

  void removeCookiesSync(String sourceKey) {
    _cookieCache.remove(sourceKey);
    SharedPreferences.getInstance().then((prefs) {
      prefs.remove('$_cookiesPrefsPrefix$sourceKey');
    });
  }

  // ── Login info (`source.getLoginInfo` / `putLoginInfo`) ───────────────────

  Future<String> getLoginInfo(String sourceKey) async {
    final cached = _loginInfoCache[sourceKey];
    if (cached != null) return cached;
    final prefs = await SharedPreferences.getInstance();
    final value = prefs.getString('$_loginInfoPrefsPrefix$sourceKey') ?? '';
    _loginInfoCache[sourceKey] = value;
    return value;
  }

  String getLoginInfoSync(String sourceKey) => _loginInfoCache[sourceKey] ?? '';

  Map<String, String> getLoginInfoMapSync(String sourceKey) {
    final raw = _loginInfoCache[sourceKey] ?? '';
    if (raw.isEmpty) return <String, String>{};
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map) {
        return {
          for (final e in decoded.entries) e.key.toString(): '${e.value}',
        };
      }
    } catch (_) {}
    return <String, String>{};
  }

  Future<Map<String, String>> getLoginInfoMap(String sourceKey) async {
    await getLoginInfo(sourceKey);
    return getLoginInfoMapSync(sourceKey);
  }

  bool putLoginInfoSync(String sourceKey, String json) {
    try {
      final decoded = jsonDecode(json);
      if (decoded is! Map) return false;
    } catch (_) {
      return false;
    }
    _loginInfoCache[sourceKey] = json;
    SharedPreferences.getInstance().then((prefs) {
      prefs.setString('$_loginInfoPrefsPrefix$sourceKey', json);
    });
    return true;
  }

  Future<bool> putLoginInfo(String sourceKey, String json) async {
    final ok = putLoginInfoSync(sourceKey, json);
    if (ok) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('$_loginInfoPrefsPrefix$sourceKey', json);
    }
    return ok;
  }

  Future<void> removeLoginInfo(String sourceKey) async {
    removeLoginInfoSync(sourceKey);
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('$_loginInfoPrefsPrefix$sourceKey');
  }

  void removeLoginInfoSync(String sourceKey) {
    _loginInfoCache.remove(sourceKey);
    SharedPreferences.getInstance().then((prefs) {
      prefs.remove('$_loginInfoPrefsPrefix$sourceKey');
    });
  }

  Future<String> getLoginHeader(String sourceKey) async {
    final cached = _loginHeaderCache[sourceKey];
    if (cached != null) return cached;
    try {
      final prefs = await _getPrefs();
      final val = prefs.getString('$_loginHeaderPrefsPrefix$sourceKey') ?? '';
      _loginHeaderCache[sourceKey] = val;
      return val;
    } catch (_) {
      return '';
    }
  }

  String getLoginHeaderSync(String sourceKey) =>
      _loginHeaderCache[sourceKey] ?? '';

  Future<void> putLoginHeader(String sourceKey, String headerJson) async {
    putLoginHeaderSync(sourceKey, headerJson);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('$_loginHeaderPrefsPrefix$sourceKey', headerJson);
  }

  void putLoginHeaderSync(String sourceKey, String headerJson) {
    _loginHeaderCache[sourceKey] = headerJson;
    SharedPreferences.getInstance().then((prefs) {
      prefs.setString('$_loginHeaderPrefsPrefix$sourceKey', headerJson);
    });
  }

  Future<String> getSourceVariable(String sourceKey) async {
    final cached = _variableCache[sourceKey];
    if (cached != null) return cached;
    try {
      final prefs = await _getPrefs();
      final val = prefs.getString('$_variablePrefsPrefix$sourceKey') ?? '';
      _variableCache[sourceKey] = val;
      return val;
    } catch (_) {
      return '';
    }
  }

  String getSourceVariableSync(String sourceKey) =>
      _variableCache[sourceKey] ?? '';

  Future<void> setSourceVariable(String sourceKey, String value) async {
    _variableCache[sourceKey] = value;
    final prefs = await _getPrefs();
    await prefs.setString('$_variablePrefsPrefix$sourceKey', value);
  }

  void setSourceVariableSync(String sourceKey, String value) {
    _variableCache[sourceKey] = value;
    SharedPreferences.getInstance().then((prefs) {
      prefs.setString('$_variablePrefsPrefix$sourceKey', value);
    });
  }

  /// `source.put` 存下来的键值（Legado 里是书源变量，登录态/发现页模式都用它）。
  Map<String, String> getSourceValuesSync(String sourceKey) =>
      _sourceValuesCache[sourceKey] ?? const <String, String>{};

  Future<Map<String, String>> getSourceValues(String sourceKey) async {
    final cached = _sourceValuesCache[sourceKey];
    if (cached != null) return cached;
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('$_sourceValuesPrefsPrefix$sourceKey') ?? '';
    final values = <String, String>{};
    if (raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          decoded.forEach((k, v) => values[k.toString()] = v?.toString() ?? '');
        }
      } catch (_) {}
    }
    _sourceValuesCache[sourceKey] = values;
    return values;
  }

  void putSourceValueSync(String sourceKey, String key, String value) {
    final map = _sourceValuesCache.putIfAbsent(
      sourceKey,
      () => <String, String>{},
    );
    map[key] = value;
    if (isolateMode) return;
    final raw = jsonEncode(map);
    SharedPreferences.getInstance().then((prefs) {
      prefs.setString('$_sourceValuesPrefsPrefix$sourceKey', raw);
    });
  }

  Future<void> putSourceValue(
    String sourceKey,
    String key,
    String value,
  ) async {
    final map = _sourceValuesCache.putIfAbsent(
      sourceKey,
      () => <String, String>{},
    );
    map[key] = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      '$_sourceValuesPrefsPrefix$sourceKey',
      jsonEncode(map),
    );
  }

  /// Hydrate per-source cookies, login headers, and variables into memory
  /// before executing JS rules synchronously. Optional state failures degrade
  /// cleanly per field so one unreadable key never aborts JS evaluation.
  Future<void> hydrateSourceSession(
    String sourceKey, {
    bool loadCookies = true,
  }) async {
    Future<void> bestEffort(Future<void> Function() step) async {
      try {
        await step();
      } catch (_) {}
    }

    if (loadCookies) await bestEffort(() => _loadCookies(sourceKey));
    await bestEffort(() => getLoginHeader(sourceKey));
    await bestEffort(() => getSourceVariable(sourceKey));
    await bestEffort(() => getSourceValues(sourceKey));
    await bestEffort(() => getLoginInfo(sourceKey));
  }

  /// Clear all isolated cookies, login headers, and custom variables for a
  /// single Legado book source. Never touches any other source or host login.
  Future<void> clearSourceSession(String sourceKey) async {
    _cookieCache.remove(sourceKey);
    _loginHeaderCache.remove(sourceKey);
    _variableCache.remove(sourceKey);
    _sourceValuesCache.remove(sourceKey);
    _loginInfoCache.remove(sourceKey);
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('$_cookiesPrefsPrefix$sourceKey');
    await prefs.remove('$_loginHeaderPrefsPrefix$sourceKey');
    await prefs.remove('$_variablePrefsPrefix$sourceKey');
    await prefs.remove('$_sourceValuesPrefsPrefix$sourceKey');
    await prefs.remove('$_loginInfoPrefsPrefix$sourceKey');
  }

  final Map<String, Map<String, String>> _sourceValuesCache =
      <String, Map<String, String>>{};

  @visibleForTesting
  void resetForTest() {
    _sources.clear();
    _checkResults.clear();
    _cookieCache.clear();
    _loginHeaderCache.clear();
    _variableCache.clear();
    _sourceValuesCache.clear();
    _loginInfoCache.clear();
    _activeSourceUrl = null;
    _initialized = false;
    _initFuture = null;
    preferencesProviderForTest = null;
  }
}
