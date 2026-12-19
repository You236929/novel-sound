import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/export.dart' as pc;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_image_decode.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 漫蛙漫画 API 源跑真实链路时暴露的 4 个引擎兼容性 bug 的回归测试：
///
/// 1. `for (var k in arr) { Object.prototype.hasOwnProperty.call(arr, k) }`
///    遍历数组得到 0 条 —— 发现频道「最新更新」整块空白。
/// 2. `BufferedReader(InputStreamReader(stream))` 被套了两层 reader，
///    正文变成 `{"_lines":[...]}` 的 JSON。
/// 3. `new IvParameterSpec(keyBytes)` 被 `String(iv)` 序列化成 JSON 当 IV，
///    AES 解密首块全乱（图片解密出垃圾）。
/// 4. `Cipher.doFinal(byte[])` 在图片场景被按 UTF-8 解码，二进制被换成
///    U+FFFD，解出来的图不是图。
LegadoBookSource _source({String imageDecode = '', String coverDecodeJs = ''}) {
  final json = <String, dynamic>{
    'bookSourceUrl': 'https://compat.example.com',
    'bookSourceName': '引擎兼容性测试源',
    'bookSourceType': 1,
    'searchUrl': '/s?k={{key}}',
    'ruleSearch': {'bookList': 'div', 'name': 'a', 'bookUrl': 'a@href'},
    'ruleToc': {
      'chapterList': 'li',
      'chapterName': 'a',
      'chapterUrl': 'a@href',
    },
    'ruleContent': {
      'content': 'div#content',
      if (imageDecode.isNotEmpty) 'imageDecode': imageDecode,
    },
    if (coverDecodeJs.isNotEmpty) 'coverDecodeJs': coverDecodeJs,
  };
  return LegadoBookSource.tryFromJson(json)!;
}

Uint8List _aesCbcDecrypt(Uint8List key, Uint8List iv, Uint8List data) {
  final cipher = pc.CBCBlockCipher(pc.AESEngine());
  final padded = pc.PaddedBlockCipherImpl(pc.PKCS7Padding(), cipher);
  padded.init(
    false,
    pc.PaddedBlockCipherParameters<pc.CipherParameters, pc.CipherParameters>(
      pc.ParametersWithIV<pc.KeyParameter>(pc.KeyParameter(key), iv),
      null,
    ),
  );
  return padded.process(data);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late LegadoJsEngine engine;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    await LegadoSourceStore.instance.init();
    engine = LegadoJsEngine(httpClient: LegadoHttpClient());
  });

  LegadoJsContext ctxOf(LegadoBookSource source) =>
      LegadoJsContext(source: source, baseUrl: source.bookSourceUrl, page: 1);

  test('for-in 遍历数组时 hasOwnProperty 返回 true（最新更新频道）', () async {
    final source = _source();
    final ctx = ctxOf(source);
    final out = await engine.eval(r'''(function(){
        var d = [{id:1},{id:2},{id:3}];
        var keys = [];
        for (var k in d) {
          if (Object.prototype.hasOwnProperty.call(d, k)) keys.push(k);
        }
        var arr = [];
        for (var i = 0; i < keys.length; i++) arr.push(d[keys[i]]);
        return 'n=' + keys.length + '|ids=' + arr.map(function(x){ return x.id; }).join(',');
      })()''', ctx);
    expect(out.toString(), 'n=3|ids=1,2,3');
  });

  test('数组下标以外仍然按原语义判定 hasOwnProperty', () async {
    final source = _source();
    final ctx = ctxOf(source);
    final out = await engine.eval(r'''(function(){
        var a = ['x','y'];
        var o = {k: 1};
        return [
          a.hasOwnProperty('0'),
          a.hasOwnProperty('9'),
          o.hasOwnProperty('k'),
          o.hasOwnProperty('missing')
        ].join(',');
      })()''', ctx);
    expect(out.toString(), 'true,false,true,false');
  });

  test('BufferedReader 套 InputStreamReader 不会把正文变成 reader 的 JSON', () async {
    final source = _source();
    final ctx = ctxOf(source);
    final out = await engine.eval(r'''(function(){
        var r = new Packages.java.io.BufferedReader(
          new Packages.java.io.InputStreamReader("hello\nworld", "UTF-8")
        );
        var sb = new Packages.java.lang.StringBuilder();
        var line;
        while ((line = r.readLine()) != null) { sb.append(line); }
        return String(sb.toString());
      })()''', ctx);
    expect(out.toString(), 'helloworld');
  });

  test('IvParameterSpec 按字节当 IV，AES/CBC 解出原文', () async {
    const keyText = 'my2ecret782ecret';
    final key = Uint8List.fromList(latin1.encode(keyText));
    // 用 Dart 侧同一套 CBC/PKCS7 造一段密文，再交给书源风格的 JS 解。
    final plain = Uint8List.fromList(latin1.encode('{"code":1,"ok":true}'));
    final encrypter = pc.PaddedBlockCipherImpl(
      pc.PKCS7Padding(),
      pc.CBCBlockCipher(pc.AESEngine()),
    );
    encrypter.init(
      true,
      pc.PaddedBlockCipherParameters<pc.CipherParameters, pc.CipherParameters>(
        pc.ParametersWithIV<pc.KeyParameter>(pc.KeyParameter(key), key),
        null,
      ),
    );
    final cipherBytes = encrypter.process(plain);

    final source = _source();
    final ctx = ctxOf(source);
    final out = await engine.eval(r'''(function(){
        var kb = new Packages.java.lang.String('my2ecret782ecret').getBytes('UTF-8');
        var C = Packages.javax.crypto.Cipher;
        var S = Packages.javax.crypto.spec.SecretKeySpec;
        var IV = Packages.javax.crypto.spec.IvParameterSpec;
        var c = C.getInstance('AES/CBC/PKCS5Padding');
        c.init(C.DECRYPT_MODE, new S(kb, 'AES'), new IV(kb));
        return String(c.doFinal(src));
      })()''', ctx..content = latin1.decode(cipherBytes));
    expect(out.toString(), '{"code":1,"ok":true}');
  });

  test('图片解密：doFinal 返回的二进制按字节原样回传', () async {
    const keyText = 'my2ecret782ecret';
    final key = Uint8List.fromList(latin1.encode(keyText));
    // 一段「假 webp」：前 4 字节是 RIFF 之外的内容，确保走解密分支。
    final plain = Uint8List.fromList([
      0x41, 0x42, 0x43, 0x44, 0x45, 0x46, 0x47, 0x48, //
      0x80, 0x90, 0xA0, 0xB0, 0xC0, 0xD0, 0xE0, 0xF0,
    ]);
    final encrypter = pc.PaddedBlockCipherImpl(
      pc.PKCS7Padding(),
      pc.CBCBlockCipher(pc.AESEngine()),
    );
    encrypter.init(
      true,
      pc.PaddedBlockCipherParameters<pc.CipherParameters, pc.CipherParameters>(
        pc.ParametersWithIV<pc.KeyParameter>(pc.KeyParameter(key), key),
        null,
      ),
    );
    final cipherBytes = encrypter.process(plain);

    final source = _source(
      imageDecode: r'''(function(){
        var b0 = (result[0] + 256) % 256;
        if (b0 === 82) return result;
        var C = Packages.javax.crypto.Cipher;
        var S = Packages.javax.crypto.spec.SecretKeySpec;
        var IV = Packages.javax.crypto.spec.IvParameterSpec;
        var kb = new Packages.java.lang.String('my2ecret782ecret').getBytes('UTF-8');
        var c = C.getInstance('AES/CBC/PKCS5Padding');
        c.init(C.DECRYPT_MODE, new S(kb, 'AES'), new IV(kb));
        return c.doFinal(result);
      })()''',
    );
    final out = await engine.evalImageRule(
      source.ruleContent!.imageDecode,
      input: cipherBytes,
      src: 'https://img.example.com/a.webp',
      ctx: ctxOf(source),
    );
    final bytes = LegadoImageDecode.decodeBytesValue(out);
    expect(bytes, isNotNull);
    expect(bytes, equals(plain));
  });

  test('coverDecodeJs 的 result 是 InputStream（read/readAllBytes 可用）', () async {
    final plain = Uint8List.fromList([for (var i = 0; i < 100; i++) i & 0xff]);
    final source = _source(
      coverDecodeJs: r'''(function(){
        var baos = new Packages.java.io.ByteArrayOutputStream();
        var buf = new Packages.java.lang.String('00000000000000000000000000000000').getBytes();
        var n = result.read(buf);
        while (n > 0) { baos.write(buf, 0, n); n = result.read(buf); }
        return baos.toByteArray();
      })()''',
    );
    final out = await engine.evalImageRule(
      source.coverDecodeJs,
      input: plain,
      src: 'https://img.example.com/cover.jpg',
      ctx: ctxOf(source),
      asStream: true,
    );
    final bytes = LegadoImageDecode.decodeBytesValue(out);
    expect(bytes, equals(plain));
  });

  test('解密后再用 CBC 解一遍能拿回原文（IV 未被 JSON 化）', () {
    // 防守性断言：上面 JS 用例已覆盖 IV 语义，这里再确认 Dart 参考实现一致。
    final key = Uint8List.fromList(latin1.encode('my2ecret782ecret'));
    final encrypter = pc.PaddedBlockCipherImpl(
      pc.PKCS7Padding(),
      pc.CBCBlockCipher(pc.AESEngine()),
    );
    encrypter.init(
      true,
      pc.PaddedBlockCipherParameters<pc.CipherParameters, pc.CipherParameters>(
        pc.ParametersWithIV<pc.KeyParameter>(pc.KeyParameter(key), key),
        null,
      ),
    );
    final cipherBytes = encrypter.process(
      Uint8List.fromList(latin1.encode('round trip')),
    );
    final back = _aesCbcDecrypt(key, key, cipherBytes);
    expect(latin1.decode(back), 'round trip');
  });
}
