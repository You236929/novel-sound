/// 书源正则的灾难性回溯（ReDoS）防护。
///
/// 书源规则里的正则完全由第三方 JSON 决定，`(.*)(.*)(.*)x` 这种写法在长文本
/// 上是指数级回溯——Dart 的 `RegExp` 没有超时、也打不断，一次匹配就能把界面
/// 线程卡到 ANR（Legado 的 Java `Pattern` 同样无超时）。
///
/// 这里做两件事：
/// 1. **结构判定**：量化组里再含量词（`(a+)+`、`(.*)*`、`(\w*)*`）、或者多个
///    相邻的 `.*` 后接字面量，都按高危处理。
/// 2. **规模限制**：高危正则只允许在小文本上跑（详情/目录这类几千字的 JSON
///    没问题），正文几 MB 的 HTML 直接拒绝执行，按「没匹配到」降级。
///
/// 判不准的时候放行：这个防护是为了挡住「把界面卡死」，不是为了禁用正则。
class LegadoRegexGuard {
  LegadoRegexGuard._();

  /// 低于这个长度的高危正则仍然执行（小文本回溯量可控）。
  static const int riskyInputLimit = 64 * 1024;

  /// 量化组里套量词：`(a+)+` `(.*)*` `(\d{1,3})+`。
  static final RegExp _quantifiedGroup = RegExp(
    r'\((?:[^()\\]|\\.)*[+*}](?:[^()\\]|\\.)*\)\s*(?:[+*]|\{\d+,?\d*\})',
  );

  /// 量化组里的分支（`(a|aa)+`）：一个分支是另一个的前缀时，每个字符都有
  /// 两种切法，回溯指数级。`(a|b)+` 这种互不相容的分支是线性的，不能用它判。
  static final RegExp _quantifiedAlternation = RegExp(
    r'\((?:\?:)?([^()\\]*\|[^()\\]*)\)\s*(?:[+*]|\{\d+,?\d*\})',
  );

  /// 连续的贪婪通配：`.*.*`、`.+.+`（回溯平方级）。
  static final RegExp _repeatedWildcard = RegExp(r'\.[*+]\s*\.[*+]');

  /// 多个通配量词紧跟一个字面量：`.*a.*b.*c` 这类常见的「贪婪扫两遍」。
  static final RegExp _multiWildcardBeforeLiteral = RegExp(
    r'\.[*+][^*+]*\.[*+][^*+]*\.[*+]',
  );

  /// 是否是高危（可能指数/平方级回溯）的正则。
  static bool isRisky(String pattern) {
    if (pattern.isEmpty) return false;
    if (_quantifiedGroup.hasMatch(pattern)) return true;
    if (_hasOverlappingAlternatives(pattern)) return true;
    if (_repeatedWildcard.hasMatch(pattern)) return true;
    if (_multiWildcardBeforeLiteral.hasMatch(pattern)) return true;
    return false;
  }

  /// 量化分支里是否存在「一个分支是另一个的前缀」。
  static bool _hasOverlappingAlternatives(String pattern) {
    for (final m in _quantifiedAlternation.allMatches(pattern)) {
      final parts = (m.group(1) ?? '')
          .split('|')
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .toList();
      for (var i = 0; i < parts.length; i++) {
        for (var j = 0; j < parts.length; j++) {
          if (i == j) continue;
          if (parts[i] == parts[j]) return true;
          if (parts[i].startsWith(parts[j]) || parts[j].startsWith(parts[i])) {
            return true;
          }
        }
      }
    }
    return false;
  }

  /// 能否在长度为 [inputLength] 的文本上安全执行。
  static bool allows(String pattern, int inputLength) {
    if (!isRisky(pattern)) return true;
    return inputLength <= riskyInputLimit;
  }

  /// 编译一个书源正则；高危且输入过大时返回 null（调用方按「没匹配到」处理）。
  static RegExp? compile(
    String pattern,
    int inputLength, {
    bool multiLine = false,
    bool dotAll = false,
    bool caseSensitive = true,
  }) {
    if (pattern.isEmpty) return null;
    if (!allows(pattern, inputLength)) return null;
    try {
      return RegExp(
        pattern,
        multiLine: multiLine,
        dotAll: dotAll,
        caseSensitive: caseSensitive,
      );
    } catch (_) {
      return null;
    }
  }
}