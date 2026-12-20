import 'dart:convert';
import 'dart:typed_data';

import 'package:image/image.dart' as pimg;
import 'package:pointycastle/export.dart' as pc;

import '../models/legado_book_source.dart';
import 'legado_book_service.dart';
import 'legado_js_engine.dart';

/// Legado 的「图片解密」（`ruleContent.imageDecode` / `coverDecodeJs`）。
///
/// 与 Legado 的 `ImageUtils.decode` 语义对齐：
/// 1. 没有规则 → 原样返回；
/// 2. `data:` 内联且字节已是成品图片 → 不再二次解密；
/// 3. 规则在 `result`（原始字节）、`src`（图片地址）、`book` 下求值；
/// 4. **解出来不是图片、原始字节反而是图片 → 回退原图**。这条是保命用的：
///    规则失效或站点取消加密后，重复解密会把整章图片打绿、打粉。
class LegadoImageDecode {
  LegadoImageDecode._();

  /// 一张图参与解码的最大像素数（32M，ARGB 约 128MB）。
  ///
  /// 压缩炸弹：8KB 的 PNG 头就能声明 50000×50000（25 亿像素、10GB 显存），
  /// 解码器照着分配就整进程闪退，宿主层 catch 不到。所有出口都先按文件头
  /// 读尺寸，超限的图按「解不出来」处理，而不是硬解。
  static const int maxPixels = 32 * 1024 * 1024;

  /// 按文件头识别 JPEG/PNG/GIF/WebP/BMP/HEIF/AVIF/SVG，不解码像素。
  static bool isImageBytes(Uint8List bytes) {
    if (bytes.length < 12) return false;
    // JPEG: FF D8 FF
    if (bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF) return true;
    // PNG: 89 50 4E 47
    if (bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return true;
    }
    // GIF: GIF8
    if (bytes[0] == 0x47 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x38) {
      return true;
    }
    // BMP: BM
    if (bytes[0] == 0x42 && bytes[1] == 0x4D) return true;
    // WebP: RIFF....WEBP
    if (bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return true;
    }
    // HEIF/AVIF: ....ftypheic|heix|mif1|avif
    if (bytes[4] == 0x66 &&
        bytes[5] == 0x74 &&
        bytes[6] == 0x79 &&
        bytes[7] == 0x70) {
      final brand = String.fromCharCodes(bytes.sublist(8, 12));
      if (brand == 'heic' ||
          brand == 'heix' ||
          brand == 'mif1' ||
          brand == 'msf1' ||
          brand == 'avif') {
        return true;
      }
    }
    return false;
  }

  /// 只按文件头读宽高，不解像素。认不出的格式（HEIF/AVIF/SVG…）返回 null。
  ///
  /// 自己解析而不是走解码器的 `startDecode`：解码器读头时也会按自己的
  /// `maxPixels` 判一次，炸弹图直接在那一层返回 null，等于「读不出尺寸 →
  /// 放行」，正好把最该拦的图漏过去。
  static ({int width, int height})? peekSize(Uint8List bytes) {
    if (bytes.length < 12) return null;
    final bd = ByteData.sublistView(bytes);
    // PNG: 8 字节魔数 + IHDR 长度/类型，宽高在 16..23（大端）。
    if (bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47) {
      if (bytes.length < 24) return null;
      return (width: bd.getUint32(16), height: bd.getUint32(20));
    }
    // GIF: 'GIF8' + 宽高（小端，6..9）。
    if (bytes[0] == 0x47 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x38) {
      if (bytes.length < 10) return null;
      return (width: bd.getUint16(6, Endian.little), height: bd.getUint16(8, Endian.little));
    }
    // BMP: 'BM' + DIB 头里的宽高（18..25，小端，高度可为负）。
    if (bytes[0] == 0x42 && bytes[1] == 0x4D) {
      if (bytes.length < 26) return null;
      final w = bd.getInt32(18, Endian.little).abs();
      final h = bd.getInt32(22, Endian.little).abs();
      return (width: w, height: h);
    }
    // JPEG: 扫段找 SOFn（长度、宽高都在段内，大端）。
    if (bytes[0] == 0xFF && bytes[1] == 0xD8) return _jpegSize(bytes);
    // WebP: RIFF....WEBP，VP8X / VP8 / VP8L 三种头。
    if (bytes.length >= 30 &&
        bytes[0] == 0x52 && bytes[1] == 0x49 && bytes[2] == 0x46 && bytes[3] == 0x46 &&
        bytes[8] == 0x57 && bytes[9] == 0x45 && bytes[10] == 0x42 && bytes[11] == 0x50) {
      return _webpSize(bytes, bd);
    }
    // 其它格式（TIFF/PSD/EXR…）借解码器读头；HEIF/AVIF/SVG 认不出就放行。
    final decoder = pimg.findDecoderForData(bytes);
    if (decoder == null) return null;
    try {
      final info = decoder.startDecode(bytes);
      if (info == null || info.width <= 0 || info.height <= 0) return null;
      return (width: info.width, height: info.height);
    } catch (_) {
      return null;
    }
  }

  static ({int width, int height})? _jpegSize(Uint8List bytes) {
    var i = 2;
    while (i + 9 < bytes.length) {
      if (bytes[i] != 0xFF) {
        i++;
        continue;
      }
      final marker = bytes[i + 1];
      // 填充字节 / 无长度的独立标记
      if (marker == 0xFF) {
        i++;
        continue;
      }
      if (marker == 0xD8 || marker == 0xD9) {
        i += 2;
        continue;
      }
      final length = (bytes[i + 2] << 8) | bytes[i + 3];
      if (length < 2) return null;
      // SOF0..SOF15，排除 DHT(C4)/JPG(C8)/DAC(CC)
      final isSof = marker >= 0xC0 && marker <= 0xCF &&
          marker != 0xC4 && marker != 0xC8 && marker != 0xCC;
      if (isSof) {
        if (i + 8 >= bytes.length) return null;
        final h = (bytes[i + 5] << 8) | bytes[i + 6];
        final w = (bytes[i + 7] << 8) | bytes[i + 8];
        if (w <= 0 || h <= 0) return null;
        return (width: w, height: h);
      }
      i += 2 + length;
    }
    return null;
  }

  static ({int width, int height})? _webpSize(Uint8List bytes, ByteData bd) {
    final chunk = String.fromCharCodes(bytes.sublist(12, 16));
    if (chunk == 'VP8X' && bytes.length >= 30) {
      final w = (bytes[24] | (bytes[25] << 8) | (bytes[26] << 16)) + 1;
      final h = (bytes[27] | (bytes[28] << 8) | (bytes[29] << 16)) + 1;
      return (width: w, height: h);
    }
    if (chunk == 'VP8L' && bytes.length >= 25) {
      final b = bytes.sublist(21, 25);
      final w = 1 + (((b[1] & 0x3F) << 8) | b[0]);
      final h = 1 + (((b[3] & 0x0F) << 10) | (b[2] << 2) | ((b[1] & 0xC0) >> 6));
      return (width: w, height: h);
    }
    if (chunk == 'VP8 ' && bytes.length >= 30) {
      final w = bd.getUint16(26, Endian.little) & 0x3FFF;
      final h = bd.getUint16(28, Endian.little) & 0x3FFF;
      if (w > 0 && h > 0) return (width: w, height: h);
    }
    return null;
  }

  /// 压缩炸弹判定：文件头声明的像素数超过 [maxPixels]。
  ///
  /// 读不出尺寸（HEIF/SVG 等）时返回 false——交给平台解码器，它们自己有尺寸
  /// 上限，不会因为少数格式就把整类图屏蔽掉。
  static bool isOversized(Uint8List bytes) {
    final size = peekSize(bytes);
    if (size == null) return false;
    return size.width * size.height > maxPixels;
  }

  /// 跑解密规则；任何异常、空结果、结果不是图片都回退 [bytes]。
  static Future<Uint8List> decode({
    required LegadoBookSource source,
    required Uint8List bytes,
    required String src,
    bool isCover = false,
    Map<String, dynamic> book = const {},
  }) async {
    final rule =
        (isCover ? source.coverDecodeJs : source.ruleContent?.imageDecode ?? '')
            .trim();
    final originalIsImage = isImageBytes(bytes);
    if (rule.isEmpty) return bytes;
    // data URL 且已经是成品图片：部分源会在规则里先解密再 base64 内联，
    // 这种字节再解一次必然坏图。
    if (src.toLowerCase().startsWith('data:') && originalIsImage) return bytes;

    final engine = LegadoBookService.instance.jsEngine;
    final ctx = LegadoJsContext(source: source, baseUrl: src, book: book);
    final raw = await engine.evalImageRule(
      rule,
      input: bytes,
      src: src,
      ctx: ctx,
      // Legado 里 coverDecodeJs 的 result 是 InputStream（图片流），
      // 书源会 `result.read(buf)` 分块读；imageDecode 才是 byte[]。
      asStream: isCover,
    );
    final decoded = decodeBytesValue(raw);
    if (decoded == null || decoded.isEmpty) {
      if (originalIsImage) return bytes;
      // 规则没给结果、原图也不是图片：交给上层的破图兜底（与回退等价）。
      return bytes;
    }
    if (isImageBytes(decoded)) return decoded;
    if (originalIsImage) return bytes;
    // 双方都不是图片头：多半是像素级加密（无文件头），仍交出去让解码器试。
    return decoded;
  }

  /// 把 JS 返回值还原成字节：数字数组、latin1 承载的字节串、base64 串。
  static Uint8List? decodeBytesValue(dynamic value) {
    if (value == null) return null;
    if (value is Uint8List) return value;
    if (value is List) {
      final out = Uint8List(value.length);
      for (var i = 0; i < value.length; i++) {
        final item = value[i];
        final n = item is num ? item.toInt() : int.tryParse('$item') ?? 0;
        out[i] = n & 0xff;
      }
      return out;
    }
    final text = value.toString();
    if (text.isEmpty) return null;
    final asLatin1 = Uint8List.fromList([
      for (final unit in text.codeUnits) unit & 0xff,
    ]);
    if (isImageBytes(asLatin1)) return asLatin1;
    // 规则直接 `java.base64Encode(decrypted)` 时返回的是 base64 文本。
    if (RegExp(r'^[A-Za-z0-9+/=\s]+$').hasMatch(text)) {
      final cleaned = text.replaceAll(RegExp(r'\s+'), '');
      try {
        final decoded = base64Decode(
          cleaned.padRight((cleaned.length + 3) ~/ 4 * 4, '='),
        );
        if (decoded.isNotEmpty) return decoded;
      } catch (_) {}
    }
    return asLatin1;
  }

  /// 供规则里 `java.createSymmetricCrypto` 的等价 Dart 实现（测试/离线解密用）。
  static Uint8List decryptAesEcb({
    required Uint8List key,
    required Uint8List data,
  }) {
    final cipher = pc.ECBBlockCipher(pc.AESEngine());
    cipher.init(false, pc.KeyParameter(key));
    final out = Uint8List(data.length);
    for (var offset = 0; offset < data.length; offset += 16) {
      cipher.processBlock(data, offset, out, offset);
    }
    return out;
  }
}
