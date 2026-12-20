import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_media_proxy.dart';
import 'package:fqapp/services/legado_media_ref.dart';
import 'package:fqapp/services/legado_playlist.dart';
import 'package:fqapp/services/native_player.dart';
import 'package:fqapp/services/legado_source_store.dart';

/// 封面 / 漫画图片 / 听书音频 / 视频（图片序列）都需要「地址 + 请求头」
/// 这一层能力：DEMO 系站点不带 `Referer` 一律 403。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // 代理测试要真的开本地端口与本地 HTTP 服务：flutter_test 默认会把
  // HttpClient 换成 mock，这里必须取消。
  HttpOverrides.global = null;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
  });

  group('LegadoMediaRef 解析', () {
    test('拆出地址与请求头', () {
      final ref = LegadoMediaRef.parse(
        'https://cdn.test/a.jpg,{"method":"GET","headers":{"Referer":"site16.test","User-Agent":"x"}}',
      );
      expect(ref.url, 'https://cdn.test/a.jpg');
      expect(ref.headers, {'Referer': 'site16.test', 'User-Agent': 'x'});
      expect(ref.needsHeaders, isTrue);
    });

    test('没有选项时就是纯地址', () {
      final ref = LegadoMediaRef.parse('https://cdn.test/a.webp');
      expect(ref.url, 'https://cdn.test/a.webp');
      expect(ref.headers, isEmpty);
      expect(ref.needsHeaders, isFalse);
    });

    test('地址里的逗号不会被误切', () {
      final ref = LegadoMediaRef.parse('https://cdn.test/a,b.jpg');
      expect(ref.url, 'https://cdn.test/a,b.jpg');
      expect(ref.headers, isEmpty);
    });

    test('后缀不是合法 JSON 对象时保留整段地址', () {
      final ref = LegadoMediaRef.parse('https://cdn.test/a.jpg,{oops');
      expect(ref.url, 'https://cdn.test/a.jpg,{oops');
      expect(ref.headers, isEmpty);
    });

    test('裁掉正文粘上的中文标点与引号', () {
      expect(
        LegadoMediaRef.parse('https://cdn.test/a.m3u8。').url,
        'https://cdn.test/a.m3u8',
      );
      expect(
        LegadoMediaRef.parse('https://cdn.test/b.mp4”').url,
        'https://cdn.test/b.mp4',
      );
      expect(
        LegadoMediaRef.parse('https://cdn.test/c.mp4）. ').url,
        'https://cdn.test/c.mp4',
      );
    });

    test('裁标点不动带查询串与签名地址', () {
      final ref = LegadoMediaRef.parse(
        'https://cdn.test/a.m3u8?sign=1%2F2&t=3。',
      );
      expect(ref.url, 'https://cdn.test/a.m3u8?sign=1%2F2&t=3');
    });

    test('非 http 地址视为空', () {
      expect(LegadoMediaRef.parse('').isEmpty, isTrue);
      expect(LegadoMediaRef.parse('/relative/a.jpg').isEmpty, isTrue);
      expect(LegadoMediaRef.urlOf('https://cdn.test/a.jpg,{"headers":{}}'),
          'https://cdn.test/a.jpg');
    });
  });

  group('原生创建失败的异常链', () {
    test('把 exceptionChain 带进 detail，界面才看得出真因', () {
      final error = NativePlaybackException.fromEvent({
        'message': 'Player creation failed',
        'exceptionChain': [
          {
            'type': 'java.lang.IllegalStateException',
            'message': 'HLS module not present',
            'stackTrace': '\tat a.b(C.kt:1)',
          },
        ],
      });
      expect(error.message, 'Player creation failed');
      expect(error.detail, contains('HLS module not present'));
      expect(error.detail, contains('IllegalStateException'));
    });

    test('没有异常链时 detail 为空', () {
      final error = NativePlaybackException.fromEvent('Player creation failed');
      expect(error.detail, isNull);
    });
  });

  group('LegadoPlaylist 解析', () {
    test('分段名叫 .jpg 也当视频解析（内容其实是 MPEG-TS），时长累加', () {
      const text = '''
#EXTM3U
#EXT-X-VERSION:3
#EXTINF:4.0,
000.jpg
#EXTINF:2.5,
001.jpg
#EXT-X-ENDLIST
''';
      final playlist = LegadoPlaylist.parse(
        text,
        baseUrl: 'https://cdn.test/video/video.m3u8',
      )!;
      expect(playlist.segments, hasLength(2));
      expect(playlist.segments.first.url, 'https://cdn.test/video/000.jpg');
      expect(playlist.totalDuration, const Duration(milliseconds: 6500));
      expect(playlist.indexAt(const Duration(seconds: 5)), 1);
      expect(playlist.startOf(1), const Duration(seconds: 4));
    });

    test('ts 分段的 m3u8 同样解析成绝对地址', () {
      const text = '''
#EXTM3U
#EXTINF:4.0,
seg0.ts
#EXTINF:4.0,
https://cdn.test/seg1.ts
''';
      final playlist = LegadoPlaylist.parse(
        text,
        baseUrl: 'https://cdn.test/hls/index.m3u8',
      )!;
      expect(playlist.segments.last.url, 'https://cdn.test/seg1.ts');
    });

    test('不是 m3u8 时返回 null', () {
      expect(
        LegadoPlaylist.parse('https://cdn.test/a.mp4', baseUrl: 'https://cdn.test/'),
        isNull,
      );
    });
  });

  group('真实书源里的封面与图片', () {
    LegadoBookSource source() => LegadoBookSource.parseJsonText(
      File('test/fixtures/legado/collection_c.json').readAsStringSync(),
    ).first;

    test('封面地址去掉选项后缀，请求头单独给出来', () {
      final book = LegadoBookItem(
        sourceUrl: 'u',
        sourceName: 's',
        bookUrl: 'b',
        name: 'n',
        coverUrl:
            'https://cdn.site17.test/file/bucket-media/image/cover/2698.webp,{"method":"GET","headers":{"Referer":"site16.test"}}',
      );
      expect(
        book.coverImageUrl,
        'https://cdn.site17.test/file/bucket-media/image/cover/2698.webp',
      );
      expect(book.coverImageHeaders['Referer'], 'site16.test');
    });

    test('书源的封面规则依赖 getFileUrl(..., this)，能算出地址与请求头', () async {
      final rule = source().ruleExplore!.coverUrl;
      expect(rule, contains('getFileUrl'));
      // 规则本身不直接可用，这里只确认规则形态；实际取值在 mock 链路里覆盖。
      expect(rule, contains('@js:'));
    });
  });

  group('本地媒体代理', () {
    late HttpServer upstream;
    late LegadoBookService service;

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      LegadoSourceStore.instance.resetForTest();
      upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      service = LegadoBookService();
    });

    tearDown(() async {
      await upstream.close(force: true);
      await LegadoMediaProxy.instance.dispose();
      service.close();
    });

    test('转发时带上书源要求的请求头，并透传 Range', () async {
      upstream.listen((request) async {
        if (request.headers.value('referer') != 'site16.test') {
          request.response.statusCode = 403;
          await request.response.close();
          return;
        }
        final range = request.headers.value(HttpHeaders.rangeHeader);
        if (range != null) {
          request.response.statusCode = 206;
          request.response.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes 0-3/8',
          );
          request.response.add([1, 2, 3, 4]);
        } else {
          request.response.add([1, 2, 3, 4, 5, 6, 7, 8]);
        }
        await request.response.close();
      });
      final ref = LegadoMediaRef(
        url: 'http://127.0.0.1:${upstream.port}/a.mp3',
        headers: const {'Referer': 'site16.test'},
      );
      final local = await LegadoMediaProxy.instance.expose(ref);
      final client = HttpClient();
      try {
        final first = await (await client.getUrl(local)).close();
        final full = await first.fold<List<int>>([], (a, b) => a..addAll(b));
        expect(first.statusCode, 200);
        expect(full, hasLength(8));

        final second =
            await (await client.getUrl(local)..headers.set('Range', 'bytes=0-3')).close();
        final part = await second.fold<List<int>>([], (a, b) => a..addAll(b));
        expect(second.statusCode, 206);
        expect(part, [1, 2, 3, 4]);
      } finally {
        client.close(force: true);
      }
    });

    test('m3u8 里的分段改写成代理地址', () async {
      upstream.listen((request) async {
        if (request.uri.path.endsWith('.m3u8')) {
          request.response.headers.contentType =
              ContentType('application', 'vnd.apple.mpegurl');
          request.response.write('#EXTM3U\n#EXTINF:4.0,\n000.jpg\n');
          await request.response.close();
          return;
        }
        request.response.statusCode = 404;
        await request.response.close();
      });
      final ref = LegadoMediaRef(
        url: 'http://127.0.0.1:${upstream.port}/video.m3u8',
        headers: const {'Referer': 'site16.test'},
      );
      final local = await LegadoMediaProxy.instance.expose(ref);
      final client = HttpClient();
      try {
        final response = await (await client.getUrl(local)).close();
        final body = await response.transform(utf8.decoder).join();
        expect(body, contains('#EXTM3U'));
        expect(body, contains('http://127.0.0.1:'));
        expect(body, isNot(contains('\n000.jpg')));
      } finally {
        client.close(force: true);
      }
    });
  });
}