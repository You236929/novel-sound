import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'app_log.dart';
import 'legado_media_ref.dart';
import 'legado_playlist.dart';

/// 本地回环代理：给「必须带特定请求头才能播」的书源媒体用。
///
/// 原生播放器（Media3 / AVPlayer）只能拿到一个 URL，没法带 `Referer`，
/// 而这些站的音频、视频一律校验 `Referer`（这类不带就是 403）。
/// 所以这里起一个只监听 `127.0.0.1` 的小服务：播放器请求本地地址，
/// 代理带上书源要求的请求头去取上游，Range 原样透传，m3u8 里的分段
/// 地址也会被改写成代理地址（否则分段同样 403）。
class LegadoMediaProxy {
  LegadoMediaProxy._();

  static final LegadoMediaProxy instance = LegadoMediaProxy._();

  HttpServer? _server;
  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 20);
  final Map<String, LegadoMediaRef> _refs = {};
  bool _starting = false;

  bool get isRunning => _server != null;

  /// 把一个「地址 + 请求头」暴露成本地可播地址。
  Future<Uri> expose(LegadoMediaRef ref) async {
    await _ensureServer();
    final id = _idOf(ref);
    _refs[id] = ref;
    return Uri.parse('http://127.0.0.1:${_server!.port}/m/$id');
  }

  Future<void> dispose() async {
    await _server?.close(force: true);
    _server = null;
    _refs.clear();
  }

  Future<void> _ensureServer() async {
    if (_server != null) return;
    if (_starting) {
      while (_server == null && _starting) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      if (_server != null) return;
    }
    _starting = true;
    try {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.autoCompress = false;
      _server = server;
      unawaited(
        server.forEach(_handle).catchError((Object error) {
          AppLog.w('legado-media-proxy', '代理接受连接失败', error: error);
        }),
      );
    } catch (error) {
      AppLog.w('legado-media-proxy', '本地代理启动失败', error: error);
      rethrow;
    } finally {
      _starting = false;
    }
  }

  String _idOf(LegadoMediaRef ref) {
    final material = [
      ref.url,
      for (final entry in ref.headers.entries) '${entry.key}=${entry.value}',
    ].join('\n');
    return sha1.convert(utf8.encode(material)).toString().substring(0, 24);
  }

  Future<void> _handle(HttpRequest request) async {
    final segments = request.uri.pathSegments;
    final id = segments.isEmpty ? '' : segments.last;
    final ref = _refs[id];
    if (ref == null) {
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
      return;
    }
    final response = request.response;
    try {
      final wanted = Uri.parse(ref.url);
      final upstream = await _client.getUrl(wanted);
      ref.headers.forEach((key, value) {
        try {
          upstream.headers.set(key, value);
        } catch (_) {}
      });
      final range = request.headers.value(HttpHeaders.rangeHeader);
      if (range != null && range.isNotEmpty) {
        upstream.headers.set(HttpHeaders.rangeHeader, range);
      }
      upstream.headers.set(HttpHeaders.acceptEncodingHeader, 'identity');
      final up = await upstream.close();

      final contentTypeText = up.headers.contentType?.toString() ?? '';
      final looksLikePlaylist =
          contentTypeText.contains('mpegurl') ||
          wanted.path.toLowerCase().endsWith('.m3u8');
      if (looksLikePlaylist) {
        final body = await up.transform(utf8.decoder).join();
        final rewritten = await _rewritePlaylist(body, wanted, ref.headers);
        response.statusCode = HttpStatus.ok;
        response.headers.set(
          HttpHeaders.contentTypeHeader,
          'application/vnd.apple.mpegurl',
        );
        response.write(rewritten);
        await response.close();
        return;
      }

      response.statusCode = up.statusCode;
      final length = up.headers.contentLength;
      if (length > 0) {
        response.headers.set(HttpHeaders.contentLengthHeader, length);
      }
      if (contentTypeText.isNotEmpty) {
        response.headers.set(HttpHeaders.contentTypeHeader, contentTypeText);
      }
      for (final name in const [
        HttpHeaders.contentRangeHeader,
        HttpHeaders.acceptRangesHeader,
        HttpHeaders.lastModifiedHeader,
        HttpHeaders.etagHeader,
      ]) {
        final value = up.headers.value(name);
        if (value != null) response.headers.set(name, value);
      }
      if (request.method == 'HEAD') {
        await up.drain<void>().catchError((Object _) {});
        await response.close();
        return;
      }
      await response.addStream(up);
      await response.close();
    } catch (error) {
      AppLog.w('legado-media-proxy', '代理转发失败', error: error);
      try {
        response.statusCode = HttpStatus.badGateway;
        await response.close();
      } catch (_) {}
    }
  }

  /// m3u8 里的分段地址可能是相对路径，而且每个分段同样要带请求头，
  /// 因此逐行换成代理地址。
  Future<String> _rewritePlaylist(
    String body,
    Uri playlistUrl,
    Map<String, String> headers,
  ) async {
    final playlist = LegadoPlaylist.parse(
      body,
      baseUrl: playlistUrl.toString(),
    );
    if (playlist == null) return body;
    final mapping = <String, String>{};
    for (final segment in playlist.segments) {
      if (mapping.containsKey(segment.url)) continue;
      final ref = LegadoMediaRef(url: segment.url, headers: headers);
      mapping[segment.url] = (await expose(ref)).toString();
    }
    final buffer = StringBuffer();
    for (final raw in body.split('\n')) {
      final line = raw.trim();
      if (line.isEmpty) {
        buffer.writeln();
        continue;
      }
      if (line.startsWith('#')) {
        buffer.writeln(line);
        continue;
      }
      final absolute = playlistUrl.resolve(line).toString();
      buffer.writeln(mapping[absolute] ?? line);
    }
    return buffer.toString();
  }
}
