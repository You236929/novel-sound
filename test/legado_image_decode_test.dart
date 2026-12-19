import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/export.dart' as pc;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_image_decode.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 1×1 透明 PNG。
final Uint8List _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

Uint8List _xor(Uint8List input, int key) =>
    Uint8List.fromList([for (final b in input) b ^ key]);

Uint8List _aesEcbEncrypt(Uint8List key, Uint8List data) {
  final cipher = pc.ECBBlockCipher(pc.AESEngine());
  final padded = pc.PaddedBlockCipherImpl(pc.PKCS7Padding(), cipher);
  padded.init(
    true,
    pc.PaddedBlockCipherParameters<pc.CipherParameters, pc.CipherParameters>(
      pc.KeyParameter(key),
      null,
    ),
  );
  return padded.process(data);
}

LegadoBookSource _source({String imageDecode = '', String coverDecodeJs = ''}) {
  final json = <String, dynamic>{
    'bookSourceUrl': 'https://img.example.com',
    'bookSourceName': '图片解密测试源',
    'bookSourceType': 2,
    'searchUrl': '/s?k={{key}}',
    'ruleSearch': {'bookList': 'div', 'name': 'a', 'bookUrl': 'a@href'},
    'ruleContent': {
      'content': 'div#content',
      if (imageDecode.isNotEmpty) 'imageDecode': imageDecode,
    },
    if (coverDecodeJs.isNotEmpty) 'coverDecodeJs': coverDecodeJs,
  };
  return LegadoBookSource.tryFromJson(json)!;
}

Future<void> _pump() async {
  await LegadoSourceStore.instance.init();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    await _pump();
  });

  group('isImageBytes', () {
    test('识别常见图片文件头', () {
      expect(LegadoImageDecode.isImageBytes(_png), isTrue);
      // JPEG
      expect(
        LegadoImageDecode.isImageBytes(
          Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, ...List.filled(16, 0)]),
        ),
        isTrue,
      );
      // GIF
      expect(
        LegadoImageDecode.isImageBytes(
          Uint8List.fromList(ascii.encode('GIF89a---------')),
        ),
        isTrue,
      );
      // WebP
      expect(
        LegadoImageDecode.isImageBytes(
          Uint8List.fromList([
            ...ascii.encode('RIFF'),
            0,
            0,
            0,
            0,
            ...ascii.encode('WEBP'),
            0,
            0,
          ]),
        ),
        isTrue,
      );
    });

    test('密文/文本不算图片', () {
      expect(
        LegadoImageDecode.isImageBytes(Uint8List.fromList([1, 2, 3])),
        isFalse,
      );
      expect(
        LegadoImageDecode.isImageBytes(
          Uint8List.fromList(utf8.encode('hello world')),
        ),
        isFalse,
      );
    });
  });

  group('decode', () {
    test('没有规则时原样返回', () async {
      final source = _source();
      final out = await LegadoImageDecode.decode(
        source: source,
        bytes: _png,
        src: 'https://img.example.com/a.png',
      );
      expect(out, _png);
    });

    test('XOR 规则能还原图片', () async {
      final source = _source(
        imageDecode: r'''(function () {
  var s = String(result);
  var out = "";
  for (var i = 0; i < s.length; i++) {
    out += String.fromCharCode(s.charCodeAt(i) ^ 0x55);
  }
  return out;
})()''',
      );
      final encrypted = _xor(_png, 0x55);
      final out = await LegadoImageDecode.decode(
        source: source,
        bytes: encrypted,
        src: 'https://img.example.com/a.png',
      );
      expect(LegadoImageDecode.isImageBytes(out), isTrue);
      expect(out, _png);
    });

    test('AES 规则（java.createSymmetricCrypto）能还原图片', () async {
      const key = '0123456789abcdef';
      final source = _source(
        imageDecode:
            'java.createSymmetricCrypto("AES/ECB/PKCS5Padding", "$key", "").decrypt(result)',
      );
      final encrypted = _aesEcbEncrypt(
        Uint8List.fromList(utf8.encode(key)),
        _png,
      );
      final out = await LegadoImageDecode.decode(
        source: source,
        bytes: encrypted,
        src: 'https://img.example.com/a.png',
      );
      expect(out, _png);
    });

    test('规则返回垃圾、原图本身是图片时回退原图', () async {
      final source = _source(imageDecode: '"broken-garbage-not-an-image"');
      final out = await LegadoImageDecode.decode(
        source: source,
        bytes: _png,
        src: 'https://img.example.com/a.png',
      );
      expect(out, _png);
    });

    test('规则报错时回退原图', () async {
      final source = _source(imageDecode: 'this.does.not.exist()');
      final out = await LegadoImageDecode.decode(
        source: source,
        bytes: _png,
        src: 'https://img.example.com/a.png',
      );
      expect(out, _png);
    });

    test('封面走 coverDecodeJs', () async {
      final source = _source(
        coverDecodeJs:
            '(function () { var s = String(result); var o = ""; '
            'for (var i = 0; i < s.length; i++) { '
            'o += String.fromCharCode(s.charCodeAt(i) ^ 0x33); } return o; })()',
      );
      final out = await LegadoImageDecode.decode(
        source: source,
        bytes: _xor(_png, 0x33),
        src: 'https://img.example.com/cover.jpg',
        isCover: true,
      );
      expect(out, _png);
    });

    test('src 变量在规则里可用（按地址分流解密）', () async {
      final source = _source(
        imageDecode:
            '(src.indexOf("/noenc/") >= 0) ? result : '
            '(function () { var s = String(result); var o = ""; '
            'for (var i = 0; i < s.length; i++) { '
            'o += String.fromCharCode(s.charCodeAt(i) ^ 0x55); } return o; })()',
      );
      final encoded = _xor(_png, 0x55);
      // 明文地址：透传
      final passthrough = await LegadoImageDecode.decode(
        source: source,
        bytes: _png,
        src: 'https://img.example.com/noenc/a.png',
      );
      expect(passthrough, _png);
      // 加密地址：解密
      final decrypted = await LegadoImageDecode.decode(
        source: source,
        bytes: encoded,
        src: 'https://img.example.com/enc/a.png',
      );
      expect(decrypted, _png);
    });
  });

  group('decodeBytesValue', () {
    test('数字数组还原成字节', () {
      final out = LegadoImageDecode.decodeBytesValue([for (final b in _png) b]);
      expect(out, _png);
    });

    test('base64 文本还原成字节', () {
      final out = LegadoImageDecode.decodeBytesValue(base64Encode(_png));
      expect(out, _png);
    });
  });
}
