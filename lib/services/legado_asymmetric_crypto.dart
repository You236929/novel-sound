import 'dart:convert';
import 'dart:typed_data';

import 'package:pointycastle/export.dart' as pc;

/// RSA 非对称加密与签名，对齐 Legado `java.createAsymmetricCrypto()` /
/// `java.createSign()`（即 hutool 的 `AsymmetricCrypto` / `Sign`）。
///
/// 兼容的密钥格式（自动识别，允许带 PEM 头尾）：
/// * 公钥：X.509 `SubjectPublicKeyInfo`、PKCS#1 `RSAPublicKey`
/// * 私钥：PKCS#8 `PrivateKeyInfo`、PKCS#1 `RSAPrivateKey`
class LegadoAsymmetricCrypto {
  LegadoAsymmetricCrypto._();

  static final Map<String, _Session> _sessions = {};
  static int _seq = 0;

  static String create(String transformation) {
    final id = 'rsa_${++_seq}';
    _trim();
    _sessions[id] = _Session(transformation.trim());
    return id;
  }

  static void _trim() {
    if (_sessions.length <= 32) return;
    final keep = _sessions.keys.skip(_sessions.length - 16).toList();
    _sessions.removeWhere((key, _) => !keep.contains(key));
  }

  static void dispose(String id) => _sessions.remove(id);

  /// 保存密钥。`type` 为 `private` 或 `public`；解析失败返回错误信息。
  static String? setKey(String id, String type, String keyText) {
    final session = _sessions[id];
    if (session == null) return '会话不存在';
    try {
      if (type == 'private') {
        session.privateKey = _parsePrivateKey(keyText);
      } else {
        session.publicKey = _parsePublicKey(keyText);
      }
      return null;
    } catch (e) {
      return '$e';
    }
  }

  /// 加解密。`op` ∈ encrypt / encryptHex / encryptBase64 / decrypt / decryptStr。
  static dynamic crypto(
    String id,
    String op,
    String data, {
    bool usePublicKey = true,
  }) {
    final session = _sessions[id];
    if (session == null) return null;
    final isEncrypt = op.startsWith('encrypt');
    final key = usePublicKey ? session.publicKey : session.privateKey;
    if (key == null) {
      throw StateError(usePublicKey ? '未设置公钥' : '未设置私钥');
    }
    final input = isEncrypt
        ? Uint8List.fromList(utf8.encode(data))
        : _decodeCipherInput(data);

    final cipher = _cipherFor(session.transformation);
    cipher.init(isEncrypt, _asParams(key));
    final out = cipher.process(input);

    if (isEncrypt) {
      switch (op) {
        case 'encryptHex':
          return _toHex(out);
        case 'encryptBase64':
          return base64Encode(out);
        default:
          return out.toList(growable: false);
      }
    }
    if (op == 'decrypt') return out.toList(growable: false);
    return utf8.decode(out, allowMalformed: true);
  }

  /// 签名 / 验签。`op` ∈ sign / signHex / signBase64 / verify。
  static dynamic sign(
    String id,
    String op,
    String data, {
    String signature = '',
  }) {
    final session = _sessions[id];
    if (session == null) return null;
    final algorithm = session.transformation;

    if (op == 'verify') {
      final key = session.publicKey;
      if (key == null) throw StateError('未设置公钥');
      final signer = _signerFor(algorithm);
      signer.init(false, _asParams(key));
      final raw = _looksHex(signature)
          ? _fromHex(signature)
          : _safeBase64Decode(signature);
      return signer.verifySignature(
        Uint8List.fromList(utf8.encode(data)),
        pc.RSASignature(raw),
      );
    }

    final key = session.privateKey;
    if (key == null) throw StateError('未设置私钥');
    final signer = _signerFor(algorithm);
    signer.init(true, _asParams(key));
    final out = _signatureBytes(
      signer.generateSignature(Uint8List.fromList(utf8.encode(data))),
    );
    switch (op) {
      case 'signHex':
        return _toHex(out);
      case 'signBase64':
        return base64Encode(out);
      default:
        return out.toList(growable: false);
    }
  }

  static pc.CipherParameters _asParams(pc.AsymmetricKey key) {
    if (key is pc.RSAPublicKey) {
      return pc.PublicKeyParameter<pc.RSAPublicKey>(key);
    }
    if (key is pc.RSAPrivateKey) {
      return pc.PrivateKeyParameter<pc.RSAPrivateKey>(key);
    }
    throw StateError('不支持的密钥类型');
  }

  static Uint8List _signatureBytes(Object? signature) {
    if (signature is pc.RSASignature) return signature.bytes;
    throw StateError('签名结果类型异常');
  }

  // ── 算法解析 ───────────────────────────────────────────────────────────

  static pc.AsymmetricBlockCipher _cipherFor(String transformation) {
    final upper = transformation.toUpperCase().replaceAll('_', '-');
    final parts = upper.split('/');
    // `RSA/ECB/PKCS1Padding` 的填充在最后一段，`RSA/None/NoPadding` 同理；
    // 只有两段时（`RSA/OAEP...`）取第二段。
    final padding = parts.length > 2
        ? parts[2]
        : (parts.length > 1 ? parts[1] : parts[0]);
    final engine = pc.RSAEngine();
    if (upper.contains('OAEP')) {
      if (upper.contains('SHA-512')) return pc.OAEPEncoding.withSHA512(engine);
      if (upper.contains('SHA-384')) {
        return pc.OAEPEncoding.withCustomDigest(
          () => pc.SHA384Digest(),
          engine,
        );
      }
      if (upper.contains('SHA-256')) return pc.OAEPEncoding.withSHA256(engine);
      if (upper.contains('SHA-224')) {
        return pc.OAEPEncoding.withCustomDigest(
          () => pc.SHA224Digest(),
          engine,
        );
      }
      return pc.OAEPEncoding.withSHA1(engine);
    }
    if (padding.contains('NOPADDING')) {
      // 无填充时调用方需自备块数据；解密侧点按原始块还原。
      return engine;
    }
    return pc.PKCS1Encoding(engine);
  }

  static const Map<String, String> _digestIdentifiers = {
    'MD5': '06082a864886f70d0205',
    'SHA-1': '06052b0e03021a',
    'SHA-224': '0609608648016503040204',
    'SHA-256': '0609608648016503040201',
    'SHA-384': '0609608648016503040202',
    'SHA-512': '0609608648016503040203',
  };

  static pc.Signer _signerFor(String algorithm) {
    final upper = algorithm.toUpperCase().replaceAll(' ', '');
    final digest = _digestFor(upper);
    final isPss = upper.contains('PSS');
    if (digest == null) {
      // NONEwithRSA：只用 PKCS#1 v1.5 填充，不再叠加摘要头。
      return _RawRsaSigner();
    }
    if (isPss) {
      return pc.PSSSigner(pc.RSAEngine(), pc.Digest(digest), pc.Digest(digest));
    }
    return pc.RSASigner(pc.Digest(digest), _digestIdentifiers[digest]!);
  }

  static String? _digestFor(String algorithm) {
    if (algorithm.contains('MD5')) return 'MD5';
    if (algorithm.contains('SHA512') || algorithm.contains('SHA-512')) {
      return 'SHA-512';
    }
    if (algorithm.contains('SHA384') || algorithm.contains('SHA-384')) {
      return 'SHA-384';
    }
    if (algorithm.contains('SHA224') || algorithm.contains('SHA-224')) {
      return 'SHA-224';
    }
    if (algorithm.contains('SHA256') || algorithm.contains('SHA-256')) {
      return 'SHA-256';
    }
    if (algorithm.contains('SHA1') || algorithm.contains('SHA-1')) {
      return 'SHA-1';
    }
    return null;
  }

  // ── 密钥解析（DER / PEM） ───────────────────────────────────────────────

  static Uint8List _keyBytes(String raw) {
    var text = raw.trim();
    if (text.contains('-----BEGIN')) {
      text = text
          .split('\n')
          .where((line) => !line.contains('-----'))
          .join()
          .trim();
    }
    final compact = text.replaceAll(RegExp(r'\s+'), '');
    if (compact.isEmpty) throw const FormatException('密钥为空');
    try {
      return base64Decode(compact);
    } catch (_) {
      if (_looksHex(compact)) return _fromHex(compact);
      rethrow;
    }
  }

  static pc.RSAPublicKey _parsePublicKey(String raw) {
    final der = _DerReader(_keyBytes(raw));
    final top = der.readSequence();
    final first = top.peekTag();
    if (first == 0x30) {
      // SubjectPublicKeyInfo: SEQUENCE { AlgorithmIdentifier, BIT STRING }
      top.readSequence();
      final bitString = top.readTagged(0x03);
      return _parseRsaPublicKey(
        _DerReader(Uint8List.sublistView(bitString, 1)),
      );
    }
    // PKCS#1 RSAPublicKey: SEQUENCE { INTEGER n, INTEGER e }
    // top 已是 SEQUENCE 内容，直接读取两个 INTEGER。
    return pc.RSAPublicKey(top.readInteger(), top.readInteger());
  }

  static pc.RSAPublicKey _parseRsaPublicKey(_DerReader der) {
    final seq = der.readSequence();
    final modulus = seq.readInteger();
    final exponent = seq.readInteger();
    return pc.RSAPublicKey(modulus, exponent);
  }

  static pc.RSAPrivateKey _parsePrivateKey(String raw) {
    final der = _DerReader(_keyBytes(raw));
    final top = der.readSequence();
    final version = top.readInteger(); // 0 (PKCS#1) / 0 (PKCS#8)
    if (top.peekTag() == 0x30) {
      // PKCS#8 PrivateKeyInfo: version, AlgorithmIdentifier, OCTET STRING
      top.readSequence();
      final octets = top.readTagged(0x04);
      return _parseRsaPrivateKey(_DerReader(octets));
    }
    if (version != BigInt.zero) {
      throw const FormatException('不支持的私钥版本');
    }
    // PKCS#1：version 已读出，后续直接是 n/e/d/p/q
    return _parseRsaPrivateKeyContent(top, hasVersion: false);
  }

  static pc.RSAPrivateKey _parseRsaPrivateKey(_DerReader der) =>
      _parseRsaPrivateKeyContent(der.readSequence());

  static pc.RSAPrivateKey _parseRsaPrivateKeyContent(
    _DerReader seq, {
    bool hasVersion = true,
  }) {
    if (hasVersion) seq.readInteger(); // version
    final modulus = seq.readInteger();
    seq.readInteger(); // publicExponent
    final privateExponent = seq.readInteger();
    final p = seq.readInteger();
    final q = seq.readInteger();
    return pc.RSAPrivateKey(modulus, privateExponent, p, q);
  }

  // ── 编码工具 ───────────────────────────────────────────────────────────

  static Uint8List _decodeCipherInput(String data) {
    final trimmed = data.trim();
    if (trimmed.startsWith('[') && trimmed.endsWith(']')) {
      final list = jsonDecode(trimmed);
      if (list is List) {
        return Uint8List.fromList(list.map((e) => (e as num).toInt()).toList());
      }
    }
    if (_looksHex(trimmed)) return _fromHex(trimmed);
    return _safeBase64Decode(trimmed);
  }

  static bool _looksHex(String text) =>
      text.isNotEmpty &&
      text.length.isEven &&
      RegExp(r'^[0-9a-fA-F]+$').hasMatch(text);

  static Uint8List _fromHex(String hex) {
    final out = Uint8List(hex.length ~/ 2);
    for (var i = 0; i < out.length; i++) {
      out[i] = int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16);
    }
    return out;
  }

  static String _toHex(List<int> bytes) {
    final sb = StringBuffer();
    for (final b in bytes) {
      sb.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }

  static Uint8List _safeBase64Decode(String raw) {
    final cleaned = raw
        .replaceAll(RegExp(r'\s+'), '')
        .replaceAll('-', '+')
        .replaceAll('_', '/');
    if (cleaned.isEmpty) return Uint8List(0);
    final padded = cleaned.padRight((cleaned.length + 3) ~/ 4 * 4, '=');
    return base64Decode(padded);
  }
}

class _Session {
  _Session(this.transformation);

  final String transformation;
  pc.RSAPublicKey? publicKey;
  pc.RSAPrivateKey? privateKey;
}

/// `NONEwithRSA`：不做摘要，直接 PKCS#1 v1.5 填充后私钥运算。
class _RawRsaSigner implements pc.Signer {
  final pc.AsymmetricBlockCipher _cipher = pc.PKCS1Encoding(pc.RSAEngine());

  @override
  String get algorithmName => 'NONE/RSA';

  @override
  void init(bool forSigning, pc.CipherParameters params) {
    _cipher.init(forSigning, params);
  }

  @override
  void reset() => _cipher.reset();

  @override
  pc.Signature generateSignature(Uint8List message) =>
      pc.RSASignature(_cipher.process(message));

  @override
  bool verifySignature(Uint8List message, pc.Signature signature) {
    if (signature is! pc.RSASignature) return false;
    try {
      final out = _cipher.process(signature.bytes);
      if (out.length != message.length) return false;
      for (var i = 0; i < out.length; i++) {
        if (out[i] != message[i]) return false;
      }
      return true;
    } catch (_) {
      return false;
    }
  }
}

/// 极简 DER 读取器，只覆盖 RSA 密钥所需的 TLV / INTEGER / SEQUENCE。
class _DerReader {
  _DerReader(this._bytes);

  final Uint8List _bytes;
  int _offset = 0;

  int peekTag() => _offset < _bytes.length ? _bytes[_offset] : -1;

  _DerReader readSequence() => _DerReader(readTagged(0x30));

  Uint8List readTagged(int expectedTag) {
    final tag = _bytes[_offset++];
    if (expectedTag >= 0 && tag != expectedTag) {
      throw FormatException(
        'DER 结构不匹配：期望 0x${expectedTag.toRadixString(16)}，'
        '实际 0x${tag.toRadixString(16)}',
      );
    }
    var length = _bytes[_offset++];
    if (length & 0x80 != 0) {
      final count = length & 0x7f;
      length = 0;
      for (var i = 0; i < count; i++) {
        length = (length << 8) | _bytes[_offset++];
      }
    }
    final value = Uint8List.sublistView(_bytes, _offset, _offset + length);
    _offset += length;
    return value;
  }

  BigInt readInteger() {
    final bytes = readTagged(0x02);
    var result = BigInt.zero;
    for (final b in bytes) {
      result = (result << 8) | BigInt.from(b);
    }
    return result;
  }
}
