import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_image_decode.dart';
import 'package:fqapp/services/legado_js_graphics.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 「拼图」类漫画书源的 `imageDecode`：用 Rhino 的 `JavaImporter` +
/// `Packages.android.graphics`（BitmapFactory / Bitmap / Canvas / Rect）
/// 把服务器打乱的长图分块重排回来。
///
/// 这里直接用真实书源的规则文本跑一遍，锁住整条链路：JS 侧构造位图 →
/// Dart 侧按矩形搬运像素 → 编码回字节。
const _scrambleRule = r'''
var javaImport = new JavaImporter();
javaImport.importPackage(
    Packages.android.graphics
    , Packages.cn.hutool.core.io
    , Packages.java.io
);
with (javaImport) {
    function decodeImg(bytes, num) {
        if(num <2) return bytes;
        var image = BitmapFactory.decodeByteArray(bytes, 0, bytes.length);
        var height = image.getHeight();
        var width = image.getWidth();
        var y = Math.floor(height / num);
        var remainder = height % num;

        var newImg = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888);
        var canvas = new Canvas(newImg);

        for (var x = 0; x < num; x++) {
            var copyH = Math.floor(height / num)
            var py = copyH * (x)
            var y = height - (copyH * (x + 1)) - remainder
            if (x == 0) {
                copyH += remainder
            } else {
                py += remainder
            }
            var src = Rect(0, y, width, y + copyH)
            var dst = Rect(0, py, width, py + copyH)
            canvas.drawBitmap(image, src, dst, null)
        }
        var newbit = new ByteArrayOutputStream();
        newImg.compress(Bitmap.CompressFormat.WEBP, 100, newbit);
        return newbit.toByteArray();
    }
}

function getRows(url) {
    var txt = String(decodeURIComponent(url))
    var m = txt.match(/photos\/(\d+)\/(\d+)/);
    var bookId = parseInt(m[1])
    var imgId = m[2]
    if (txt.indexOf("gif") != -1 || bookId < 220980) {
        return 1
    }
    var md5 = java.md5Encode(("" + bookId + imgId));
    var ascii = md5.substr(-1).charCodeAt(0);
    var num = 10;
    if (bookId > 421925) {
        num = (ascii % 8 + 1) * 2;
    } else if (bookId >= 268850) {
        num = (ascii % 10 + 1) * 2;
    } else {
        num = 10;
    }
    return num
}

num = getRows(src);
result = decodeImg(result, num)
''';

LegadoBookSource _source(String imageDecode) => LegadoBookSource.tryFromJson({
  'bookSourceUrl': 'https://jm.example.com',
  'bookSourceName': '拼图漫画测试源',
  'bookSourceType': 2,
  'ruleContent': {'content': 'img', 'imageDecode': imageDecode},
})!;

/// 每行一个颜色的竖条图：行被搬动后能一眼看出来。
img.Image _stripes(int width, int height) {
  final image = img.Image(width: width, height: height, numChannels: 4);
  for (var y = 0; y < height; y++) {
    final color = img.ColorRgba8(y * 8, 255 - y * 3, (y * 29) % 255, 255);
    for (var x = 0; x < width; x++) {
      image.setPixel(x, y, color);
    }
  }
  return image;
}

/// 规则里的分块数：`(md5(bookId + imgId) 末位 ascii % 8 + 1) * 2`。
int _segments(int bookId, String imgId) {
  final hex = md5.convert(utf8.encode('$bookId$imgId')).toString();
  final ascii = hex.substring(hex.length - 1).codeUnitAt(0);
  return (ascii % 8 + 1) * 2;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    await LegadoSourceStore.instance.init();
  });

  group('LegadoJsGraphics', () {
    test('解码 → 建空白图 → 按矩形搬运 → 编码', () {
      final graphics = LegadoJsGraphics();
      final source = _stripes(3, 4);
      final id = graphics.decode(Uint8List.fromList(img.encodePng(source)));
      expect(id, isNotEmpty);
      expect(graphics.size(id), '3,4');

      final target = graphics.create(3, 4);
      // 把源图上下两半对调。
      expect(
        graphics.drawBitmap(
          canvasId: target,
          sourceId: id,
          sourceRect: [0, 2, 3, 4],
          destRect: [0, 0, 3, 2],
        ),
        isTrue,
      );
      expect(
        graphics.drawBitmap(
          canvasId: target,
          sourceId: id,
          sourceRect: [0, 0, 3, 2],
          destRect: [0, 2, 3, 4],
        ),
        isTrue,
      );
      final out = graphics.compress(target);
      expect(out, isNotNull);
      final decoded = img.decodeImage(out!)!;
      expect(decoded.width, 3);
      expect(decoded.height, 4);
      final original = img.decodeImage(img.encodePng(source))!;
      expect(
        decoded.getPixel(0, 0).r,
        original.getPixel(0, 2).r,
        reason: '第 0 行应当来自原图第 2 行',
      );
    });
  });

  test('拼图解密：分块重排后行序反转（同一规则跑两次回到原图）', () async {
    final source = _source(_scrambleRule);
    const bookId = 500000;
    const imgId = '999';
    final num = _segments(bookId, imgId);
    // 高度取分块数的整数倍，保证每块等长、反转可逆。
    final height = num * 3;
    final original = _stripes(4, height);
    final bytes = Uint8List.fromList(img.encodePng(original));

    final once = await LegadoImageDecode.decode(
      source: source,
      bytes: bytes,
      src: 'https://cdn.example.com/photos/$bookId/$imgId.jpg',
    );
    expect(LegadoImageDecode.isImageBytes(once), isTrue);
    final first = img.decodeImage(once)!;
    expect(first.width, 4);
    expect(first.height, height);

    final twice = await LegadoImageDecode.decode(
      source: source,
      bytes: Uint8List.fromList(once),
      src: 'https://cdn.example.com/photos/$bookId/$imgId.jpg',
    );
    final restored = img.decodeImage(twice)!;
    expect(restored.height, height);
    final chunk = height ~/ num;
    for (var index = 0; index < num; index++) {
      final y = index * chunk;
      expect(
        restored.getPixel(0, y).r,
        original.getPixel(0, y).r,
        reason: '第 $index 块的行序应当还原',
      );
    }
  });

  test('bookId 小于 220980 时不切块，原样返回', () async {
    final source = _source(_scrambleRule);
    final original = _stripes(2, 6);
    final bytes = Uint8List.fromList(img.encodePng(original));
    final out = await LegadoImageDecode.decode(
      source: source,
      bytes: bytes,
      src: 'https://cdn.example.com/photos/1234/567.jpg',
    );
    expect(out, bytes);
  });

  test('超大 createBitmap 直接失败，不申请 GB 级内存', () {
    final graphics = LegadoJsGraphics();
    // 脚本算错一位给到 20000×40000 时曾经会要 3.2GB → 进程 OOM 闪退。
    expect(graphics.create(20000, 40000), isEmpty);
    expect(graphics.create(20000, 2000), isEmpty);
    expect(graphics.create(0, 10), isEmpty);
    expect(graphics.create(-1, 10), isEmpty);
    // 正常尺寸仍可用。
    expect(graphics.create(1080, 1920), isNotEmpty);
  });
}
