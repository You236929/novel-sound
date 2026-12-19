import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

import 'package:fqapp/services/legado_image_decode.dart';

/// 压缩炸弹防护：只读文件头判尺寸，不能让解码器照着上亿像素去分配内存。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  int crc32(List<int> data) {
    var crc = 0xFFFFFFFF;
    for (final b in data) {
      crc ^= b;
      for (var i = 0; i < 8; i++) {
        crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1;
      }
    }
    return crc ^ 0xFFFFFFFF;
  }

  /// 拿一张 8×8 的真 PNG，把 IHDR 的宽高改成任意值并重算 CRC。
  Uint8List pngBomb(int width, int height) {
    final bytes = Uint8List.fromList(
      img.encodePng(img.Image(width: 8, height: 8)),
    );
    final bd = ByteData.sublistView(bytes);
    bd.setUint32(16, width);
    bd.setUint32(20, height);
    bd.setUint32(29, crc32(bytes.sublist(12, 29)));
    return bytes;
  }

  test('正常 PNG 能读出尺寸且不判超限', () {
    final bytes = Uint8List.fromList(
      img.encodePng(img.Image(width: 1200, height: 1800)),
    );
    final size = LegadoImageDecode.peekSize(bytes);
    expect(size, isNotNull);
    expect(size!.width, 1200);
    expect(size.height, 1800);
    expect(LegadoImageDecode.isOversized(bytes), isFalse);
  });

  test('几 KB 的 PNG 头声明 70000×70000 判为超限', () {
    final bytes = pngBomb(70000, 70000);
    expect(bytes.length, lessThan(4000), reason: '真实大小只有几 KB');
    final size = LegadoImageDecode.peekSize(bytes);
    expect(size!.width, 70000);
    expect(LegadoImageDecode.isOversized(bytes), isTrue);
  });

  test('JPEG 从 SOF 段读尺寸', () {
    final bytes = Uint8List.fromList(
      img.encodeJpg(img.Image(width: 640, height: 480)),
    );
    final size = LegadoImageDecode.peekSize(bytes);
    expect(size, isNotNull);
    expect(size!.width, 640);
    expect(size.height, 480);
  });

  test('GIF / BMP 从文件头读尺寸', () {
    final gif = Uint8List.fromList(
      img.encodeGif(img.Image(width: 32, height: 16)),
    );
    expect(LegadoImageDecode.peekSize(gif)?.width, 32);
    expect(LegadoImageDecode.peekSize(gif)?.height, 16);

    final bmp = Uint8List.fromList(
      img.encodeBmp(img.Image(width: 40, height: 24)),
    );
    expect(LegadoImageDecode.peekSize(bmp)?.width, 40);
    expect(LegadoImageDecode.peekSize(bmp)?.height, 24);
  });

  test('随机字节 / 太短的数据当作读不出尺寸', () {
    expect(LegadoImageDecode.peekSize(Uint8List.fromList([1, 2, 3])), isNull);
    expect(
      LegadoImageDecode.peekSize(Uint8List.fromList(List.filled(64, 0x41))),
      isNull,
    );
    expect(
      LegadoImageDecode.isOversized(Uint8List.fromList(List.filled(64, 0x41))),
      isFalse,
    );
  });
}
