import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';

import '../../services/legado_book_service.dart';
import '../../services/legado_image_decode.dart';
import '../../services/legado_http_client.dart';
import '../../services/legado_source_store.dart';

/// 一张需要按书源规则「先下载、再解密」的图片。
///
/// 书源的 `ruleContent.imageDecode`（正文/漫画）或 `coverDecodeJs`（封面）非空
/// 时，直接 `NetworkImage(url)` 只能拿到一堆密文，解码器会当损坏图片丢掉。
/// 这里走完整链路：`LegadoHttpClient`（带书源 header / cookie）取字节 →
/// `imageDecode` 求值 → 交给 Flutter 解码。
///
/// 缓存只放内存：漫画 URL 里带每次启动的 loopback capability，落盘会让它
/// 活过发它的那次启动（与 [ComicImageTile] 的注释同一原因）。
/// 封面/正文图片共用一个 HTTP 客户端：一页 100 张封面如果各建一个，
/// 就是 100 次 TCP+TLS 握手，网络层自己就把首屏拖慢半秒以上。
final LegadoHttpClient _sharedHttpClient = LegadoHttpClient(
  store: LegadoSourceStore.instance,
);

class LegadoImageProvider extends ImageProvider<LegadoImageProvider> {
  const LegadoImageProvider({
    required this.url,
    this.headers = const {},
    this.sourceUrl = '',
    this.isCover = false,
    this.cacheWidth,
    this.cacheHeight,
  });

  final String url;
  final Map<String, String> headers;

  /// 用来找回书源（规则、header、cookie 都挂在书源上）。
  final String sourceUrl;
  final bool isCover;

  /// 解码目标宽度（像素）。列表里一页上百张封面时，按原始尺寸解码会造成
  /// 上百次大图解码 + 内存峰值，这里按显示尺寸乘设备像素比传下来。
  final int? cacheWidth;
  final int? cacheHeight;

  /// 解密后的字节缓存（LRU，只存内存）。
  static final Map<String, Uint8List> _bytes = <String, Uint8List>{};
  static const int _maxCacheEntries = 24;

  static String cacheKey(String url, String sourceUrl, bool isCover) =>
      '$sourceUrl|${isCover ? "cover" : "page"}|$url';

  /// 清掉某张图的缓存（书源规则变化、解密失败重试时用）。
  static void evictCached(String url, {String sourceUrl = ''}) {
    _bytes.removeWhere(
      (key, _) =>
          key == cacheKey(url, sourceUrl, false) ||
          key == cacheKey(url, sourceUrl, true),
    );
  }

  static void clearCache() => _bytes.clear();

  static void _remember(String key, Uint8List bytes) {
    _bytes.remove(key);
    _bytes[key] = bytes;
    if (_bytes.length <= _maxCacheEntries) return;
    final oldest = _bytes.keys.first;
    _bytes.remove(oldest);
  }

  /// 直接取一张图的最终字节（下载 + 解密）。失败返回空字节。
  /// 测试注入：绕开真实网络（`fetchBytes` 的下载 + 解密链路要能单独验）。
  @visibleForTesting
  static LegadoHttpClient? debugHttpClient;

  static Future<Uint8List> fetchBytes({
    required String url,
    Map<String, String> headers = const {},
    String sourceUrl = '',
    bool isCover = false,
  }) async {
    final key = cacheKey(url, sourceUrl, isCover);
    final cached = _bytes[key];
    if (cached != null) return cached;

    await LegadoSourceStore.instance.init();
    final source = sourceUrl.isEmpty
        ? null
        : LegadoSourceStore.instance.findByUrl(sourceUrl);
    final http = debugHttpClient ?? _sharedHttpClient;
    final spec = LegadoHttpClient.buildRequestSpec(
      url,
      baseUrl: source?.bookSourceUrl ?? '',
      sourceHeaders: headers,
    );
    final resp = await http.send(spec, source: source);
    var bytes = resp.bodyBytes;
    if (bytes.isEmpty) return bytes;
    if (source != null) {
      bytes = await LegadoBookService.instance.decodeImageBytes(
        source,
        bytes: bytes,
        src: resp.url.isEmpty ? url : resp.url,
        isCover: isCover,
      );
    }
    _remember(key, bytes);
    return bytes;
  }

  @override
  Future<LegadoImageProvider> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture<LegadoImageProvider>(this);

  @override
  ImageStreamCompleter loadImage(
    LegadoImageProvider key,
    ImageDecoderCallback decode,
  ) {
    return MultiFrameImageStreamCompleter(
      codec: _loadAsync(key, decode),
      scale: 1.0,
      debugLabel: key.url,
      informationCollector: () => <DiagnosticsNode>[
        DiagnosticsProperty<ImageProvider>('Image provider', this),
        DiagnosticsProperty<String>('Image URL', key.url),
      ],
    );
  }

  Future<ui.Codec> _loadAsync(
    LegadoImageProvider key,
    ImageDecoderCallback decode,
  ) async {
    final bytes = await fetchBytes(
      url: key.url,
      headers: key.headers,
      sourceUrl: key.sourceUrl,
      isCover: key.isCover,
    );
    if (bytes.isEmpty) {
      throw StateError('图片下载失败：${key.url}');
    }
    // 压缩炸弹：几 KB 的文件头可以声明上亿像素，解码器照着分配就是几百 MB
    // 到几 GB 内存，属于「一崩整个进程就没了」。离谱的直接判失败；只是偏大的
    // 交给下面的 getTargetSize 按显示尺寸解码，不按原图吃内存。
    final size = LegadoImageDecode.peekSize(bytes);
    if (size != null &&
        size.width * size.height > LegadoImageDecode.maxPixels * 4) {
      throw StateError('图片尺寸过大：${size.width}×${size.height}');
    }
    final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
    return decode(buffer, getTargetSize: (width, height) {
      var targetWidth = width;
      var targetHeight = height;
      // 按显示尺寸解码：一页 100 张封面时，原始尺寸（常见 800×1200）每张
      // 要 3.8MB，光解码就能把首帧拖到几十毫秒以上。
      final maxW = cacheWidth;
      final maxH = cacheHeight;
      if (maxW != null || maxH != null) {
        final scaleW = maxW == null ? null : maxW / width;
        final scaleH = maxH == null ? null : maxH / height;
        final scale = math.min(
          scaleW ?? double.infinity,
          scaleH ?? double.infinity,
        );
        // 只缩不放：放大解码纯属浪费内存。
        if (scale.isFinite && scale < 1) {
          targetWidth = math.max(1, (width * scale).floor());
          targetHeight = math.max(1, (height * scale).floor());
        }
      }
      // 再兜一层像素上限（宽高比极端的长图也吃不住）。
      final pixels = targetWidth * targetHeight;
      if (pixels > LegadoImageDecode.maxPixels) {
        final scale = math.sqrt(LegadoImageDecode.maxPixels / pixels);
        targetWidth = math.max(1, (targetWidth * scale).floor());
        targetHeight = math.max(1, (targetHeight * scale).floor());
      }
      if (targetWidth == width && targetHeight == height) {
        return const ui.TargetImageSize();
      }
      return ui.TargetImageSize(width: targetWidth, height: targetHeight);
    });
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is LegadoImageProvider &&
        other.url == url &&
        other.sourceUrl == sourceUrl &&
        other.isCover == isCover &&
        other.cacheWidth == cacheWidth &&
        other.cacheHeight == cacheHeight &&
        mapEquals(other.headers, headers);
  }

  @override
  int get hashCode => Object.hash(
    url,
    sourceUrl,
    isCover,
    cacheWidth,
    cacheHeight,
    Object.hashAllUnordered(headers.entries.map((e) => '${e.key}:${e.value}')),
  );

  @override
  String toString() => 'LegadoImageProvider("$url")';
}
