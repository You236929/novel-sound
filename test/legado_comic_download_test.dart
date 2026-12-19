import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:fqapp/models/chapter_media.dart';
import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/services/legado_source_store.dart';
import 'package:fqapp/services/comic_download_store.dart';
import 'package:fqapp/services/comic_downloads.dart';
import 'package:fqapp/services/legado_comic_images.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 书源漫画的下载取图不能走后端：后端不认识 `legado:` 的 id，只会回
/// `full chapter content missing`。这些用例锁住「路由到书源」这条链。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final item = MediaItem(
    id: 'legado:abc:def',
    title: '书源漫画',
    cover: '',
    author: '',
    badge: '书源',
    ep: '',
    kind: 'manga',
    source: 'legado_sha',
  );

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('书源条目交给 LegadoComicImages，后端条目不拦', () {
    expect(LegadoComicImages.handles(item), isTrue);
    expect(
      LegadoComicImages.handles(
        MediaItem(
          id: '12345',
          title: '普通漫画',
          cover: '',
          author: '',
          badge: '',
          ep: '',
          kind: 'manga',
          source: 'fanqie',
        ),
      ),
      isFalse,
    );
  });

  test('下载队列遇到书源章节走书源，报错不再是后端文案', () async {
    final root = await Directory.systemTemp.createTemp('legado-comic-');
    final downloads = ComicDownloads(
      store: ComicDownloadStore(directoryResolver: () async => root),
    );
    try {
      await downloads.enqueue(item, [
        Chapter(itemId: 'chapter-hash', title: '第 1 话', volumeName: ''),
      ]);
      final stopwatch = Stopwatch()..start();
      while (downloads.value.single.status.name != 'failed') {
        if (stopwatch.elapsed > const Duration(seconds: 5)) {
          throw StateError('等待下载失败超时：${downloads.value.single.status}');
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      // 没有书记忆（测试环境没存过书），应当是「请从书源打开」这类可读提示；
      // 关键是不能出现后端的 full chapter content missing。
      expect(downloads.value.single.error, contains('书源'));
      expect(downloads.value.single.error, isNot(contains('full chapter content')));
      expect(
        downloads.value.single.error,
        isNot(contains('full chapter content')),
      );
    } finally {
      await downloads.clearAllAndWait();
      if (await root.exists()) await root.delete(recursive: true);
    }
  });

  test('加密书源的图片先解密再落盘（缓存里不能是密文）', () async {
    // 1×1 透明 PNG
    final png = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==',
    );
    const key = 0x55;
    final encrypted = Uint8List.fromList([for (final b in png) b ^ key]);
    const rule = r'''(function () {
  var s = String(result);
  var out = "";
  for (var i = 0; i < s.length; i++) {
    out += String.fromCharCode(s.charCodeAt(i) ^ 0x55);
  }
  return out;
})()''';

    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    await LegadoSourceStore.instance.init();
    final source = LegadoBookSource.tryFromJson({
      'bookSourceUrl': 'https://enc.example.com',
      'bookSourceName': '加密漫画源',
      'bookSourceType': 2,
      'ruleContent': {'content': 'img', 'imageDecode': rule},
    })!;
    await LegadoSourceStore.instance.upsertAll([source]);

    final root = await Directory.systemTemp.createTemp('legado-comic-enc-');
    final downloads = ComicDownloads(
      store: ComicDownloadStore(directoryResolver: () async => root),
      imageLoader: (media, chapter, request) async => [
        ComicImage(
          url: 'https://enc.example.com/1.png',
          decodeJs: rule,
          sourceUrl: source.bookSourceUrl,
        ),
      ],
      clientFactory: () => MockClient(
        (request) async => http.Response.bytes(encrypted, 200),
      ),
    );
    try {
      await downloads.enqueue(item, [
        Chapter(itemId: 'chapter-enc', title: '第 1 话', volumeName: ''),
      ]);
      final stopwatch = Stopwatch()..start();
      while (downloads.value.single.status.name != 'completed') {
        if (downloads.value.single.status.name == 'failed') {
          fail('下载失败：${downloads.value.single.error}');
        }
        if (stopwatch.elapsed > const Duration(seconds: 10)) {
          throw StateError('等待下载完成超时：${downloads.value.single.status}');
        }
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final pages = await downloads.store.chapter(item, 'chapter-enc');
      expect(pages.images, hasLength(1));
      final cached = await File(pages.images.single.localPath!).readAsBytes();
      expect(cached, png, reason: '落盘必须是解密后的图片字节');
    } finally {
      await downloads.clearAllAndWait();
      if (await root.exists()) await root.delete(recursive: true);
    }
  });
}