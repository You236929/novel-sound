import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/services/drama_download_store.dart';
import 'package:fqapp/services/drama_downloader.dart';
import 'package:fqapp/services/episode_source_cache.dart';

import 'support/fakes.dart';

/// 本地假 HLS 站点：一个 master → media playlist → 若干分段。
class _FakeHls {
  _FakeHls(this.segments, {this.failOnceStatus});

  final List<List<int>> segments;

  /// 非空时，第二段返回这个状态码 —— 用来断言分段失败会重试。
  int? failOnceStatus;
  bool _failed = false;

  int playlistRequests = 0;
  int segmentRequests = 0;

  late final HttpServer server;

  String get playlistUrl =>
      'http://127.0.0.1:${server.port}/video.m3u8?token=abc';

  List<int> get expected {
    final out = <int>[];
    for (final segment in segments) {
      out.addAll(segment);
    }
    return out;
  }

  Future<void> start() async {
    server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((request) async {
      final path = request.uri.path;
      if (path.contains('broken')) {
        request.response.write('<html>not a playlist</html>');
        await request.response.close();
        return;
      }
      if (path.endsWith('.m3u8')) {
        playlistRequests++;
        final body = StringBuffer()
          ..writeln('#EXTM3U')
          ..writeln('#EXT-X-VERSION:3')
          ..writeln('#EXT-X-TARGETDURATION:4');
        for (final segment in segments) {
          body.writeln('#EXTINF:4.0,');
          body.writeln('seg${segments.indexOf(segment)}.ts');
        }
        body.writeln('#EXT-X-ENDLIST');
        request.response.headers.contentType = ContentType.parse(
          'application/vnd.apple.mpegurl; charset=utf-8',
        );
        request.response.write(body.toString());
        await request.response.close();
        return;
      }
      segmentRequests++;
      if (failOnceStatus != null && !_failed && path.contains('seg1')) {
        _failed = true;
        request.response.statusCode = failOnceStatus!;
        await request.response.close();
        return;
      }
      final match = RegExp(r'seg(\d+)\.ts').firstMatch(path);
      final index = int.tryParse(match?.group(1) ?? '') ?? 0;
      final body = index < segments.length ? segments[index] : const <int>[];
      request.response.headers.contentType = ContentType.binary;
      request.response.add(body);
      await request.response.close();
    });
  }

  Future<void> stop() => server.close(force: true);
}

void main() {
  late MemoryDramaDownloadStore store;
  late Directory videoDir;

  setUp(() async {
    videoDir = await Directory.systemTemp.createTemp('fqapp-hls-dl-');
    store = MemoryDramaDownloadStore(videoDirectory: videoDir);
  });

  tearDown(() async {
    try {
      await videoDir.delete(recursive: true);
    } catch (_) {}
  });

  DramaDownloader buildDownloader(
    Future<EpisodeSource> Function(Chapter episode) resolve,
  ) => DramaDownloader(store: store, resolve: resolve, concurrency: 1);

  CachedDrama drama(int count) => CachedDrama(
    id: 'series1',
    title: '测试剧',
    cover: '',
    episodes: [
      for (var i = 0; i < count; i++)
        Chapter(itemId: 'ep$i', title: '第${i + 1}集', volumeName: ''),
    ],
  );

  Future<void> settle(DramaDownloader downloader) async {
    final end = DateTime.now().add(const Duration(seconds: 15));
    while (DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final tasks = downloader.value;
      final settled = tasks.every(
        (task) =>
            task.status == DramaDownloadStatus.completed ||
            task.status == DramaDownloadStatus.failed ||
            task.status == DramaDownloadStatus.paused,
      );
      if (tasks.isNotEmpty && settled) return;
    }
    fail('下载队列没有在时限内收敛: ${downloader.value}');
  }

  test('m3u8 按分段顺序拼接成一个可离线播放的文件', () async {
    final hls = _FakeHls([
      List<int>.generate(64, (i) => i),
      List<int>.generate(48, (i) => 200 - i),
      List<int>.generate(32, (i) => i * 3),
    ]);
    await hls.start();
    addTearDown(hls.stop);

    final downloader = buildDownloader(
      (episode) async => EpisodeSource(hls.playlistUrl, 'hls1', const []),
    );
    await downloader.enqueue(drama: drama(1), episodes: drama(1).episodes);
    await settle(downloader);

    expect(downloader.value.single.status, DramaDownloadStatus.completed);
    expect(hls.playlistRequests, 1);
    expect(hls.segmentRequests, 3);

    final record = await store.episode('ep0');
    expect(record, isNotNull);
    expect(record!.bytes, hls.expected.length);
    expect(record.keyHex, 'hls1');
    final saved = File(record.filePath);
    expect(saved.existsSync(), isTrue);
    expect(saved.readAsBytesSync(), hls.expected);
    expect(await store.isDownloaded('ep0'), isTrue);
  });

  test('分段请求失败会重试，最终仍能拼出完整文件', () async {
    final hls = _FakeHls([
      List<int>.filled(16, 7),
      List<int>.filled(16, 8),
    ], failOnceStatus: HttpStatus.serviceUnavailable);
    await hls.start();
    addTearDown(hls.stop);

    final downloader = buildDownloader(
      (episode) async => EpisodeSource(hls.playlistUrl, 'hls2', const []),
    );
    await downloader.enqueue(drama: drama(1), episodes: drama(1).episodes);
    await settle(downloader);

    expect(downloader.value.single.status, DramaDownloadStatus.completed);
    final record = await store.episode('ep0');
    expect(File(record!.filePath).readAsBytesSync(), hls.expected);
  });

  test('播放列表解析失败时任务标记失败，不会留下半成品记录', () async {
    final hls = _FakeHls(const []);
    await hls.start();
    addTearDown(hls.stop);

    final downloader = buildDownloader(
      (episode) async => EpisodeSource(
        // 地址以 .m3u8 结尾但返回的不是播放列表。
        hls.playlistUrl.replaceFirst('video.m3u8', 'broken.m3u8'),
        'hls3',
        const [],
      ),
    );
    await downloader.enqueue(drama: drama(1), episodes: drama(1).episodes);
    await settle(downloader);

    expect(downloader.value.single.status, DramaDownloadStatus.failed);
    expect(await store.isDownloaded('ep0'), isFalse);
  });
}