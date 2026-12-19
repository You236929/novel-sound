/// 番茄源 `x-argus` 签名里的分组加密（书源里的 `FQ_srk` / `FQ_sEnc`）。
///
/// 它不是标准 SM4：密钥扩展按 64 位字做 72 轮，加密体是一个 72 轮 Feistel，
/// 轮函数 `xor(r, (rol(a,1)&rol(a,8)), rol(a,2), k)`。书源的纯 JS 版在解释器里
/// 一块 16 字节要 21ms，一个签名 20 块就是 400ms；这里按位逐个对齐搬成原生实现，
/// 只做 32 位截断与位运算，不改任何一步。
///
/// 约定与书源一致：输入 / 输出都是 latin1 承载的字节串（一个字节一个码点），
/// 64 位字按小端序从字节串读写（`FQ_r64` / `FQ_w64le2`）。
library;

/// 64 位字按 (lo, hi) 两个 32 位无符号整数保存，与书源 `FQ_w(lo, hi)` 同构。
typedef _W = (int lo, int hi);

const int _m32 = 0xFFFFFFFF;
const int _m64 = 0xFFFFFFFFFFFFFFFF;

_W _w(int lo, int hi) => (lo & _m32, hi & _m32);

_W _rol(_W x, int t) {
  final r = (t % 64 + 64) % 64;
  if (r == 0) return x;
  final lo = x.$1;
  final hi = x.$2;
  if (r < 32) {
    final s = 32 - r;
    return _w(
      ((lo << r) & _m32) | ((hi >> s) & _m32),
      ((hi << r) & _m32) | ((lo >> s) & _m32),
    );
  }
  if (r == 32) return _w(hi, lo);
  final a = r - 32;
  final s = 32 - a;
  return _w(
    ((hi << a) & _m32) | ((lo >> s) & _m32),
    ((lo << a) & _m32) | ((hi >> s) & _m32),
  );
}

_W _ror(_W x, int t) => _rol(x, 64 - (t % 64));

_W _xor(_W a, _W b) => _w(a.$1 ^ b.$1, a.$2 ^ b.$2);

_W _xorN(List<_W> ws) {
  var lo = 0;
  var hi = 0;
  for (final w in ws) {
    lo ^= w.$1;
    hi ^= w.$2;
  }
  return _w(lo, hi);
}

_W _n64(_W a) => _w(~a.$1, ~a.$2);

/// `FQ_r64(text, off)`：按小端读一个 64 位字。
///
/// 书源是 `charCodeAt(i) | charCodeAt(i+1) << 8 | …`——没有 `& 0xFF`，超出一个
/// 字节的码点会溢出到相邻字节位上。正常输入是 latin1 承载的字节串（每个码点
/// ≤255），这里保持与书源同样的语义，避免个别字符上少一位就整段签名对不上。
_W _r64(String text, int off) {
  int b(int i) => i < text.length ? text.codeUnitAt(i) : 0;
  final lo = b(off) | (b(off + 1) << 8) | (b(off + 2) << 16) | (b(off + 3) << 24);
  final hi =
      b(off + 4) | (b(off + 5) << 8) | (b(off + 6) << 16) | (b(off + 7) << 24);
  return _w(lo, hi);
}

/// `FQ_w64le2(a, b)`：两个字按小端写回 16 字节。
String _w64le2(_W a, _W b) {
  final buf = StringBuffer();
  for (var i = 0; i < 4; i++) {
    buf.writeCharCode((a.$1 >> (8 * i)) & 0xFF);
  }
  for (var i = 0; i < 4; i++) {
    buf.writeCharCode((a.$2 >> (8 * i)) & 0xFF);
  }
  for (var i = 0; i < 4; i++) {
    buf.writeCharCode((b.$1 >> (8 * i)) & 0xFF);
  }
  for (var i = 0; i < 4; i++) {
    buf.writeCharCode((b.$2 >> (8 * i)) & 0xFF);
  }
  return buf.toString();
}

/// `FQ_SZ = FQ_w(74278795, 1036602426)`，密钥扩展里那位常量比特的来源。
const int _szLo = 74278795;
const int _szHi = 1036602426;

_W _zbit(int e) {
  final bit = e < 32 ? (_szLo >> e) & 1 : (_szHi >> (e - 32)) & 1;
  return _w(bit, 0);
}

/// 番茄分组加密：`FQ_srk(keyBytes)` + `FQ_sEnc(block, rounds)`。
class LegadoFqSenc {
  LegadoFqSenc._();

  /// 密钥扩展（`FQ_srk`）：32 字节密钥 → 72 个轮密钥。
  static List<_W> _schedule(String keyText) {
    final rounds = <_W>[];
    for (var i = 0; i < 4; i++) {
      rounds.add(_r64(keyText, 8 * i));
    }
    for (var n = 4; n < 72; n++) {
      var i = _xor(_ror(rounds[n - 1], 3), rounds[n - 3]);
      i = _xor(i, _ror(i, 1));
      rounds.add(_xorN(<_W>[
        _n64(rounds[n - 4]),
        i,
        _zbit((n - 4) % 62),
        _w(3, 0),
      ]));
    }
    return rounds;
  }

  /// 加密一块 16 字节。`keyText` 是 32 字节密钥（latin1 承载的字节串，
  /// 书源里是 `FQ_unhex(FQ_SK)` 的结果）。返回 16 字节的 latin1 串。
  static String encryptBlock(String block, String keyText) {
    final rounds = _schedule(keyText);
    var r = _r64(block, 0);
    var a = _r64(block, 8);
    for (var n = 0; n < rounds.length; n++) {
      final prev = a;
      final r1 = _rol(a, 1);
      final r8 = _rol(a, 8);
      final mix = _w(r1.$1 & r8.$1, r1.$2 & r8.$2);
      a = _xorN(<_W>[r, mix, _rol(a, 2), rounds[n]]);
      r = prev;
    }
    return _w64le2(r, a);
  }

  /// 整串按 16 字节一块 ECB 加密（书源里 `for (d=0; d<s.length; d+=16)`）。
  /// 长度不是 16 的倍数时，末尾不足一块的部分按书源语义原样补零字节。
  static String encryptEcb(String text, String keyText) {
    final rounds = _schedule(keyText);
    final out = StringBuffer();
    for (var off = 0; off < text.length; off += 16) {
      final block = off + 16 <= text.length
          ? text.substring(off, off + 16)
          : text.substring(off).padRight(16, '\u0000');
      var r = _r64(block, 0);
      var a = _r64(block, 8);
      for (var n = 0; n < rounds.length; n++) {
        final prev = a;
        final r1 = _rol(a, 1);
        final r8 = _rol(a, 8);
        final mix = _w(r1.$1 & r8.$1, r1.$2 & r8.$2);
        a = _xorN(<_W>[r, mix, _rol(a, 2), rounds[n]]);
        r = prev;
      }
      out.write(_w64le2(r, a));
    }
    return out.toString();
  }

  /// 调试用：把 64 位字写成 16 位十六进制。
  static String debugHex(int v) => (v & _m64).toRadixString(16).padLeft(16, '0');
}