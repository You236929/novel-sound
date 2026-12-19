import 'dart:convert';

/// 宽容 JSON 解析。
///
/// 书源里手写的 JSON（尤其是 `loginUi`）经常不是严格 JSON：键用单引号、
/// 键不加引号、多写尾逗号。Legado 用 Gson 的宽松模式解析，所以这些书源在
/// 官方客户端能用；Dart 的 `jsonDecode` 会直接抛 `FormatException`。
///
/// 这里先按严格模式解析，失败后做一次「单引号 → 双引号、裸键加引号、去尾逗号」
/// 的规范化再试，尽量贴近 Gson lenient 的行为。
class LegadoLenientJson {
  const LegadoLenientJson._();

  /// 解析 JSON；[fallback] 为解析失败时的返回值。
  static dynamic tryDecode(String raw, {dynamic fallback}) {
    final text = raw.trim();
    if (text.isEmpty) return fallback;
    try {
      return jsonDecode(text);
    } on FormatException {
      // fall through
    }
    try {
      return jsonDecode(normalize(text));
    } on FormatException {
      return fallback;
    }
  }

  /// 把宽松 JSON 文本规范化为严格 JSON 文本。
  static String normalize(String raw) {
    final sb = StringBuffer();
    var i = 0;
    while (i < raw.length) {
      final ch = raw[i];
      if (ch == "'") {
        // 单引号字符串 → 双引号字符串
        sb.write('"');
        i++;
        while (i < raw.length && raw[i] != "'") {
          final c = raw[i];
          if (c == r'\' && i + 1 < raw.length) {
            final next = raw[i + 1];
            if (next == "'") {
              sb.write("'");
            } else {
              sb.write(c);
              sb.write(next);
            }
            i += 2;
            continue;
          }
          if (c == '"') {
            sb.write(r'\"');
          } else {
            sb.write(c);
          }
          i++;
        }
        sb.write('"');
        i++; // 跳过收尾的单引号
        continue;
      }
      if (ch == '"') {
        // 双引号字符串原样拷贝
        sb.write(ch);
        i++;
        while (i < raw.length) {
          final c = raw[i];
          sb.write(c);
          if (c == r'\' && i + 1 < raw.length) {
            sb.write(raw[i + 1]);
            i += 2;
            continue;
          }
          i++;
          if (c == '"') break;
        }
        continue;
      }
      if (_identStart(ch) && _isObjectKeyAhead(raw, i)) {
        final end = _identEnd(raw, i);
        sb.write('"${raw.substring(i, end)}"');
        i = end;
        continue;
      }
      if (ch == ',') {
        final next = _nextNonSpace(raw, i + 1);
        if (next < raw.length && (raw[next] == '}' || raw[next] == ']')) {
          i++; // 去掉尾逗号
          continue;
        }
      }
      sb.write(ch);
      i++;
    }
    return sb.toString();
  }

  static bool _identStart(String ch) => RegExp(r'[A-Za-z_$]').hasMatch(ch);

  static int _identEnd(String raw, int start) {
    var i = start;
    while (i < raw.length && RegExp(r'[\w$]').hasMatch(raw[i])) {
      i++;
    }
    return i;
  }

  static int _nextNonSpace(String raw, int i) {
    while (i < raw.length &&
        (raw[i] == ' ' || raw[i] == '\n' || raw[i] == '\r' || raw[i] == '\t')) {
      i++;
    }
    return i;
  }

  /// [i] 处是否是「裸对象键」：`key:` 且前一个非空字符是 `{` 或 `,`。
  static bool _isObjectKeyAhead(String raw, int i) {
    final end = _identEnd(raw, i);
    var j = _nextNonSpace(raw, end);
    if (j >= raw.length || raw[j] != ':') return false;
    // 排除 `http://` 之类的值（前面不是 `{` / `,`）。
    var k = i - 1;
    while (k >= 0 &&
        (raw[k] == ' ' || raw[k] == '\n' || raw[k] == '\r' || raw[k] == '\t')) {
      k--;
    }
    return k >= 0 && (raw[k] == '{' || raw[k] == ',');
  }
}
