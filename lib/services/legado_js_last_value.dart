/// Legado（Rhino）里一段 JS 脚本的值就是「最后一个被求值的表达式」。
/// 书源的规则脚本经常长这样：
///
/// ```js
/// let type = ...
/// if (type == 'novel') {
///   data.content
/// } else if (type == 'comic') {
///   ...
/// }
/// ```
///
/// 这种以 `if/else` 块收尾的脚本没有 `return`，直接丢给 `js_interpreter`
/// 求值只能拿到 undefined。这里做一次源码改写，把各分支末尾的表达式语句改成
/// `return`，再整体包进函数里执行，就能还原 Rhino 的求值语义。
class LegadoJsLastValue {
  const LegadoJsLastValue._();

  /// 把 [code] 最后一个语句「表达式化」：追加 `return` 或逐分支追加。
  ///
  /// 无法安全改写时原样返回，调用方无需回退处理。
  static String injectReturn(String code) {
    final stmts = _topLevelStatements(code);
    if (stmts.isEmpty) return code;
    final last = stmts.last;
    final raw = code.substring(last.start, last.end);
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return code;

    final String? rewritten;
    if (trimmed.startsWith('try')) {
      // `try { ... } catch (e) { ... }` 收尾：书源常在 try 里拼结果、在 catch
      // 里退回一段兜底字符串（起点系的「按钮筛选」源就是这样）。两个分支各
      // 自注入 `return`，整段脚本才有值。
      final injected = _injectIntoTry(trimmed);
      if (injected == null) return code;
      final lead = raw.substring(0, raw.indexOf(trimmed));
      final tail = raw.substring(lead.length + trimmed.length);
      return code.substring(0, last.start) + lead + injected + tail;
    }
    if (trimmed.startsWith('if')) {
      rewritten = _injectIntoChain(trimmed);
      if (rewritten == null) return code;
      final lead = raw.substring(0, raw.indexOf(trimmed));
      final tail = raw.substring(lead.length + trimmed.length);
      return code.substring(0, last.start) + lead + rewritten + tail;
    }

    // 语句以「声明 + if 链」合在一起（ASI 没写分号）时，从最后一个顶层
    // `if` 处切开，只改 If 链。
    final lastIf = _firstTopLevelKeyword(trimmed, 'if');
    if (lastIf > 0) {
      final suffix = _injectIntoChain(trimmed.substring(lastIf));
      if (suffix != null) {
        final replaced = '${trimmed.substring(0, lastIf)}$suffix';
        return code.substring(0, last.start) +
            raw.replaceFirst(trimmed, replaced);
      }
    }

    // ASI 场景：整段是一条「声明 + 末尾表达式」的语句（书源普遍不写分号），
    // 把最后一行的表达式改成 return。必须排在「整段当表达式」之前：书源里
    // 常见
    // ```js
    // `【刷新正文】…${url}`   // 只是给用户看的提示
    // url                    // 真正的脚本值
    // ```
    // 这种两行连写（没有分号）的写法，先把整段 return 会返回提示文本。
    final head2 = trimmed.trimRight();
    final asis = _lastTopLevelLineStart(head2);
    if (asis > 0) {
      final tail = head2.substring(asis).trim();
      if (_isPlainExpression(tail)) {
        final replaced = '${head2.substring(0, asis)}return $tail';
        return code.substring(0, last.start) +
            raw.replaceFirst(trimmed, replaced);
      }
    }

    if (_isPlainExpression(trimmed)) {
      return code.substring(0, last.start) +
          raw.replaceFirst(trimmed, 'return $trimmed');
    }
    return code;
  }

  /// 处理 `try {...} catch (e) {...} [finally {...}]`，给 try / catch 的块体
  /// 各注入 `return`。
  static String? _injectIntoTry(String stmt) {
    final tryIdx = _firstTopLevelKeyword(stmt, 'try');
    if (tryIdx < 0) return null;
    var out = stmt;
    var cursor = tryIdx + 3;
    var touched = false;
    while (true) {
      final braceOpen = _skipWs(out, cursor);
      if (braceOpen >= out.length || out[braceOpen] != '{') break;
      final braceClose = _matchBracket(out, braceOpen, '{', '}');
      if (braceClose < 0) return null;
      final inner = out.substring(braceOpen + 1, braceClose);
      final injected = injectReturn(inner);
      out =
          out.substring(0, braceOpen + 1) +
          injected +
          out.substring(braceClose);
      final afterBody = _skipWs(
        out,
        braceClose + 1 + (injected.length - inner.length),
      );
      // 下一个 `catch (e) {` / `finally {`；都没有就结束。
      if (afterBody < out.length &&
          (out.startsWith('catch', afterBody) ||
              out.startsWith('finally', afterBody))) {
        final wordLen = out.startsWith('catch', afterBody) ? 5 : 7;
        var p = _skipWs(out, afterBody + wordLen);
        if (p < out.length && out[p] == '(') {
          final parenClose = _matchBracket(out, p, '(', ')');
          if (parenClose < 0) return null;
          p = _skipWs(out, parenClose + 1);
        }
        cursor = p;
        touched = true;
        continue;
      }
      touched = true;
      break;
    }
    return touched ? out : null;
  }

  /// 处理 `if (...) {...} else {...}`，逐个分支体注入 `return`。
  static String? _injectIntoChain(String chain) {
    final reps = <({int start, int end, String text})>[];
    var pos = 0;
    while (pos < chain.length) {
      final kw = _nextKeyword(chain, pos, const {'if', 'else'});
      if (kw == null) break;
      var bodyStart = kw.word == 'else'
          ? _skipWs(chain, kw.index + 4)
          : _ifBodyStart(chain, kw.index);
      if (bodyStart < 0) return null;
      if (chain.startsWith('if', bodyStart)) {
        pos = bodyStart;
        continue;
      }
      if (bodyStart >= chain.length) return null;
      if (chain[bodyStart] == '{') {
        final bodyClose = _matchBracket(chain, bodyStart, '{', '}');
        if (bodyClose < 0) return null;
        final inner = chain.substring(bodyStart + 1, bodyClose);
        reps.add((
          start: bodyStart + 1,
          end: bodyClose,
          text: injectReturn(inner),
        ));
        pos = bodyClose + 1;
      } else {
        final semi = _statementEnd(chain, bodyStart);
        if (semi <= bodyStart) return null;
        reps.add((
          start: bodyStart,
          end: semi,
          text: '{ return ${chain.substring(bodyStart, semi)}; }',
        ));
        pos = semi + 1;
      }
    }
    if (reps.isEmpty) return null;
    var out = chain;
    for (final r in reps.reversed) {
      out = out.substring(0, r.start) + r.text + out.substring(r.end);
    }
    return out;
  }

  /// `if` 关键字之后分支体的起点（跳过 `(...)`）。
  static int _ifBodyStart(String code, int ifIndex) {
    final parenOpen = code.indexOf('(', ifIndex);
    if (parenOpen < 0) return -1;
    final parenClose = _matchBracket(code, parenOpen, '(', ')');
    if (parenClose < 0) return -1;
    return _skipWs(code, parenClose + 1);
  }

  static int _skipWs(String code, int i) {
    while (i < code.length &&
        (code[i] == ' ' ||
            code[i] == '\n' ||
            code[i] == '\r' ||
            code[i] == '\t')) {
      i++;
    }
    return i;
  }

  /// 单条语句的结束位置（`;` 之前，或块结束）。
  static int _statementEnd(String code, int start) {
    final stmts = _topLevelStatements(code.substring(start));
    if (stmts.isEmpty) return -1;
    return start + stmts.first.end;
  }

  /// 单个语句是否可以直接 `return`（排除声明/控制结构）。
  static bool _isPlainExpression(String stmt) {
    // 整行注释不是表达式：`return //真的值\nfoo()` 会把值注释掉，返回 undefined。
    final head = stmt.trimLeft();
    if (head.startsWith('//') || head.startsWith('/*')) return false;
    for (final kw in const [
      'var ',
      'let ',
      'const ',
      'return',
      'if',
      'for',
      'while',
      'do ',
      'switch',
      'try',
      'throw',
      'function',
      'class',
      'async ',
      'import',
      'export',
      '{',
      '}',
    ]) {
      if (stmt.startsWith(kw)) return false;
    }
    return stmt.isNotEmpty && !stmt.endsWith('}');
  }

  /// 最后一个顶层换行之后的内容起点（用于 ASI 拆分）。
  static int _lastTopLevelLineStart(String code) {
    var depth = 0;
    var mode = _Mode.code;
    var found = -1;
    for (var i = 0; i < code.length; i++) {
      final ch = code[i];
      switch (mode) {
        case _Mode.code:
          if (ch == "'") {
            mode = _Mode.single;
          } else if (ch == '"') {
            mode = _Mode.double;
          } else if (ch == '`') {
            mode = _Mode.template;
          } else if (ch == '/' && i + 1 < code.length && code[i + 1] == '/') {
            mode = _Mode.lineComment;
            i++;
          } else if (ch == '/' && i + 1 < code.length && code[i + 1] == '*') {
            mode = _Mode.blockComment;
            i++;
          } else if (ch == '{' || ch == '(' || ch == '[') {
            depth++;
          } else if (ch == '}' || ch == ')' || ch == ']') {
            depth--;
          } else if (ch == '\n' && depth == 0) {
            found = i + 1;
          }
        case _Mode.single:
        case _Mode.double:
        case _Mode.template:
          if (ch == r'\') {
            i++;
          } else if ((mode == _Mode.single && ch == "'") ||
              (mode == _Mode.double && ch == '"') ||
              (mode == _Mode.template && ch == '`')) {
            mode = _Mode.code;
          }
        case _Mode.lineComment:
          if (ch == '\n') {
            // 行注释的换行同样是「上一行的结尾」，必须记下来，否则
            // `//注释\n表达式` 这种收尾（书源里极常见）找不到行首，
            // 整段被当成一个表达式返回第一个值。
            if (depth == 0) found = i + 1;
            mode = _Mode.code;
          }
        case _Mode.blockComment:
          if (ch == '*' && i + 1 < code.length && code[i + 1] == '/') {
            mode = _Mode.code;
            i++;
          }
      }
    }
    return found;
  }

  static int _firstTopLevelKeyword(String code, String word) {
    final kw = _nextKeyword(code, 0, {word});
    return kw?.index ?? -1;
  }

  static ({String word, int index})? _nextKeyword(
    String code,
    int from,
    Set<String> words,
  ) {
    var depth = 0;
    var mode = _Mode.code;
    for (var i = from; i < code.length; i++) {
      final ch = code[i];
      switch (mode) {
        case _Mode.code:
          if (ch == "'") {
            mode = _Mode.single;
          } else if (ch == '"') {
            mode = _Mode.double;
          } else if (ch == '`') {
            mode = _Mode.template;
          } else if (ch == '/' && i + 1 < code.length && code[i + 1] == '/') {
            mode = _Mode.lineComment;
            i++;
          } else if (ch == '/' && i + 1 < code.length && code[i + 1] == '*') {
            mode = _Mode.blockComment;
            i++;
          } else if (ch == '{' || ch == '(' || ch == '[') {
            depth++;
          } else if (ch == '}' || ch == ')' || ch == ']') {
            depth--;
          } else if (depth == 0) {
            for (final w in words) {
              if (code.startsWith(w, i) &&
                  (i == 0 || !_identChar(code[i - 1])) &&
                  (i + w.length >= code.length ||
                      !_identChar(code[i + w.length]))) {
                return (word: w, index: i);
              }
            }
          }
        case _Mode.single:
        case _Mode.double:
        case _Mode.template:
          if (ch == r'\') {
            i++;
          } else if ((mode == _Mode.single && ch == "'") ||
              (mode == _Mode.double && ch == '"') ||
              (mode == _Mode.template && ch == '`')) {
            mode = _Mode.code;
          }
        case _Mode.lineComment:
          if (ch == '\n') mode = _Mode.code;
        case _Mode.blockComment:
          if (ch == '*' && i + 1 < code.length && code[i + 1] == '/') {
            mode = _Mode.code;
            i++;
          }
      }
    }
    return null;
  }

  static bool _identChar(String c) => RegExp(r'[\w$.]').hasMatch(c);

  /// 顶层语句切分（`;` 结束，或 `if/for/... {}` 块结束；`} else {` 视为同一条）。
  static List<({int start, int end})> _topLevelStatements(String code) {
    final out = <({int start, int end})>[];
    var depth = 0;
    var mode = _Mode.code;
    var stmtStart = 0;
    void commit(int end) {
      if (end > stmtStart) out.add((start: stmtStart, end: end));
      stmtStart = end;
    }

    for (var i = 0; i < code.length; i++) {
      final ch = code[i];
      switch (mode) {
        case _Mode.code:
          if (ch == "'") {
            mode = _Mode.single;
          } else if (ch == '"') {
            mode = _Mode.double;
          } else if (ch == '`') {
            mode = _Mode.template;
          } else if (ch == '/' && i + 1 < code.length && code[i + 1] == '/') {
            mode = _Mode.lineComment;
            i++;
          } else if (ch == '/' && i + 1 < code.length && code[i + 1] == '*') {
            mode = _Mode.blockComment;
            i++;
          } else if (ch == '{' || ch == '(' || ch == '[') {
            depth++;
          } else if (ch == '}' || ch == ')' || ch == ']') {
            depth--;
            if (ch == '}' && depth == 0) {
              final next = _skipWs(code, i + 1);
              final joins =
                  code.startsWith('else', next) ||
                  code.startsWith('catch', next) ||
                  code.startsWith('finally', next) ||
                  code.startsWith('while', next);
              if (!joins) commit(i + 1);
            }
          } else if (ch == ';' && depth == 0) {
            commit(i + 1);
          }
        case _Mode.single:
        case _Mode.double:
        case _Mode.template:
          if (ch == r'\') {
            i++;
          } else if ((mode == _Mode.single && ch == "'") ||
              (mode == _Mode.double && ch == '"') ||
              (mode == _Mode.template && ch == '`')) {
            mode = _Mode.code;
          }
        case _Mode.lineComment:
          if (ch == '\n') mode = _Mode.code;
        case _Mode.blockComment:
          if (ch == '*' && i + 1 < code.length && code[i + 1] == '/') {
            mode = _Mode.code;
            i++;
          }
      }
    }
    if (stmtStart < code.length) out.add((start: stmtStart, end: code.length));
    out.removeWhere((s) => code.substring(s.start, s.end).trim().isEmpty);
    return out;
  }

  /// 返回与 [openIndex] 处 [open] 匹配的 [close] 下标（跳过字符串/注释/模板）。
  static int _matchBracket(
    String code,
    int openIndex,
    String open,
    String close,
  ) {
    var depth = 0;
    var mode = _Mode.code;
    for (var i = openIndex; i < code.length; i++) {
      final ch = code[i];
      switch (mode) {
        case _Mode.code:
          if (ch == "'") {
            mode = _Mode.single;
          } else if (ch == '"') {
            mode = _Mode.double;
          } else if (ch == '`') {
            mode = _Mode.template;
          } else if (ch == '/' && i + 1 < code.length && code[i + 1] == '/') {
            mode = _Mode.lineComment;
            i++;
          } else if (ch == '/' && i + 1 < code.length && code[i + 1] == '*') {
            mode = _Mode.blockComment;
            i++;
          } else if (ch == open) {
            depth++;
          } else if (ch == close) {
            depth--;
            if (depth == 0) return i;
          }
        case _Mode.single:
        case _Mode.double:
        case _Mode.template:
          if (ch == r'\') {
            i++;
          } else if ((mode == _Mode.single && ch == "'") ||
              (mode == _Mode.double && ch == '"') ||
              (mode == _Mode.template && ch == '`')) {
            mode = _Mode.code;
          }
        case _Mode.lineComment:
          if (ch == '\n') mode = _Mode.code;
        case _Mode.blockComment:
          if (ch == '*' && i + 1 < code.length && code[i + 1] == '/') {
            mode = _Mode.code;
            i++;
          }
      }
    }
    return -1;
  }
}

enum _Mode { code, single, double, template, lineComment, blockComment }
