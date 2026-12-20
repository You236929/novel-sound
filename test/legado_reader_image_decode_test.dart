import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/widgets/legado/legado_image_provider.dart';

/// 1×1 透明 PNG。
final Uint8List _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
);

Uint8List _xor(Uint8List input, int key) =>
    Uint8List.fromList([for (final b in input) b ^ key]);

class _FakeHttp extends LegadoHttpClient {
  _FakeHttp(this.bytes) : super(store: LegadoSourceStore.instance);

  final Uint8List bytes;
  final List<String> requested = [];

  @override
  Future<LegadoHttpResponse> send(
    LegadoRequestSpec spec, {
    LegadoBookSource? source,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    requested.add(spec.url);
    return LegadoHttpResponse(
      url: spec.url,
      statusCode: 200,
      body: '',
      bodyBytes: bytes,
      headers: const {},
    );
  }
}

const _sourceUrl = 'https://img.example.com##decode';

LegadoBookSource _source(String imageDecode) =>
    LegadoBookSource.tryFromJson(<String, dynamic>{
      'bookSourceUrl': _sourceUrl,
      'bookSourceName': '图片解密测试源',
      'bookSourceType': 2,
      'searchUrl': '/s?k={{key}}',
      'ruleSearch': {'bookList': 'div', 'name': 'a', 'bookUrl': 'a@href'},
      'ruleContent': {'content': 'div#content', 'imageDecode': imageDecode},
    })!;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    await LegadoSourceStore.instance.init();
    LegadoImageProvider.debugHttpClient = null;
    LegadoImageProvider.clearCache();
  });

  tearDown(() => LegadoImageProvider.debugHttpClient = null);

  test('正文插图走 LegadoImageProvider 时按 imageDecode 解密', () async {
    // 源规则取反一次：字节异或 0x5A 后还能还原成 PNG。
    await LegadoSourceStore.instance.upsertAll([_source(r'''
      (function () {
        var s = String(result);
        var out = "";
        for (var i = 0; i < s.length; i++) {
          out += String.fromCharCode(s.charCodeAt(i) ^ 0x5A);
        }
        return out;
      })()
    ''')]);
    final encrypted = _xor(_png, 0x5A);
    final http = _FakeHttp(encrypted);
    LegadoImageProvider.debugHttpClient = http;

    final bytes = await LegadoImageProvider.fetchBytes(
      url: 'https://cdn.example.com/a.png',
      headers: const {'Referer': 'https://img.example.com/'},
      sourceUrl: _sourceUrl,
    );

    expect(http.requested, ['https://cdn.example.com/a.png']);
    expect(bytes, _png);
  });

  test('源没有 imageDecode 时原样返回，不做多余处理', () async {
    await LegadoSourceStore.instance.upsertAll([_source('')]);
    final http = _FakeHttp(_png);
    LegadoImageProvider.debugHttpClient = http;

    final bytes = await LegadoImageProvider.fetchBytes(
      url: 'https://cdn.example.com/a.png',
      sourceUrl: _sourceUrl,
    );

    expect(bytes, _png);
  });

  test('解密规则坏掉时回退原图（不打绿）', () async {
    await LegadoSourceStore.instance.upsertAll([_source('throw new Error("boom")')]);
    final http = _FakeHttp(_png);
    LegadoImageProvider.debugHttpClient = http;

    final bytes = await LegadoImageProvider.fetchBytes(
      url: 'https://cdn.example.com/a.png',
      sourceUrl: _sourceUrl,
    );

    expect(bytes, _png);
  });
}
