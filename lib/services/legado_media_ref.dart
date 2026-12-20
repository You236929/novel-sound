import 'dart:convert';

/// Legado 书源里的资源地址经常带一段「附加选项」：
///
/// ```text
/// https://cdn.example.com/a.jpg,{"method":"GET","headers":{"Referer":"example.test"}}
/// ```
///
/// 前半段是真正的地址，后半段是 JSON 选项（`headers` 最常用，也有书源写
/// `method`/`body`）。播放器与图片组件都只认地址，所以统一在这里拆开。
///
/// 注意不能简单地按第一个逗号切：图片地址本身可能带逗号，只有「逗号 +
/// JSON 对象」且能解析出 map 时才算选项。
class LegadoMediaRef {
  const LegadoMediaRef({required this.url, this.headers = const {}});

  final String url;

  /// 书源要求的请求头（通常至少有一个 `Referer`）。
  final Map<String, String> headers;

  static const empty = LegadoMediaRef(url: '');

  bool get isEmpty => url.isEmpty;
  bool get isNotEmpty => url.isNotEmpty;

  /// 有没有需要额外下发的请求头。
  bool get needsHeaders => headers.isNotEmpty;

  /// 解析 `地址,{json}`。地址不合法（不是 http/https）时返回 [empty]。
  factory LegadoMediaRef.parse(String raw) {
    final text = _clean(raw);
    if (text.isEmpty) return empty;
    for (
      var idx = text.indexOf(',{');
      idx >= 0;
      idx = text.indexOf(',{', idx + 1)
    ) {
      final candidate = _clean(text.substring(0, idx));
      if (!candidate.startsWith('http')) continue;
      final option = _tryDecode(text.substring(idx + 1));
      if (option == null) continue;
      return LegadoMediaRef(url: candidate, headers: _headersOf(option));
    }
    if (!text.startsWith('http')) return empty;
    return LegadoMediaRef(url: text);
  }

  /// 正文里的地址常被中文标点或引号「粘」住，比如
  ///
  /// ```text
  /// 视频链接：https://cdn.example.com/a.m3u8。
  /// ```
  ///
  /// 这些字符进入 `Uri` / `MediaItem` 就是非法字符，播放器会直接报创建失败。
  /// 只裁掉**不可能属于地址**的尾部符号，已经百分号编码的内容原样保留
  /// （带签名的地址多编码一次就会被服务端判成签名错误）。
  static String _clean(String raw) {
    var text = raw.trim();
    while (text.isNotEmpty) {
      final last = text.codeUnitAt(text.length - 1);
      final isInvisible = last == 0x200B || last == 0xFEFF || last < 0x20;
      if (!isInvisible && !_tailPunctuation.contains(last)) break;
      text = text.substring(0, text.length - 1);
    }
    return text;
  }

  /// 中文标点与常见收尾引号/括号：正文里写「…/a.m3u8。」时会把它们粘进地址。
  static const Set<int> _tailPunctuation = {
    0x3002, 0xFF0C, 0x3001, 0xFF1B, 0xFF1A, 0xFF01, 0xFF1F, // 。，、；：！？
    0xFF09, 0x3011, 0x300B, 0x300D, 0x300F, // ）】》」』
    0x201D, 0x2019, // ” ’
    0x29, 0x2E, 0x2C, 0x3B, 0x3A, 0x21, 0x3F, 0x27, 0x22, 0x3E, // ASCII 收尾
  };

  /// 只要地址，丢掉选项（书架封面、去重键这类只存字符串的地方用）。
  static String urlOf(String raw) => LegadoMediaRef.parse(raw).url;

  static Map<String, dynamic>? _tryDecode(String optionText) {
    try {
      final decoded = jsonDecode(optionText.trim());
      if (decoded is Map) return Map<String, dynamic>.from(decoded);
    } catch (_) {}
    return null;
  }

  static Map<String, String> _headersOf(Map<String, dynamic> option) {
    final out = <String, String>{};
    final raw = option['headers'];
    if (raw is Map) {
      raw.forEach((key, value) {
        if (value == null) return;
        out['$key'] = '$value';
      });
    }
    return out;
  }

  @override
  String toString() =>
      'LegadoMediaRef($url${headers.isEmpty ? '' : ', $headers'})';
}
