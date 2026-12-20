/// JavaScript bootstrap that recreates Legado's scripting surface inside the
/// pure-Dart `js_interpreter`: `java`, `cookie`, `cache`, `source`, `book`,
/// `chapter`, plus the helper wrappers Legado returns from `java.connect`,
/// `java.getElement` etc.
///
/// Every host capability is reached through `sendMessage` (synchronous) or
/// `sendMessageAsync` (network / WebView). Argument counts are fixed per call so
/// the Dart side always receives a `List`; the single exception is a one-argument
/// call, which arrives as the bare value. `LegadoJsEngine._args` normalises both.
///
/// Keep this file dependency free: it is evaluated before `jsLib` and before the
/// user rule, so it may only rely on ES5 syntax plus the object-literal getters
/// the interpreter already supports elsewhere in this project.
const String legadoJsBootstrap = r'''
/* 整体包在函数里：bootstrap 里的 `var java` / `var cache` 等只做函数局部变量，
   真正的可见性通过下面的 globalThis 赋值提供。这样书源脚本自己写
   `let cache = ...` 时不会与宿主绑定冲突（js_interpreter 会报 TDZ）。 */
(function () {
/* js_interpreter 的 Date.prototype.toLocaleString 目前返回对象（String() 后是
   "[object Object]"），书源里大量用它格式化章节时间，这里改成字符串实现。 */
(function () {
  function _pad(n) { n = String(n); return n.length < 2 ? '0' + n : n; }
  Date.prototype.toLocaleString = function (locale, opts) {
    var y = this.getFullYear();
    var mo = _pad(this.getMonth() + 1);
    var day = _pad(this.getDate());
    var h = _pad(this.getHours());
    var mi = _pad(this.getMinutes());
    var sec = _pad(this.getSeconds());
    return y + '/' + mo + '/' + day + ' ' + h + ':' + mi + ':' + sec;
  };
})();

/* 宿主把裸 `eval(X)` 改写成 `eval(__legadoPrepare(X))`，让 eval 保持 direct
   语义（脚本里声明的函数在自己的递归调用里可见）。真正的实现在 jsLib 的
   eval 包装里；jsLib 没加载时这里兜一层直通，免得 ReferenceError。 */
if (typeof globalThis.__legadoPrepare !== 'function') {
  globalThis.__legadoPrepare = function (code) { return code; };
}

/* ─────────────────────────── small helpers ─────────────────────────── */
function _isArray(v) { return Object.prototype.toString.call(v) === '[object Array]'; }
function _isObj(v) { return v !== null && typeof v === 'object'; }
function _str(v) {
  if (v === null || v === undefined) return '';
  if (typeof v === 'string') return v;
  if (typeof v === 'number' || typeof v === 'boolean') return String(v);
  if (_isArray(v)) {
    var out = [];
    for (var i = 0; i < v.length; i++) out.push(_str(v[i]));
    return out.join('\n');
  }
  try { return JSON.stringify(v); } catch (e) { return String(v); }
}
function _num(v) { var n = Number(v); return isNaN(n) ? 0 : n; }
function _bool(v) { return v === true || v === 'true' || v === 1 || v === '1'; }
function _nz(v) { return v === undefined || v === null ? '' : _str(v); }

/* Legado hands scripts parsed JSON where it can, `result.title` must work. */
function _jsonOrString(s) {
  var t = _str(s).trim();
  if (!t) return s;
  var head = t.charAt(0);
  if (head === '{' || head === '[') {
    try {
      var parsed = _attachJsonToString(JSON.parse(t));
      return globalThis.__legadoWrapResult === true
        ? _wrapHtmlElementList(parsed)
        : parsed;
    } catch (e) { return s; }
  }
  return s;
}

/* 规则链里「选择器段 → JS 段」传给 `result` 的是上一段选出来的 HTML 片段
   数组（示例源A：第一段 `<js>` 拼好整页 HTML，中间一段 `a` 取出所有
   链接，第二段 `<js>` 里写 `item.text()` / `item.attr('href')`）。Legado 传
   下来的是 Jsoup Element，我们只有字符串，这些调用就是 `not a function`。
   这里把「每个元素都是 HTML 片段」的字符串数组包成元素对象，其余数组原样
   返回（普通字符串数组仍按字符串用）。 */
function _wrapHtmlElementList(v) {
  if (!Array.isArray(v) || v.length === 0) return v;
  for (var i = 0; i < v.length; i++) {
    var s = v[i];
    if (typeof s !== 'string') return v;
    var t = s.replace(/^\s+/, '');
    if (t.charAt(0) !== '<' || t.indexOf('>') < 0) return v;
  }
  return _wrapElements(v);
}

/* Legado 的 Rhino 里 `<js>` 的 `result` 是**响应原文**（字符串），书源普遍写
   `result = String(result).replace(...)`。我们为了支持 `result.title` 这类写法
   把 JSON 解析成了对象，`String(obj)` 就变成 `[object Object]`，规则全部落空。
   这里给解析出来的对象挂一个不可枚举的 `toString`，两种写法就都能工作。 */
function _attachJsonToString(v) {
  if (v === null || typeof v !== 'object') return v;
  if (Array.isArray(v)) {
    for (var i = 0; i < v.length; i++) _attachJsonToString(v[i]);
  } else {
    for (var k in v) _attachJsonToString(v[k]);
  }
  try {
    Object.defineProperty(v, 'toString', {
      value: function () { return JSON.stringify(this); },
      enumerable: false,
      configurable: true,
      writable: true
    });
  } catch (e) {
    try { v.toString = function () { return JSON.stringify(this); }; } catch (e2) {}
  }
  return v;
}

/* ─────────────────────── HTTP / WebView responses ──────────────────── */
/* 书源里同一个属性两种写法都有人用：`res.body()` 和 `res.body`（当值用）、
   `res.code()` 和 `res.code >= 200`（当数字比较）。把取值器做成「函数 +
   valueOf/toString」，两种写法都能拿到真实值，避免照抄 Legado 的
   `raw().code()` / `raw().toString()` 风格时静默失败。 */
function _numAccessor(v) {
  var f = function () { return v; };
  f.valueOf = function () { return v; };
  f.toString = function () { return String(v); };
  return f;
}
function _strAccessor(v) {
  var f = function () { return v; };
  f.valueOf = function () { return v; };
  f.toString = function () { return v; };
  return f;
}
function _wrapResponse(r) {
  var raw = r === null || r === undefined ? {} : r;
  var hdrs = raw.headers ? raw.headers : {};
  var code = raw.code !== null && raw.code !== undefined ? Number(raw.code) : 0;
  var msg = raw.message !== null && raw.message !== undefined ? String(raw.message) : '';
  var url = raw.url !== null && raw.url !== undefined ? String(raw.url) : '';
  var bodyText = raw.body !== null && raw.body !== undefined ? String(raw.body) : '';
  var time = raw.time !== null && raw.time !== undefined ? Number(raw.time) : 0;
  var rawResponse = {
    code: _numAccessor(code),
    statusCode: _numAccessor(code),
    message: _strAccessor(msg),
    url: _strAccessor(url),
    headers: function () { return hdrs; },
    body: function () { return resp.body(); },
    isSuccessful: function () { return code >= 200 && code < 300; },
    toString: function () {
      return 'Response{protocol=http/1.1, code=' + code + ', message=' + msg + ', url=' + url + '}';
    }
  };
  var resp = {
    body: _strAccessor(bodyText),
    url: _strAccessor(url),
    code: _numAccessor(code),
    statusCode: _numAccessor(code),
    message: _strAccessor(msg),
    /* StrResponse.callTime()：本次请求耗时（毫秒），书源用它挑最快线路。 */
    callTime: _numAccessor(time),
    headers: function () { return hdrs; },
    header: function (name) {
      var target = String(name === undefined ? '' : name).toLowerCase();
      for (var k in hdrs) {
        if (String(k).toLowerCase() === target) return String(hdrs[k]);
      }
      return '';
    },
    cookie: function (name) {
      var sc = hdrs['set-cookie'] || hdrs['Set-Cookie'] || '';
      var target = String(name === undefined ? '' : name);
      var m = String(sc).match(new RegExp('(?:^|[;,]\\s*)' + target + '=([^;\\s,]+)'));
      return m ? m[1] : '';
    },
    cookies: function () {
      var sc = hdrs['set-cookie'] || hdrs['Set-Cookie'] || '';
      var out = {};
      var parts = String(sc).split(/,(?=[^;]+=)/);
      for (var i = 0; i < parts.length; i++) {
        var kv = String(parts[i]).split(';')[0];
        var eq = kv.indexOf('=');
        if (eq > 0) out[kv.substring(0, eq).trim()] = kv.substring(eq + 1).trim();
      }
      return out;
    },
    isSuccessful: function () { return code >= 200 && code < 300; },
    /* Legado 的 `StrResponse.raw()` 返回 okhttp Response，书源常写
       `res[k].raw().code()` / `res[k].raw().toString()`。 */
    raw: function () { return rawResponse; },
    toString: function () { return bodyText; }
  };
  return resp;
}

/* ─────────────────────────── DOM elements ─────────────────────────── */
function _wrapElement(html) {
  var s = html === null || html === undefined ? '' : String(html);
  var el = {
    toString: function () { return s; },
    valueOf: function () { return s; },
    // Dart 侧偶尔会把元素塞进 jsonEncode（段落链的中间结果），没这个就会
    // 抛「Converting object to an encodable object failed」。
    toJSON: function () { return s; },
    html: function () { return s; },
    outerHtml: function () { return s; },
    text: function () { return sendMessage('legado_elem_text', s); },
    ownText: function () { return sendMessage('legado_elem_text', s); },
    attr: function (name) { return sendMessage('legado_elem_attr', s, _str(name)); },
    attrs: function () { return sendMessage('legado_elem_attrs', s); },
    hasAttr: function (name) { return el.attr(name) !== ''; },
    select: function (rule) { return _wrapElements(sendMessage('legado_select_in', s, _str(rule), baseUrl)); },
    selectFirst: function (rule) {
      var list = sendMessage('legado_select_in', s, _str(rule), baseUrl);
      return _wrapElement(_isArray(list) && list.length > 0 ? list[0] : '');
    },
    size: function () { return 1; },
    get: function (i) { return Number(i) === 0 ? el : _wrapElement(''); },
    val: function () { return el.attr('value'); },
    is: function () { return false; }
  };
  return el;
}

function _wrapElements(arr) {
  var list = [];
  var src = _isArray(arr) ? arr : (arr === null || arr === undefined || arr === '' ? [] : [arr]);
  for (var i = 0; i < src.length; i++) list.push(_wrapElement(src[i]));
  list.toArray = function () { return list; };
  list.text = function () {
    var out = [];
    for (var i = 0; i < list.length; i++) out.push(list[i].text());
    return out.join('\n');
  };
  list.size = function () { return list.length; };
  list.get = function (i) { return list[Number(i)] || _wrapElement(''); };
  return list;
}

/* ─────────────────────────────── java ─────────────────────────────── */
var java = {};

/* network */
/* ── 同步取网（thread 内用） ─────────────────────────────────────────────
   社区「域名探测」脚本把请求塞进 `new java.lang.Thread(function(){ ... })`
   里批量跑，随后 `join()` 收集结果——这要求线程体里的网络调用是**同步**的。
   宿主只有异步通道，所以这里用「缓存命中即返回、未命中抛预取标记」实现阻塞
   语义：宿主看到标记会真发一次请求，然后整段脚本重跑，第二次命中缓存。
   `__legadoSyncRegion` 由 shim 的 Thread 在调用线程体期间置为 > 0。 */
globalThis.__legadoSyncRegion = 0;

function __legadoSyncFetch(url, headers) {
  var payload = JSON.stringify({
    url: String(url),
    headers: headers && typeof headers === 'object' ? headers : {}
  });
  var raw = '';
  try {
    raw = String(sendMessage('legado_http_prefetch_lookup', payload) || '');
  } catch (e) {
    raw = '';
  }
  if (!raw) throw new Error('__LEGADO_HTTP_PREFETCH__' + payload);
  var parsed = null;
  try {
    parsed = JSON.parse(raw);
  } catch (e) {
    parsed = null;
  }
  if (!parsed || typeof parsed !== 'object') {
    return { code: 0, body: '', headers: {}, url: String(url) };
  }
  /* 预取缓存只存了 `{code, body, headers}`，而 `StrResponse.raw().toString()`
     与 `resp.url()` 都要 URL：不补的话脚本拿到的是一串 Dart 的 Response 描述。 */
  if (parsed.url === undefined || parsed.url === null) {
    parsed.url = String(url);
  }
  return parsed;
}

java.ajax = function (url, timeout) {
  if ((Number(globalThis.__legadoSyncRegion) || 0) > 0) {
    var r = __legadoSyncFetch(url, {});
    return r.code >= 400 ? '' : String(r.body == null ? '' : r.body);
  }
  return sendMessageAsync('legado_ajax', _str(url), _num(timeout));
};
/* `ajaxAll` 在 Legado 里是**同步**的：社区源的「目录分页合并」脚本
   （`combine_chapter_page_html.js` 这类靠 `eval(java.importScript(...))` 执行的
   运行期脚本）都是直接 `all_conn = java.ajaxAll(urls)` 然后立刻读
   `all_conn[i].code()`。运行期脚本走的是 `eval`，宿主无法给它注入 `await`，
   async 版本只会把 Promise 交回去，导致 `code is not a function` ——
   表现就是「目录、正文为空」。

   所以这里做成双模式：同步执行期（`__legadoSyncHost`，由宿主在同步路径和
   `eval` 体内置位）返回真数组，未命中缓存时抛预取标记让宿主补请求重跑；
   其余情况仍返回 Promise，供 `await` 注入后的异步脚本使用。 */
java.ajaxAll = function (urls, skipRateLimit) {
  var payload = _isArray(urls) ? urls : [urls];
  var out = [];
  for (var j = 0; j < payload.length; j++) {
    out.push(_wrapResponse(__legadoSyncFetch(payload[j], {})));
  }
  return out;
};
java.ajaxTestAll = async function (urls, timeout, skipRateLimit) {
  var payload = _isArray(urls) ? urls : [urls];
  var list = await sendMessageAsync('legado_ajax_test_all', payload, _num(timeout), _bool(skipRateLimit));
  var out = [];
  for (var i = 0; i < (list || []).length; i++) out.push(_wrapResponse(list[i]));
  return out;
};
java.connect = function (url, header, timeout) {
  if ((Number(globalThis.__legadoSyncRegion) || 0) > 0) {
    return _wrapResponse(__legadoSyncFetch(url, header));
  }
  return sendMessageAsync('legado_connect', _str(url), header === undefined ? null : header, _num(timeout))
      .then(function (r) { return _wrapResponse(r); });
};
/* Aliases produced by LegadoJsEngine.liftAsyncHostCalls(). */
/* `java.get(url, ...)` returns the response body as a string (Legado
   semantics), while `java.get(key)` reads a rule variable. */
java.__httpGet = async function (url, header, timeout) {
  var r = await sendMessageAsync('legado_http_get', _str(url),
      header === undefined ? null : header, _num(timeout));
  if (r === null || r === undefined) return '';
  return r.body !== undefined && r.body !== null ? String(r.body) : String(r);
};
java.get = function (a, b, c) {
  if (arguments.length <= 1) return sendMessage('legado_get_var', _str(a));
  if ((Number(globalThis.__legadoSyncRegion) || 0) > 0) {
    var r = __legadoSyncFetch(a, b);
    return String(r.body == null ? '' : r.body);
  }
  return java.__httpGet(a, b, c);
};
java.post = async function (url, body, header, timeout) {
  return _wrapResponse(await sendMessageAsync('legado_post', _str(url), _str(body), header === undefined ? null : header, _num(timeout)));
};
java.head = async function (url, header, timeout) {
  return _wrapResponse(await sendMessageAsync('legado_head', _str(url), header === undefined ? null : header, _num(timeout)));
};
java.webView = async function (html, url, js, cacheFirst) {
  return await sendMessageAsync('legado_webview', _nz(html), _nz(url), _nz(js), _bool(cacheFirst));
};
java.webViewGetSource = async function (html, url, js, sourceRegex, cacheFirst) {
  return await sendMessageAsync('legado_webview_source', _nz(html), _nz(url), _nz(js), _nz(sourceRegex), _bool(cacheFirst));
};
java.webViewGetOverrideUrl = async function (html, url, js, overrideUrlRegex, cacheFirst) {
  return await sendMessageAsync('legado_webview_override', _nz(html), _nz(url), _nz(js), _nz(overrideUrlRegex), _bool(cacheFirst));
};
java.startBrowser = async function (url, title, html) {
  return _wrapResponse(await sendMessageAsync('legado_start_browser', _str(url), _nz(title), _nz(html)));
};
java.startBrowserAwait = async function (url, title, refetchAfterSuccess, html) {
  return _wrapResponse(await sendMessageAsync('legado_start_browser_await', _str(url), _nz(title), _bool(refetchAfterSuccess), _nz(html)));
};
java.getVerificationCode = async function (imageUrl) {
  return await sendMessageAsync('legado_verification_code', _str(imageUrl));
};
// 动态地址的 importScript 只补拉一次：拉不到就按 Legado 的语义报错，
// 否则重跑循环会一直重试同一个坏地址。
var __legadoImportTried = (globalThis.__legadoImportTried =
  globalThis.__legadoImportTried || {});
java.importScript = function (path) {
  var target = _str(path);
  var code = sendMessage('legado_import_script', target);
  if (!code) {
    // 预取阶段只扫得到**字面量**地址；书源里 `t_url="https://…"; importScript(t_url)`
    // 这种运行期才确定的地址只能现拉。宿主通道是同步的（拿不到网络结果），
    // 这里按 `java.ajax` 的既有约定抛「预取标记」：宿主补一次请求后整段脚本
    // 重跑，第二轮的 `_readCachedScript` 就命中了。
    // 第二次还拿不到（镜像回了 HTML / 404）才报错，否则重跑会无限循环。
    if (!__legadoImportTried[target]) {
      __legadoImportTried[target] = true;
      throw new Error(
        '__LEGADO_HTTP_PREFETCH__' +
          JSON.stringify({ url: target, method: 'GET', script: true })
      );
    }
    // Legado 在这里是 `throw NoStackTraceException("$path 内容获取失败或者为空")`。
    // 返回空串只会让 `eval(String(java.importScript(url)))` 抛一句
    // `SyntaxError: Unexpected end of input`，完全看不出是哪个脚本没拉到。
    throw new Error(target + ' 内容获取失败或者为空');
  }
  // 间接 eval：脚本里的 `function xxx()` 要落进全局作用域，书源下一行才会
  // 直接调用它（`eval(String(java.importScript(url))); get_qd_chapter_list()`）。
  // 直接 eval 会把声明留在本函数的局部作用域里，函数看不见。
  try {
    (0, eval)(code);
  } catch (e) {
    try { eval(code); } catch (e2) {}
  }
  // 返回的是**已做异步改写**的源码，书源再写一次
  // `eval(String(java.importScript(u)))` 也是幂等的，不会用原文覆盖掉全局版本。
  return code;
};
java.cacheFile = async function (url, saveTime) {
  return await sendMessageAsync('legado_cache_file', _str(url), _num(saveTime));
};
java.downloadFile = async function (url) {
  return await sendMessageAsync('legado_download_file', _str(url));
};
java.getCookie = function (tag, key) {
  return sendMessage('legado_get_cookie', _str(tag), key === undefined || key === null ? null : _str(key));
};

/* files (sandboxed to the app cache directory) */
java.getFile = function (path) {
  var resolved = sendMessage('legado_file_resolve', _str(path));
  return {
    path: resolved,
    absolutePath: resolved,
    name: (function () {
      var p = _str(resolved);
      var i = p.lastIndexOf('/');
      return i >= 0 ? p.substring(i + 1) : p;
    })(),
    exists: function () { return sendMessage('legado_file_exists', resolved) === true; },
    isFile: function () { return sendMessage('legado_file_exists', resolved) === true; },
    isDirectory: function () { return sendMessage('legado_file_exists', resolved) === true ? false : false; },
    length: function () { return _num(sendMessage('legado_file_length', resolved)); },
    readText: function (charset) { return sendMessage('legado_file_read_text', resolved, _str(charset)); },
    readBytes: function () { return sendMessage('legado_file_read_hex', resolved); },
    writeText: function (text) { return sendMessage('legado_file_write_text', resolved, _str(text)) === true; },
    delete: function () { return sendMessage('legado_file_delete', resolved) === true; },
    toString: function () { return resolved; }
  };
};
java.readFile = function (path) { return sendMessage('legado_file_read_hex', _str(path)); };
java.readTxtFile = function (path, charset) { return sendMessage('legado_file_read_text', _str(path), _str(charset)); };
java.deleteFile = function (path) { return sendMessage('legado_file_delete', _str(path)) === true; };
java.writeTxtFile = function (path, text) { return sendMessage('legado_file_write_text', _str(path), _str(text)) === true; };

/* bytes & text */
java.strToBytes = function (s, charset) { return sendMessage('legado_str_to_bytes', _str(s), _str(charset)); };
java.bytesToStr = function (bytes, charset) { return sendMessage('legado_bytes_to_str', _str(bytes), _str(charset)); };
java.base64Encode = function (s, flags) { return sendMessage('legado_base64_encode', _str(s), _num(flags)); };
java.base64Decode = function (s, charsetOrFlags) {
  if (typeof charsetOrFlags === 'number') return sendMessage('legado_base64_decode', _str(s), '', _num(charsetOrFlags));
  return sendMessage('legado_base64_decode', _str(s), _str(charsetOrFlags), 0);
};
java.base64DecodeToByteArray = function (s, flags) {
  return sendMessage('legado_base64_decode_bytes', _str(s), _num(flags));
};
java.hexDecodeToByteArray = function (hex) { return sendMessage('legado_hex_decode_bytes', _str(hex)); };
java.hexDecodeToString = function (hex) { return sendMessage('legado_hex_decode', _str(hex), ''); };
java.hexEncodeToString = function (s) { return sendMessage('legado_hex_encode', _str(s)); };
java.encodeURI = function (s, enc) { return sendMessage('legado_encode_uri', _str(s), _str(enc)); };
java.htmlFormat = function (s) { return sendMessage('legado_html_format', _str(s)); };
java.t2s = function (s) { return sendMessage('legado_t2s', _str(s)); };
java.s2t = function (s) { return sendMessage('legado_s2t', _str(s)); };
java.toNumChapter = function (s) { return sendMessage('legado_to_num_chapter', _str(s)); };
java.toURL = function (url, base) {
  var p = sendMessage('legado_to_url', _str(url), _nz(base));
  var parsed = _isObj(p) ? p : {};
  return {
    protocol: parsed.protocol ? String(parsed.protocol) : '',
    host: parsed.host ? String(parsed.host) : '',
    origin: parsed.origin ? String(parsed.origin) : '',
    pathname: parsed.pathname ? String(parsed.pathname) : '',
    searchParams: parsed.searchParams ? parsed.searchParams : {},
    href: parsed.href ? String(parsed.href) : _str(url),
    toString: function () { return parsed.href ? String(parsed.href) : _str(url); }
  };
};

/* digest & crypto */
java.md5Encode = function (s) { return sendMessage('legado_md5', _str(s), false); };
java.md5Encode16 = function (s) { return sendMessage('legado_md5', _str(s), true); };
java.digestHex = function (data, algorithm) { return sendMessage('legado_digest_hex', _str(data), _str(algorithm)); };
java.digestBase64Str = function (data, algorithm) { return sendMessage('legado_digest_base64', _str(data), _str(algorithm)); };
java.HMacHex = function (data, algorithm, key) { return sendMessage('legado_hmac_hex', _str(data), _str(algorithm), _str(key)); };
java.HMacBase64 = function (data, algorithm, key) { return sendMessage('legado_hmac_base64', _str(data), _str(algorithm), _str(key)); };
java.hmacHex = java.HMacHex;
java.hmacBase64 = java.HMacBase64;

java.createSymmetricCrypto = function (transformation, key, iv) {
  var trans = _str(transformation);
  var k = _str(key);
  var v = _nz(iv);
  var api = {
    transformation: trans,
    setIv: function (next) { v = _nz(next); return api; },
    encrypt: function (data) { return sendMessage('legado_symmetric_crypto', 'encryptHex', trans, k, v, _str(data)); },
    encryptHex: function (data) { return sendMessage('legado_symmetric_crypto', 'encryptHex', trans, k, v, _str(data)); },
    encryptBase64: function (data) { return sendMessage('legado_symmetric_crypto', 'encryptBase64', trans, k, v, _str(data)); },
    decrypt: function (data) { return sendMessage('legado_symmetric_crypto', 'decryptAuto', trans, k, v, _str(data)); },
    decryptStr: function (data) { return sendMessage('legado_symmetric_crypto', 'decryptAuto', trans, k, v, _str(data)); },
    decryptHexStr: function (data) { return sendMessage('legado_symmetric_crypto', 'decryptHex', trans, k, v, _str(data)); }
  };
  return api;
};

function _cryptoOp(op, transformation, key, iv, data) {
  return sendMessage('legado_symmetric_crypto', op, _str(transformation), _str(key), _nz(iv), _str(data));
}
/* Deprecated helpers kept by Legado for compatibility. */
java.aesEncodeToString = function (data, key, transformation, iv) { return _cryptoOp('encryptHex', transformation, key, iv, data); };
java.aesEncodeToBase64String = function (data, key, transformation, iv) { return _cryptoOp('encryptBase64', transformation, key, iv, data); };
java.aesDecodeToString = function (data, key, transformation, iv) { return _cryptoOp('decryptAuto', transformation, key, iv, data); };
java.aesBase64DecodeToString = function (data, key, transformation, iv) { return _cryptoOp('decryptAuto', transformation, key, iv, data); };
java.aesEncodeArgsBase64Str = function (data, key, mode, padding, iv) {
  return sendMessage('legado_symmetric_crypto_args', 'encryptBase64', 'AES', _str(mode), _str(padding), _str(data), _str(key), _nz(iv));
};
java.aesDecodeArgsBase64Str = function (data, key, mode, padding, iv) {
  return sendMessage('legado_symmetric_crypto_args', 'decryptBase64', 'AES', _str(mode), _str(padding), _str(data), _str(key), _nz(iv));
};
java.desEncodeToString = function (data, key, transformation, iv) { return _cryptoOp('encryptHex', transformation, key, iv, data); };
java.desEncodeToBase64String = function (data, key, transformation, iv) { return _cryptoOp('encryptBase64', transformation, key, iv, data); };
java.desDecodeToString = function (data, key, transformation, iv) { return _cryptoOp('decryptAuto', transformation, key, iv, data); };
java.desBase64DecodeToString = function (data, key, transformation, iv) { return _cryptoOp('decryptAuto', transformation, key, iv, data); };
java.tripleDESEncodeBase64Str = function (data, key, mode, padding, iv) { return _cryptoOp('encryptBase64', 'DESede/' + mode + '/' + padding, key, iv, data); };
java.tripleDESDecodeStr = function (data, key, mode, padding, iv) { return _cryptoOp('decryptAuto', 'DESede/' + mode + '/' + padding, key, iv, data); };
java.tripleDESEncodeArgsBase64Str = function (data, key, mode, padding, iv) {
  return sendMessage('legado_symmetric_crypto_args', 'encryptBase64', 'DESede', _str(mode), _str(padding), _str(data), _str(key), _nz(iv));
};
java.tripleDESDecodeArgsBase64Str = function (data, key, mode, padding, iv) {
  return sendMessage('legado_symmetric_crypto_args', 'decryptBase64', 'DESede', _str(mode), _str(padding), _str(data), _str(key), _nz(iv));
};
/* Asymmetric crypto / signature（对齐 hutool AsymmetricCrypto / Sign） */
java.createAsymmetricCrypto = function (transformation) {
  var trans = _str(transformation) || 'RSA';
  var id = sendMessage('legado_rsa_new', trans);
  var api = {
    transformation: trans,
    setPrivateKey: function (key) {
      sendMessage('legado_rsa_set_key', id, 'private', _str(key));
      return api;
    },
    setPublicKey: function (key) {
      sendMessage('legado_rsa_set_key', id, 'public', _str(key));
      return api;
    },
    encrypt: function (data, usePublicKey) {
      return sendMessage('legado_rsa_op', id, 'encrypt', _str(data), usePublicKey !== false);
    },
    encryptHex: function (data, usePublicKey) {
      return sendMessage('legado_rsa_op', id, 'encryptHex', _str(data), usePublicKey !== false);
    },
    encryptBase64: function (data, usePublicKey) {
      return sendMessage('legado_rsa_op', id, 'encryptBase64', _str(data), usePublicKey !== false);
    },
    decrypt: function (data, usePublicKey) {
      /* hutool 语义：解密默认用私钥 */
      return sendMessage('legado_rsa_op', id, 'decrypt', _str(data), usePublicKey === true);
    },
    decryptStr: function (data, usePublicKey) {
      return sendMessage('legado_rsa_op', id, 'decryptStr', _str(data), usePublicKey === true);
    }
  };
  return api;
};
java.createSign = function (algorithm) {
  var alg = _str(algorithm) || 'SHA256withRSA';
  var id = sendMessage('legado_sign_new', alg);
  var api = {
    algorithm: alg,
    setPrivateKey: function (key) {
      sendMessage('legado_sign_set_key', id, 'private', _str(key));
      return api;
    },
    setPublicKey: function (key) {
      sendMessage('legado_sign_set_key', id, 'public', _str(key));
      return api;
    },
    sign: function (data) {
      return sendMessage('legado_sign_op', id, 'sign', _str(data), '');
    },
    signHex: function (data) {
      return sendMessage('legado_sign_op', id, 'signHex', _str(data), '');
    },
    signBase64: function (data) {
      return sendMessage('legado_sign_op', id, 'signBase64', _str(data), '');
    },
    verify: function (data, signature) {
      return sendMessage('legado_sign_op', id, 'verify', _str(data), _str(signature)) === true;
    }
  };
  return api;
};

/* String.fromCharCode 容错：`js_interpreter` 的原生实现对非整数参数直接抛
   `Unsupported operation: Infinity or NaN toInt`，而 ES 规范要求 ToUint16
   （NaN / Infinity → 0）。签名脚本里 `charCodeAt` 越界就会拿到 NaN，原生实现
   一抛整条规则就废；这里先按规范归一化再交给原生。 */
try {
  var __fc0 = String.fromCharCode;
  String.fromCharCode = function () {
    var a = [];
    for (var i = 0; i < arguments.length; i++) {
      var v = Number(arguments[i]);
      if (!isFinite(v)) v = 0;
      a.push(v & 0xFFFF);
    }
    return __fc0.apply(String, a);
  };
} catch (e) {}

/* misc utilities */
java.timeFormat = function (time) { return sendMessage('legado_time_format', _num(time), ''); };
java.timeFormatUTC = function (time, format, sh) { return sendMessage('legado_time_format', _num(time), _str(format), _num(sh)); };
java.randomUUID = function () { return sendMessage('legado_random_uuid', 0); };
java.androidId = function () { return sendMessage('legado_android_id', 0); };
java.getWebViewUA = function () { return sendMessage('legado_webview_ua', 0); };
java.log = function (msg) { return sendMessage('legado_log', _str(msg)); };
java.logType = function (msg) { return sendMessage('legado_log', '[type] ' + _str(msg)); };
java.toast = function (msg) { return sendMessage('legado_toast', _str(msg), false); };
java.longToast = function (msg) { return sendMessage('legado_toast', _str(msg), true); };
java.openUrl = function (url, mimeType) { return sendMessage('legado_open_url', _str(url), _nz(mimeType)); };
java.copyText = function (text) { return sendMessage('legado_copy_text', _str(text)); };
java.getReadBookConfig = function () { return sendMessage('legado_get_read_config', 0); };
java.getReadBookConfigMap = function () { return sendMessage('legado_get_read_config_map', 0); };
java.getThemeMode = function () { return sendMessage('legado_get_theme_mode', 0); };
java.getThemeConfig = function () { return sendMessage('legado_get_theme_config', 0); };
java.getThemeConfigMap = function () { return sendMessage('legado_get_theme_config_map', 0); };
java.refreshBookInfo = function () { return true; };
java.refreshBookToc = function () { return true; };
java.refreshContent = function () { return true; };
java.clearTtsCache = function () { return true; };

/* login-dialog extensions (Legado SourceLoginJsExtensions) */
java.upLoginData = function (data) { return sendMessage('legado_login_up_data', _isObj(data) ? data : null); };
java.reLoginView = function (deltaUp) { return sendMessage('legado_login_re_view', _bool(deltaUp)); };
java.refreshExplore = function () { return sendMessage('legado_login_re_view', false); };
java.showBrowser = function (url, html, preloadJs) {
  return sendMessage('legado_show_browser', _str(url), _nz(html), _nz(preloadJs));
};

/* parsing & variables (AnalyzeRule) */
java.setContent = function (content, url) {
  return sendMessage('legado_set_content', _nz(content), _nz(url));
};
java.put = function (key, value) { return sendMessage('legado_put_var', _str(key), _str(value)); };
java.getString = function (rule, mContent, isUrl) {
  var content = null;
  var url = false;
  if (typeof mContent === 'boolean') {
    url = mContent;
  } else if (typeof mContent === 'string' || typeof mContent === 'number') {
    content = _str(mContent);
    url = _bool(isUrl);
  } else if (mContent !== undefined && mContent !== null) {
    content = _str(mContent);
    url = _bool(isUrl);
  }
  return sendMessage('legado_get_string', _str(rule), content, url);
};
java.getStringList = function (rule, mContent, isUrl) {
  var content = null;
  var url = false;
  if (typeof mContent === 'boolean') {
    url = mContent;
  } else if (mContent !== undefined && mContent !== null) {
    content = _str(mContent);
    url = _bool(isUrl);
  }
  return sendMessage('legado_get_string_list', _str(rule), content, url);
};
java.getElement = function (rule, mContent, isUrl) {
  var content = mContent === undefined || mContent === null ? '' : _str(mContent);
  var list = sendMessage('legado_get_elements', _str(rule), content, _bool(isUrl));
  return _wrapElement(_isArray(list) && list.length > 0 ? list[0] : '');
};
java.getElements = function (rule, mContent, isUrl) {
  var content = mContent === undefined || mContent === null ? '' : _str(mContent);
  return _wrapElements(sendMessage('legado_get_elements', _str(rule), content, _bool(isUrl)));
};
java.getTag = function () { return sendMessage('legado_source_op', 'getTag', null); };
java.getSource = function () { return source; };
java.reGetBook = function () { return sendMessage('legado_book_op', 'reGetBook', null); };
java.refreshTocUrl = function () { return sendMessage('legado_book_op', 'refreshTocUrl', null); };

/* ─────────────────────────────── infoMap ───────────────────────────── */
/**
 * 「阅读Σ / 洛娅橙改版」这类定制版内置的筛选控件注册表：书源在 exploreUrl 里
 * 直接调 `infoMap.save()`，并在控件 action 里读 `infoMap['排序']`。
 *
 * 标准 Legado 没有这个对象，脚本会 `infoMap is not defined` 抛错，整个发现
 * 页面就只剩「发现加载错误」。这里给一个惰性兼容层：读写都收下、`save()` 不
 * 做持久化（我们自己的 `source.getVariable` 已经存了同一份筛选状态）。
 */
var infoMap = (function () {
  var store = {};
  return {
    get: function (key) { return store[_str(key)]; },
    put: function (key, value) { store[_str(key)] = value; return value; },
    save: function () { return store; },
    load: function () { return store; },
    clear: function () { store = {}; return store; }
  };
})();

/* ─────────────────────────────── cookie ────────────────────────────── */
var cookie = {
  getCookie: function (url, key) {
    return sendMessage('legado_cookie_get', _str(url), key === undefined || key === null ? null : _str(key));
  },
  setCookie: function (url, ck) { return sendMessage('legado_cookie_set', _str(url), _str(ck)); },
  replaceCookie: function (url, ck) { return sendMessage('legado_cookie_replace', _str(url), _str(ck)); },
  removeCookie: function (url) { return sendMessage('legado_cookie_remove', _str(url)); },
  getCookieHeader: function () { return sendMessage('legado_cookie_header', 0); },
  /* Legado 的 `CookieStore.getKey(url, key)`：直接取某个 cookie 的值。
     书源里写成 `{{cookie.getKey("https://example.com","_csrfToken")}}`，
     等价于 `cookie.getCookie(url, key)`，这里给个同名别名。 */
  getKey: function (url, key) {
    return sendMessage('legado_cookie_get', _str(url), key === undefined || key === null ? null : _str(key));
  }
};

/* ──────────────────────────────── cache ────────────────────────────── */
var cache = {
  get: function (key) { return sendMessage('legado_cache_get', _str(key)); },
  put: function (key, value, saveTime) { return sendMessage('legado_cache_put', _str(key), _str(value), _num(saveTime)); },
  delete: function (key) { return sendMessage('legado_cache_delete', _str(key)); },
  // Legado 的内存缓存（不落盘，只在本次执行上下文里有效）。
  // 社区补丁脚本（如 skip_chapter_html.js）用它缓存「这一章是否已下载」。
  getFromMemory: function (key) {
    var k = _str(key);
    return Object.prototype.hasOwnProperty.call(__memCache, k) ? __memCache[k] : null;
  },
  putMemory: function (key, value) { __memCache[_str(key)] = value; },
  deleteFromMemory: function (key) { delete __memCache[_str(key)]; },
  // Legado 的 CacheManager 叫 `deleteMemory`，社区补丁脚本按这个名字写
  // （`multi_thread_js_code.js` 就每轮 `cache.deleteMemory(key)`）。少这个
  // 方法会让整个多线程取页脚本 `undefined is not a function`，
  // 依赖它的域探 / 并发拼页源直接「一个域名都测不出来」。
  deleteMemory: function (key) { delete __memCache[_str(key)]; }
};

var __memCache = {};

// Legado 的 `source.getLoginInfoMap()` / `getHeaderMap()` 返回 Java 的
// HashMap，书源里习惯写 `.get("下载书籍")`、`.containsKey(...)`。
// 我们跨桥拿到的是普通 JS 对象，没有这些方法，源就会
// `TypeError: not a function`。这里补一层 Map 形态的包装（原对象仍可读属性）。
function __javaMap(obj) {
  var src = (obj && typeof obj === 'object') ? obj : {};
  var m = {};
  for (var k in src) {
    if (Object.prototype.hasOwnProperty.call(src, k)) m[k] = src[k];
  }
  // 方法必须**不可枚举**：header map 会被宿主当请求头遍历，方法一旦可枚举
  // 就会混进请求头（`function(){…}`），整个请求失效。defineProperty 之后
  // `for in` / Object.keys / JSON.stringify 都只看真实条目。
  function def(name, fn) {
    try {
      Object.defineProperty(m, name, { value: fn, enumerable: false, configurable: true, writable: true });
    } catch (e) { m[name] = fn; }
  }
  function keys() {
    var out = [];
    for (var k in m) {
      if (Object.prototype.hasOwnProperty.call(m, k)) out.push(k);
    }
    return out;
  }
  def('get', function (k) {
    var key = _str(k);
    return Object.prototype.hasOwnProperty.call(m, key) ? m[key] : null;
  });
  def('put', function (k, v) { m[_str(k)] = v; return v; });
  def('remove', function (k) { delete m[_str(k)]; });
  def('containsKey', function (k) { return Object.prototype.hasOwnProperty.call(m, _str(k)); });
  def('containsValue', function (v) {
    return keys().some(function (k) { return m[k] === v; });
  });
  def('keySet', function () { return keys(); });
  def('values', function () { return keys().map(function (k) { return m[k]; }); });
  def('entrySet', function () {
    return keys().map(function (k) { return { key: k, value: m[k] }; });
  });
  def('size', function () { return keys().length; });
  def('isEmpty', function () { return keys().length === 0; });
  def('toJSON', function () {
    var out = {};
    keys().forEach(function (k) { out[k] = m[k]; });
    return out;
  });
  def('toString', function () { try { return JSON.stringify(m); } catch (e) { return '{}'; } });
  return m;
}

/* ─────────────────────────────── source ────────────────────────────── */
/* Legado 的 `source` 带着全部规则对象（`source.ruleContent.content`、
   `source.ruleReview.detailListRule`…），社区脚本大量直接读这些字段。整份
   规则集按书源缓存一次，读字段不再走通道。 */
var __legadoRuleGroups = null;
function __legadoRuleGroup(name) {
  if (__legadoRuleGroups === null) {
    try {
      __legadoRuleGroups = JSON.parse(
        String(sendMessage('legado_source_op', 'getRuleJson', null) || '{}')
      );
    } catch (e) {
      __legadoRuleGroups = {};
    }
  }
  return __legadoRuleGroups[name] || {};
}

var source = {
  get key() { return sendMessage('legado_source_op', 'getKey', null); },
  get ruleExplore() { return __legadoRuleGroup('ruleExplore'); },
  get ruleSearch() { return __legadoRuleGroup('ruleSearch'); },
  get ruleBookInfo() { return __legadoRuleGroup('ruleBookInfo'); },
  get ruleToc() { return __legadoRuleGroup('ruleToc'); },
  get ruleContent() { return __legadoRuleGroup('ruleContent'); },
  get ruleReview() { return __legadoRuleGroup('ruleReview'); },
  get bookSourceUrl() { return sendMessage('legado_source_op', 'getKey', null); },
  get bookSourceName() { return sendMessage('legado_source_op', 'getName', null); },
  get bookSourceComment() { return sendMessage('legado_source_op', 'getComment', null); },
  get sourceComment() { return sendMessage('legado_source_op', 'getComment', null); },
  get bookSourceType() { return sendMessage('legado_source_op', 'getType', null); },
  get bookSourceGroup() { return sendMessage('legado_source_op', 'getGroup', null); },
  getKey: function () { return sendMessage('legado_source_op', 'getKey', null); },
  getTag: function () { return sendMessage('legado_source_op', 'getTag', null); },
  getName: function () { return sendMessage('legado_source_op', 'getName', null); },
  getSource: function () { return source; },
  getLoginJs: function () { return sendMessage('legado_source_op', 'getLoginJs', null); },
  login: function () { return sendMessage('legado_source_op', 'login', null); },
  getHeaderMap: function (hasLoginHeader) { return __javaMap(sendMessage('legado_source_op', 'getHeaderMap', _bool(hasLoginHeader))); },
  getLoginHeader: function () { return sendMessage('legado_source_op', 'getLoginHeader', null); },
  getLoginHeaderMap: function () { return __javaMap(sendMessage('legado_source_op', 'getLoginHeaderMap', null)); },
  putLoginHeader: function (header) { return sendMessage('legado_source_op', 'putLoginHeader', _str(header)); },
  removeLoginHeader: function () { return sendMessage('legado_source_op', 'removeLoginHeader', null); },
  getLoginInfo: function () { return sendMessage('legado_source_op', 'getLoginInfo', null); },
  getLoginInfoMap: function () { return __javaMap(sendMessage('legado_source_op', 'getLoginInfoMap', null)); },
  putLoginInfo: function (info) { return sendMessage('legado_source_op', 'putLoginInfo', _str(info)); },
  removeLoginInfo: function () { return sendMessage('legado_source_op', 'removeLoginInfo', null); },
  getVariable: function () { return sendMessage('legado_source_op', 'getVariable', null); },
  setVariable: function (v) { return sendMessage('legado_source_op', 'setVariable', _str(v)); },
  putVariable: function (v) { return sendMessage('legado_source_op', 'setVariable', _str(v)); },
  put: function (key, value) { return sendMessage('legado_source_op', 'put', _str(key), _str(value)); },
  get: function (key) { return sendMessage('legado_source_op', 'get', _str(key)); },
  evalJS: function (code) { return sendMessage('legado_source_op', 'evalJS', _str(code)); },
  putConcurrent: function (v) { return sendMessage('legado_source_op', 'putConcurrent', _str(v)); },
  refreshExplore: function () { return true; },
  refreshJSLib: function () { return true; }
};

/* ──────────────────────────── book / chapter ───────────────────────── */
var book = {
  get name() { return sendMessage('legado_book_op', 'get', 'name', null); },
  get author() { return sendMessage('legado_book_op', 'get', 'author', null); },
  get bookUrl() { return sendMessage('legado_book_op', 'get', 'bookUrl', null); },
  get tocUrl() { return sendMessage('legado_book_op', 'get', 'tocUrl', null); },
  get origin() { return sendMessage('legado_book_op', 'get', 'origin', null); },
  get originName() { return sendMessage('legado_book_op', 'get', 'originName', null); },
  get type() { return sendMessage('legado_book_op', 'get', 'type', null); },
  get group() { return sendMessage('legado_book_op', 'get', 'group', null); },
  get intro() { return sendMessage('legado_book_op', 'get', 'intro', null); },
  get kind() { return sendMessage('legado_book_op', 'get', 'kind', null); },
  get coverUrl() { return sendMessage('legado_book_op', 'get', 'coverUrl', null); },
  get latestChapterTitle() { return sendMessage('legado_book_op', 'get', 'latestChapterTitle', null); },
  get latestChapterTime() { return sendMessage('legado_book_op', 'get', 'latestChapterTime', null); },
  get lastCheckTime() { return sendMessage('legado_book_op', 'get', 'lastCheckTime', null); },
  get wordCount() { return sendMessage('legado_book_op', 'get', 'wordCount', null); },
  get variable() { return sendMessage('legado_book_op', 'get', 'variable', null); },
  get chapterIndex() { return _num(sendMessage('legado_book_op', 'get', 'chapterIndex', null)); },
  get totalChapterNum() { return _num(sendMessage('legado_book_op', 'get', 'totalChapterNum', null)); },
  set type(v) { sendMessage('legado_book_op', 'set', 'type', _str(v)); },
  set group(v) { sendMessage('legado_book_op', 'set', 'group', _str(v)); },
  set wordCount(v) { sendMessage('legado_book_op', 'set', 'wordCount', _str(v)); },
  set latestChapterTime(v) { sendMessage('legado_book_op', 'set', 'latestChapterTime', _str(v)); },
  set lastCheckTime(v) { sendMessage('legado_book_op', 'set', 'lastCheckTime', _str(v)); },
  set canUpdate(v) { sendMessage('legado_book_op', 'set', 'canUpdate', _str(v)); },
  set name(v) { sendMessage('legado_book_op', 'set', 'name', _str(v)); },
  set author(v) { sendMessage('legado_book_op', 'set', 'author', _str(v)); },
  set bookUrl(v) { sendMessage('legado_book_op', 'set', 'bookUrl', _str(v)); },
  set tocUrl(v) { sendMessage('legado_book_op', 'set', 'tocUrl', _str(v)); },
  set intro(v) { sendMessage('legado_book_op', 'set', 'intro', _str(v)); },
  set kind(v) { sendMessage('legado_book_op', 'set', 'kind', _str(v)); },
  set coverUrl(v) { sendMessage('legado_book_op', 'set', 'coverUrl', _str(v)); },
  set latestChapterTitle(v) { sendMessage('legado_book_op', 'set', 'latestChapterTitle', _str(v)); },
  putVariable: function (key, value) { return sendMessage('legado_book_op', 'putVar', _str(key), _str(value)); },
  getVariable: function (key) { return sendMessage('legado_book_op', 'getVar', _str(key), null); },
  put: function (key, value) { return sendMessage('legado_book_op', 'putVar', _str(key), _str(value)); },
  get: function (key) { return sendMessage('legado_book_op', 'getVar', _str(key), null); }
};

var chapter = {
  get title() { return sendMessage('legado_chapter_op', 'get', 'title', null); },
  set title(v) { sendMessage('legado_chapter_op', 'set', 'title', _str(v)); },
  get url() { return sendMessage('legado_chapter_op', 'get', 'url', null); },
  get baseUrl() { return sendMessage('legado_chapter_op', 'get', 'baseUrl', null); },
  get bookUrl() { return sendMessage('legado_chapter_op', 'get', 'bookUrl', null); },
  get resourceUrl() { return sendMessage('legado_chapter_op', 'get', 'resourceUrl', null); },
  get index() { return _num(sendMessage('legado_chapter_op', 'get', 'index', null)); },
  get isVip() { return _bool(sendMessage('legado_chapter_op', 'get', 'isVip', null)); },
  get isVolume() { return _bool(sendMessage('legado_chapter_op', 'get', 'isVolume', null)); },
  get isRead() { return _bool(sendMessage('legado_chapter_op', 'get', 'isRead', null)); },
  get isPay() { return _bool(sendMessage('legado_chapter_op', 'get', 'isPay', null)); },
  get tag() { return sendMessage('legado_chapter_op', 'get', 'tag', null); },
  get wordCount() { return sendMessage('legado_chapter_op', 'get', 'wordCount', null); },
  get start() { return _num(sendMessage('legado_chapter_op', 'get', 'start', null)); },
  get end() { return _num(sendMessage('legado_chapter_op', 'get', 'end', null)); },
  putVariable: function (key, value) { return sendMessage('legado_chapter_op', 'putVar', _str(key), _str(value)); },
  getVariable: function (key) { return sendMessage('legado_chapter_op', 'getVar', _str(key), null); },
  put: function (key, value) { return sendMessage('legado_chapter_op', 'putVar', _str(key), _str(value)); },
  get: function (key) { return sendMessage('legado_chapter_op', 'getVar', _str(key), null); }
};

/* ── 暴露宿主对象到全局对象 ───────────────────────────────────────────
   Legado 的规则脚本里普遍写 `xxx(..., this)` 并在 jsLib 里用 `_.java.xyz()`：
   Rhino 下顶层 `this` 就是全局对象，因此 java / source 等必须是 globalThis
   的属性，否则 `_.java` 取不到值。 */
/* Legado 的 `<js>` 里 `result` 是响应原文，书源普遍写
   `result = String(result).replace(...)`。我们把 JSON 解析成了对象，
   `String(obj)` 只会得到 `[object Object]`，正则替换就全部失效（目录为空）。
   这里把全局 `String()` 包一层：对象参数先序列化成 JSON。 */
var __legadoOrigString = String;
function __LegadoStringBox(v) {
  this.value = __legadoOrigString(v);
}
__LegadoStringBox.prototype.toString = function () { return this.value; };
__LegadoStringBox.prototype.valueOf = function () { return this.value; };
var __legadoString = function (v) {
  // `new java.lang.String(x)`（Rhino 里是装箱字符串）必须真的产出 String 对象：
  // 构造函数返回原始值时 `new` 会忽略它，得到空对象，接着 getBytes 全变空。
  var isNew = this !== undefined && this instanceof __legadoString;
  if (v !== null && typeof v === 'object') {
    // 带自定义 toString 的对象（装箱字符串、StringBuilder、Reader 返回值…）
    // 先按它的 toString 走，否则会被 JSON 化成 `{"value":"…"}`，解出来的
    // JSON 文本再 JSON.parse 就全错。
    try {
      var fn = v.toString;
      if (typeof fn === 'function' && fn !== Object.prototype.toString) {
        var t = fn.call(v);
        if (typeof t === 'string' && t !== '[object Object]') {
          return isNew ? new __LegadoStringBox(t) : t;
        }
      }
    } catch (e0) {}
    try {
      var j = JSON.stringify(v);
      if (typeof j === 'string' && j.length > 0) {
        return isNew ? new __LegadoStringBox(j) : j;
      }
    } catch (e) {}
  }
  var text = __legadoOrigString(v);
  return isNew ? new __LegadoStringBox(text) : text;
};
try {
  __legadoString.prototype = __legadoOrigString.prototype;
  __legadoString.fromCharCode = __legadoOrigString.fromCharCode;
  __legadoString.fromCodePoint = __legadoOrigString.fromCodePoint;
  __legadoString.raw = __legadoOrigString.raw;
  globalThis.String = __legadoString;
} catch (e) {}

/* Rhino / 浏览器里 `arr.hasOwnProperty("0")` 是 true，这个解释器的
   Object.prototype.hasOwnProperty 只查对象属性表，数组下标一律返回 false。
   书源里非常常见的写法是
   `for (var k in d) { if (Object.prototype.hasOwnProperty.call(d, k)) ... }`，
   一旦 d 是数组（服务端有时把列表包成对象、有时直接返回数组）就会遍历出
   0 条——漫蛙源「最新更新」频道整块空白就是这么来的。这里补上下标判定。 */
(function () {
  try {
    var origHasOwn = Object.prototype.hasOwnProperty;
    Object.prototype.hasOwnProperty = function (key) {
      var k = '' + key;
      if (this && Array.isArray(this) && /^[0-9]+$/.test(k)) {
        var idx = Number(k);
        if (idx >= 0 && idx < this.length && this[idx] !== undefined) {
          return true;
        }
      }
      return origHasOwn.call(this, k);
    };
  } catch (e) {}
})();

globalThis._jsonOrString = _jsonOrString;

/* 书源规则里最常见的写法是 `JSON.parse(result)`。宿主为了支持 `result.title`
   已经把 JSON 响应预解析成了对象（见 _jsonOrString），对象再进 JSON.parse
   会抛「Unexpected character」——有些源的段评摘要规则整条返回空就是
   这个原因。这里让 JSON.parse 对对象入参原样返回，两种写法都能跑。 */
(function () {
  var rawParse = JSON.parse;
  var tolerantParse = function (v) {
    if (v !== null && typeof v === 'object') return v;
    return rawParse(v);
  };
  try {
    JSON.parse = tolerantParse;
  } catch (e) {}
})();
globalThis.java = java;
globalThis.cookie = cookie;
globalThis.cache = cache;
globalThis.source = source;
globalThis.book = book;
globalThis.chapter = chapter;
globalThis.infoMap = infoMap;
})();

''';
