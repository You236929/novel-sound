/// Legado 书源的 JS 是「同步阻塞」语义：`java.ajax(url)` 直接返回响应体，
/// 书源里可以写 `let res = JSON.parse(java.ajax(url))`。
///
/// 本客户端基于纯 Dart 的 `js_interpreter`，网络请求只能是异步的，因此需要在
/// 执行前做一次源码改写：
///
/// 1. 把 `java.ajax(...)` / `_.java.ajax(...)` 这类宿主调用改写成 `await ...`；
/// 2. `jsLib` 里一旦出现 `await`，其函数就整体声明为 `async function`，并把
///    对它们的调用改写成 `await 函数名(...)`，让「同步」调用链在 await 语义下
///    保持串行。
///
/// 改写只在扫描到「字符串/注释之外」的位置进行，避免误伤字面量。
class LegadoJsAsyncify {
  const LegadoJsAsyncify._();

  /// 需要 `await` 的 `java.*` 方法（会阻塞等待网络的宿主调用）。
  static const Set<String> asyncMethods = <String>{
    'ajax',
    'get',
    'ajaxAll',
    'ajaxTestAll',
    'connect',
    'post',
    'head',
    'webView',
    'webViewGetSource',
    'webViewGetOverrideUrl',
    'startBrowserAwait',
    'getVerificationCode',
    'cacheFile',
    'downloadFile',
  };

  static final RegExp _hostCall = RegExp(
    r'(?:[A-Za-z_$][\w$]*\s*\.\s*)*java\s*\.\s*(' +
        asyncMethods.map(RegExp.escape).join('|') +
        r')\s*\(',
  );

  /// 把 `xxx.java.foo()` / `xxx.source.get()` 这类「经由 `this`（Rhino 下等于
  /// 全局对象）访问宿主对象」的写法统一改成直接访问全局对象。
  ///
  /// 书源里常见 `getApiUrl(path, data, _)`，调用处却只传两个参数，于是 `_`
  /// 为 undefined，`_.java.androidId()` 直接抛 TypeError。宿主对象本来就是全局
  /// 单例，去掉接收者后语义完全一致，还能顺带让后面的 await 改写生效。
  static final RegExp _hostReceiver = RegExp(
    r'\b[A-Za-z_$][\w$]*\s*\.\s*(java|source|book|chapter|cookie|cache)\s*\.',
  );

  /// Java 包名。`X.java.io.Y` 里的 `io` 是包，不是宿主 API，
  /// 这类链**不能**剥接收者：书源写 `var P = Packages; new P.java.io.X()`。
  static const Set<String> _javaPackages = <String>{
    'io',
    'util',
    'lang',
    'net',
    'nio',
    'math',
    'security',
    'text',
    'time',
    'javax',
    'android',
  };

  /// 只可能来自宿主 `java` 的「网络/浏览器」方法名。
  ///
  /// 书源经常先取到 java 再调用：`qmC_JavaOf.call(this).ajax(url)`、
  /// `var j = java; j.ajax(...)`、`getJava().connect(...)`。`_hostReceiver`
  /// 只剥 `X.java.` 这种字面链，别名调用不会被剥，也就不会被后面的 await
  /// 改写命中，最终落到宿主的同步占位实现上——`java.ajax` 在非同步区返回的
  /// 是 Promise，`String(promise)` 恒为 `"{}"`，表现为「登录拿不到 token」、
  /// 「正文接口返回空内容」，而同一份 jsLib 里的搜索/详情（走字面量
  /// `java.ajax`）完全正常。
  ///
  /// 这些方法名在书源里不会出现在普通对象上，因此可以按「丢弃接收者」统一
  /// 归一到 `java.<m>(`。`post`/`head`/`get` 不在此列：脚本自建的对象上
  /// 常见同名同步方法，误改会破坏语义。
  static const Set<String> _networkAliasMethods = <String>{
    'ajax',
    'ajaxAll',
    'ajaxTestAll',
    'connect',
    'webView',
    'webViewGetSource',
    'webViewGetOverrideUrl',
    'startBrowser',
    'startBrowserAwait',
    'getVerificationCode',
    'cacheFile',
    'downloadFile',
  };

  static final RegExp _networkAliasCall = RegExp(
    r'(?<![\w$.])(?:[A-Za-z_$][\w$]*\s*)?(?:\??\.\s*call\s*\([^()]*\)\s*)?\.\s*(' +
        _networkAliasMethods.map(RegExp.escape).join('|') +
        r')\s*\(',
  );

  /// 把别名接收者的网络调用归一成 `java.<m>(`，让后续 await 改写能命中。
  static String normalizeNetworkAliases(String code) {
    if (!_networkAliasCall.hasMatch(code)) return code;
    return code.replaceAllMapped(
      _networkAliasCall,
      (m) => 'java.${m.group(1)}(',
    );
  }

  static String normalizeHostReceivers(String code) {
    if (!_hostReceiver.hasMatch(code)) return code;
    return code.replaceAllMapped(_hostReceiver, (m) {
      final whole = m[0] ?? '';
      // `Packages.java.io.BufferedReader`、`Packages.java.security.MessageDigest`
      // 是 Java 包路径，不是「经由 this 访问宿主对象」。把 `Packages.` 去掉会
      // 变成不存在的 `io.BufferedReader` / `security.MessageDigest`，规则静默失败。
      if (whole.contains('Packages')) return whole;
      // 同理：`P.java.io.ByteArrayOutputStream`（书源自起别名）剥成
      // `java.io.X` 在纯 JS 沙箱里是 undefined，异常被书源 try/catch 吞掉，
      // 表现为「图片没有解密」。
      final next = RegExp(
        r'^[A-Za-z_$][\w$]*',
      ).firstMatch(code.substring(m.end))?.group(0);
      if (next != null && _javaPackages.contains(next)) return whole;
      return '${m.group(1)}.';
    });
  }

  /// 宿主对象名（Legado 里是全局绑定）。
  static const List<String> hostNames = <String>[
    'java',
    'source',
    'book',
    'chapter',
    'cookie',
    'cache',
    'result',
  ];

  /// 书源脚本里若自己 `let cache = ...` / `const book = ...`，会与宿主全局绑定
  /// 撞名（js_interpreter 会抛 "Cannot access 'cache' before initialization"）。
  /// 这里把脚本内声明的同名局部变量整体改名（引用也一起改），保持脚本原意。
  static String renameShadowedHostObjects(String code) {
    var out = code;
    for (final name in hostNames) {
      final declares = RegExp(
        r'\b(?:let|const|var)\s+' + name + r'\b',
      ).hasMatch(out);
      if (!declares) continue;
      out = _replaceIdentifiers(out, name, '$name\$');
    }
    return out;
  }

  /// 把字符串/注释之外、且不是成员访问（`a.name`）的 [name] 替换成 [replacement]。
  static String _replaceIdentifiers(
    String code,
    String name,
    String replacement,
  ) {
    final sb = StringBuffer();
    final n = name.length;
    var mode = _ScanMode.code;
    for (var i = 0; i < code.length; i++) {
      final ch = code[i];
      switch (mode) {
        case _ScanMode.code:
          if (ch == "'") {
            mode = _ScanMode.single;
            sb.write(ch);
          } else if (ch == '"') {
            mode = _ScanMode.double;
            sb.write(ch);
          } else if (ch == '`') {
            mode = _ScanMode.template;
            sb.write(ch);
          } else if (ch == '/' && i + 1 < code.length && code[i + 1] == '/') {
            mode = _ScanMode.lineComment;
            sb.write(ch);
          } else if (ch == '/' && i + 1 < code.length && code[i + 1] == '*') {
            mode = _ScanMode.blockComment;
            sb.write(ch);
          } else if (code.startsWith(name, i) &&
              (i == 0 || !RegExp(r'[\w$]').hasMatch(code[i - 1])) &&
              !RegExp(
                r'[\w$]',
              ).hasMatch(i + n < code.length ? code[i + n] : ' ')) {
            final prev = i == 0 ? '' : code[i - 1];
            sb.write(prev == '.' ? name : replacement);
            i += n - 1;
          } else {
            sb.write(ch);
          }
        case _ScanMode.single:
        case _ScanMode.double:
        case _ScanMode.template:
          sb.write(ch);
          if (ch == r'\') {
            if (i + 1 < code.length) sb.write(code[++i]);
          } else if ((mode == _ScanMode.single && ch == "'") ||
              (mode == _ScanMode.double && ch == '"') ||
              (mode == _ScanMode.template && ch == '`')) {
            mode = _ScanMode.code;
          }
        case _ScanMode.lineComment:
          sb.write(ch);
          if (ch == '\n') mode = _ScanMode.code;
        case _ScanMode.blockComment:
          sb.write(ch);
          if (ch == '*' && i + 1 < code.length && code[i + 1] == '/') {
            sb.write('/');
            i++;
            mode = _ScanMode.code;
          }
      }
    }
    return sb.toString();
  }

  /// 把 `let` / `const` 声明降级为 `var`。
  ///
  /// 书源脚本普遍按 Rhino 的宽松语义写（先用后声明、hoisted function 里引用
  /// 后面的 `let`），`js_interpreter` 的 TDZ 会直接抛
  /// "Cannot access 'x' before initialization"。改成 `var` 后按函数作用域提升，
  /// 与书源作者的实际预期一致。
  /// `let` / `const` → `var`，**只改脚本顶层**。
  ///
  /// 顶层声明在预取重跑时会被重复执行，`let x = …` 第二次就报「重复声明」，
  /// 所以顶层要放宽成 `var`。但函数体里绝不能动：`for (let i …) { …闭包… }`
  /// 和 `let url = …; new Thread(function(){ … url … })` 依赖每次迭代/每次调用
  /// 一个独立绑定，改成 `var` 后所有闭包共享同一个变量——域名探测脚本会把
  /// 整批探测请求都打到最后一个域名上（表现是「只有最后一个 host 被测试」）。
  /// [allDepths] 为真时连函数体/块内的 `let`/`const` 一起放宽——Rhino 没有块级
  /// 作用域，`let x` 就是 `var x`，脚本因此敢「先赋值、后声明」（`rep_all = f()`
  /// 写在 `let rep_all` 之前）。标准 JS 下这是 TDZ 错误，整条规则直接挂掉。
  static String relaxDeclarations(String code, {bool allDepths = false}) {
    final declRe = RegExp(r'(?<![\w$.])(let|const)(\s+)(?=[A-Za-z_$\[{])');
    final mask = _maskLiterals(code);
    final sb = StringBuffer();
    var pos = 0;
    var depth = 0;
    for (final m in declRe.allMatches(code)) {
      // 用掩码后的同位置字符累计花括号深度，字符串里的 `{` 不算。
      for (var i = pos; i < m.start; i++) {
        final ch = i < mask.length ? mask[i] : '';
        if (ch == '{') depth++;
        if (ch == '}') depth--;
      }
      sb.write(code.substring(pos, m.start));
      if (allDepths || depth <= 0) {
        sb.write('var${m.group(2)}');
      } else {
        sb.write(code.substring(m.start, m.end));
      }
      pos = m.end;
    }
    sb.write(code.substring(pos));
    return sb.toString();
  }

  /// 处理 `jsLib`：返回改写后的代码与「已异步化」的函数名集合。
  ///
  /// 只有真正需要等待网络的函数（自身含宿主调用，或调用了这种函数）才异步化。
  /// 书源里大量纯字符串工具函数（`getFileUrl` / `getHost` / `getApiUrl`）如果
  /// 一并变成 async，调用点会被改写成 `(await getFileUrl(...))`，而它们经常出现
  /// 在模板字符串插值 `` `${getFileUrl(x, this)}` `` 里，js_interpreter 的模板
  /// 插值不支持 `await`，整段脚本会直接语法报错。
  /// `Object.hasOwnProperty.call(dict, key)` → `Object.prototype.hasOwnProperty.call(...)`。
  ///
  /// 宿主解释器里 `Object.hasOwnProperty` 取到的方法被绑到 Object 自身上，
  /// `.call(dict, key)` 之后恒为 false，而且运行时重新赋值也无效。社区脚本
  /// 普遍用这种写法遍历字典（域名探测的 `handle_pub_html_list` 就是），
  /// 改写成 `Object.prototype.hasOwnProperty` 后语义与浏览器一致。
  static final RegExp _objHasOwnProperty = RegExp(
    r'(?<![\w$.])Object\s*\.\s*hasOwnProperty',
  );

  static String fixObjectHasOwnProperty(String code) {
    if (!code.contains('hasOwnProperty')) return code;
    return code.replaceAll(
      _objHasOwnProperty,
      'Object.prototype.hasOwnProperty',
    );
  }

  /// 最近处理过的 jsLib 结果（书源加载后每一条规则求值都会走 [processLibrary]，
  /// 98KB 的 jsLib 重复处理是崩溃/卡死的主因）。用「长度 + hashCode + 内容相等」
  /// 三重校验，避免 hashCode 碰撞拿到别人的结果。
  static final Map<String, (String, LegadoJsLibrary)> _libraryCache =
      <String, (String, LegadoJsLibrary)>{};
  static const int _libraryCacheLimit = 6;

  static LegadoJsLibrary processLibrary(String lib) {
    if (lib.trim().isEmpty) {
      return const LegadoJsLibrary(code: '', asyncFunctions: <String>{});
    }
    final key = '${lib.length}:${lib.hashCode}';
    final cached = _libraryCache[key];
    if (cached != null && cached.$1 == lib) {
      // 命中缓存：把条目移到末尾（LRU）。
      _libraryCache.remove(key);
      _libraryCache[key] = cached;
      return cached.$2;
    }
    final result = _processLibraryUncached(lib);
    _libraryCache[key] = (lib, result);
    if (_libraryCache.length > _libraryCacheLimit) {
      _libraryCache.remove(_libraryCache.keys.first);
    }
    return result;
  }

  static LegadoJsLibrary _processLibraryUncached(String lib) {
    var code = liftHostCalls(
      fixObjectHasOwnProperty(
        normalizeNetworkAliases(
          normalizeHostReceivers(
            relaxDeclarations(
              renameShadowedHostObjects(
                rewriteDirectEval(
                  parenthesizeRegexAfterKeyword(
                    rewriteGetBytes(stripWithStatements(lib)),
                  ),
                ),
              ),
              allDepths: true,
            ),
          ),
        ),
      ),
    );
    // jsLib / importScript 拉来的脚本里，含 `java.ajax` 的函数经常是嵌套在
    // 别的函数里的（如 `skip_chapter_html.js` 的 `isAllow`），只扫顶层会漏掉，
    // 结果 `await` 落在一个非 async 函数里，eval 时直接 `Expected ')'`。
    final decls = _allFunctions(code);
    if (decls.isEmpty) {
      return LegadoJsLibrary(code: code, asyncFunctions: const <String>{});
    }

    final bodies = <String, String>{};
    for (final d in decls) {
      bodies[d.name] = code.substring(d.bodyOpen, d.bodyClose + 1);
    }

    final asyncNames = <String>{
      for (final e in bodies.entries)
        if (e.value.contains('await ')) e.key,
    };
    // 传染：调用了异步函数，自己也得异步。
    var changed = true;
    while (changed) {
      changed = false;
      for (final e in bodies.entries) {
        if (asyncNames.contains(e.key)) continue;
        for (final callee in asyncNames) {
          // `qmRGet.call(this, …)` / `qmRGet.apply(null, […])` 也是调用。
          // 只认 `name(` 会漏掉这种写法：函数体里被塞进了 `(await …)`，自己
          // 却没被标成 async，整段 jsLib 直接 `Expected ')'`（表现为整条书源
          // 的所有规则都报 `xxx is not defined`）。
          if (RegExp(
            r'(?<![\w$.])' +
                RegExp.escape(callee) +
                r'\s*(\.\s*(?:call|apply)\s*)?\(',
          ).hasMatch(e.value)) {
            asyncNames.add(e.key);
            changed = true;
            break;
          }
        }
      }
    }

    if (asyncNames.isNotEmpty) {
      // 只给顶层声明加 `async`（按声明位置倒序替换，避免下标漂移）。
      for (final d in decls.reversed) {
        if (!asyncNames.contains(d.name)) continue;
        code =
            '${code.substring(0, d.declStart)}async '
            '${code.substring(d.declStart)}';
      }
      code = _awaitCalls(code, asyncNames);
      // `_awaitCalls` 会在**调用点**注入 `await`，这些调用点所在的函数原本
      // 可能是同步的（`qmC_CommentWindow` 里 `(await qmC_BookReviews.call(...))`）。
      // 不补一轮传染，函数体带 `await` 却不是 `async`，整段 jsLib 语法错误。
      // 和 [processCode] 一样迭代到稳定。
      for (var round = 0; round < 4; round++) {
        final local = asyncifyFunctions(code);
        code = local.code;
        final extra = local.asyncFunctions.difference(asyncNames);
        if (extra.isEmpty) break;
        asyncNames.addAll(extra);
        code = _awaitCalls(code, extra);
      }
      code = promoteAsyncFunctions(code);
    }
    return LegadoJsLibrary(
      code: _collapseAsync(code),
      asyncFunctions: asyncNames,
    );
  }

  /// 把字符串 / 模板串 / 注释 / 正则字面量统一替换成等长空白。
  ///
  /// 书源里常见 `var m = ph.match(/var\\s+urls\\s*=\\s*\\[([\\s\\S]*?)\\]/)`
  /// 这样的正则，其中 `['"]` 的引号会让「按字符扫引号」的分析器误判成字符串开头，
  /// 之后整段代码的花括号配对全乱，函数体被判成不完整（表现就是书源用了
  /// `java.ajax` 却始终没被异步化，运行时报 `Expected ')' after expression`）。
  /// 这里先做一层等长掩码，括号配对、函数提取都只看掩码。
  /// 供外部（JS 引擎判断脚本末尾是否有可返回表达式）复用的同款掩码。
  static String maskLiterals(String code) => _maskLiterals(code);

  /// 供测试断言「整段脚本没有被反复掩码」用的计数（只增不减）。
  static int debugMaskLiteralsCalls = 0;

  static String _maskLiterals(String code) {
    debugMaskLiteralsCalls++;
    final out = StringBuffer();
    var lastSignificant = '';
    var i = 0;
    bool regexCanStart(String prev) =>
        prev.isEmpty || '(,=:[!&|?{};+-*%^~<>\n'.contains(prev);
    while (i < code.length) {
      final ch = code[i];
      if (ch == "'" || ch == '"' || ch == '`') {
        out.write(' ');
        i++;
        while (i < code.length) {
          final c = code[i];
          if (c == '\\') {
            out.write(' ');
            i++;
            if (i < code.length) {
              out.write(code[i] == '\n' ? '\n' : ' ');
              i++;
            }
            continue;
          }
          out.write(c == '\n' ? '\n' : ' ');
          i++;
          if (c == ch) break;
        }
        lastSignificant = '"';
        continue;
      }
      if (ch == '/' && i + 1 < code.length && code[i + 1] == '/') {
        while (i < code.length && code[i] != '\n') {
          out.write(' ');
          i++;
        }
        continue;
      }
      if (ch == '/' && i + 1 < code.length && code[i + 1] == '*') {
        out.write('  ');
        i += 2;
        while (i < code.length &&
            !(code[i] == '*' && i + 1 < code.length && code[i + 1] == '/')) {
          out.write(code[i] == '\n' ? '\n' : ' ');
          i++;
        }
        if (i < code.length) {
          out.write('  ');
          i += 2;
        }
        continue;
      }
      if (ch == '/' && regexCanStart(lastSignificant)) {
        out.write(' ');
        i++;
        var inClass = false;
        while (i < code.length) {
          final c = code[i];
          if (c == '\n') break;
          if (c == '\\') {
            out.write('  ');
            i += 2;
            continue;
          }
          out.write(' ');
          i++;
          if (c == '[') {
            inClass = true;
          } else if (c == ']') {
            inClass = false;
          } else if (c == '/' && !inClass) {
            break;
          }
        }
        lastSignificant = '"';
        continue;
      }
      out.write(ch);
      if (!RegExp(r'\s').hasMatch(ch)) lastSignificant = ch;
      i++;
    }
    return out.toString();
  }

  /// 扫描任意层级的函数声明（`loginUi` / 目录脚本里会内嵌 `function`）。
  static List<_FunctionDecl> _scanFunctions(
    String code, {
    required bool topLevelOnly,
  }) {
    final mask = _maskCached(code);
    final out = <_FunctionDecl>[];
    var depth = 0;
    for (var i = 0; i < mask.length; i++) {
      final ch = mask[i];
      if (ch == '{') {
        depth++;
        continue;
      }
      if (ch == '}') {
        depth--;
        continue;
      }
      if (ch != 'f' || !code.startsWith('function', i)) continue;
      if (topLevelOnly && depth != 0) continue;
      if (i > 0 && RegExp(r'[\w$]').hasMatch(mask[i - 1])) continue;
      final m = RegExp(
        r'function\s+([A-Za-z_$][\w$]*)\s*\(',
      ).matchAsPrefix(code, i);
      if (m == null) continue;
      final open = m.end - 1;
      final close = _matchParen(code, open);
      if (close < 0) continue;
      var bodyOpen = close + 1;
      while (bodyOpen < mask.length && mask[bodyOpen] != '{') {
        bodyOpen++;
      }
      final bodyClose = bodyOpen < mask.length
          ? _matchBrace(code, bodyOpen)
          : -1;
      if (bodyClose < 0) continue;
      out.add(
        _FunctionDecl(
          name: m.group(1)!,
          declStart: i,
          bodyOpen: bodyOpen,
          bodyClose: bodyClose,
        ),
      );
      i = close;
    }
    return out;
  }

  /// 掩码版括号配对：只看「代码区」，字符串 / 正则里的括号不参与。
  static String? _maskCacheSource;
  static String? _maskCacheValue;

  /// [maskLiterals] 的记忆版：同一轮处理里 `_matchPair` 会被调用成百上千次，
  /// 每次都重新掩码整段 98KB 的 jsLib 就是 O(函数数 × 脚本长度)（实测 4s+，
  /// 手机上是直接 ANR/崩溃）。掩码只取决于源码内容，这里按「同一个字符串实例」
  /// 命中——每轮处理内部传给 `_matchPair` 的都是同一个 code 实例。
  static String _maskCached(String code) {
    if (identical(code, _maskCacheSource)) return _maskCacheValue!;
    final mask = _maskLiterals(code);
    _maskCacheSource = code;
    _maskCacheValue = mask;
    return mask;
  }

  static int _matchPair(String code, int openIndex, String open, String close) {
    final mask = _maskCached(code);
    var depth = 0;
    for (var i = openIndex; i < mask.length; i++) {
      final ch = mask[i];
      if (ch == open) {
        depth++;
      } else if (ch == close) {
        depth--;
        if (depth == 0) return i;
      }
    }
    return -1;
  }

  /// 返回与 [openIndex] 处 `{` 匹配的 `}` 下标。
  static int _matchBrace(String code, int openIndex) =>
      _matchPair(code, openIndex, '{', '}');

  /// 把 Rhino 风格的 `with (javaImport) { ... }` 拆成普通块。
  ///
  /// 书源里大量出现 `with (javaImport) { var key = SecretKeySpec(...) }`。
  /// 我们执行脚本时统一包在 async IIFE 里，而 **async 函数体是严格模式**，
  /// 严格模式下 `with` 直接是语法错误（`'with' statement is not allowed in
  /// strict mode`），整段规则就废了。宿主已把 `SecretKeySpec` / `Cipher` /
  /// `Base64` 挂到全局，去掉 `with (...)` 只留块，语义不变。
  static String stripWithStatements(String code) {
    if (!code.contains('with')) return code;
    final mask = _maskLiterals(code);
    final matches = <(int, int)>[];
    for (final m in RegExp(r'\bwith\s*\(').allMatches(mask)) {
      final open = mask.indexOf('(', m.start);
      if (open < 0) continue;
      final close = _matchPair(mask, open, '(', ')');
      if (close < 0) continue;
      matches.add((m.start, close));
    }
    if (matches.isEmpty) return code;
    var out = code;
    for (final (start, close) in matches.reversed) {
      out = out.substring(0, start) + out.substring(close + 1);
    }
    return out;
  }

  /// 把 Java 风格的 `expr.getBytes()` 改写成 `__legadoGetBytes(expr)`。
  ///
  /// 解释器调用字符串基元的原型方法时不会把原语绑到 `this` 上（`this` 是个
  /// 空对象），所以原型里定义的 `getBytes` 永远拿不到内容。改成显式传参就绕开
  /// 了这个限制，语义与 Java 的 `String.getBytes()` 一致（UTF-8 字节）。
  static String rewriteGetBytes(String code) {
    if (!code.contains('.getBytes(')) return code;
    final mask = _maskLiterals(code);
    const marker = '.getBytes(';
    final out = StringBuffer();
    var cursor = 0;
    var searchFrom = 0;
    var changed = false;
    while (true) {
      final idx = mask.indexOf(marker, searchFrom);
      if (idx < 0) break;
      final open = idx + marker.length - 1;
      final close = _matchPair(mask, open, '(', ')');
      if (close < 0) {
        searchFrom = idx + marker.length;
        continue;
      }
      var start = _receiverStart(mask, idx);
      if (start < 0) {
        searchFrom = close + 1;
        continue;
      }
      // `new Packages.java.lang.String(x).getBytes()` 的接收者带着 `new`：
      // 只包 `String(x)` 会变成 `new __legadoGetBytes(...)`，拿到的是对象
      // （转字符串成了 `{}`，md5 直接算错）。把 `new` 一起算进接收者。
      final newMatch = RegExp(
        r'\bnew\s+$',
      ).firstMatch(code.substring(0, start));
      if (newMatch != null) start = newMatch.start;
      out.write(code.substring(cursor, start));
      out.write('__legadoGetBytes(');
      out.write(code.substring(start, idx));
      // 实参（通常是 `Charset.forName('ISO-8859-1')`）必须一起带过去，
      // 否则一律按 UTF-8 取字节，客户端加密类书源的密钥与密文全错。
      final inner = code.substring(open + 1, close).trim();
      if (inner.isNotEmpty) {
        out.write(', ');
        out.write(inner);
      }
      out.write(')');
      cursor = close + 1;
      searchFrom = close + 1;
      changed = true;
    }
    if (!changed) return code;
    out.write(code.substring(cursor));
    return out.toString();
  }

  /// 从 [end]（不含）向左找到「接收者表达式」的起始下标。
  static int _receiverStart(String mask, int end) {
    var i = end - 1;
    var start = -1;
    while (i >= 0) {
      final ch = mask[i];
      if (ch == ')' || ch == ']') {
        final open = _matchPairBack(mask, i);
        if (open < 0) break;
        i = open - 1;
        start = open;
        continue;
      }
      if (ch == '.' ||
          ch == r'$' ||
          RegExp(r'[0-9A-Za-z_\u0080-\uffff]').hasMatch(ch)) {
        start = i;
        i--;
        continue;
      }
      break;
    }
    return start;
  }

  /// 从 [closeIndex]（不含）向左找到与右括号匹配的左括号下标。
  static int _matchPairBack(String code, int closeIndex) {
    final ch = code[closeIndex];
    final openCh = ch == ')' ? '(' : '[';
    var depth = 0;
    for (var i = closeIndex; i >= 0; i--) {
      final c = code[i];
      if (c == ch) {
        depth++;
      } else if (c == openCh) {
        depth--;
        if (depth == 0) return i;
      }
    }
    return -1;
  }

  /// 处理规则 / 登录脚本：宿主调用与 `jsLib` 里的异步函数调用补 `await`。
  /// 把裸 `eval(...)` 改成 `__legadoEval(...)`。
  ///
  /// `js_interpreter` 把 `eval` 实现成「解析期就把代码内联进来」的特殊调用，
  /// 不走我们挂在 `globalThis.eval` 上的包装——于是运行期执行
  /// `bookSourceComment`（说明文字 + `<js>` 块）时直接 ParseError。
  /// 改走一个普通的全局函数，包装才生效。
  static final RegExp _directEvalCall = RegExp(r'(?<![\w$.])eval\s*\(');

  /// 保留 `eval(...)` 外壳，只把实参换成宿主同步预处理过的代码：
  /// `eval(X)` → `eval(__legadoPrepare(X))`。
  ///
  /// 之前是改写成一个普通全局函数 `__legadoEval(X)`，代价是丢掉 **direct eval**
  /// 语义：`eval` 进来的脚本在外层作用域里定义的函数（目录分页合并脚本的
  /// `get_multiple_chapter_pages`）在它自己的递归调用里就不可见了，表现为
  /// `TypeError: not a function`，整条目录链直接失败。保留 `eval(` 后解释器依旧
  /// 内联它，作用域与外层一致（Rhino 行为），只是入参先过一遍宿主清洗。
  static String rewriteDirectEval(String code) {
    if (!code.contains('eval')) return code;
    final mask = _maskLiterals(code);
    final sb = StringBuffer();
    var pos = 0;
    for (final m in _directEvalCall.allMatches(code)) {
      if (m.start >= mask.length || mask[m.start] != 'e') continue;
      final open = m.end - 1;
      final close = _matchParen(code, open);
      if (close < 0) break;
      final arg = code.substring(open + 1, close);
      sb.write(code.substring(pos, open + 1));
      sb.write('__legadoPrepare(');
      sb.write(arg);
      /* 第一个 `)` 关 `__legadoPrepare(`，第二个关 `eval(`。 */
      sb.write('))');
      pos = close + 1;
    }
    sb.write(code.substring(pos));
    return sb.toString();
  }

  /// 续行（下一行以二元/一元运算符或 `.` `(` `[` 开头）合并到上一行。
  ///
  /// `js_interpreter` 的自动分号插入比 Rhino 激进：书源注释里的 JS 常见
  /// ```js
  /// var f = "第一段"
  ///       + "第二段";
  /// ```
  /// 解释器在第一行结尾补分号后，第二行变成以 `+` 开头的语句，直接
  /// `ParseError: Expected expression`。把续行并回上一行即可（Rhino 里本来就
  /// 是一条语句）。上一行以 `;` / `{` / `}` 结尾时不并，避免真的断开两条语句。
  static String joinContinuationLines(String code) {
    if (!code.contains('\n')) return code;
    final lines = code.split('\n');
    final out = <String>[];
    for (final line in lines) {
      if (out.isEmpty) {
        out.add(line);
        continue;
      }
      final t = line.trimLeft();
      final prev = out.last;
      final prevTrim = prev.trimRight();
      // 上一行是行注释时不能续接：`//…` 后面的内容会被注释掉，块就少了个 `}`。
      final prevIsComment = prevTrim.startsWith('//');
      final mergeable =
          t.isNotEmpty &&
          !prevIsComment &&
          !prevTrim.endsWith(';') &&
          !prevTrim.endsWith('{') &&
          !prevTrim.endsWith('}') &&
          !prevTrim.endsWith('&&') &&
          !prevTrim.endsWith('||') &&
          !prevTrim.endsWith(',') &&
          !prevTrim.endsWith('(') &&
          _continuationHead(t);
      if (mergeable) {
        out[out.length - 1] = '$prevTrim $t';
      } else {
        out.add(line);
      }
    }
    return out.join('\n');
  }

  static bool _continuationHead(String t) {
    if (t.startsWith('//') || t.startsWith('/*')) return false;
    const multi = <String>[
      '&&',
      '||',
      '??',
      '===',
      '!==',
      '==',
      '!=',
      '<=',
      '>=',
    ];
    for (final op in multi) {
      if (t.startsWith(op)) return true;
    }
    // 只认「不可能作为语句开头」的运算符。括号类（`[` `(` `{`）故意不收：
    // 书源大量写「先赋值，下一行直接给数组/对象当返回值」，
    // `book.type = 64` + `[{…}]` 是两条语句，并起来就废了（解释器的分号插入
    // 在这里本来就是对的）。
    // `/` 和 `*` 不收：行首的 `/…/` 是正则、`/*` 是注释，合并会把它们并进
    // 上一行变成除法。
    const one = '+-%?:,.';
    return one.contains(t[0]);
  }

  /// 给「关键字后紧跟正则字面量」的写法加一对括号。
  ///
  /// `js_interpreter` 的词法分析用「上一个 token 类型」判断 `/` 是除号还是正则，
  /// 而它那张白名单里少了 `else` / `case` / `do` / `typeof` / `delete` / `void` /
  /// `new` / `in` / `of` / `instanceof` / `default`（也没有 `=>`）。于是
  /// ```js
  /// } else /\.heic(\?|$)/i.test(u) && (u = …)
  /// ```
  /// 里的 `/` 被当成除号，`\.` 的反斜杠落到顶层，整个脚本 `Unexpected character: \`
  /// 直接编译失败（番茄源 jsLib 8.9 万字符全废，表现为发现/搜索一条数据都没有）。
  ///
  /// 语义等价地包一层括号：`else (/…/i).test(u)`，括号让上一个 token 变成 `(`，
  /// 词法分析就能正确识别正则。
  static String parenthesizeRegexAfterKeyword(String code) {
    if (!code.contains('/')) return code;
    const keywords = <String>{
      'else',
      'case',
      'do',
      'typeof',
      'delete',
      'void',
      'new',
      'in',
      'of',
      'instanceof',
      'default',
    };
    final sb = StringBuffer();
    var i = 0;
    var changed = false;
    while (i < code.length) {
      final ch = code[i];
      // 字符串 / 模板字符串 / 注释：原样跳过，避免把里面的 `else /` 当真。
      if (ch == '"' || ch == "'" || ch == r'`') {
        final end = _skipString(code, i);
        sb.write(code.substring(i, end));
        i = end;
        continue;
      }
      if (ch == '/' && i + 1 < code.length) {
        final next = code[i + 1];
        if (next == '/') {
          final end = code.indexOf('\n', i);
          final stop = end < 0 ? code.length : end;
          sb.write(code.substring(i, stop));
          i = stop;
          continue;
        }
        if (next == '*') {
          final end = code.indexOf('*/', i + 2);
          final stop = end < 0 ? code.length : end + 2;
          sb.write(code.substring(i, stop));
          i = stop;
          continue;
        }
      }
      // `=> /re/`
      if (ch == '=' && i + 1 < code.length && code[i + 1] == '>') {
        var j = _skipSpace(code, i + 2);
        if (j < code.length && code[j] == '/') {
          final end = _scanRegex(code, j);
          if (end > 0) {
            sb.write('=>( ${code.substring(j, end)} )');
            i = end;
            changed = true;
            continue;
          }
        }
      }
      if (_isWordStart(ch)) {
        var j = i;
        while (j < code.length && _isWordPart(code[j])) {
          j++;
        }
        final word = code.substring(i, j);
        if (keywords.contains(word) && !_prevIsDot(code, i)) {
          var k = _skipSpace(code, j);
          if (k < code.length && code[k] == '/') {
            final end = _scanRegex(code, k);
            if (end > 0) {
              sb.write(word);
              sb.write('( ');
              sb.write(code.substring(k, end));
              sb.write(' )');
              i = end;
              changed = true;
              continue;
            }
          }
        }
        sb.write(word);
        i = j;
        continue;
      }
      sb.write(ch);
      i++;
    }
    return changed ? sb.toString() : code;
  }

  static bool _isWordStart(String c) {
    final u = c.codeUnitAt(0);
    return (u >= 65 && u <= 90) ||
        (u >= 97 && u <= 122) ||
        c == '_' ||
        c == r'$';
  }

  static bool _isWordPart(String c) => _isWordStart(c) || _isDigitChar(c);

  static bool _isDigitChar(String c) {
    final u = c.codeUnitAt(0);
    return u >= 48 && u <= 57;
  }

  static bool _prevIsDot(String code, int i) {
    var j = i - 1;
    while (j >= 0 && (code[j] == ' ' || code[j] == '\t' || code[j] == '\n')) {
      j--;
    }
    return j >= 0 && code[j] == '.';
  }

  static int _skipSpace(String code, int i) {
    while (i < code.length) {
      final c = code[i];
      if (c == ' ' || c == '\t' || c == '\n' || c == '\r') {
        i++;
      } else {
        break;
      }
    }
    return i;
  }

  /// 从 [start] 的 `/` 开始扫一个正则字面量，返回结束位置（含 flags）；
  /// 不是合法正则返回 -1。
  static int _scanRegex(String code, int start) {
    var i = start + 1;
    var inClass = false;
    while (i < code.length) {
      final c = code[i];
      if (c == '\\') {
        i += 2;
        continue;
      }
      if (c == '\n') return -1;
      if (inClass) {
        if (c == ']') inClass = false;
      } else if (c == '[') {
        inClass = true;
      } else if (c == '/') {
        var j = i + 1;
        while (j < code.length && _isWordPart(code[j])) {
          j++;
        }
        return j;
      }
      i++;
    }
    return -1;
  }

  static int _skipString(String code, int start) {
    final quote = code[start];
    var i = start + 1;
    while (i < code.length) {
      final c = code[i];
      if (c == '\\') {
        i += 2;
        continue;
      }
      if (c == quote) return i + 1;
      i++;
    }
    return code.length;
  }

  static String processCode(String code, Set<String> asyncFunctions) {
    code = rewriteDirectEval(
      joinContinuationLines(rewriteGetBytes(stripWithStatements(code))),
    );
    code = parenthesizeRegexAfterKeyword(code);
    var out = liftHostCalls(
      normalizeNetworkAliases(
        normalizeHostReceivers(
          relaxDeclarations(renameShadowedHostObjects(code)),
        ),
      ),
    );
    // 有些书源没有 `jsLib`，`loginUrl` / 规则脚本里自带函数，所以这里不能因为
    // `asyncFunctions` 为空就直接返回：脚本内的函数同样需要按 `await` 异步化
    // （否则 `java.ajax` 被补了 await、所在函数却不是 async，语法直接报错）。
    //
    // `jsLib` 里的异步函数调用先补 await，这样下面才能判断脚本自己的函数是否
    // 需要异步化（`loginUrl` 里的 `function _login(info) {...}` 调用
    // `requestApiUrl(...)`，补完 await 后它自己也必须变成 `async`）。
    var names = <String>{...asyncFunctions};
    if (names.isNotEmpty) {
      out = _awaitCalls(out, names);
    }
    // 异步化会产生新的「调用必须 await」的关系，迭代到稳定。
    for (var round = 0; round < 4; round++) {
      final local = asyncifyFunctions(out);
      out = local.code;
      final extra = local.asyncFunctions.difference(names);
      if (extra.isEmpty) break;
      names = {...names, ...local.asyncFunctions};
      out = _awaitCalls(out, extra);
    }
    // 最后再补一轮「匿名函数表达式」的 async：`_awaitCalls` / `liftHostCalls`
    // 是在这一轮之后才注入 await 的，早期那一轮 promote 看不到它们，于是出现
    // `(function () { ... (await x) ... })()` 这种非 async 函数体里带 await 的
    // 语法错误（`Expected ')' after expression`）。
    return _collapseAsync(promoteAsyncFunctions(out));
  }

  /// 收敛重复的 `async`：多轮改写（宿主调用补 await、函数异步化、匿名函数
  /// 异步化）可能在同一位置各插一次，`async async function` 是语法错误。
  static String _collapseAsync(String code) {
    var out = code;
    final dup = RegExp(r'\basync\s+async\b');
    while (dup.hasMatch(out)) {
      out = out.replaceAll(dup, 'async');
    }
    return out;
  }

  /// 把脚本内（任意层级）含 `await` 的函数声明改成 `async function`，
  /// 并同步把「调用了这些函数的函数」也异步化。
  static ({String code, Set<String> asyncFunctions}) asyncifyFunctions(
    String code,
  ) {
    var out = code;
    final fns = _allFunctions(out);
    if (fns.isEmpty) return (code: code, asyncFunctions: const <String>{});

    final bodies = <String, String>{};
    for (final f in fns) {
      bodies[f.name] = out.substring(f.bodyOpen, f.bodyClose + 1);
    }
    final asyncNames = <String>{
      for (final e in bodies.entries)
        if (e.value.contains('await ')) e.key,
    };
    var changed = true;
    while (changed) {
      changed = false;
      for (final e in bodies.entries) {
        if (asyncNames.contains(e.key)) continue;
        for (final callee in asyncNames) {
          if (RegExp(
            r'(?<![\w$.])' + RegExp.escape(callee) + r'\s*\(',
          ).hasMatch(e.value)) {
            asyncNames.add(e.key);
            changed = true;
            break;
          }
        }
      }
    }
    if (asyncNames.isEmpty) {
      return (code: code, asyncFunctions: const <String>{});
    }

    for (final f in fns.reversed) {
      if (!asyncNames.contains(f.name)) continue;
      final head = out.substring(
        f.declStart > 6 ? f.declStart - 6 : 0,
        f.declStart,
      );
      if (head.endsWith('async ')) continue;
      out =
          '${out.substring(0, f.declStart)}async ${out.substring(f.declStart)}';
    }
    return (code: _collapseAsync(out), asyncFunctions: asyncNames);
  }

  /// 扫描任意层级的函数声明（包含函数体内嵌的 `function`）。
  static List<_FunctionDecl> _allFunctions(String code) =>
      _scanFunctions(code, topLevelOnly: false);

  /// 给宿主调用补 `await`（已有 `await` 的不重复添加）。
  /// `new java.lang.Thread(function(){ … })` 的实参区间。
  ///
  /// 线程体在 Legado 里是真并发执行的，宿主没有线程，只能让 `join()` 顺序跑，
  /// 于是线程体里的网络调用必须是**同步**的（缓存命中即返回，未命中抛预取
  /// 标记，宿主补一次请求后整段重跑）。因此这些区间不能做 `await` 改写，
  /// 否则 `java.ajax` 返回 Promise，线程体拿到的就是一个 Promise 对象。
  static List<(int, int)> syncThreadRegions(String code) {
    final mask = _maskCached(code);
    final regions = <(int, int)>[];
    final re = RegExp(r'Thread\s*\(');
    for (final m in re.allMatches(mask)) {
      final open = m.end - 1;
      final close = _matchPair(code, open, '(', ')');
      if (close < 0) continue;
      regions.add((open + 1, close - 1));
    }
    return regions;
  }

  static bool _inRegions(List<(int, int)> regions, int index) {
    for (final r in regions) {
      if (index > r.$1 && index < r.$2) return true;
    }
    return false;
  }

  static String liftHostCalls(String code) {
    // 只在掩码后的文本上找调用：注释/字符串里的 `java.ajax(...)` 只是说明文字，
    // 改写它会把注释行切断（某社区源的 `// let data = requestApiUrl(...)`）。
    final mask = _maskCached(code);
    if (!_hostCall.hasMatch(mask)) return promoteAsyncFunctions(code);
    final threadRegions = syncThreadRegions(code);
    final sb = StringBuffer();
    var pos = 0;
    // 一次 `allMatches` 扫完整段掩码：之前每个命中都 `mask.substring(pos)`
    // 复制一遍剩余源码，调用点一多就是 O(命中数 × 脚本长度)（98KB 的 jsLib
    // 上直接秒级到分钟级）。
    for (final m in _hostCall.allMatches(mask)) {
      final start = m.start;
      if (start < pos) continue;
      final openParen = m.end - 1;
      final closeParen = _matchParen(code, openParen);
      if (closeParen < 0) {
        sb.write(code.substring(pos));
        pos = code.length;
        break;
      }
      final call = code.substring(start, closeParen + 1);
      if (_inRegions(threadRegions, start)) {
        // 线程体保持同步语义，不插入 await。
        sb.write(code.substring(pos, closeParen + 1));
        pos = closeParen + 1;
        continue;
      }
      if (_isAlreadyAwaited(code, start)) {
        sb.write(code.substring(pos, closeParen + 1));
      } else {
        sb.write(code.substring(pos, start));
        sb.write('(await ${_normalizeHostCall(call)})');
      }
      pos = closeParen + 1;
    }
    if (pos < code.length) sb.write(code.substring(pos));
    return promoteAsyncFunctions(sb.toString());
  }

  /// 把「函数体里出现了 `await`、但函数本身没写 async」的函数声明补上 async。
  ///
  /// 书源里极常见的写法是函数表达式：
  /// ```js
  /// var category = function () {
  ///   return (await java.ajax(url));
  /// };
  /// ```
  /// 只给 `function name(...)` 加 async 会漏掉这种匿名形式，补完 await 后
  /// 直接语法错误（`Expected ')' after expression`，报在 await 之后的位置）。
  static String promoteAsyncFunctions(String code) {
    if (!code.contains('await ') && !code.contains('await(')) return code;
    final mask = _maskCached(code);
    final inserts = <int>[];
    for (var i = 0; i < mask.length; i++) {
      if (mask[i] != 'f' || !code.startsWith('function', i)) continue;
      if (i > 0 && RegExp(r'[\w$]').hasMatch(mask[i - 1])) continue;
      final m = RegExp(r'function\s*\(?').matchAsPrefix(code, i);
      if (m == null) continue;
      var open = code.indexOf('(', i);
      if (open < 0 || open - i > 40) continue;
      final close = _matchParen(code, open);
      if (close < 0) continue;
      var bodyOpen = close + 1;
      while (bodyOpen < mask.length && mask[bodyOpen] != '{') {
        bodyOpen++;
      }
      if (bodyOpen >= mask.length) continue;
      final bodyClose = _matchBrace(code, bodyOpen);
      if (bodyClose < 0) continue;
      final body = code.substring(bodyOpen, bodyClose + 1);
      if (!body.contains('await ')) continue;
      final head = code.substring(i > 24 ? i - 24 : 0, i);
      if (RegExp(r'\basync\s+$').hasMatch(head)) continue;
      inserts.add(i);
    }
    if (inserts.isEmpty) return code;
    final out = StringBuffer();
    var pos = 0;
    for (final at in inserts) {
      out.write(code.substring(pos, at));
      out.write('async ');
      pos = at;
    }
    out.write(code.substring(pos));
    return out.toString();
  }

  /// `_.java.ajax` → `java.ajax`：宿主对象都是同一个全局对象，去掉前缀后
  /// 才能被统一的 `java.*` 语义（含单参 `java.get` 的读变量/发请求判定）覆盖。
  ///
  /// 只剥离「指向同一个 Package」的接收者。书源常自己起别名：
  /// `var P = Packages; new P.java.io.ByteArrayOutputStream()`。这类前缀不能剥
  /// （`java` 在我们这里是宿主 API 桥，不是包根），剥掉会变成
  /// `undefined is not a constructor`，整段 `imageDecode` 静默回退成原图。
  static const Set<String> _packageAliases = <String>{
    '_',
    'this',
    'globalThis',
    'Packages',
    'java',
  };

  static String _normalizeHostCall(String call) {
    final m = RegExp(
      r'^((?:[A-Za-z_$][\w$]*\s*\.\s*)+)java\s*\.',
    ).firstMatch(call);
    if (m == null) return call;
    final parts = m
        .group(1)!
        .split('.')
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty);
    if (!parts.every(_packageAliases.contains)) return call;
    return call.replaceFirst(m.group(0)!, 'java.');
  }

  static bool _isAlreadyAwaited(String code, int index) {
    var i = index - 1;
    while (i >= 0 && (code[i] == ' ' || code[i] == '\t' || code[i] == '\n')) {
      i--;
    }
    if (i < 4) return false;
    return code.substring(i - 4, i + 1) == 'await';
  }

  /// 把对 [names] 中函数的调用改写为 `await name(...)`。
  static String _awaitCalls(String code, Set<String> names) {
    if (names.isEmpty) return code;
    // `name(...)` 之外还有两种发起方式：`name.call(this, ...)`
    // / `name.apply(this, [...])`。七猫系 jsLib 几乎全部用 `xxx.call(this)`
    // 传递上下文（`qmC_Login.call(this)`、`qmC_Headers.call(this, token)`）。
    // 这些函数一旦因为内部有网络调用被异步化，`call` 形式没补 `await` 就会把
    // Promise 当返回值用：`String(promise)` 恒为 `"{}"`，`authorization` 头
    // 直接变成 `{}`，服务端回 200 空 body——搜索/目录正常、正文永远拿不到。
    final pattern = RegExp(
      r'(?<![\w$.])(' +
          names.map(RegExp.escape).join('|') +
          r')\s*(\.\s*(?:call|apply)\s*)?\(',
    );
    // 同样只在掩码上匹配：书源常在注释里留一行旧写法
    // （`// let data = requestApiUrl(...)`），照着加 `(await ...)` 会切碎注释行。
    final mask = _maskCached(code);
    final threadRegions = syncThreadRegions(code);
    final sb = StringBuffer();
    var pos = 0;
    // 同 [liftHostCalls]：整段掩码只扫一次，避免每个命中都复制剩余源码。
    for (final m in pattern.allMatches(mask)) {
      final start = m.start;
      if (start < pos) continue;
      final openParen = m.end - 1;
      final closeParen = _matchParen(code, openParen);
      if (closeParen < 0) {
        sb.write(code.substring(pos));
        pos = code.length;
        break;
      }
      if (_inRegions(threadRegions, start)) {
        // 线程体里的调用保持同步（见 syncThreadRegions）。
        sb.write(code.substring(pos, closeParen + 1));
        pos = closeParen + 1;
        continue;
      }
      // 声明处（`async function name(`）不加 await。`name.call(...)`
      // 一定不是声明，跳过这项判断。
      final isCallSyntax = m.group(2) != null;
      final isDecl = !isCallSyntax && _precededByFunction(code, start);
      sb.write(code.substring(pos, start));
      final call = code.substring(start, closeParen + 1);
      sb.write(
        isDecl || _isAlreadyAwaited(code, start) ? call : '(await $call)',
      );
      pos = closeParen + 1;
    }
    if (pos < code.length) sb.write(code.substring(pos));
    return sb.toString();
  }

  /// `start` 之前紧挨着的是 `function` 关键字（声明处）？
  ///
  /// 之前用 `RegExp(r'function\s+$').hasMatch(code.substring(0, start))`，
  /// 每个命中都复制一遍前缀，同样是 O(n²)。
  static bool _precededByFunction(String code, int start) {
    var i = start - 1;
    while (i >= 0 && (code[i] == ' ' || code[i] == '\t' || code[i] == '\n')) {
      i--;
    }
    const kw = 'function';
    if (i + 1 < kw.length) return false;
    return code.substring(i - kw.length + 1, i + 1) == kw &&
        (i - kw.length < 0 || !RegExp(r'[\w$]').hasMatch(code[i - kw.length]));
  }

  /// 返回与 [openIndex] 处 `(` 匹配的 `)` 下标，跳过字符串/模板/注释/正则。
  static int _matchParen(String code, int openIndex) =>
      _matchPair(code, openIndex, '(', ')');
}

class _FunctionDecl {
  const _FunctionDecl({
    required this.name,
    required this.declStart,
    required this.bodyOpen,
    required this.bodyClose,
  });

  final String name;
  final int declStart;
  final int bodyOpen;
  final int bodyClose;
}

enum _ScanMode { code, single, double, template, lineComment, blockComment }

/// [LegadoJsAsyncify.processLibrary] 的结果。
class LegadoJsLibrary {
  const LegadoJsLibrary({required this.code, required this.asyncFunctions});

  final String code;
  final Set<String> asyncFunctions;
}
