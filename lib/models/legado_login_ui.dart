import 'dart:convert';

import '../services/legado_lenient_json.dart';

/// 单个登录控件在书源 flex 容器里的排版参数。
///
/// 与 Legado 的 `FlexChildStyle`（`io.legado.app.data.entities.rule`）一一对应：
/// 书源 `loginUi` 每行可以带 `style: {layout_flexBasisPercent: 0.32, ...}`，
/// 容器是所有行共用的一个 wrap flex 容器——`basisPercent` 决定宽度占比
/// （0.32 ≈ 一行三个），`wrapBefore` 强制换行，`flexGrow` 分配剩余空间，
/// `justifySelf` 控制控件内部的水平对齐。
class LegadoFlexChildStyle {
  const LegadoFlexChildStyle({
    this.flexGrow = 0,
    this.flexShrink = 1,
    this.alignSelf = 'auto',
    this.flexBasisPercent = -1,
    this.wrapBefore = false,
    this.justifySelf = 'auto',
  });

  final double flexGrow;
  final double flexShrink;
  final String alignSelf;

  /// 宽度占比（0~1）；`-1` 表示未设置（Legado 里等价于 wrap_content，
  /// 对 `match_parent` 的输入框表现为占满整行）。
  final double flexBasisPercent;
  final bool wrapBefore;

  /// 自定义扩展属性：控件内文字的对齐方式（`right` / `center` / 其他=左）。
  final String justifySelf;

  static const defaultStyle = LegadoFlexChildStyle();

  bool get hasBasis =>
      flexBasisPercent > 0 && flexBasisPercent <= 1 ? true : false;

  bool get isRightAligned =>
      justifySelf == 'right' || justifySelf == 'flex_end';

  bool get isCenterAligned => justifySelf == 'center';

  static LegadoFlexChildStyle? tryParse(dynamic raw) {
    if (raw is! Map) return null;
    double asDouble(dynamic v, double fallback) {
      if (v is num) return v.toDouble();
      final parsed = double.tryParse(v?.toString() ?? '');
      return parsed ?? fallback;
    }

    bool asBool(dynamic v) {
      if (v is bool) return v;
      final text = v?.toString().toLowerCase().trim();
      return text == 'true' || text == '1';
    }

    final style = LegadoFlexChildStyle(
      flexGrow: asDouble(raw['layout_flexGrow'], 0),
      flexShrink: asDouble(raw['layout_flexShrink'], 1),
      alignSelf: (raw['layout_alignSelf'] ?? 'auto').toString(),
      flexBasisPercent: asDouble(raw['layout_flexBasisPercent'], -1),
      wrapBefore: asBool(raw['layout_wrapBefore']),
      justifySelf: (raw['layout_justifySelf'] ?? 'auto').toString(),
    );
    return style;
  }
}

/// One row of a Legado login form (`loginUi` v1 array or v2 `rows` output).
///
/// Mirrors `io.legado.app.data.entities.rule.RowUi` from Legado_Max:
/// `text` / `password` / `select` / `toggle` are inputs, `label` renders text,
/// `button` runs `action` (either an absolute URL or a JS snippet).
class LegadoLoginField {
  const LegadoLoginField({
    required this.name,
    this.type = 'text',
    this.action,
    this.chars = const [],
    this.defaultValue,
    this.key,
    this.hint,
    this.value,
    this.options = const [],
    this.countdown,
    this.viewName,
    this.style,
  });

  final String name;
  final String type;
  final String? action;
  final List<String> chars;
  final String? defaultValue;

  /// v2 only: stable form key, falls back to [name].
  final String? key;
  final String? hint;
  final String? value;
  final List<String> options;
  final int? countdown;

  /// 显示名：可以是 JS 表达式（如 `FQ_siteName(0)`）或 `'固定文案'`，
  /// 由登录页求值后替换 [name]。与 Legado 的 `RowUi.viewName` 一致。
  final String? viewName;

  /// 排版参数（Legado `RowUi.style`）。
  final LegadoFlexChildStyle? style;

  LegadoFlexChildStyle get layout => style ?? LegadoFlexChildStyle.defaultStyle;

  bool get isInput =>
      type == 'text' ||
      type == 'password' ||
      type == 'select' ||
      type == 'toggle';

  bool get isButton => type == 'button';

  /// 按钮是否真的能触发动作（书源里存在只做标题的无 action 按钮）。
  bool get isClickable =>
      isButton && action != null && action!.trim().isNotEmpty;

  /// Key used in `loginInfo` JSON and passed to `loginAction(action, state, form)`.
  String get formKey => (key != null && key!.isNotEmpty) ? key! : name;

  /// Options for `select` / `toggle`: `chars` (v1) or `options` (v2).
  List<String> get choices => options.isNotEmpty
      ? options
      : chars.whereType<String>().toList(growable: false);

  /// Initial value for the widget, falling back to the toggle default.
  String get initialValue {
    if (type == 'toggle') {
      if (value == 'true' || value == 'false') return value!;
      if (defaultValue == 'true' || defaultValue == 'false') {
        return defaultValue!;
      }
      return 'false';
    }
    if (defaultValue != null && defaultValue!.isNotEmpty) return defaultValue!;
    if (value != null && value!.isNotEmpty) return value!;
    return '';
  }

  static LegadoLoginField? tryParse(Map<String, dynamic> json) {
    final name = (json['name'] ?? '').toString().trim();
    if (name.isEmpty) return null;
    var type = (json['type'] ?? 'text').toString().trim();
    const known = {'text', 'password', 'button', 'label', 'toggle', 'select'};
    // 未知控件类型按纯文本渲染即可，不能让一行怪数据把整个表单判为非法
    // （真实书源里常见 `type: 'button'` 但没有 action 的「分区标题」按钮）。
    if (!known.contains(type)) type = 'label';
    List<String> asList(dynamic raw) {
      if (raw is List) {
        return raw.map((e) => e?.toString() ?? '').toList(growable: false);
      }
      return const [];
    }

    final countdownRaw = json['countdown'];
    return LegadoLoginField(
      name: name,
      type: type,
      action: json['action']?.toString(),
      chars: asList(json['chars']),
      defaultValue: json['default']?.toString(),
      key: json['key']?.toString(),
      hint: json['hint']?.toString(),
      value: json['value']?.toString(),
      options: asList(json['options']),
      countdown: countdownRaw is num ? countdownRaw.toInt() : null,
      viewName: json['viewName']?.toString(),
      style: LegadoFlexChildStyle.tryParse(json['style']),
    );
  }

  /// Legado_Max validates v2 rows strictly; v1 rows only need a name.
  bool isValid() {
    if (name.isEmpty) return false;
    if (countdown != null && countdown! < 0) return false;
    switch (type) {
      case 'text':
      case 'password':
        return key == null || key!.isNotEmpty;
      case 'label':
        return true;
      case 'select':
        return (key == null || key!.isNotEmpty) && choices.isNotEmpty;
      case 'toggle':
        return (key == null || key!.isNotEmpty) &&
            (value == null || value == 'true' || value == 'false');
      case 'button':
        // 没有 action 的按钮是「分区标题」，允许存在，只是不可点击。
        return true;
      default:
        return false;
    }
  }
}

/// 按书源的 flex 排版参数把登录行切成「物理行」。
///
/// Legado 的登录表单是**一个** wrap flex 容器：所有行按顺序流入，靠
/// `layout_flexBasisPercent` 控制宽度占比（0.32 → 一行三个）、
/// `layout_wrapBefore` 强制换行。这里用纯函数实现同样的断行规则，方便测试。
class LegadoLoginLayout {
  const LegadoLoginLayout._();

  /// 估算一行里能放多少占比（容差，避免 0.32×3=0.96 被误判溢出）。
  static const _epsilon = 0.0001;

  /// 没写 `layout_flexBasisPercent` 的按钮按这个占比估算：按钮是
  /// `wrap_content`，宽度跟着文字走，一行能并排三个，不该各占一整行。
  /// 输入框/文本仍按整行（1.0）——它们本来就是 `match_parent`。
  static const buttonWeight = 0.32;

  /// [rows] 折成多行；每行内元素按顺序排列。
  static List<List<LegadoLoginField>> lines(List<LegadoLoginField> rows) {
    final lines = <List<LegadoLoginField>>[];
    var current = <LegadoLoginField>[];
    var used = 0.0;

    for (final row in rows) {
      final layout = row.layout;
      final weight = layout.hasBasis
          ? layout.flexBasisPercent
          : (row.isButton ? buttonWeight : 1.0);
      final wraps = layout.wrapBefore && current.isNotEmpty;
      final overflows = current.isNotEmpty && used + weight > 1 + _epsilon;
      if (wraps || overflows) {
        lines.add(current);
        current = <LegadoLoginField>[];
        used = 0;
      }
      current.add(row);
      used += weight;
    }
    if (current.isNotEmpty) lines.add(current);
    return lines;
  }
}

/// Parsed `loginUi`: v1 (JSON array of rows) or v2 (`{"version":2}` marker whose
/// rows come from `loginUi(state)`).
class LegadoLoginUi {
  const LegadoLoginUi({required this.isV2, required this.rows});

  final bool isV2;
  final List<LegadoLoginField> rows;

  static const v2Marker = '{"version":2}';

  static bool detectV2(String raw) {
    final text = raw.trim();
    if (!text.startsWith('{')) return false;
    final decoded = LegadoLenientJson.tryDecode(text);
    if (decoded is Map) return decoded['version'] == 2;
    return false;
  }

  /// Parses a `loginUi` JSON array. Returns `null` when the payload is invalid
  /// so the UI can show "登录界面解析失败" instead of an empty form.
  static List<LegadoLoginField>? parseRows(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    // 书源的 loginUi 常是「宽松 JSON」（单引号键、裸键、尾逗号），
    // 严格 jsonDecode 会直接抛错，这里走宽容解析。
    dynamic decoded = LegadoLenientJson.tryDecode(raw);
    if (decoded == null) return null;
    if (decoded is Map) {
      decoded = decoded['rows'];
    }
    if (decoded is! List) return null;
    final rows = <LegadoLoginField>[];
    for (final item in decoded) {
      if (item is! Map) return null;
      final field = LegadoLoginField.tryParse(
        item.map((k, v) => MapEntry(k.toString(), v)),
      );
      if (field == null) return null;
      rows.add(field);
    }
    if (rows.isEmpty) return null;
    return rows;
  }
}

/// Parsed `loginAction(...)` result for the v2 login UI protocol.
class LegadoLoginActionResult {
  const LegadoLoginActionResult({
    this.stateJson,
    this.error,
    this.loginJson,
    this.close = false,
    this.unknownKeys = const [],
    this.malformed = false,
  });

  final String? stateJson;
  final Map<String, String>? error;
  final String? loginJson;
  final bool close;
  final List<String> unknownKeys;
  final bool malformed;

  static const _knownCommands = {'state', 'error', 'login', 'close'};

  static LegadoLoginActionResult parse(String? raw) {
    if (raw == null || raw.trim().isEmpty) {
      return const LegadoLoginActionResult();
    }
    dynamic decoded;
    try {
      decoded = jsonDecode(raw);
    } catch (_) {
      return const LegadoLoginActionResult(malformed: true);
    }
    if (decoded is! Map) {
      return const LegadoLoginActionResult(malformed: true);
    }
    final state = decoded['state'];
    final error = decoded['error'];
    final login = decoded['login'];
    final close = decoded['close'];
    if (state != null && state is! Map) {
      return const LegadoLoginActionResult(malformed: true);
    }
    if (error != null && error is! Map) {
      return const LegadoLoginActionResult(malformed: true);
    }
    if (login != null && login is! Map) {
      return const LegadoLoginActionResult(malformed: true);
    }
    if (close != null && close is! bool) {
      return const LegadoLoginActionResult(malformed: true);
    }
    final errorMap = error == null
        ? null
        : {
            for (final e in (error as Map).entries)
              e.key.toString(): e.value?.toString() ?? '',
          };
    return LegadoLoginActionResult(
      stateJson: state == null ? null : jsonEncode(state),
      error: errorMap,
      loginJson: login == null ? null : jsonEncode(login),
      close: close == true,
      unknownKeys: decoded.keys
          .map((k) => k.toString())
          .where((k) => !_knownCommands.contains(k))
          .toList(growable: false),
    );
  }
}
