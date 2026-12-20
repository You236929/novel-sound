import 'dart:convert';
import 'dart:typed_data';

import 'package:charset/charset.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:http/http.dart' as http;

import '../models/legado_book_source.dart';
import 'app_log.dart';
import 'legado_source_store.dart';
import 'legado_webview_client.dart';

/// Parsed Legado URL specification: `url,{"method":"POST","body":"...","headers":{...},"charset":"gbk","webView":true}`.
class LegadoRequestSpec {
  const LegadoRequestSpec({
    required this.url,
    this.method = 'GET',
    this.body,
    this.bodyBytes,
    this.headers = const {},
    this.charsetName = '',
    this.useWebView = false,
    this.webJs = '',
    this.sourceRegex = '',
    this.js = '',
  });

  final String url;
  final String method;
  final String? body;

  /// 已经是字节的请求体（`HttpURLConnection.getOutputStream()` 写进来的
  /// protobuf / 加密体）。非空时优先生效，绝不能再按 UTF-8 编一次：番茄的
  /// `device_register` 是二进制 protobuf，多编一层服务端直接拒绝。
  final Uint8List? bodyBytes;
  final Map<String, String> headers;
  final String charsetName;
  final bool useWebView;
  final String webJs;
  final String sourceRegex;

  /// URL 参数里的 `"js"`：请求拿到响应体后，把它当 `result` 跑这段脚本，
  /// 返回值就是后续规则看到的内容。
  ///
  /// Legado 里这个字段靠 webView 承载（`BackstageWebView(javaScript=…)`），
  /// 社区补丁脚本把它当「并发取页」用：`java.ajaxAll([url,{"method":"head",
  /// "js":"conn=java.ajax('…');__html=conn"}])`，脚本里写的 `__html` 由
  /// `cache.putMemory` 回传给外层。我们直接在宿主里跑这段脚本，效果等价，
  /// 少一次 webView 往返。
  final String js;
}

/// 一次请求最多跟随多少次重定向。
///
/// 书源站大量用 301/302 换域名，正常链路 1~3 跳；跳数不设上限时，两个站互相
/// 302 就会一直跟下去（OkHttp 默认 20 跳，超了抛 ProtocolException）。这里比
/// OkHttp 更保守：超过就当作「拿到最后一次 3xx」原样返回，让规则自己去处理，
/// 绝不把异常抛给界面。
const int kLegadoMaxRedirects = 8;

/// 单个响应体最大字节数（32MB）。重定向到静态大文件、书源把视频地址当正文
/// 抓时，一次性 toBytes 会把内存打满直接闪退。
const int kLegadoMaxBodyBytes = 32 * 1024 * 1024;

bool _hasNonAscii(String value) {
  for (final unit in value.codeUnits) {
    if (unit > 0x7f) return true;
  }
  return false;
}

/// 只把非 ASCII 字符换成 `%XX`，保留 `&`、`=`、`+` 等表单结构字符。
String _percentEncodeNonAscii(String value) {
  final sb = StringBuffer();
  for (final rune in value.runes) {
    if (rune <= 0x7f) {
      sb.writeCharCode(rune);
      continue;
    }
    for (final byte in utf8.encode(String.fromCharCode(rune))) {
      sb.write('%${byte.toRadixString(16).toUpperCase().padLeft(2, '0')}');
    }
  }
  return sb.toString();
}

/// Decoded HTTP response returned by [LegadoHttpClient].
class LegadoHttpResponse {
  const LegadoHttpResponse({
    required this.url,
    required this.statusCode,
    required this.body,
    required this.bodyBytes,
    required this.headers,
  });

  final String url;
  final int statusCode;
  final String body;
  final Uint8List bodyBytes;
  final Map<String, String> headers;
}

/// HTTP client implementing Legado URL templates, charset encoding/decoding
/// (UTF-8/GBK/GB18030/Big5), custom headers, and per-source isolated cookies.
class LegadoHttpClient {
  LegadoHttpClient({http.Client? client, LegadoSourceStore? store})
    : _client = client ?? http.Client(),
      _ownsClient = client == null,
      _store = store ?? LegadoSourceStore.instance;

  static const defaultUserAgent =
      'Mozilla/5.0 (Linux; Android 13; Pixel 7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Mobile Safari/537.36';

  final http.Client _client;
  final bool _ownsClient;
  final LegadoSourceStore _store;

  void close() {
    if (_ownsClient) _client.close();
  }

  /// Resolve [rawUrl] against [baseUrl] according to RFC 3986.
  static String resolveUrl(String baseUrl, String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return '';
    if (trimmed.startsWith('http://') || trimmed.startsWith('https://')) {
      return trimmed;
    }
    if (trimmed.startsWith('//')) {
      final scheme = Uri.tryParse(baseUrl)?.scheme ?? 'https';
      return '$scheme:$trimmed';
    }
    final base = Uri.tryParse(baseUrl.trim());
    if (base == null) return trimmed;
    try {
      return base.resolve(trimmed).toString();
    } catch (_) {
      return trimmed;
    }
  }

  /// Encode [value] using the requested charset (`gbk`/`gb2312`/`gb18030`/UTF-8)
  /// as percent-encoded URI bytes, matching Legado's `charset` URL option.
  static String encodeQueryComponent(String value, {String charsetName = ''}) {
    final cs = charsetName.trim().toLowerCase();
    if (cs == 'gbk' || cs == 'gb2312' || cs == 'gb18030') {
      final bytes = gbk.encode(value);
      final sb = StringBuffer();
      for (final b in bytes) {
        final isUnreserved =
            (b >= 0x41 && b <= 0x5A) ||
            (b >= 0x61 && b <= 0x7A) ||
            (b >= 0x30 && b <= 0x39) ||
            b == 0x2D ||
            b == 0x5F ||
            b == 0x2E ||
            b == 0x7E;
        if (isUnreserved) {
          sb.writeCharCode(b);
        } else {
          sb.write('%${b.toRadixString(16).toUpperCase().padLeft(2, '0')}');
        }
      }
      return sb.toString();
    }
    return Uri.encodeComponent(value);
  }

  /// Split a Legado URL expression into URL part and optional trailing JSON
  /// option object (`url,{...}`).
  /// 解析 Legado 的 `data:` 内联数据（`;base64` 或原文），返回响应对象。
  ///
  /// 与 Legado 保持一致：`data:` 地址的 `body` 返回 **hex 编码**字符串而不是
  /// 原文——书目规则里 `tocUrl` / 章节 `url` 常用
  /// ``data:;base64,${java.base64Encode(id)},{...}``，规则脚本再用
  /// `java.hexDecodeToString(result)` 解回 id。返回原文会让该函数拿到非 hex
  /// 字符而抛错（表现为 `[object Object]`）。
  static LegadoHttpResponse _inlineDataResponse(String raw) {
    final bytes = _dataUriBytes(raw);
    return LegadoHttpResponse(
      url: raw,
      statusCode: 200,
      body: _hexEncode(bytes),
      bodyBytes: bytes,
      headers: const {},
    );
  }

  /// `data:[<mediatype>][;base64],<payload>[,{...}]` → 原始字节。
  /// 末尾的 `,{...}` 是书源附带的元信息，保留在 URL 里给规则解析，不参与解码。
  static Uint8List _dataUriBytes(String raw) {
    var body = raw.substring(5); // 去掉 `data:`
    final tailIdx = body.indexOf(',{');
    if (tailIdx > 0) body = body.substring(0, tailIdx);
    final comma = body.indexOf(',');
    if (comma < 0) return Uint8List(0);
    final meta = body.substring(0, comma).toLowerCase();
    final payload = body.substring(comma + 1);
    if (meta.contains('base64')) {
      try {
        return base64Decode(payload.replaceAll(RegExp(r'\s'), ''));
      } catch (_) {
        return Uint8List.fromList(utf8.encode(payload));
      }
    }
    return Uint8List.fromList(utf8.encode(Uri.decodeFull(payload)));
  }

  static String _hexEncode(List<int> bytes) {
    final sb = StringBuffer();
    for (final b in bytes) {
      sb.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }

  static (String urlPart, Map<String, dynamic> options) splitUrlAndOptions(
    String rawExpr,
  ) {
    final trimmed = rawExpr.trim();
    // `data:;base64,xxx,{...}` 是 Legado 的「内联数据」约定，逗号后面是章节
    // 元信息而不是请求选项，不能被当作 url,options 拆开。
    if (trimmed.toLowerCase().startsWith('data:')) {
      return (trimmed, const <String, dynamic>{});
    }
    final commaBrace = trimmed.indexOf(',{');
    if (commaBrace > 0) {
      final urlPart = trimmed.substring(0, commaBrace).trim();
      final optStr = trimmed.substring(commaBrace + 1).trim();
      final parsed = _tryDecodeLooseJsonObject(optStr);
      if (parsed != null) {
        return (urlPart, parsed);
      }
    }
    // 书源规则里的 URL 会先经过「按 URL 编码」再入队（`bookUrl` 这类字段
    // 走 `isUrl: true`），选项部分就成了 `,%7B%22headers%22...%7D`。
    // 不还原的话整串被当成路径去请求，服务端返回 404，正文解密直接空。
    final encodedIdx = trimmed.toUpperCase().indexOf(',%7B');
    if (encodedIdx > 0) {
      final urlPart = trimmed.substring(0, encodedIdx).trim();
      final decoded = Uri.decodeFull(trimmed.substring(encodedIdx + 1));
      final parsed = _tryDecodeLooseJsonObject(decoded);
      if (parsed != null) return (urlPart, parsed);
    }
    // Also support `, {` with whitespace between comma and brace.
    final m = RegExp(r',\s*(\{[\s\S]*\})$').firstMatch(trimmed);
    if (m != null) {
      final urlPart = trimmed.substring(0, m.start).trim();
      final parsed = _tryDecodeLooseJsonObject(m.group(1)!);
      if (parsed != null) {
        return (urlPart, parsed);
      }
    }
    return (trimmed, const {});
  }

  static Map<String, dynamic>? _tryDecodeLooseJsonObject(String raw) {
    try {
      final v = jsonDecode(raw);
      if (v is Map) return v.cast<String, dynamic>();
    } catch (_) {
      // Community Legado sources occasionally use single quotes or unquoted keys.
      try {
        var fixed = raw.replaceAll("'", '"');
        fixed = fixed.replaceAllMapped(
          RegExp(r'([{,]\s*)([a-zA-Z_][a-zA-Z0-9_]*)(\s*:)'),
          (m) => '${m[1]}"${m[2]}"${m[3]}',
        );
        final v = jsonDecode(fixed);
        if (v is Map) return v.cast<String, dynamic>();
      } catch (_) {}
    }
    return null;
  }

  /// Parse a Legado `header` JSON string (or loginHeader JSON) into a flat map.
  static Map<String, String> parseHeaderString(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return const {};
    final map = _tryDecodeLooseJsonObject(trimmed);
    if (map == null) return const {};
    return {
      for (final e in map.entries)
        if (e.key.trim().isNotEmpty) e.key.trim(): e.value.toString(),
    };
  }

  /// Build a [LegadoRequestSpec] from a Legado URL template string, replacing
  /// `{{key}}`, `{{page}}`, `{{baseUrl}}`, and optional custom [variables].
  static LegadoRequestSpec buildRequestSpec(
    String rawTemplate, {
    required String baseUrl,
    String key = '',
    int page = 1,
    Map<String, String> variables = const {},
    Map<String, String> sourceHeaders = const {},
  }) {
    final (rawUrlPart, opts) = splitUrlAndOptions(rawTemplate);
    final charsetName = (opts['charset'] ?? '').toString().trim();
    final encodedKey = encodeQueryComponent(key, charsetName: charsetName);

    String interpolate(String input, {required bool encodeKey}) {
      var out = input;
      out = out.replaceAll('{{key}}', encodeKey ? encodedKey : key);
      out = out.replaceAll('{{page}}', '$page');
      out = out.replaceAll('{{baseUrl}}', baseUrl);
      out = out.replaceAll('searchKey', encodeKey ? encodedKey : key);
      out = out.replaceAll('searchPage', '$page');
      // Handle conditional page syntax `<,page_{{page}}>` -> empty on page 1,
      // second branch on page > 1.
      out = out.replaceAllMapped(RegExp(r'<([^<>]*),([^<>]*)>'), (m) {
        return page <= 1 ? (m.group(1) ?? '') : (m.group(2) ?? '');
      });
      // Replace `{{@get:{k}}}` and `{{k}}` from variables.
      out = out.replaceAllMapped(
        RegExp(r'\{\{@get:\{?([^}\s]+)\}?\}\}'),
        (m) => variables[m.group(1)] ?? '',
      );
      for (final entry in variables.entries) {
        out = out.replaceAll('{{${entry.key}}}', entry.value);
      }
      return out;
    }

    final resolvedUrl = resolveUrl(
      baseUrl,
      interpolate(rawUrlPart, encodeKey: true),
    );
    final method = (opts['method'] ?? 'GET').toString().trim().toUpperCase();
    final rawBody = opts['body']?.toString();
    final body = rawBody == null
        ? null
        : interpolate(rawBody, encodeKey: !rawBody.trimLeft().startsWith('{'));

    final headers = <String, String>{
      'User-Agent': defaultUserAgent,
      ...sourceHeaders,
    };
    final optHeaders = opts['headers'];
    if (optHeaders is Map) {
      optHeaders.forEach((k, v) {
        headers[k.toString()] = interpolate(v.toString(), encodeKey: false);
      });
    } else if (optHeaders is String && optHeaders.trim().isNotEmpty) {
      headers.addAll(parseHeaderString(optHeaders));
    }

    final rawWebView = opts['webView'];
    final useWebView =
        rawWebView == true ||
        rawWebView?.toString().trim().toLowerCase() == 'true' ||
        rawWebView?.toString().trim() == '1';
    final webJs = (opts['webJs'] ?? '').toString().trim();
    final jsOpt = (opts['js'] ?? '').toString();
    final sourceRegex = (opts['sourceRegex'] ?? '').toString().trim();

    return LegadoRequestSpec(
      url: resolvedUrl,
      method: method.isEmpty ? 'GET' : method,
      body: body,
      headers: headers,
      charsetName: charsetName,
      useWebView: useWebView,
      webJs: webJs,
      sourceRegex: sourceRegex,
      js: jsOpt,
    );
  }

  /// Decode HTTP response bytes respecting explicit [charsetHint], response
  /// `Content-Type` header, and HTML `<meta charset=...>` declaration.
  static String decodeResponseBytes(
    Uint8List bytes, {
    String charsetHint = '',
    String contentType = '',
  }) {
    String detected = charsetHint.trim().toLowerCase();
    if (detected.isEmpty) {
      final ctMatch = RegExp(
        r'charset=([a-zA-Z0-9_-]+)',
        caseSensitive: false,
      ).firstMatch(contentType);
      if (ctMatch != null) {
        detected = ctMatch.group(1)!.toLowerCase();
      }
    }
    if (detected.isEmpty && bytes.isNotEmpty) {
      final headLen = bytes.length < 2048 ? bytes.length : 2048;
      final headAscii = latin1.decode(bytes.sublist(0, headLen));
      final metaMatch = RegExp(
        r'<meta[^>]+charset=["\x27]?\s*([a-zA-Z0-9_-]+)',
        caseSensitive: false,
      ).firstMatch(headAscii);
      if (metaMatch != null) {
        detected = metaMatch.group(1)!.toLowerCase();
      }
    }

    if (detected == 'gbk' ||
        detected == 'gb2312' ||
        detected == 'gb18030' ||
        detected == 'gb_2312-80') {
      try {
        return gbk.decode(bytes);
      } catch (_) {}
    }
    if (detected == 'big5') {
      try {
        final enc = Charset.getByName('big5');
        if (enc != null) return enc.decode(bytes);
      } catch (_) {}
    }
    try {
      return utf8.decode(bytes);
    } catch (_) {
      try {
        return gbk.decode(bytes);
      } catch (_) {
        return utf8.decode(bytes, allowMalformed: true);
      }
    }
  }

  /// Execute an HTTP request scoped to [source] with isolated cookies and
  /// login headers. Never touches host Fanqie cookies or account state.
  /// 有些站点（起点系、番茄系之外的老站）要求请求必须带 cookie，而 cookie
  /// 只能由站点自己下发：书源里写 `{{cookie.getKey(url,"_csrfToken")}}`，但
  /// 用户从没访问过站点，cookie 罐是空的，接口就一路 `{"code":1,"msg":"失败"}`。
  /// 这里在第一次请求前先访问一次书源主页把 cookie 收下来（每个源只做一次，
  /// 失败静默）。
  static final Set<String> _warmedUpSources = <String>{};

  Future<void> _warmUpCookies(LegadoBookSource source) async {
    if (!source.enabledCookieJar) return;
    final key = source.sourceKey;
    if (_warmedUpSources.contains(key)) return;
    _warmedUpSources.add(key);
    final existing = await _store.getCookieHeader(key);
    if (existing.isNotEmpty) return;
    final home = _originOf(source.bookSourceUrl);
    if (home.isEmpty) return;
    try {
      final req = http.Request('GET', Uri.parse(home))
        ..headers.addAll(parseHeaderString(source.header));
      final resp = await _client.send(req).timeout(const Duration(seconds: 10));
      await resp.stream.drain<void>();
      final setCookie = resp.headers['set-cookie'];
      if (setCookie != null && setCookie.isNotEmpty) {
        await _store.mergeCookiesFromHeader(key, setCookie);
      }
    } catch (_) {
      // 预热失败不影响主请求，最多还是没 cookie。
    }
  }

  static String _originOf(String url) {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || uri.host.isEmpty) return '';
    return '${uri.scheme.isEmpty ? 'https' : uri.scheme}://${uri.host}/';
  }

  Future<LegadoHttpResponse> send(
    LegadoRequestSpec spec, {
    LegadoBookSource? source,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    // 内联数据 URI：`data:;base64,<b64>,<extra>` / `data:,<text>`
    if (spec.url.toLowerCase().startsWith('data:')) {
      return _inlineDataResponse(spec.url);
    }

    // `Uri.parse` 在地址畸形时抛 FormatException——书源拿 `##` 正则拼出来的
    // 地址经常带空格、残留片段，这个异常一路冒到界面就是闪退。改成「无效地址
    // 当作空响应」，交给规则层按「没取到内容」正常降级。
    final uri = Uri.tryParse(spec.url.trim());
    if (uri == null || uri.host.isEmpty || !uri.hasScheme) {
      return LegadoHttpResponse(
        url: spec.url,
        statusCode: 0,
        body: '',
        bodyBytes: Uint8List(0),
        headers: const {},
      );
    }
    final headers = <String, String>{...spec.headers};

    if (source != null) {
      await _warmUpCookies(source);
      try {
        final loginHdr = await _store.getLoginHeader(source.sourceKey);
        if (loginHdr.isNotEmpty) {
          headers.addAll(parseHeaderString(loginHdr));
        }
      } catch (_) {
        // Optional per-source login header storage failure must not fail requests.
      }
      if (source.enabledCookieJar) {
        try {
          final cookie = await _store.getCookieHeader(source.sourceKey);
          if (cookie.isNotEmpty &&
              !headers.keys.any((k) => k.toLowerCase() == 'cookie')) {
            headers['Cookie'] = cookie;
          }
        } catch (_) {
          // Optional cookie jar failure degrades to cookieless request.
        }
      }
    }

    if (spec.useWebView && source != null) {
      try {
        final wv = await LegadoWebViewClient.fetch(
          source: source,
          url: spec.url,
          method: spec.method,
          body: spec.body,
          js: spec.webJs.isEmpty ? null : spec.webJs,
          sourceRegex: spec.sourceRegex.isEmpty ? null : spec.sourceRegex,
          headers: headers,
          store: _store,
        );
        final bodyText = wv.jsResult.isNotEmpty ? wv.jsResult : wv.html;
        return LegadoHttpResponse(
          url: wv.url.isNotEmpty ? wv.url : spec.url,
          statusCode: wv.statusCode,
          body: bodyText,
          bodyBytes: Uint8List.fromList(utf8.encode(bodyText)),
          headers: wv.cookieHeader.isEmpty
              ? const {}
              : {'set-cookie': wv.cookieHeader},
        );
      } on LegadoWebViewUnavailableException catch (error) {
        // 桌面端 / 测试环境没有原生 WebView，人机验证也取消不了。
        // 书源写 `webView:true` 多半只是「这站有前端加密，普通请求也能拿到
        // HTML」。直接整条请求失败，表现为搜索/详情空空如也；这里降级成
        // 普通 HTTP 再试一次，拿不到再说（日志里留一行，别装成功）。
        if (error.cancelled) rethrow;
        AppLog.w('legado', 'WebView 不可用，降级普通请求：${spec.url}', error: error);
      }
    }

    var method = spec.method;
    var requestBody = spec.body;
    var current = uri;
    var redirects = 0;
    final visited = <String>{uri.toString()};
    http.StreamedResponse streamed;

    // 自己跟重定向：`http` 包遇到重定向会抛 ClientException，遇到非 http(s)
    // 的 Location 抛 ArgumentError、遇到畸形 Location 抛 FormatException，
    // 这三种异常都不是书源能处理的（Legado 里 OkHttp 也只是跟着走、超限才抛）。
    // 统一收在这里：最多 kLegadoMaxRedirects 跳，遇到环/非 http(s)/畸形地址
    // 就把最后一次响应原样交出去。
    while (true) {
      final req = http.Request(method, current)
        ..headers.addAll(headers)
        ..followRedirects = false;
      if (spec.bodyBytes != null && method != 'GET' && method != 'HEAD') {
        req.bodyBytes = spec.bodyBytes!;
        if (!req.headers.keys.any((k) => k.toLowerCase() == 'content-type')) {
          req.headers['Content-Type'] = 'application/octet-stream';
        }
      } else if (requestBody != null && method != 'GET' && method != 'HEAD') {
        final cs = spec.charsetName.toLowerCase();
        var body = requestBody;
        final isForm = !body.trimLeft().startsWith('{');
        if (isForm && _hasNonAscii(body)) {
          // 表单体里的中文必须百分号编码：腾讯漫画这类站点的签名是按
          // `java.encodeURI(value)` 拼出来的（`key_word=%E6%96%97...`），
          // 服务器会拿原始 body 重算签名，发裸中文就 403。
          body = _percentEncodeNonAscii(body);
        }
        if (cs == 'gbk' || cs == 'gb2312' || cs == 'gb18030') {
          req.bodyBytes = gbk.encode(body);
        } else {
          req.bodyBytes = utf8.encode(body);
        }
        if (!req.headers.keys.any((k) => k.toLowerCase() == 'content-type')) {
          req.headers['Content-Type'] = body.trimLeft().startsWith('{')
              ? 'application/json; charset=utf-8'
              : 'application/x-www-form-urlencoded';
        }
      }

      streamed = await _client.send(req).timeout(timeout);
      final location = streamed.headers['location'];
      final isRedirect =
          streamed.statusCode >= 300 &&
          streamed.statusCode < 400 &&
          location != null &&
          location.trim().isNotEmpty;
      if (!isRedirect) break;
      if (redirects >= kLegadoMaxRedirects) {
        // 跳数超限：把这次 3xx 原样返回，别再往下跟（否则就是死循环）。
        break;
      }
      var next = _resolveRedirectTarget(current, location);
      if (next == null) break;
      next = _migrateRedirectTarget(current, next, streamed.statusCode);
      if (!visited.add(next.toString())) break;
      redirects++;
      // 301/302/303 语义上会把 POST 变成 GET，且丢掉请求体。
      if (streamed.statusCode == 303 ||
          (streamed.statusCode != 307 && streamed.statusCode != 308)) {
        method = 'GET';
        requestBody = null;
      }
      current = next;
    }

    final bytes = await _readCappedBody(streamed.stream).timeout(timeout);
    final respHeaders = <String, String>{...streamed.headers};

    if (source != null && source.enabledCookieJar) {
      final setCookie = respHeaders['set-cookie'];
      if (setCookie != null && setCookie.isNotEmpty) {
        try {
          await _store.mergeCookiesFromHeader(source.sourceKey, setCookie);
        } catch (_) {
          // Cookie persistence failure must not discard a successful HTTP response.
        }
      }
    }

    final body = decodeResponseBytes(
      bytes,
      charsetHint: spec.charsetName,
      contentType: respHeaders['content-type'] ?? '',
    );

    return LegadoHttpResponse(
      url: streamed.request?.url.toString() ?? current.toString(),
      statusCode: streamed.statusCode,
      body: body,
      bodyBytes: bytes,
      headers: respHeaders,
    );
  }

  /// 站点换域名时的兜底：301/308 到「新域名首页」而又丢了原路径。
  ///
  /// 有的源整站 301 到 `新域名/`，客户端跟过去只会读到首页（首页上也有
  /// `<h1>`/目录类节点），于是详情读成「另一本书」、目录读成整页链接。书源里
  /// 写的是旧域名，用户书架上的老书 URL 也是旧域名，这类「详情和目录都是空/
  /// 是别人」的报障就都落在这里。
  ///
  /// 只在「永久迁移 + 换了 host + 目标路径是根 + 原路径不是根」时把原路径搬
  /// 到新域名上重试一次，其余情况照旧跟随，不做猜测。
  @visibleForTesting
  static Uri debugMigrateRedirectTarget(Uri c, Uri n, int s) =>
      _migrateRedirectTarget(c, n, s);

  static Uri _migrateRedirectTarget(Uri current, Uri next, int statusCode) {
    if (statusCode != 301 && statusCode != 308) return next;
    if (next.host.isEmpty || next.host == current.host) return next;
    if (next.path.isNotEmpty && next.path != '/') return next;
    if (current.path.isEmpty || current.path == '/') return next;
    final query = current.hasQuery
        ? current.query
        : (next.hasQuery ? next.query : null);
    return next.replace(path: current.path, query: query);
  }

  /// 解析一次重定向的目标地址；非 http(s)、畸形地址一律返回 null（当作终点）。
  static Uri? _resolveRedirectTarget(Uri base, String location) {
    final raw = location.trim();
    if (raw.isEmpty) return null;
    Uri? next;
    try {
      next = base.resolve(raw);
    } catch (_) {
      try {
        next = Uri.parse(raw);
      } catch (_) {
        return null;
      }
    }
    final scheme = next.scheme.toLowerCase();
    if (scheme != 'http' && scheme != 'https') return null;
    if (next.host.isEmpty) return null;
    return next;
  }

  /// 读响应体，最多 [kLegadoMaxBodyBytes]（超出直接截断）。
  ///
  /// 超时交给调用方的 `Future.timeout`：`Stream.timeout` 会给每个事件重置一次
  /// `Timer`，在 widget 测试的 fake async 里这些 Timer 永远不触发，整个请求就
  /// 挂死在「目录一直转圈」。
  Future<Uint8List> _readCappedBody(Stream<List<int>> stream) async {
    final builder = BytesBuilder(copy: false);
    await for (final chunk in stream) {
      builder.add(chunk);
      if (builder.length >= kLegadoMaxBodyBytes) break;
    }
    final bytes = builder.takeBytes();
    if (bytes.length > kLegadoMaxBodyBytes) {
      return Uint8List.sublistView(bytes, 0, kLegadoMaxBodyBytes);
    }
    return bytes;
  }
}
