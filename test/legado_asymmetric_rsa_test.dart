import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:pointycastle/export.dart' as pc;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// `java.createAsymmetricCrypto()` / `java.createSign()` 的端到端测试。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const source = LegadoBookSource(
    bookSourceUrl: 'https://novel.example.test',
    bookSourceName: 'RSA 测试源',
  );

  late LegadoJsEngine js;
  late pc.RSAPrivateKey privateKey;
  late pc.RSAPublicKey publicKey;
  late String pkcs1Private;
  late String pkcs8Private;
  late String pkcs1Public;
  late String x509Public;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });

  Future<dynamic> run(String code) {
    return js.eval(
      code,
      LegadoJsContext(
        source: source,
        baseUrl: 'https://novel.example.test',
      ),
    );
  }

  setUpAll(() {
    final random = pc.FortunaRandom()
      ..seed(pc.KeyParameter(Uint8List.fromList(List.filled(32, 7))));
    final keyGen = pc.RSAKeyGenerator()
      ..init(
        pc.ParametersWithRandom(
          pc.RSAKeyGeneratorParameters(BigInt.from(65537), 1024, 64),
          random,
        ),
      );
    final pair = keyGen.generateKeyPair();
    privateKey = pair.privateKey;
    publicKey = pair.publicKey;

    final n = publicKey.modulus!;
    final e = publicKey.publicExponent!;
    final d = privateKey.privateExponent!;
    final p = privateKey.p!;
    final q = privateKey.q!;

    final pkcs1PubDer = _der(0x30, [..._derInt(n), ..._derInt(e)]);
    pkcs1Public = base64Encode(pkcs1PubDer);

    final rsaOid = [
      0x06, 0x09, 0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01, //
    ];
    final algId = _der(0x30, [...rsaOid, 0x05, 0x00]);

    x509Public = base64Encode(
      _der(0x30, [...algId, ..._der(0x03, [0x00, ...pkcs1PubDer])]),
    );

    final pkcs1PrivDer = _der(0x30, [
      ..._derInt(BigInt.zero),
      ..._derInt(n),
      ..._derInt(e),
      ..._derInt(d),
      ..._derInt(p),
      ..._derInt(q),
      ..._derInt(d % (p - BigInt.one)),
      ..._derInt(d % (q - BigInt.one)),
      ..._derInt(q.modInverse(p)),
    ]);
    pkcs1Private = base64Encode(pkcs1PrivDer);

    pkcs8Private = base64Encode(
      _der(0x30, [
        ..._derInt(BigInt.zero),
        ...algId,
        ..._der(0x04, pkcs1PrivDer),
      ]),
    );
  });

  group('非对称加密与签名（RSA）', () {
    test('PKCS#1 填充：X.509 公钥加密 + PKCS#8 私钥解密', () async {
      final httpClient = LegadoHttpClient(
        client: MockClient((_) async => http.Response('', 404)),
      );
      js = LegadoJsEngine(httpClient: httpClient);

      final encrypted = await run('''
        var rsa = java.createAsymmetricCrypto("RSA/ECB/PKCS1Padding");
        rsa.setPublicKey("$x509Public");
        return rsa.encryptBase64("什锦铺 RSA");
      ''');
      expect(encrypted, isNotEmpty);

      final decrypted = await run('''
        var rsa = java.createAsymmetricCrypto("RSA/ECB/PKCS1Padding");
        rsa.setPrivateKey("$pkcs8Private");
        return rsa.decryptStr("$encrypted");
      ''');
      expect(decrypted, '什锦铺 RSA');
    });

    test('PKCS#1 公钥/私钥与 PEM 换行写法', () async {
      js = LegadoJsEngine(
        httpClient: LegadoHttpClient(
          client: MockClient((_) async => http.Response('', 404)),
        ),
      );

      final lines = <String>[];
      for (var i = 0; i < x509Public.length; i += 64) {
        lines.add(
          x509Public.substring(
            i,
            i + 64 > x509Public.length ? x509Public.length : i + 64,
          ),
        );
      }
      final pem = [
        '-----BEGIN PUBLIC KEY-----',
        ...lines,
        '-----END PUBLIC KEY-----',
      ].join(r'\n');

      final encrypted = await run('''
        var rsa = java.createAsymmetricCrypto("RSA");
        rsa.setPublicKey("$pem");
        return rsa.encryptHex("pem ok");
      ''');
      expect(encrypted, isNotEmpty);

      final decrypted = await run('''
        var rsa = java.createAsymmetricCrypto("RSA");
        rsa.setPrivateKey("$pkcs1Private");
        return rsa.decryptStr("$encrypted");
      ''');
      expect(decrypted, 'pem ok');
    });

    test('OAEP 填充与字节数组返回值', () async {
      js = LegadoJsEngine(
        httpClient: LegadoHttpClient(
          client: MockClient((_) async => http.Response('', 404)),
        ),
      );
      final encrypted = await run('''
        var rsa = java.createAsymmetricCrypto(
            "RSA/ECB/OAEPWithSHA-256AndMGF1Padding");
        rsa.setPublicKey("$pkcs1Public");
        return rsa.encryptBase64("oaep");
      ''');
      final decrypted = await run('''
        var rsa = java.createAsymmetricCrypto(
            "RSA/ECB/OAEPWithSHA-256AndMGF1Padding");
        rsa.setPrivateKey("$pkcs1Private");
        return rsa.decryptStr("$encrypted");
      ''');
      expect(decrypted, 'oaep');

      expect(
        await run('''
          var rsa = java.createAsymmetricCrypto("RSA/ECB/PKCS1Padding");
          rsa.setPublicKey("$pkcs1Public");
          var out = rsa.encrypt("bytes");
          return Array.isArray(out) && out.length > 0;
        '''),
        isTrue,
      );
    });

    test('无填充（RSA/None/NoPadding）按原始块加解密', () async {
      js = LegadoJsEngine(
        httpClient: LegadoHttpClient(
          client: MockClient((_) async => http.Response('', 404)),
        ),
      );
      final block = 'A' * 128; // 1024 位密钥 = 128 字节块
      final encrypted = await run('''
        var rsa = java.createAsymmetricCrypto("RSA/None/NoPadding");
        rsa.setPublicKey("$pkcs1Public");
        return rsa.encryptBase64("$block");
      ''');
      expect(encrypted, isNotEmpty);
      expect(
        await run('''
          var rsa = java.createAsymmetricCrypto("RSA/None/NoPadding");
          rsa.setPrivateKey("$pkcs1Private");
          return rsa.decryptStr("$encrypted");
        '''),
        block,
      );
    });

    test('SHA256withRSA 签名可被 Java 标准验签通过', () async {
      js = LegadoJsEngine(
        httpClient: LegadoHttpClient(
          client: MockClient((_) async => http.Response('', 404)),
        ),
      );
      final signature = await run('''
        var sign = java.createSign("SHA256withRSA");
        sign.setPrivateKey("$pkcs8Private");
        return sign.signBase64("chapter-content");
      ''');
      expect(signature, isNotEmpty);

      expect(
        await run('''
          var sign = java.createSign("SHA256withRSA");
          sign.setPublicKey("$x509Public");
          return sign.verify("chapter-content", "$signature");
        '''),
        isTrue,
      );
      expect(
        await run('''
          var sign = java.createSign("SHA256withRSA");
          sign.setPublicKey("$x509Public");
          return sign.verify("tampered", "$signature");
        '''),
        isFalse,
      );

      final signer = pc.RSASigner(
        pc.Digest('SHA-256'),
        '0609608648016503040201',
      )..init(false, pc.PublicKeyParameter<pc.RSAPublicKey>(publicKey));
      expect(
        signer.verifySignature(
          Uint8List.fromList(utf8.encode('chapter-content')),
          pc.RSASignature(base64Decode(signature as String)),
        ),
        isTrue,
      );
    });

    test('MD5withRSA 签名 + 验签', () async {
      js = LegadoJsEngine(
        httpClient: LegadoHttpClient(
          client: MockClient((_) async => http.Response('', 404)),
        ),
      );
      expect(
        await run('''
          var sign = java.createSign("MD5withRSA");
          sign.setPrivateKey("$pkcs1Private");
          var s = sign.signBase64("md5 data");
          var v = java.createSign("MD5withRSA");
          v.setPublicKey("$x509Public");
          return s.length > 0 && v.verify("md5 data", s);
        '''),
        isTrue,
      );
    });

    test('非法密钥会抛错而不是静默失败', () async {
      js = LegadoJsEngine(
        httpClient: LegadoHttpClient(
          client: MockClient((_) async => http.Response('', 404)),
        ),
      );
      await expectLater(
        run('''
          var rsa = java.createAsymmetricCrypto("RSA");
          rsa.setPublicKey("not-a-key");
          return true;
        '''),
        throwsA(anything),
      );
    });
  });
}

List<int> _der(int tag, List<int> value) {
  final length = <int>[];
  if (value.length < 0x80) {
    length.add(value.length);
  } else if (value.length <= 0xff) {
    length.addAll([0x81, value.length]);
  } else {
    length.addAll([0x82, value.length >> 8, value.length & 0xff]);
  }
  return [tag, ...length, ...value];
}

List<int> _derInt(BigInt value) {
  var bytes = <int>[];
  var v = value;
  while (v > BigInt.zero) {
    bytes.insert(0, (v & BigInt.from(0xff)).toInt());
    v = v >> 8;
  }
  if (bytes.isEmpty) bytes = [0];
  if (bytes.first & 0x80 != 0) bytes.insert(0, 0);
  return _der(0x02, bytes);
}