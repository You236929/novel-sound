import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_image_decode.dart';
import 'package:fqapp/services/legado_js_asyncify.dart';
import 'package:fqapp/services/legado_js_engine.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 「示例漫画源 · 直连API」的 `ruleContent.imageDecode` 端到端回归。
///
/// 这个源的规则在 jsLib 里写成：
///
/// ```js
/// var P = Packages;                       // 书源自己起的别名
/// var bos = new P.java.io.ByteArrayOutputStream();
/// ```
///
/// 引擎把整段 jsLib 做异步化改写时，`P.java.io.X` 被当成「宿主调用的多余前缀」
/// 剥成了 `java.io.X`；而宿主桥上的 `java` 只挂了 `util`，`java.io` 是
/// undefined → `new undefined()` 抛异常 → 规则 `try{}catch{}` 静默回退原图，
/// 用户看到的就是「这个源的图片没有解密」（图是乱序的）。
///
/// 这里守住三件事：
/// 1. `java.*` 包命名空间和 `Packages.java.*` 等价（Rhino 语义）；
/// 2. 异步化改写不剥陌生接收者（`P.` 保留）；
/// 3. 整条 imageDecode 真的把打乱的竖条还原回原顺序。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;

  late String raw;

  setUpAll(() {
    raw = File(
      'test/fixtures/legado/comic_api_source.json',
    ).readAsStringSync();
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    await LegadoSourceStore.instance.init();
  });

  LegadoBookSource source() => LegadoBookSource.parseJsonText(raw).first;

  test('java 包根：java.io / java.security / java.lang 与 Packages 等价', () async {
    final s = source();
    final engine = LegadoBookService(
      store: LegadoSourceStore.instance,
    ).jsEngine;
    final out = await engine.eval('''
(function () {
  var names = ['io.ByteArrayOutputStream', 'security.MessageDigest', 'lang.Thread'];
  var bad = [];
  for (var i = 0; i < names.length; i++) {
    var p = names[i].split('.');
    var a = java, b = Packages.java;
    for (var j = 0; j < p.length; j++) { a = a[p[j]]; b = b[p[j]]; }
    if (!a || a !== b) bad.push(names[i]);
  }
  var bos = new java.io.ByteArrayOutputStream();
  return bad.join(',') + '|' + (bos ? 'ok' : 'null');
})()
''', LegadoJsContext(source: s, baseUrl: ''));
    expect(out.toString(), '|ok', reason: 'java 包根不完整：$out');
  });

  test('异步化改写不剥陌生接收者的 .java 前缀', () {
    final code = LegadoJsAsyncify.processLibrary('''
var P = Packages;
function f() {
  var bos = new P.java.io.ByteArrayOutputStream();
  var bytes = java.ajax('https://a.test/x');
  return bos;
}
''').code;
    expect(code, contains('new P.java.io.ByteArrayOutputStream()'));
    // 已知别名（`_.java.ajax`）仍然照旧归一。
    final aliased = LegadoJsAsyncify.processLibrary(
      "function g(){ return _.java.ajax('https://a.test/x'); }",
    ).code;
    expect(aliased, contains('java.ajax'));
    expect(aliased, isNot(contains('_.java')));
  });

  test('imageDecode：打乱的竖条被还原成原顺序', () async {
    final s = source();
    final rule = s.ruleContent?.imageDecode ?? '';
    expect(rule, contains('cmImg'), reason: '这个源必须带拼图解密规则');

    final engine = LegadoBookService(
      store: LegadoSourceStore.instance,
    ).jsEngine;
    final ctx = LegadoJsContext(source: s, baseUrl: '');

    // 段数由规则自己算（md5(书号+页码) 决定），别在测试里写死。
    const aid = '300001';
    const pageNo = '1';
    final rawNum = await engine.eval(
      'cmNum("$aid","$pageNo")',
      LegadoJsContext(source: s, baseUrl: ''),
    );
    final bands = rawNum is num ? rawNum.toInt() : 0;
    expect(bands, greaterThan(1));

    const band = 40;
    const w = 200;
    final h = bands * band;

    // 原始图：每段一个亮度，越靠下越亮，方便判断顺序。
    final plain = img.Image(width: w, height: h, numChannels: 4);
    for (var y = 0; y < h; y++) {
      final shade = 10 + (y ~/ band) * 10;
      for (var x = 0; x < w; x++) {
        plain.setPixel(x, y, img.ColorRgba8(shade, shade, shade, 255));
      }
    }

    // 按规则的反向打乱（源 y = h-dy-sh → 目标 dy）。
    final scrambled = img.Image(width: w, height: h, numChannels: 4);
    final copyH = h ~/ bands;
    final rem = h % bands;
    var dy = 0;
    for (var i = 0; i < bands; i++) {
      final sh = i == 0 ? copyH + rem : copyH;
      final sy = h - dy - sh;
      for (var r = 0; r < sh; r++) {
        for (var x = 0; x < w; x++) {
          scrambled.setPixel(x, dy + r, plain.getPixel(x, sy + r));
        }
      }
      dy += sh;
    }

    final input = Uint8List.fromList(img.encodeJpg(scrambled, quality: 95));
    final out = await LegadoImageDecode.decode(
      source: s,
      bytes: input,
      src: 'https://cdn.site2.test/media/photos/$aid/$pageNo.jpg',
    );

    expect(out.length, isNot(input.length), reason: '规则没生效，返回的是原图');
    expect(LegadoImageDecode.isImageBytes(out), isTrue);
    final decoded = img.decodeImage(out);
    expect(decoded, isNotNull);
    expect(decoded!.height, h);

    final shades = <int>[];
    for (var i = 0; i < bands; i++) {
      shades.add(decoded.getPixel(1, i * band + band ~/ 2).r.toInt());
    }
    for (var i = 1; i < shades.length; i++) {
      expect(
        shades[i],
        greaterThan(shades[i - 1]),
        reason: '第 $i 段顺序不对：$shades',
      );
    }
    expect(ctx.logs, isEmpty);
  }, timeout: const Timeout(Duration(minutes: 2)));
}