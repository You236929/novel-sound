/// 书源脚本里的「纯 CPU 死循环」静态拦截。
///
/// JS 解释器同步跑在 UI isolate 上，`while (true) {}` 这种一圈里没有任何
/// `await` 的循环一旦跑起来，Dart 侧没有任何手段打断它——`Future.timeout`
/// 只能打断「会让出事件循环」的代码，纯计算循环会把整个界面冻死到 ANR。
/// Legado 侧同理（Rhino 在协程里也没有超时）。
///
/// 唯一能做的便宜事：跑之前静态扫一遍，把**测试条件恒真、循环体里又没有
/// `break`/`return`/`throw`** 的循环判出来直接报错。这类循环在书源里 100%
/// 是写错了（真要死等都是有出口的轮询），报错比冻死好。
///
/// 只做「保守判真」：认不出来的一律放行，宁可漏也不误伤正常的
/// `while (true) { ...; if (ok) break; }` 轮询写法。
class LegadoJsLoopGuard {
  LegadoJsLoopGuard._();

  /// 返回问题描述（带行号），没问题返回 null。
  static String? findRunawayLoop(String code) {
    if (code.isEmpty) return null;
    final masked = _mask(code);
    var index = 0;
    while (true) {
      final hit = _findLoopKeyword(masked, index);
      if (hit == null) return null;
      index = hit.start + 2;
      final keyword = hit.keyword;
      final open = _skipSpaces(masked, hit.start + keyword.length);
      if (open >= masked.length || masked[open] != '(') continue;
      final close = _matchParen(masked, open);
      if (close == null) continue;
      final header = masked.substring(open + 1, close);
      if (!_isConstantTrue(keyword, header)) continue;
      final bodyStart = _skipSpaces(masked, close + 1);
      if (bodyStart >= masked.length) continue;
      final body = _bodyText(masked, bodyStart);
      if (body == null) continue;
      if (_hasOwnExit(body)) continue;
      final line = _lineOf(masked, hit.start);
      return '第 $line 行的 `$keyword (...)` 条件恒真且循环体里没有 '
          'break/return/throw，会一直占着界面线程';
    }
  }

  // ── 词法遮罩 ──────────────────────────────────────────────────────────
  // 把字符串、模板串、注释、正则字面量的内容换成空格（保持长度与换行），
  // 这样后面按字符扫括号、找关键字都不会被 `"while (true)"` 这种文本骗到。
  static String _mask(String code) {
    final out = StringBuffer();
    var i = 0;
    var lastSignificant = '';
    while (i < code.length) {
      final c = code[i];
      final next = i + 1 < code.length ? code[i + 1] : '';
      // 注释
      if (c == '/' && next == '/') {
        while (i < code.length && code[i] != '\n') {
          out.write(' ');
          i++;
        }
        continue;
      }
      if (c == '/' && next == '*') {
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
      // 字符串
      if (c == '"' || c == "'" || c == '`') {
        final quote = c;
        out.write(quote);
        i++;
        while (i < code.length) {
          final d = code[i];
          if (d == '\\' && i + 1 < code.length) {
            out.write('  ');
            i += 2;
            continue;
          }
          if (d == quote) {
            out.write(quote);
            i++;
            break;
          }
          out.write(d == '\n' ? '\n' : ' ');
          i++;
        }
        lastSignificant = quote;
        continue;
      }
      // 正则字面量：只在「上一个有意义字符不像值」时按正则处理
      if (c == '/' && !_valueLike(lastSignificant)) {
        out.write('/');
        i++;
        var inClass = false;
        while (i < code.length) {
          final d = code[i];
          if (d == '\\' && i + 1 < code.length) {
            out.write('  ');
            i += 2;
            continue;
          }
          if (d == '[') inClass = true;
          if (d == ']') inClass = false;
          if (d == '/' && !inClass) {
            out.write('/');
            i++;
            break;
          }
          out.write(d == '\n' ? '\n' : ' ');
          i++;
        }
        lastSignificant = '/';
        continue;
      }
      out.write(c);
      if (c.trim().isNotEmpty) lastSignificant = c;
      i++;
    }
    return out.toString();
  }

  static bool _valueLike(String ch) =>
      ch.isNotEmpty &&
      (ch == ')' || ch == ']' || ch == '}' || _isWordChar(ch.codeUnitAt(0)));

  static bool _isWordChar(int c) =>
      (c >= 0x30 && c <= 0x39) ||
      (c >= 0x41 && c <= 0x5A) ||
      (c >= 0x61 && c <= 0x7A) ||
      c == 0x24 ||
      c == 0x5F;

  // ── 扫描 ──────────────────────────────────────────────────────────────
  static ({int start, String keyword})? _findLoopKeyword(
    String code,
    int from,
  ) {
    for (var i = from; i < code.length; i++) {
      final c = code[i];
      if (c != 'w' && c != 'f' && c != 'd') continue;
      if (i > 0 && _isWordChar(code.codeUnitAt(i - 1))) continue;
      for (final keyword in const ['while', 'for', 'do']) {
        if (i + keyword.length > code.length) continue;
        if (!code.startsWith(keyword, i)) continue;
        final after = i + keyword.length;
        if (after < code.length && _isWordChar(code.codeUnitAt(after))) {
          continue;
        }
        return (start: i, keyword: keyword);
      }
    }
    return null;
  }

  static bool _isConstantTrue(String keyword, String header) {
    final compact = header.replaceAll(RegExp(r'\s+'), '');
    if (keyword == 'for') {
      // `for (;;)` / `for (; ; i++)`：test 为空即恒真。
      final parts = header.split(';');
      if (parts.length < 2) return false;
      return parts[1].trim().isEmpty;
    }
    return compact == 'true';
  }

  /// 取循环体文本：`{...}` 取块内，否则取到第一个 `;`（单语句体）。
  static String? _bodyText(String code, int start) {
    if (code[start] == '{') {
      final end = _matchBrace(code, start);
      if (end == null) return null;
      return code.substring(start + 1, end);
    }
    final semi = code.indexOf(';', start);
    if (semi < 0) return null;
    return code.substring(start, semi);
  }

  /// 循环体里有没有**属于这个循环**的出口。
  ///
  /// `break` 在嵌套的内层循环里不算——`while(true){ while(true){ break; } }`
  /// 外层依然跑不完。所以这里遇到内层循环就把它的整个循环体跳过去，只在
  /// 当前层（含 if/try 等普通块）里找 `break`/`return`/`throw`。
  static bool _hasOwnExit(String body) {
    final exitRe = RegExp(r'(break|return|throw)');
    var i = 0;
    while (i < body.length) {
      final rest = body.substring(i);
      final exit = exitRe.matchAsPrefix(rest);
      if (exit != null) {
        final before = i == 0 ? ' ' : body[i - 1];
        if (!_isWordChar(before.codeUnitAt(0))) return true;
      }
      final loop = RegExp(r'(while|for|do)').matchAsPrefix(rest);
      if (loop != null &&
          (i == 0 || !_isWordChar(body.codeUnitAt(i - 1)))) {
        final keywordEnd = i + loop.group(1)!.length;
        var cursor = _skipSpaces(body, keywordEnd);
        // do 语句：body 紧跟其后；while/for 先跳过 (条件) 再取 body。
        if (body.startsWith('do', i)) {
          cursor = _skipSpaces(body, keywordEnd);
        } else if (cursor < body.length && body[cursor] == '(') {
          final close = _matchParen(body, cursor);
          if (close != null) cursor = _skipSpaces(body, close + 1);
        }
        if (cursor < body.length) {
          final inner = _bodyRange(body, cursor);
          if (inner != null) {
            i = inner.end + 1;
            continue;
          }
        }
      }
      i++;
    }
    return false;
  }

  /// 返回循环体在 [code] 里的 `[start, end]`（end 为块结束符或分号）。
  static ({int start, int end})? _bodyRange(String code, int start) {
    if (code[start] == '{') {
      final end = _matchBrace(code, start);
      if (end == null) return null;
      return (start: start, end: end);
    }
    final semi = code.indexOf(';', start);
    if (semi < 0) return null;
    return (start: start, end: semi);
  }

  static int _skipSpaces(String code, int i) {
    while (i < code.length && code[i].trim().isEmpty) {
      i++;
    }
    return i;
  }

  static int? _matchParen(String code, int open) => _matchPair(code, open, '(', ')');

  static int? _matchBrace(String code, int open) => _matchPair(code, open, '{', '}');

  static int? _matchPair(String code, int open, String left, String right) {
    var depth = 0;
    for (var i = open; i < code.length; i++) {
      if (code[i] == left) depth++;
      if (code[i] == right) {
        depth--;
        if (depth == 0) return i;
      }
    }
    return null;
  }

  static int _lineOf(String code, int index) {
    var line = 1;
    for (var i = 0; i < index && i < code.length; i++) {
      if (code[i] == '\n') line++;
    }
    return line;
  }
}