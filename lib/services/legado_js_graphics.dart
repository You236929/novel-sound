import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// `android.graphics` 的最小可用实现。
///
/// 一批漫画书源（拼图类漫画源）的 `imageDecode` 规则是「拼图」：服务器
/// 把一张长图切成 N 段乱序拼回去，规则里用 `BitmapFactory` / `Bitmap` /
/// `Canvas` / `Rect` 重新排块。`js_interpreter` 里没有这些类，整条解密直接
/// 抛 `BitmapFactory is not defined`，表现为图片解密失败、缓存存不进去。
///
/// 这里把图片本体放在 Dart 侧（`package:image`），JS 只拿一个 id：
/// 解码 / 建空白图 / 按矩形拷贝 / 编码回字节。
class LegadoJsGraphics {
  /// 同时保留的位图上限。一本漫画解密时逐张来，超过就丢最早的。
  static const int _maxBitmaps = 32;

  /// 单张位图的像素上限（ARGB 4 字节/像素 → 约 128MB）。
  ///
  /// 书源的 `Bitmap.createBitmap(w, h)` 里 w/h 完全由脚本给出，脚本里算错一位
  /// （比如把字节数当边长）就会请求 20000×40000，Dart 侧直接要 3.2GB 连续内存，
  /// 结果是整进程 `OutOfMemoryError` 闪退——宿主层拦不住，只能在这里判掉。
  static const int maxPixels = 32 * 1024 * 1024;

  /// 单边上限：超长条漫用得上，但没必要更宽。
  static const int maxEdge = 16384;

  static bool _tooLarge(int width, int height) =>
      width <= 0 ||
      height <= 0 ||
      width > maxEdge ||
      height > maxEdge ||
      width * height > maxPixels;

  final Map<String, img.Image> _bitmaps = {};
  int _nextId = 0;

  String _store(img.Image image) {
    final id = 'bmp${_nextId++}';
    _bitmaps[id] = image;
    while (_bitmaps.length > _maxBitmaps) {
      _bitmaps.remove(_bitmaps.keys.first);
    }
    return id;
  }

  /// `BitmapFactory.decodeByteArray(bytes, 0, bytes.length)`。
  String decode(Uint8List bytes) {
    if (bytes.isEmpty) return '';
    final image = img.decodeImage(bytes);
    if (image == null) return '';
    // 解码本身已经吃了内存，但超大图继续参与 createBitmap / drawBitmap 拼图会
    // 再翻几倍，这里直接按失败处理，让上层走「图片解密失败」而不是闪退。
    if (_tooLarge(image.width, image.height)) return '';
    return _store(image);
  }

  /// `Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)`。
  String create(int width, int height) {
    if (_tooLarge(width, height)) {
      return '';
    }
    return _store(img.Image(width: width, height: height, numChannels: 4));
  }

  /// `bitmap.getWidth()` / `getHeight()`：返回 `w,h`，取不到时返回空串。
  String size(String id) {
    final image = _bitmaps[id];
    if (image == null) return '';
    return '${image.width},${image.height}';
  }

  void release(String id) => _bitmaps.remove(id);

  /// `canvas.drawBitmap(src, srcRect, dstRect, paint)`：把源图的一块矩形拷到
  /// 目标图（尺寸不同时按目标矩形缩放）。
  bool drawBitmap({
    required String canvasId,
    required String sourceId,
    required List<int> sourceRect,
    required List<int> destRect,
  }) {
    final target = _bitmaps[canvasId];
    final source = _bitmaps[sourceId];
    if (target == null || source == null) return false;
    if (sourceRect.length != 4 || destRect.length != 4) return false;
    final sx = sourceRect[0].clamp(0, source.width);
    final sy = sourceRect[1].clamp(0, source.height);
    final sr = sourceRect[2].clamp(sx, source.width);
    final sb = sourceRect[3].clamp(sy, source.height);
    final dw = sr - sx;
    final dh = sb - sy;
    if (dw <= 0 || dh <= 0) return false;
    var piece = img.copyCrop(source, x: sx, y: sy, width: dw, height: dh);
    final destW = destRect[2] - destRect[0];
    final destH = destRect[3] - destRect[1];
    if (destW <= 0 || destH <= 0) return false;
    if (destW != dw || destH != dh) {
      piece = img.copyResize(piece, width: destW, height: destH);
    }
    img.compositeImage(target, piece, dstX: destRect[0], dstY: destRect[1]);
    return true;
  }

  /// `bitmap.compress(Bitmap.CompressFormat.WEBP, quality, out)`。
  Uint8List? compress(String id, {bool webp = false, int quality = 100}) {
    final image = _bitmaps[id];
    if (image == null) return null;
    final clamped = quality <= 0 ? 100 : quality.clamp(1, 100);
    if (webp) {
      try {
        return img.encodeWebP(image, quality: clamped);
      } catch (_) {
        // 有些构建里 WebP 编码不可用；PNG 同样是合法图片，阅读端只认字节。
      }
    }
    return Uint8List.fromList(img.encodePng(image));
  }
}