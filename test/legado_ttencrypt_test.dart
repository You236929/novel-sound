import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pointycastle/export.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';

/// 番茄的 `device_register` 请求体是 `TTEncrypt(gzip(JSON))`，服务端会解密
/// 校验；解不开就固定回 `{"device_id":0,"install_id":0}`，目录／正文／段评
/// 于是全部拿不到。
///
/// 这里用一份**最小复刻**的规则脚本（与社区源同源的写法）在我们的 JS 宿主
/// 里生成密文，再用 Dart 的独立实现（crypto + pointycastle）解回来逐字节
/// 比对。它验证的是「我们这一侧算得对不对」：SHA-512、AES-CBC、Base64、
/// gzip 以及字节搬运任何一处偏差，这里都会对上不去。
const _fixed = 'TdTC5rgxYgkOUrPHpnM7pByyRiuCmrWKGWs521cXdST0m69/COjWjSanLjfBqVovHwW'
    'lGJKu8pSXMrYqOKrdWA==';

const _jsLib = r'''
var FQ_FIXED = 'TdTC5rgxYgkOUrPHpnM7pByyRiuCmrWKGWs521cXdST0m69/COjWjSanLjfBqVovHwWlGJKu8pSXMrYqOKrdWA==';
function FQ_j2s(e) { return String(new Packages.java.lang.String(e, Packages.java.nio.charset.Charset.forName('ISO-8859-1'))); }
function FQ_s2j(e) { return new Packages.java.lang.String(e).getBytes(Packages.java.nio.charset.Charset.forName('ISO-8859-1')); }
function FQ_b64d(e) { return FQ_j2s(Packages.java.util.Base64.getDecoder().decode(String(e))); }
function FQ_pad(e) { var t = 16 - e.length % 16; 0 === t && (t = 16); for (var r = e, a = 0; a < t; a++) r += String.fromCharCode(t); return r; }
function FQ_gz(e) {
  var t = new Packages.java.io.ByteArrayOutputStream,
      r = new Packages.java.util.zip.GZIPOutputStream(t),
      a = new Packages.java.lang.String(e).getBytes(Packages.java.nio.charset.Charset.forName('UTF-8'));
  r.write(a, 0, a.length); r.close();
  for (var n = t.toByteArray(), i = '', o = 0; o < n.length; o++) { var s = 255 & n[o]; 8 === o && (s = 2), 9 === o && (s = 3), i += String.fromCharCode(s); }
  return i;
}
function FQ_ttEnc(e) {
  for (var t = '', r = 0; r < 32; r++) t += String.fromCharCode(Math.floor(256 * Math.random()));
  var a = Packages.java.security.MessageDigest.getInstance('SHA-512');
  a.update(FQ_s2j(t));
  var n = a.digest(),
      i = Packages.java.security.MessageDigest.getInstance('SHA-512');
  i.update(n); i.update(FQ_s2j(FQ_b64d(FQ_FIXED)));
  var o = i.digest(),
      s = Packages.java.util.Arrays.copyOfRange(o, 0, 16),
      c = Packages.java.util.Arrays.copyOfRange(o, 16, 32),
      l = Packages.java.security.MessageDigest.getInstance('SHA-512');
  l.update(FQ_s2j(e));
  var d = l.digest(),
      p = Packages.javax.crypto.Cipher,
      g = p.getInstance('AES/CBC/NoPadding');
  g.init(p.ENCRYPT_MODE, new Packages.javax.crypto.spec.SecretKeySpec(s, 'AES'), new Packages.javax.crypto.spec.IvParameterSpec(c));
  return String.fromCharCode(116, 99, 5, 16, 0, 0) + t + FQ_j2s(g.doFinal(FQ_s2j(FQ_pad(FQ_j2s(d) + e))));
}
// 与源规则逐字相同，只是把「32 个随机字节」固定下来，好让断言可复现。
function FQ_ttEncT(e, t) {
  var a = Packages.java.security.MessageDigest.getInstance('SHA-512');
  a.update(FQ_s2j(t));
  var n = a.digest(),
      i = Packages.java.security.MessageDigest.getInstance('SHA-512');
  i.update(n); i.update(FQ_s2j(FQ_b64d(FQ_FIXED)));
  var o = i.digest(),
      s = Packages.java.util.Arrays.copyOfRange(o, 0, 16),
      c = Packages.java.util.Arrays.copyOfRange(o, 16, 32),
      l = Packages.java.security.MessageDigest.getInstance('SHA-512');
  l.update(FQ_s2j(e));
  var d = l.digest(),
      p = Packages.javax.crypto.Cipher,
      g = p.getInstance('AES/CBC/NoPadding');
  g.init(p.ENCRYPT_MODE, new Packages.javax.crypto.spec.SecretKeySpec(s, 'AES'), new Packages.javax.crypto.spec.IvParameterSpec(c));
  return String.fromCharCode(116, 99, 5, 16, 0, 0) + t + FQ_j2s(g.doFinal(FQ_s2j(FQ_pad(FQ_j2s(d) + e))));
}
function enc(json, seed) {
  var out = FQ_ttEncT(FQ_gz(json), seed);
  var bytes = [];
  for (var i = 0; i < out.length; i++) bytes.push(out.charCodeAt(i));
  return bytes.join(',');
}
''';

Uint8List _sha512(List<int> data) =>
    Uint8List.fromList(crypto.sha512.convert(data).bytes);

Uint8List _aesCbcDecrypt(Uint8List key, Uint8List iv, Uint8List cipher) {
  final cbc = CBCBlockCipher(AESEngine());
  cbc.init(false, ParametersWithIV<KeyParameter>(KeyParameter(key), iv));
  final out = Uint8List(cipher.length);
  for (var off = 0; off < cipher.length; off += 16) {
    cbc.processBlock(cipher, off, out, off);
  }
  return out;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final seed = String.fromCharCodes(List.generate(32, (i) => (i * 7 + 1) & 0xFF));

  Future<Uint8List> encrypt(String json) async {
    final engine = LegadoJsEngine(
      httpClient: LegadoHttpClient(
        client: MockClient((_) async => http.Response('', 200)),
      ),
    );
    final ctx = LegadoJsContext(
      source: LegadoBookSource(
        bookSourceUrl: 'https://novel.example.test',
        bookSourceName: 'ttEncrypt 自检',
        jsLib: _jsLib,
      ),
      baseUrl: 'https://novel.example.test',
      page: 1,
    );
    final script = 'enc(${jsonEncode(json)}, ${jsonEncode(seed)})';
    final raw = '${await engine.eval(script, ctx)}';
    return Uint8List.fromList(
      raw.split(',').map((e) => int.parse(e.trim())).toList(),
    );
  }

  test('generates the ttencrypt envelope the server expects', () async {
    const payload = '{"a":1}';
    final out = await encrypt(payload);

    // [116,99,5,16,0,0] 是 TTEncrypt 的版本头（"tc" + 版本），随后 32 字节
    // 随机数，再往后是 AES-CBC 密文，必须是 16 的倍数。
    expect(out.sublist(0, 6), [116, 99, 5, 16, 0, 0]);
    final cipher = out.sublist(38);
    expect(cipher.length % 16, 0);
    expect(cipher.length, greaterThan(16));

    // 用 Dart 独立实现解回来：前缀 64 字节应是 SHA-512(gzip)，其余是 gzip。
    final rand = out.sublist(6, 38);
    final derived = _sha512(
      Uint8List.fromList([
        ..._sha512(rand),
        ...base64.decode(_fixed),
      ]),
    );
    final plain = _aesCbcDecrypt(
      derived.sublist(0, 16),
      derived.sublist(16, 32),
      cipher,
    );
    final digest = plain.sublist(0, 64);
    // 末尾是 PKCS#7 补位：去掉补位才是真正的 gzip 正文。
    final padded = plain.sublist(64);
    final padLen = padded.last;
    expect(padLen, inInclusiveRange(1, 16));
    for (var i = padded.length - padLen; i < padded.length; i++) {
      expect(padded[i], padLen);
    }
    final gz = padded.sublist(0, padded.length - padLen);

    expect(digest, _sha512(gz), reason: 'SHA-512 前缀与 gzip 正文对不上');
    expect(gz.sublist(0, 3), [0x1f, 0x8b, 0x08], reason: '不是 gzip 头');
    // 规则把 gzip 头里的 XFL/OS 两个字节改成 02/03（真客户端的指纹）。
    expect(gz[8], 2);
    expect(gz[9], 3);
    expect(utf8.decode(gzip.decode(gz)), payload);
  });

  test('padding is PKCS#7 and always adds 1..16 bytes', () async {
    for (final payload in ['a' * 15, 'a' * 16, 'a' * 31]) {
      final out = await encrypt(payload);
      final cipher = out.sublist(38);
      // 解密后长度 = 64(SHA-512) + len(gzip)；密文必须是 16 的整数倍。
      expect(cipher.length % 16, 0);
    }
  });
}