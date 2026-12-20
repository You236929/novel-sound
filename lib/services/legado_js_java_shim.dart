/// Rhino 专属加密 API 的最小兼容层。
///
/// 一批书源（腾讯漫画、部分漫画/视频源）把签名与解密函数写在
/// `bookSourceComment` 的 `<js>` 块里，写法是 Rhino 风格的：
///
/// ```js
/// var javaImport = new JavaImporter();
/// javaImport.importPackage(Packages.java.lang, Packages.javax.crypto,
///                          Packages.javax.crypto.spec, Packages.android.util);
/// function decrypt(str) {
///   with (javaImport) {
///     var key = SecretKeySpec(String("...").getBytes(), "DESede");
///     var chipher = Cipher.getInstance("DESede/ECB/PKCS5Padding");
///     chipher.init(2, key);
///     return String(chipher.doFinal(Base64.decode(String(str).getBytes(), 2)));
///   }
/// }
/// ```
///
/// `js_interpreter` 没有 `Packages` / `JavaImporter`，也没有 Java 的
/// `String.getBytes()`。这里只补这些名字（纯 ES5，`with` 语句解释器本身支持），
/// 真正的加解密走宿主通道，`android.util.Base64` 与
/// `javax.crypto.Cipher` 的常用分支都映射到同一条 Dart 实现。
const String legadoJsJavaShim = r'''
(function () {
  /* Java 的 byte[] 在这些脚本里只被 `String(...)` 转回文本，所以整条链路
     用普通字符串承载字节（latin1），不再包一层对象——bootstrap 换过全局
     `String`，对对象做 `String(obj)` 会序列化成 JSON 而不是调 toString。 */

  /* Java 的 String 可以被 `new`：`new Packages.java.lang.String(x).getBytes()`
     是书源最常用的「转字节」写法。bootstrap 把全局 String 包了一层（对象参数
     序列化成 JSON），而 `new` 一个返回原语的函数拿到的是空对象，字节就丢了。
     这里给 Java 侧一个真正的构造器：不带 new 时等价于全局 String，带 new 时
     返回能 valueOf / getBytes 的装箱对象。 */
  function JavaString(v, charset) {
    if (!(this instanceof JavaString)) return globalThis.String(v);
    if (v && typeof v.length === 'number' && typeof v !== 'string' &&
        typeof v.charCodeAt !== 'function') {
      // Java 的 `new String(byte[], charset)`：字节数组按 charset 解码。
      var bin = '';
      for (var i = 0; i < v.length; i++) {
        bin += String.fromCharCode(Number(v[i]) & 0xFF);
      }
      this._v = String(
        sendMessage('legado_decode_bytes', bin, __legadoCharsetName(charset))
      );
      return;
    }
    this._v = v === undefined || v === null ? '' : globalThis.String(v);
  }
  JavaString.prototype.valueOf = function () { return this._v; };
  JavaString.prototype.toString = function () { return this._v; };
  JavaString.prototype.getBytes = function (charset) {
    var name = __legadoCharsetName(charset).toLowerCase();
    if (name.indexOf('8859') >= 0 || name.indexOf('latin') >= 0) {
      var out = '';
      for (var i = 0; i < this._v.length; i++) {
        var c = this._v.charCodeAt(i);
        if (c > 255) {
          // 非 latin1 文本先按 UTF-8 取字节，再逐字节落成 latin1 串。
          var u = '';
          var encoded = __legadoGetBytes(this._v);
          return encoded;
        }
        out += String.fromCharCode(c);
      }
      return out;
    }
    return __legadoGetBytes(this._v);
  };

  /* Java: new String(byte[]).getBytes() —— 书源拿它把字符串变成 byte[]。 */
  try {
    if (!globalThis.String.prototype.getBytes) {
      globalThis.String.prototype.getBytes = function () {
        // 不能用 `String(this)`：bootstrap 包装过的 String 会把装箱对象
        // 序列化成 `{}`；走原型上的 valueOf 才能拿到字符串原语。
        try {
          var v = String.prototype.valueOf.call(this);
          if (typeof v === 'string') return v;
        } catch (e) {}
        try {
          var t = String.prototype.toString.call(this);
          if (typeof t === 'string') return t;
        } catch (e) {}
        return '' + this;
      };
    }
  } catch (e) {}

  /* 解释器不会把字符串原语绑到原型方法的 `this` 上，所以 `x.getBytes()`
     由 Dart 侧改写成 `__legadoGetBytes(x)`（见 rewriteGetBytes）。 */
  globalThis.__legadoGetBytes = function (value, charset) {
    var text = '';
    if (typeof value === 'string') {
      text = value;
    } else if (value !== null && value !== undefined) {
      // `new Packages.java.lang.String(x)` 是装箱对象，解释器里 `'' + obj`
      // 只会得到 `[object Object]`（md5 直接算错），必须走 valueOf / toString。
      try {
        var v = String.prototype.valueOf.call(value);
        if (typeof v === 'string') text = v;
      } catch (e) {}
      if (!text) {
        try {
          var t = value.toString ? value.toString() : '';
          if (typeof t === 'string' && t !== '[object Object]') text = t;
        } catch (e2) {}
      }
      if (!text && typeof value === 'number') text = '' + value;
    }
    // charset 必须透传：`getBytes(Charset.forName('ISO-8859-1'))` 是一字符
    // 一字节，按 UTF-8 算会把二进制串长度翻倍（TTEncrypt 的密文全靠这个）。
    return String(
      sendMessage(
        'legado_string_to_bytes',
        text,
        charset === undefined || charset === null ? '' : __legadoCharsetName(charset)
      )
    );
  };

  function __legadoCharsetName(charset) {
    if (charset === undefined || charset === null) return 'UTF-8';
    if (typeof charset === 'string') return charset;
    if (charset._name) return String(charset._name);
    try {
      return String(charset);
    } catch (e) {
      return 'UTF-8';
    }
  }
  function __LegadoCharset(name) { this._name = String(name || 'UTF-8'); }
  __LegadoCharset.prototype.name = function () { return this._name; };
  __LegadoCharset.prototype.toString = function () { return this._name; };
  var Charset = {
    forName: function (name) { return new __LegadoCharset(name); },
    defaultCharset: function () { return new __LegadoCharset('UTF-8'); }
  };

  var Base64 = {
    decode: function (data, flags) {
      return String(sendMessage('legado_base64_decode_text', String(data)));
    },
    encode: function (bytes, flags) {
      return String(sendMessage('legado_base64_encode_text', __legadoBytesText(bytes)));
    },
    // `java.util.Base64.getDecoder()` / `getEncoder()`（书源很常用）。
    getDecoder: function () {
      return {
        decode: function (data) {
          return String(sendMessage('legado_base64_decode_text', String(data)));
        }
      };
    },
    getEncoder: function () {
      return {
        /* Java 的 `encodeToString` 只接受 byte[]。书源传进来的往往是
           `ByteArrayOutputStream.toByteArray()` 的结果——那是 JS 数组，
           直接 `String(arr)` 会变成 "-115,-114,10,..." 这串文本，再 base64
           就成了「数字文本的 base64」。番茄正文通道的 DH 公钥 `y` 这么编码
           后服务端解不开，只回空 body，看上去像被风控。 */
        encodeToString: function (data) {
          return String(sendMessage('legado_base64_encode_text', __legadoBytesText(data)));
        }
      };
    },
    DEFAULT: 0,
    NO_WRAP: 2,
    NO_PADDING: 1,
    URL_SAFE: 8
  };

  /* Java 的 `new SecretKeySpec(byte[], "AES")` / `Cipher.doFinal(byte[])`
     接受的是字节数组。书源在 `Arrays.copyOfRange(...)` 之后拿到的是数组而不是
     latin1 字符串，直接 `String(arr)` 会序列化成 "12,-5,7" 这样的文本，密钥
     长度瞬间变成几十个字符，加密直接报 Key length not 128/192/256 bits。
     这里统一把「字符串 / 字节数组 / 带 _bytes 的 spec 对象」落成 latin1 串。 */
  function __legadoBytesText(v) {
    if (v === undefined || v === null) return '';
    if (typeof v === 'string') return v;
    if (typeof v === 'number') return String.fromCharCode(v & 0xFF);
    // 解释器对「构造函数里赋的属性」从外部读取不稳定，优先走 getEncoded()：
    // 原型方法内部的 this 是可靠的。
    try {
      if (v.getEncoded) {
        var enc = v.getEncoded();
        if (enc !== undefined && enc !== null) return __legadoBytesText(enc);
      }
    } catch (e0) {}
    if (v._bytes !== undefined) return __legadoBytesText(v._bytes);
    if (typeof v.length === 'number' && typeof v !== 'function') {
      var s = '';
      for (var i = 0; i < v.length; i++) {
        s += String.fromCharCode(Number(v[i]) & 0xFF);
      }
      return s;
    }
    return String(v);
  }

  /* 密钥 / IV：`new SecretKeySpec(bytes, 'AES')` 传进来的是我们自己的 spec
     对象。解释器里对这类对象做 `typeof` / 直接取属性会走样（取回来是空的
     装箱字符串），只有走原型上的 `getEncoded()` 才稳定拿到字节。 */
  function __legadoSpecText(v) {
    if (v === undefined || v === null) return '';
    try {
      if (v.getEncoded) return String(v.getEncoded());
    } catch (e) {}
    return __legadoBytesText(v);
  }

  /* 书源里常写 `SecretKeySpec(...)` 而不带 `new`（Rhino 允许），
     所以既支持 new 也支持直接调用。 */
  function SecretKeySpec(bytes, algorithm) {
    if (!(this instanceof SecretKeySpec)) {
      return new SecretKeySpec(bytes, algorithm);
    }
    this._bytes = __legadoBytesText(bytes);
    this.algorithm = algorithm;
  }
  SecretKeySpec.prototype.getAlgorithm = function () { return this.algorithm; };
  SecretKeySpec.prototype.getEncoded = function () {
    return String(this._bytes);
  };

  function __LegadoCipher(transformation) {
    this._transformation = String(transformation);
    this._mode = 1;
    this._key = '';
    this._iv = '';
  }
  __LegadoCipher.prototype.init = function (mode, key, iv) {
    this._mode = mode;
    this._key = __legadoSpecText(key);
    // 书源几乎都写 `new IvParameterSpec(keyBytes)`：那是个带 `_bytes` 的
    // spec 对象，直接 `String(iv)` 会把对象序列化成 JSON 当 IV，首块全乱。
    this._iv = __legadoSpecText(iv);
    return true;
  };
  __LegadoCipher.prototype.doFinal = function (data) {
    return String(
      sendMessage(
        'legado_cipher_text',
        this._mode,
        this._transformation,
        this._key,
        this._iv,
        __legadoBytesText(data)
      )
    );
  };
  __LegadoCipher.prototype.update = function (data) { return this.doFinal(data); };

  var Cipher = {
    ENCRYPT_MODE: 1,
    DECRYPT_MODE: 2,
    getInstance: function (transformation) {
      return new __LegadoCipher(transformation);
    }
  };

  /* `with (javaImport) { ... }` 靠作用域链查找，importPackage 只是把这些名字
     挂到全局，语义上等价于 Rhino 的 import。 */
  function JavaImporter() {}
  JavaImporter.prototype.importPackage = function () { return true; };
  JavaImporter.prototype.importClass = function () { return true; };

  /* Java 集合：书源的发现/搜索/目录规则习惯写
     `var list = new Packages.java.util.ArrayList(); list.add({...}); return list;`
     Rhino 里那是真正的 java.util.ArrayList，规则引擎按 List 读取。这里用普通
     数组承载，保留常见的 add/size/get/isEmpty/remove/clear/toArray/toString，
     Dart 侧凭 `__legadoList` 标记还原成 List。 */
  function ArrayList(v) {
    this.items = v && v.length !== undefined ? Array.prototype.slice.call(v) : [];
    this.__legadoList = true;
  }
  ArrayList.prototype.add = function (v) { this.items.push(v); return true; };
  ArrayList.prototype.addAt = function (i, v) { this.items.splice(i, 0, v); };
  ArrayList.prototype.get = function (i) { return this.items[i]; };
  ArrayList.prototype.set = function (i, v) { this.items[i] = v; return v; };
  ArrayList.prototype.size = function () { return this.items.length; };
  ArrayList.prototype.isEmpty = function () { return this.items.length === 0; };
  ArrayList.prototype.remove = function (i) {
    return typeof i === 'number' ? this.items.splice(i, 1)[0] : null;
  };
  ArrayList.prototype.clear = function () { this.items = []; };
  ArrayList.prototype.toArray = function () { return this.items; };
  ArrayList.prototype.toString = function () { return this.items.join(','); };
  try {
    Object.defineProperty(ArrayList.prototype, 'length', {
      get: function () { return this.items.length; }
    });
  } catch (e) {}

  /* `new HashMap()` 只要 put/get/containsKey/size 这几个方法就够用了
     （部分书源用它攒请求参数）。 */
  function HashMap(init) {
    this.map = {};
    this.__legadoMap = true;
    if (init && typeof init === 'object') {
      for (var k in init) {
        if (Object.prototype.hasOwnProperty.call(init, k)) this.map[k] = init[k];
      }
    }
  }
  HashMap.prototype.put = function (k, v) { this.map['' + k] = v; return v; };
  HashMap.prototype.get = function (k) {
    var v = this.map['' + k];
    return v === undefined ? null : v;
  };
  HashMap.prototype.containsKey = function (k) {
    return Object.prototype.hasOwnProperty.call(this.map, '' + k);
  };
  HashMap.prototype.size = function () { return Object.keys(this.map).length; };
  HashMap.prototype.isEmpty = function () { return Object.keys(this.map).length === 0; };
  HashMap.prototype.remove = function (k) { delete this.map['' + k]; };
  HashMap.prototype.keySet = function () { return Object.keys(this.map); };
  HashMap.prototype.toString = function () { return JSON.stringify(this.map); };

  /* ── java.lang.StringBuilder ──────────────────────────────────────────
     书源普遍用 `var sb = new StringBuilder(); sb.append(line); String(sb)`。
     之前把它错映射成全局 String（没有 append），整段读流代码直接报错。 */
  function StringBuilder(init) {
    this._parts = [];
    if (init !== undefined && init !== null) this._parts.push('' + init);
  }
  StringBuilder.prototype.append = function (v) { this._parts.push('' + v); return this; };
  StringBuilder.prototype.toString = function () { return this._parts.join(''); };
  try {
    Object.defineProperty(StringBuilder.prototype, 'length', {
      get: function () { return this._parts.join('').length; }
    });
  } catch (e) {}

  /* ── Date 冻结 ────────────────────────────────────────────────────────
     预取模式下脚本会整段重跑，而书源拿 `new Date().getTime()` 当 Devid：
     时间一变请求签名就变，缓存键也跟着变，永远补不完。重跑时把时钟钉在
     第一次那一毫秒上（`__legadoNowMs` > 0 生效），书源看到的就是同一时刻。 */
  var __LegadoRealDate = globalThis.Date;
  function __legadoDateNow() {
    var frozen = 0;
    try { frozen = Number(globalThis.__legadoNowMs) || 0; } catch (e) { frozen = 0; }
    return frozen > 0 ? frozen : new __LegadoRealDate().getTime();
  }
  var __LegadoDate = function (a, b, c, d, e, f, g) {
    if (!(this instanceof __LegadoDate)) {
      return new __LegadoRealDate(__legadoDateNow()).toString();
    }
    if (arguments.length === 0) return new __LegadoRealDate(__legadoDateNow());
    if (arguments.length === 1) return new __LegadoRealDate(a);
    return new __LegadoRealDate(a, b, c || 1, d || 0, e || 0, f || 0, g || 0);
  };
  __LegadoDate.prototype = __LegadoRealDate.prototype;
  __LegadoDate.now = function () { return __legadoDateNow(); };
  __LegadoDate.parse = __LegadoRealDate.parse;
  __LegadoDate.UTC = __LegadoRealDate.UTC;
  try {
    globalThis.Date = __LegadoDate;
  } catch (e) {}

  /* ── java.net.URL / URLConnection ──────────────────────────────────────
     Dart 里没有同步阻塞 HTTP，所以这里用「预取」实现阻塞语义：
     第一次要结果时抛一个带请求参数的标记，宿主看到后真正发一次请求并缓存，
     然后整段脚本重跑；第二次到这里就命中缓存。对书源完全透明。 */
  var PREFETCH_MARK = '__LEGADO_HTTP_PREFETCH__';
  function __LegadoConnection(u) {
    this._url = String(u);
    this._headers = {};
    this._res = null;
    this._method = 'GET';
    this._body = '';
    this._binary = false;
  }
  __LegadoConnection.prototype.setRequestMethod = function (m) {
    var method = String(m || 'GET').toUpperCase();
    if (method) this._method = method;
  };
  __LegadoConnection.prototype.setConnectTimeout = function () {};
  __LegadoConnection.prototype.setReadTimeout = function () {};
  __LegadoConnection.prototype.setInstanceFollowRedirects = function () {};
  __LegadoConnection.prototype.setDoInput = function () {};
  __LegadoConnection.prototype.setDoOutput = function () {};
  __LegadoConnection.prototype.setUseCaches = function () {};
  __LegadoConnection.prototype.setRequestProperty = function (k, v) {
    this._headers['' + k] = '' + v;
  };
  __LegadoConnection.prototype.addRequestProperty =
    __LegadoConnection.prototype.setRequestProperty;
  __LegadoConnection.prototype._load = function () {
    if (this._res) return this._res;
    var payload = JSON.stringify({
      url: this._url,
      headers: this._headers,
      now: __legadoDateNow(),
      method: this._method,
      body: this._body,
      binary: this._binary
    });
    var raw = '';
    try {
      raw = String(sendMessage('legado_http_prefetch_lookup', payload) || '');
    } catch (e) {
      raw = '';
    }
    if (!raw) throw new Error(PREFETCH_MARK + payload);
    var o = JSON.parse(raw);
    this._res = o;
    return o;
  };
  __LegadoConnection.prototype.getResponseCode = function () {
    return this._load().code;
  };
  __LegadoConnection.prototype.getInputStream = function () {
    var r = this._load();
    return r.code >= 400 ? null : String(r.body == null ? '' : r.body);
  };
  __LegadoConnection.prototype.getErrorStream = function () {
    var r = this._load();
    return r.code >= 400 ? String(r.body == null ? '' : r.body) : null;
  };
  __LegadoConnection.prototype.getHeaderField = function (name) {
    var r = this._load();
    var h = r.headers || {};
    var want = ('' + name).toLowerCase();
    for (var k in h) {
      if (('' + k).toLowerCase() === want) return String(h[k]);
    }
    return null;
  };
  __LegadoConnection.prototype.getContentLength = function () {
    return String(this._load().body == null ? '' : this._load().body).length;
  };
  __LegadoConnection.prototype.disconnect = function () {};
  __LegadoConnection.prototype.getOutputStream = function () {
    var conn = this;
    return {
      write: function (buf, off, len) {
        conn._binary = true;
        var text = __legadoBytesText(buf);
        var o = Number(off) || 0;
        conn._body += len === undefined ? text.substring(o) : text.substring(o, o + Number(len));
      },
      flush: function () {},
      close: function () {}
    };
  };

  function __LegadoURL(u) {
    this._u = String(u);
  }
  __LegadoURL.prototype.openConnection = function () { return new __LegadoConnection(this._u); };
  __LegadoURL.prototype.openStream = function () {
    return new __LegadoConnection(this._u).getInputStream();
  };
  __LegadoURL.prototype.toString = function () { return this._u; };

  /* BufferedReader(InputStreamReader(stream)) —— 这里的 stream 其实就是
     上面返回的文本，按行切一下即可。 */
  function __LegadoReader(text) {
    // BufferedReader 常常套在 InputStreamReader 外面，外面那层实际拿到的是
    // 已经建好的 reader，直接复用（否则会对 reader 对象再做一次 String()，
    // 正文变成 `{"_lines":[...]}` 这种 JSON）。
    if (text && text.__legadoReader) return text;
    this.__legadoReader = true;
    this._lines = String(text == null ? '' : text).split(/\r?\n/);
    this._i = 0;
  }
  __LegadoReader.prototype.readLine = function () {
    if (this._i >= this._lines.length) return null;
    return this._lines[this._i++];
  };
  __LegadoReader.prototype.close = function () {};

  function __LegadoInputStreamReader(stream, enc) {
    return new __LegadoReader(stream);
  }

  /* coverDecodeJs 拿到的 `result` 在 Legado 里是 InputStream：
     `var n = result.read(buf); while (n > 0) { baos.write(buf, 0, n); ... }`。
     这里的字符串承载字节且不可变，`read(buf)` 没法把数据写回 buf，所以把
     这次读到的分片挂在全局，`ByteArrayOutputStream.write(buf, off, len)` 优先
     用这个分片拼装（书源实际写法都是「读一块、写一块」，语义等价）。 */
  function __LegadoByteStream(text) {
    if (!(this instanceof __LegadoByteStream)) {
      return new __LegadoByteStream(text);
    }
    if (text && text.__legadoByteStream) return text;
    this.__legadoByteStream = true;
    this._t = String(text == null ? '' : text);
    this._i = 0;
  }
  __LegadoByteStream.prototype.read = function (buf) {
    if (buf === undefined || buf === null) {
      if (this._i >= this._t.length) return -1;
      return this._t.charCodeAt(this._i++);
    }
    var want = buf.length === undefined ? 0 : buf.length;
    if (want <= 0) return 0;
    var left = this._t.length - this._i;
    if (left <= 0) return -1;
    var n = want < left ? want : left;
    globalThis.__legadoLastReadChunk = this._t.substring(this._i, this._i + n);
    this._i += n;
    return n;
  };
  __LegadoByteStream.prototype.available = function () {
    return this._t.length - this._i;
  };
  __LegadoByteStream.prototype.skip = function (n) {
    var k = Number(n) || 0;
    if (k > this._t.length - this._i) k = this._t.length - this._i;
    this._i += k;
    return k;
  };
  __LegadoByteStream.prototype.close = function () {};
  // 有些源的 coverDecodeJs 直接 `String(result)` 当字节串处理（不读流），
  // 这里让 toString 返回原始字节串，两种写法都能跑。
  __LegadoByteStream.prototype.toString = function () { return this._t; };
  __LegadoByteStream.prototype.readAllBytes = function () {
    var rest = this._t.substring(this._i);
    this._i = this._t.length;
    return rest;
  };

  globalThis.__LegadoByteStream = __LegadoByteStream;

  function __LegadoByteArrayOutputStream() {
    this._parts = [];
  }
  __LegadoByteArrayOutputStream.prototype.write = function (buf, off, len) {
    if (buf === undefined || buf === null) return;
    // `write(int)` 是单字节重载。按 `String(buf)` 会写成 "255" 三个字符，
    // 字节流整体错位（番茄的 DH 公钥就是这么被撑大的，服务端解不开）。
    if (typeof buf === 'number') {
      this._parts.push(String.fromCharCode(Number(buf) & 0xFF));
      return;
    }
    if (off === undefined) {
      this._parts.push(__legadoBytesText(buf));
      return;
    }
    var chunk = globalThis.__legadoLastReadChunk;
    var o = Number(off) || 0;
    var l = len === undefined ? undefined : Number(len);
    if (typeof chunk === 'string' && chunk.length === (l === undefined ? chunk.length : l)) {
      this._parts.push(chunk);
      return;
    }
    var text = __legadoBytesText(buf);
    this._parts.push(l === undefined ? text.substring(o) : text.substring(o, o + l));
  };
  __LegadoByteArrayOutputStream.prototype.writeBytes = function (buf) {
    this._parts.push(__legadoBytesText(buf));
  };
  /* Java 返回的是 byte[]，书源普遍按 `255 & n[i]` / `n[i] + 256` 逐字节读
     （gzip 头、加密前的字节拼装都靠这个）。返回字符串时 `n[i]` 取到的是字符，
     `255 & 字符` 恒为 0——整段字节会变成一串 NUL，加密体直接作废。 */
  __LegadoByteArrayOutputStream.prototype.toByteArray = function () {
    var text = this._parts.join('');
    var out = [];
    for (var i = 0; i < text.length; i++) {
      var c = text.charCodeAt(i) & 0xFF;
      out.push(c > 127 ? c - 256 : c);
    }
    return out;
  };
  __LegadoByteArrayOutputStream.prototype.toByteText = function () {
    return this._parts.join('');
  };
  __LegadoByteArrayOutputStream.prototype.toString = function () {
    return this._parts.join('');
  };
  __LegadoByteArrayOutputStream.prototype.size = function () {
    return this._parts.join('').length;
  };
  __LegadoByteArrayOutputStream.prototype.reset = function () {
    this._parts = [];
  };

  /* java.security.MessageDigest：`getInstance("MD5").digest(bytes)`。
     返回普通数组（书源按 `d.length` / `d[i]` 逐字节读），元素是 Java
     byte 语义的有符号值。 */
  /* MessageDigest：Java 的 `update(...)` 是累积的，`digest()` 才出结果。
     之前把 update 写成空实现、digest 只用最后一次传参，等于永远对空数据求
     哈希——签名和密钥派生全部作废（番茄的设备注册就死在这）。 */
  function __legadoDigestChunk(v) {
    if (v === undefined || v === null) return '';
    if (typeof v === 'string') return v;
    if (typeof v.length === 'number' && typeof v !== 'function') {
      var s = '';
      for (var i = 0; i < v.length; i++) s += String.fromCharCode(Number(v[i]) & 0xFF);
      return s;
    }
    return __legadoBytesText(v);
  }

  var MessageDigest = {
    getInstance: function (alg) {
      var name = String(alg || 'MD5');
      // `update(...)` 累积、`digest()` 出结果并清空，与 Java 一致。
      var buf = '';
      return {
        algorithm: name,
        update: function (data) {
          if (data !== undefined && data !== null) buf += __legadoDigestChunk(data);
          return undefined;
        },
        digest: function (data) {
          var all = buf +
            (data === undefined || data === null ? '' : __legadoDigestChunk(data));
          buf = '';
          var hex = String(sendMessage('legado_digest', name, all));
          var out = [];
          var bin = String(sendMessage('legado_hex_to_bytes', hex));
          for (var i = 0; i < bin.length; i++) {
            var c = bin.charCodeAt(i);
            out.push(c > 127 ? c - 256 : c);
          }
          return out;
        },
        reset: function () { buf = ''; },
        getAlgorithm: function () { return name; },
        toString: function () { return 'MessageDigest:' + name; }
      };
    }
  };

  /* android.graphics：拼图类书源（拼图类漫画源）的 imageDecode 规则用
     BitmapFactory / Bitmap / Canvas / Rect 把一张长图按块重排。

     ```js
     var image = BitmapFactory.decodeByteArray(bytes, 0, bytes.length);
     var newImg = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888);
     var canvas = new Canvas(newImg);
     canvas.drawBitmap(image, Rect(0, y, w, y + h), Rect(0, py, w, py + h), null);
     newImg.compress(Bitmap.CompressFormat.WEBP, 100, out);
     ```
     图片本体在 Dart 侧（package:image），JS 只拿 id。 */
  function __LegadoBitmap(id) {
    this._id = String(id);
  }
  __LegadoBitmap.prototype.getWidth = function () {
    var size = String(sendMessage('legado_bitmap_size', this._id));
    var at = size.indexOf(',');
    return at < 0 ? 0 : Number(size.substring(0, at)) || 0;
  };
  __LegadoBitmap.prototype.getHeight = function () {
    var size = String(sendMessage('legado_bitmap_size', this._id));
    var at = size.indexOf(',');
    return at < 0 ? 0 : Number(size.substring(at + 1)) || 0;
  };
  __LegadoBitmap.prototype.recycle = function () {
    try { sendMessage('legado_bitmap_release', this._id); } catch (e) {}
  };
  __LegadoBitmap.prototype.compress = function (format, quality, out) {
    var name = String(format);
    var bytes = sendMessage(
      'legado_bitmap_compress',
      this._id,
      name,
      String(quality === undefined ? 100 : quality)
    );
    var data = String(bytes === undefined || bytes === null ? '' : bytes);
    if (out && data.length) {
      if (typeof out.write === 'function') {
        out.write(data);
      } else if (typeof out.writeBytes === 'function') {
        out.writeBytes(data);
      }
    }
    return data.length > 0;
  };

  var BitmapFactory = {
    decodeByteArray: function (bytes, offset, length) {
      var id = String(sendMessage('legado_bitmap_decode', String(bytes)));
      return id ? new __LegadoBitmap(id) : null;
    },
    decodeFile: function () {
      return null;
    }
  };

  var Bitmap = {
    Config: { ARGB_8888: 'ARGB_8888', RGB_565: 'RGB_565', ARGB_4444: 'ARGB_4444' },
    CompressFormat: { WEBP: 'WEBP', PNG: 'PNG', JPEG: 'JPEG' },
    createBitmap: function (width, height, config) {
      var id = String(
        sendMessage('legado_bitmap_create', String(width), String(height))
      );
      return id ? new __LegadoBitmap(id) : null;
    }
  };

  /* Rhino 里 `Rect(...)` 不写 new 也能用（Java 类），所以显式兜一层。 */
  function Rect(left, top, right, bottom) {
    if (!(this instanceof Rect)) return new Rect(left, top, right, bottom);
    this.left = Number(left) || 0;
    this.top = Number(top) || 0;
    this.right = Number(right) || 0;
    this.bottom = Number(bottom) || 0;
  }
  Rect.prototype.width = function () { return this.right - this.left; };
  Rect.prototype.height = function () { return this.bottom - this.top; };
  Rect.prototype.toString = function () {
    return 'Rect(' + this.left + ', ' + this.top + ', ' + this.right + ', ' + this.bottom + ')';
  };

  function Canvas(bitmap) {
    this._target = bitmap && bitmap._id ? String(bitmap._id) : '';
  }
  Canvas.prototype.drawBitmap = function (source, srcRect, dstRect, paint) {
    if (!source || !source._id) return;
    var a = srcRect || new Rect(0, 0, source.getWidth(), source.getHeight());
    var b = dstRect || a;
    sendMessage(
      'legado_canvas_draw',
      this._target,
      String(source._id),
      a.left + ',' + a.top + ',' + a.right + ',' + a.bottom,
      b.left + ',' + b.top + ',' + b.right + ',' + b.bottom
    );
  };

  var graphics = {
    BitmapFactory: BitmapFactory,
    Bitmap: Bitmap,
    Canvas: Canvas,
    Rect: Rect
  };

  /* ── java.lang.Thread ─────────────────────────────────────────────────
     社区「域名探测」类脚本（get_domain_by_pub.js）用
     `new Packages.java.lang.Thread(fn); thread.start();` 批量探测站点，
     随后 `handle_thread()` 里逐个 `join(timeout)`。
     宿主没有真正的线程，这里退化成「join 时才执行」的顺序执行：
     start() 只标记，join() 跑一次（含 try/catch 吞异常，与 Rhino 里
     线程内异常不会冒到调用方的行为一致）。 */
  function __LegadoThread(fn) {
    this._fn = fn;
    this._ran = false;
    this._started = false;
  }
  __LegadoThread.prototype._run = function () {
    if (this._ran) return;
    this._ran = true;
    if (typeof this._fn !== 'function') return;
    // 线程体是「同步区」：里面的 java.ajax / java.connect 走同步取网
    // （缓存命中即返回，未命中抛预取标记让宿主补一次再重跑整段脚本）。
    // 抛出的标记不能在这里吞掉——它会由 handle_thread 里的 try/catch 吞，
    // 但宿主已经记下待补请求，本轮结束后会照常补发并重跑。
    var prev = 0;
    try {
      prev = Number(globalThis.__legadoSyncRegion) || 0;
      globalThis.__legadoSyncRegion = prev + 1;
    } catch (e) {}
    try {
      this._fn();
    } finally {
      try {
        globalThis.__legadoSyncRegion = prev;
      } catch (e) {}
    }
  };
  /* start() 立即执行、join() 只兜底。
     原因有两个：
     1. 宿主没有线程，join 时才跑等于顺序执行；
     2. 解释器里 `for (let i…) { let u = …; new Thread(function(){ …u… }) }`
        的闭包共享同一个绑定（每次迭代不是独立绑定），等到 join 时所有线程
        看到的都是最后一个值——域名探测脚本会把整批请求都打到最后一个域名上。
     在 start() 当场执行，闭包读到的就是本次迭代的值。 */
  __LegadoThread.prototype.start = function () {
    this._started = true;
    this._run();
  };
  __LegadoThread.prototype.run = function () { this._run(); };
  __LegadoThread.prototype.join = function () { this._run(); };
  __LegadoThread.prototype.interrupt = function () {};
  __LegadoThread.prototype.isAlive = function () { return false; };
  __LegadoThread.prototype.getName = function () { return 'legado-thread'; };
  __LegadoThread.prototype.setName = function () {};
  __LegadoThread.sleep = function () {};
  __LegadoThread.currentThread = function () { return new __LegadoThread(null); };
  __LegadoThread.currentTimeMillis = function () { return new Date().getTime(); };

  var javaLangThread = __LegadoThread;

  /* `Object.hasOwnProperty.call(dict, key)` 是社区脚本（域名探测的
     handle_pub_html_list 等）判断对象自有键的常见写法。宿主里
     `Object.hasOwnProperty` 取到的是函数对象上的属性，`.call` 之后
     恒为 false，导致「遍历一次字典却什么都拿不到」。这里直接把它指回
     Object.prototype 上的同名方法，语义与浏览器一致。 */
  try {
    if (Object.hasOwnProperty !== Object.prototype.hasOwnProperty) {
      Object.hasOwnProperty = Object.prototype.hasOwnProperty;
    }
  } catch (e) {}

  var javaUtil = {
    ArrayList: ArrayList,
    List: ArrayList,
    HashMap: HashMap,
    Map: HashMap,
    Base64: Base64,
    Arrays: Arrays,
    UUID: {
      randomUUID: function () {
        return String(sendMessage('legado_random_uuid', 0));
      }
    }
  };

  /* ── org.jsoup.Jsoup（极简） ──────────────────────────────────────────
     社区「域名探测」脚本拿 `org.jsoup.Jsoup.parse(html).select("html")`
     只是为了把整页 HTML 交给正则去抓域名。这里给一个只保留「整页文本」
     语义的最小实现：select 返回长度为 1 的节点数组，节点 toString() 就是
     解析前的 HTML；其他选择器返回空数组（脚本里的结果只会更少，不会出错）。 */
  function __LegadoJsoupDocument(html) {
    this._html = String(html == null ? '' : html);
  }
  __LegadoJsoupDocument.prototype._node = function () {
    var html = this._html;
    return {
      toString: function () { return html; },
      text: function () { return html.replace(/<[^>]*>/g, ''); },
      html: function () { return html; },
      attr: function () { return ''; },
      select: function () { return []; }
    };
  };
  __LegadoJsoupDocument.prototype.select = function (sel) {
    var q = String(sel == null ? '' : sel).trim().toLowerCase();
    if (q === 'html' || q === 'body' || q === '*') {
      return [this._node()];
    }
    return [];
  };
  __LegadoJsoupDocument.prototype.toString = function () { return this._html; };
  __LegadoJsoupDocument.prototype.text = function () {
    return this._html.replace(/<[^>]*>/g, '');
  };

  /* java.util.Arrays：书源里常见 `Arrays.copyOfRange(bytes, from, to)` /
     `copyOf(bytes, len)`（番茄系签名里切片用得多）。返回值按 Java byte 语义
     （-128~127），书源随后会逐个 `& 0xFF`。 */
  function __legadoArrayValues(src) {
    var out = [];
    if (src === undefined || src === null) return out;
    if (typeof src === 'string') {
      for (var i = 0; i < src.length; i++) out.push(src.charCodeAt(i));
      return out;
    }
    for (var j = 0; j < src.length; j++) out.push(Number(src[j]) || 0);
    return out;
  }
  function __legadoArrayOut(src, values) {
    // 入参是字符串（latin1 承载的 byte[]）时按字符串回传，保证书源后续
    // `x[A-1]` / `charCodeAt` / `String(bytes)` 都还能用。
    if (typeof src === 'string') {
      var s = '';
      for (var i = 0; i < values.length; i++) {
        s += String.fromCharCode(values[i] & 0xFF);
      }
      return s;
    }
    return values;
  }

  var Arrays = {
    copyOfRange: function (src, from, to) {
      var a = __legadoArrayValues(src);
      var f = Number(from) || 0;
      var t = to === undefined ? a.length : Number(to) || 0;
      if (t < f) t = f;
      var out = [];
      for (var i = f; i < t; i++) {
        var v = a[i] === undefined ? 0 : Number(a[i]) || 0;
        out.push(v > 127 ? v - 256 : v < -128 ? v + 256 : v);
      }
      return __legadoArrayOut(src, out);
    },
    copyOf: function (src, len) {
      var a = __legadoArrayValues(src);
      var n = Number(len) || 0;
      if (n < 0) n = 0;
      var out = [];
      for (var i = 0; i < n; i++) {
        var v = a[i] === undefined ? 0 : Number(a[i]) || 0;
        out.push(v > 127 ? v - 256 : v < -128 ? v + 256 : v);
      }
      return __legadoArrayOut(src, out);
    },
    fill: function (arr) {
      for (var i = 0; i < arr.length; i++) arr[i] = 0;
      return arr;
    },
    equals: function (a, b) {
      if (!a || !b || a.length !== b.length) return false;
      for (var i = 0; i < a.length; i++) {
        if (Number(a[i]) !== Number(b[i])) return false;
      }
      return true;
    },
    toString: function (arr) {
      return '[' + Array.prototype.slice.call(arr || []).join(', ') + ']';
    }
  };

  /* java.math.BigInteger / java.security.SecureRandom。
     番茄系 jsLib 用 DH 交换拿正文密钥：`new BigInteger(256, SecureRandom)`
     生成私钥、`BigInteger.valueOf(2).modPow(i, n)` 算公钥，正文侧再
     `new BigInteger(1, bytes).modPow(i, n).toByteArray()`。大数运算与安全随机
     都在 Dart 侧（BigInt / Random.secure），这里只做十进制字符串的搬运。 */
  function __LegadoSecureRandom() {}
  __LegadoSecureRandom.prototype.nextBytes = function (buf) {
    var s = String(sendMessage('legado_random_bytes', String(buf && buf.length ? buf.length : 0)));
    for (var i = 0; i < s.length && i < buf.length; i++) {
      buf[i] = s.charCodeAt(i) > 127 ? s.charCodeAt(i) - 256 : s.charCodeAt(i);
    }
    return buf;
  };
  __LegadoSecureRandom.prototype.generateSeed = function (n) {
    return String(sendMessage('legado_random_bytes', String(Number(n) || 0)));
  };
  __LegadoSecureRandom.prototype.nextInt = function (bound) {
    var seed = String(sendMessage('legado_random_bytes', 4));
    var v = 0;
    for (var i = 0; i < seed.length; i++) v = (v * 256 + seed.charCodeAt(i)) % 2147483647;
    var b = Number(bound) || 0;
    return b > 0 ? v % b : v;
  };

  function __LegadoBigInteger(a, b) {
    if (!(this instanceof __LegadoBigInteger)) return new __LegadoBigInteger(a, b);
    if (b === undefined || b === null) {
      if (typeof a === 'string') {
        this._d = String(sendMessage('legado_bigint', 'str', a, '10'));
        return;
      }
      this._d = String(sendMessage('legado_bigint', 'num', String(a)));
      return;
    }
    if (typeof a === 'number' && typeof b === 'object') {
      // BigInteger(bitLength, SecureRandom)
      this._d = String(sendMessage('legado_bigint', 'random', String(a)));
      return;
    }
    if (typeof a === 'number') {
      // BigInteger(signum, byte[])
      this._d = String(
        sendMessage('legado_bigint', 'bytes', String(a), __legadoBytesText(b))
      );
      return;
    }
    var radix = Number(b) || 10;
    this._d = String(sendMessage('legado_bigint', 'str', String(a), String(radix)));
  }
  function __legadoBigFromDec(dec) {
    var v = new __LegadoBigInteger('0');
    v._d = String(dec);
    return v;
  }
  function __legadoBytesText(v) {
    if (v === undefined || v === null) return '';
    if (typeof v === 'string') return v;
    var out = '';
    for (var i = 0; i < v.length; i++) out += String.fromCharCode(Number(v[i]) & 0xFF);
    return out;
  }
  function __legadoBigDec(v) {
    if (v instanceof __LegadoBigInteger) return String(v._d);
    return String(sendMessage('legado_bigint', 'num', String(v)));
  }
  __LegadoBigInteger.prototype.toString = function (radix) {
    var r = Number(radix) || 10;
    if (r === 10) return String(this._d);
    return String(sendMessage('legado_bigint', 'toRadix', this._d, String(r)));
  };
  __LegadoBigInteger.prototype.modPow = function (e, m) {
    return __legadoBigFromDec(
      String(
        sendMessage('legado_bigint', 'modpow', this._d, __legadoBigDec(e), __legadoBigDec(m))
      )
    );
  };
  __LegadoBigInteger.prototype.toByteArray = function () {
    var s = String(sendMessage('legado_bigint', 'toBytes', this._d));
    var out = [];
    for (var i = 0; i < s.length; i++) {
      var c = s.charCodeAt(i);
      out.push(c > 127 ? c - 256 : c);
    }
    return out;
  };
  __LegadoBigInteger.prototype.bitLength = function () {
    return Number(sendMessage('legado_bigint', 'bitLength', this._d));
  };
  __LegadoBigInteger.prototype.signum = function () {
    return Number(sendMessage('legado_bigint', 'signum', this._d));
  };
  __LegadoBigInteger.prototype.intValue = function () {
    return Number(String(this._d).slice(-9)) | 0;
  };
  __LegadoBigInteger.prototype.longValue = function () { return Number(this._d); };
  __LegadoBigInteger.prototype.doubleValue = function () { return Number(this._d); };
  __LegadoBigInteger.prototype.add = function (o) {
    return __legadoBigFromDec(String(sendMessage('legado_bigint', 'add', this._d, __legadoBigDec(o))));
  };
  __LegadoBigInteger.prototype.subtract = function (o) {
    return __legadoBigFromDec(String(sendMessage('legado_bigint', 'subtract', this._d, __legadoBigDec(o))));
  };
  __LegadoBigInteger.prototype.multiply = function (o) {
    return __legadoBigFromDec(String(sendMessage('legado_bigint', 'multiply', this._d, __legadoBigDec(o))));
  };
  __LegadoBigInteger.prototype.divide = function (o) {
    return __legadoBigFromDec(String(sendMessage('legado_bigint', 'divide', this._d, __legadoBigDec(o))));
  };
  __LegadoBigInteger.prototype.mod = function (o) {
    return __legadoBigFromDec(String(sendMessage('legado_bigint', 'mod', this._d, __legadoBigDec(o))));
  };
  __LegadoBigInteger.prototype.negate = function () {
    return __legadoBigFromDec(String(sendMessage('legado_bigint', 'negate', this._d)));
  };
  __LegadoBigInteger.prototype.compareTo = function (o) {
    return Number(sendMessage('legado_bigint', 'cmp', this._d, __legadoBigDec(o)));
  };
  __LegadoBigInteger.prototype.equals = function (o) { return this.compareTo(o) === 0; };
  __LegadoBigInteger.valueOf = function (v) { return new __LegadoBigInteger(String(v)); };
  // 常量不能走构造器：构造器会 sendMessage，而 shim 是在宿主通道注册之前
  // 加载的，加载期调用会抛错，后面的 `globalThis.Packages = Packages` 就再也
  // 执行不到，运行期报 `Packages is not defined`。
  function __legadoBigConst(dec) {
    var v = Object.create(__LegadoBigInteger.prototype);
    v._d = dec;
    return v;
  }
  __LegadoBigInteger.ONE = __legadoBigConst('1');
  __LegadoBigInteger.ZERO = __legadoBigConst('0');
  __LegadoBigInteger.TWO = __legadoBigConst('2');

  /* java.util.zip.GZIPOutputStream / GZIPInputStream。
     书源里的用法固定成「写字节 → close → 拿 ByteArrayOutputStream」和
     「包一层 InputStream → 交给 InputStreamReader 读文本」，所以这里只在
     close/finish 时把攒到的字节整体 gzip，toString 时整体 gunzip。 */
  function __LegadoGZIPOutputStream(out) {
    this._out = out;
    this._parts = [];
    this._done = false;
  }
  __LegadoGZIPOutputStream.prototype.write = function (buf, off, len) {
    if (buf === undefined || buf === null) return;
    var text = String(buf);
    var o = Number(off) || 0;
    if (len === undefined) {
      this._parts.push(o ? text.substring(o) : text);
      return;
    }
    var l = Number(len);
    this._parts.push(text.substring(o, o + l));
  };
  __LegadoGZIPOutputStream.prototype.writeBytes = function (buf) {
    this._parts.push(String(buf));
  };
  __LegadoGZIPOutputStream.prototype._finish = function () {
    if (this._done) return;
    this._done = true;
    var packed = String(sendMessage('legado_gzip', 'c', this._parts.join('')));
    if (this._out && this._out.write) this._out.write(packed);
  };
  __LegadoGZIPOutputStream.prototype.finish = function () { this._finish(); };
  __LegadoGZIPOutputStream.prototype.close = function () { this._finish(); };
  __LegadoGZIPOutputStream.prototype.flush = function () {};

  function __LegadoGZIPInputStream(stream) {
    this.__legadoByteStream = true;
    var raw = stream && stream.__legadoByteStream
      ? stream._t
      : __legadoBytesText(stream == null ? '' : stream);
    this._t = String(sendMessage('legado_gzip', 'd', String(raw)));
    this._i = 0;
  }
  __LegadoGZIPInputStream.prototype.read = function (buf) {
    if (buf === undefined || buf === null) {
      if (this._i >= this._t.length) return -1;
      return this._t.charCodeAt(this._i++);
    }
    var want = buf.length === undefined ? 0 : buf.length;
    if (want <= 0) return 0;
    var left = this._t.length - this._i;
    if (left <= 0) return -1;
    var n = want < left ? want : left;
    globalThis.__legadoLastReadChunk = this._t.substring(this._i, this._i + n);
    this._i += n;
    return n;
  };
  __LegadoGZIPInputStream.prototype.toString = function () { return this._t; };
  __LegadoGZIPInputStream.prototype.close = function () {};

  function __LegadoJsDate(v) {
    this._ms = v == null ? sendMessage('legado_now_ms', 0) : Number(v);
  }
  __LegadoJsDate.prototype.getTime = function () { return this._ms; };

  var jsoup = {
    parse: function (html) { return new __LegadoJsoupDocument(html); },
    parseBodyFragment: function (html) { return new __LegadoJsoupDocument(html); }
  };
  var org = { jsoup: { Jsoup: jsoup } };

  var Packages = {
    java: {
      lang: { String: JavaString, StringBuilder: StringBuilder },
      util: {
        Base64: Base64,
        // `Base64.getDecoder().decode(text)`：书源很常用，等价于 Base64.decode。
        getDecoder: function () {
          return { decode: function (data) { return Base64.decode(data, 2); } };
        },
        getEncoder: function () {
          return { encodeToString: function (data) { return Base64.encode(data, 2); } };
        },
        ArrayList: ArrayList,
        List: ArrayList,
        // `Packages.java.util.UUID.randomUUID()`：番茄系 jsLib 用它拼请求 id，
        // 缺了会在详情页抛 `Cannot read properties of undefined (reading 'randomUUID')`
        // （发现/搜索正常、一进详情就整条失败）。
        UUID: {
          randomUUID: function () {
            return String(sendMessage('legado_random_uuid', 0));
          }
        },
        Date: __LegadoJsDate,
        HashMap: HashMap,
        Map: HashMap
      },
      javax: {
        crypto: {
          Cipher: Cipher,
          spec: { SecretKeySpec: SecretKeySpec, IvParameterSpec: SecretKeySpec }
        }
      }
    },
    javax: {
      crypto: {
        Cipher: Cipher,
        spec: { SecretKeySpec: SecretKeySpec, IvParameterSpec: SecretKeySpec }
      }
    },
    android: {
      util: { Base64: Base64 },
      graphics: graphics
    }
  };
  Packages.java.util.Arrays = Arrays;
  Packages.java.util.zip = {
    GZIPOutputStream: __LegadoGZIPOutputStream,
    GZIPInputStream: __LegadoGZIPInputStream
  };
  Packages.java.io = {
    BufferedReader: __LegadoReader,
    InputStreamReader: __LegadoInputStreamReader,
    ByteArrayOutputStream: __LegadoByteArrayOutputStream,
    ByteArrayInputStream: __LegadoByteStream,
    File: function (p) { this._p = String(p); }
  };
  Packages.java.net = { URL: __LegadoURL, URI: __LegadoURL };
  Packages.java.security = { MessageDigest: MessageDigest };
  Packages.java.lang.Thread = javaLangThread;
  Packages.java.math = { BigInteger: __LegadoBigInteger };
  Packages.java.security.SecureRandom = __LegadoSecureRandom;
  Packages.java.nio = { charset: { Charset: Charset } };
  Packages.org = org;
  try {
    globalThis.org = org;
  } catch (e) {}

  /* 书源靠 `eval(...)` 在**运行期**执行 bookSourceComment 里的 `<js>` 脚本，
     那段代码不经过 Dart 侧的预处理，`with (javaImport)` 会在 async 严格模式
     上报语法错误。这里把全局 eval 包一层，先让宿主把 `with` 拆掉。

     注意：这个包装**不能**指望把脚本里的声明带到外层作用域——解释器里
     `eval` 套 `eval` 时全局对象是隔离开的（探针实测：内层 `globalThis.x = 1`
     出了外层 eval 就消失）。所以 bookSourceComment 的 `<js>` 由宿主在每次
     会话里当顶层脚本注入（见 LegadoJsEngine 的 commentScript 处理），这里
     只负责「拆 with / 只跑 `<js>` 块」这些语法搬运。 */
  try {
    var __legadoRawEval = globalThis.eval;
    if (__legadoRawEval) {
      /* `eval(X)` 被宿主改写成 `eval(__legadoPrepare(X))`：外壳还是 direct eval
         （作用域与外层一致，脚本里定义的函数能在自己的递归调用里看见），
         实参先过一遍宿主的语法清洗。 */
      globalThis.__legadoPrepare = function (code) {
        var prepared = code;
        try {
          prepared = sendMessage('legado_prepare_eval', String(code));
        } catch (e) {}
        if (prepared === undefined || prepared === null) return '';
        return String(prepared);
      };
      var __legadoEvalImpl = function (code) {
        var prepared = code;
        try {
          prepared = sendMessage('legado_prepare_eval', String(code));
        } catch (e) {}
        // Rhino 里 `eval('')` 就是 undefined，不算语法错误；解释器会抛
        // `SyntaxError: Unexpected end of input`。书源里
        // `eval(String(java.importScript(url)))` 一旦脚本没拉回来（镜像站
        // 掐连接、回空包），整条规则就跟着挂，表现成「明明能搜索，详情空白」。
        if (prepared === undefined || prepared === null) return undefined;
        if (!String(prepared).replace(/\s+/g, '').length) return undefined;
        // `eval` 的代码块是**同步**语义（Rhino），没法被注入 `await`：这类脚本
        // 里的 `java.ajaxAll(...)` 必须当场拿到数组（目录分页合并脚本就直接读
        // `all_conn[i].code()`）。这里在 eval 期间置同步标记，让 ajaxAll 走
        // 「缓存命中即返回、未命中抛预取标记」的同步实现。
        var prevSyncHost = globalThis.__legadoSyncHost;
        globalThis.__legadoSyncHost = true;
        try {
          return __legadoRawEval(prepared);
        } finally {
          globalThis.__legadoSyncHost = prevSyncHost;
        }
      };
      globalThis.eval = __legadoEvalImpl;
      // 解释器把 `eval` 当特殊调用（解析期内联），上面这个包装对它无效。
      // 宿主侧会把裸 `eval(` 改写成 `__legadoEval(`，走的就是这里。
      globalThis.__legadoEval = __legadoEvalImpl;
    }
  } catch (e) {}

  globalThis.Base64 = Base64;
  globalThis.Cipher = Cipher;

  /* 番茄源的 SM3 是书源自带的纯 JS 实现（`FQ_sm3`），解释器执行 400 字节要
     150ms，而 x-argus / x-ladon 每个请求算两次。宿主有原生 SM3，这里暴露
     一个入口，jsLib 检测到就改走它；legado 里没有这个全局，源仍用 JS 版本，
     两边摘要结果逐字节一致（都按 charCode & 0xFF 取字节）。 */
  /* 番茄 `x-argus` 的分组加密（书源 `FQ_sEnc`）：每块 16 字节，纯 JS 实现一块
     21ms。宿主侧有逐位对齐的原生版本，密钥固定取书源的 `FQ_SK`。 */
  globalThis.__legadoFqSEnc = function (block, keyHex) {
    return String(sendMessage('legado_fq_senc', String(block), String(keyHex)));
  };

  globalThis.__legadoSm3Hex = function (text) {
    var s = (text === undefined || text === null) ? '' : String(text);
    return String(sendMessage('legado_sm3_hex', s));
  };
  globalThis.SecretKeySpec = SecretKeySpec;
  globalThis.IvParameterSpec = SecretKeySpec;
  globalThis.JavaImporter = JavaImporter;
  globalThis.BitmapFactory = BitmapFactory;
  globalThis.Bitmap = Bitmap;
  globalThis.Canvas = Canvas;
  globalThis.Rect = Rect;
  /* `importPackage(Packages.java.io)` 之后书源直接写 `ByteArrayOutputStream()`。 */
  try {
    if (!globalThis.ByteArrayOutputStream) {
      globalThis.ByteArrayOutputStream = __LegadoByteArrayOutputStream;
    }
  } catch (e) {}
  globalThis.Packages = Packages;
  /* Rhino 里 `java` 就是包根：`java.io.ByteArrayOutputStream`、
     `java.security.MessageDigest`、`java.lang.Thread` 都能直接 new。
     我们这边 `java` 是宿主 API 桥（`java.ajax` 等），以前只挂了 `util`，
     于是书源写 `new java.io.ByteArrayOutputStream()` 会拿到 undefined，
     异常被 `try{}catch(e){}` 吞掉、解密静默回退成原图（表现为「图片没有解密」）。
     这里把包命名空间补齐，和 `Packages.java.*` 指向同一批对象。 */
  try {
    var jg = globalThis.java;
    if (jg) {
      jg.io = Packages.java.io;
      jg.net = Packages.java.net;
      jg.security = Packages.java.security;
      jg.lang = Packages.java.lang;
      jg.util = javaUtil;
      jg.android = Packages.android;
      jg.javax = Packages.javax;
    }
  } catch (e) {}
  try {
    globalThis.ArrayList = ArrayList;
    globalThis.HashMap = HashMap;
  } catch (e) {}
})();
''';
