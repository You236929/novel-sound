import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../models/media_item.dart';
import '../../services/legado_media_ref.dart';
import '../../services/app_theme.dart';
import '../../services/poster_cache.dart';
import '../../services/theme_package.dart';
import '../home/home_archive.dart' show einkCoverFilter;
import '../reader/heif_illustration_provider.dart';
import '../wenku/wenku_archive.dart' show ArchiveDesign;
import '../wenku/wenku_theme.dart' show WenkuTheme;

/// The cover pipeline shared by the archive carousel, the shelf tiles and the
/// existing `bookshelf_card` cards. It keeps fqapp's single poster cache,
/// file/svg local covers and the e-ink grayscale treatment.
///
/// Upstream `NovelCover` loads through `LegacyCover`/`LocalBookMedia`
/// (`W/lib/app_ui.dart:1531-1748`). Those are a second cache; fqapp maps the
/// remote path to `PosterCache` and the local path to direct file reads.

bool isRemoteCover(String value) {
  final lower = value.toLowerCase();
  return lower.startsWith('http://') || lower.startsWith('https://');
}

/// Decoded pixel width for a logical [width], matching the upstream cap.
int shelfCoverDecodeWidth(double width, double devicePixelRatio) =>
    (width * devicePixelRatio).ceil().clamp(1, 1536);

/// Max decoded height paired with [decodeWidth] when routing Windows HEIC
/// covers through [HeifIllustrationProvider], keeping precache and paint keys
/// identical.
int shelfCoverHeifMaxHeight(int decodeWidth) =>
    (decodeWidth * 2).clamp(1, 3072);

/// Applies the active package's cover shape and optional readability overlay.
/// The `radius` remains the inherited style's rounded value when no package
/// cover shape is selected. E-ink always uses the inherited neutral treatment.
Widget applyThemeCoverStyle(
  BuildContext context,
  Widget child, {
  double radius = 0,
  bool includeOverlay = true,
}) {
  final spec = einkModeNotifier.value
      ? null
      : Theme.of(context).extension<ThemePresentation>()?.covers;
  Widget styled = child;
  if (includeOverlay && spec?.overlay == true) {
    styled = Stack(
      fit: StackFit.expand,
      children: [
        child,
        const IgnorePointer(
          child: DecoratedBox(
            key: ValueKey('theme-cover-overlay'),
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                stops: [0.42, 1],
                colors: [Colors.transparent, Color(0xB8000000)],
              ),
            ),
          ),
        ),
      ],
    );
  }
  return switch (spec?.shape ?? 'rounded') {
    'square' => ClipRect(child: styled),
    'oval' => ClipOval(child: styled),
    _ =>
      radius > 0
          ? ClipRRect(
              borderRadius: BorderRadius.circular(radius),
              child: styled,
            )
          : styled,
  };
}

/// Splits a shelf cover value into its real address and the source-declared
/// headers.
///
/// 书源的 `地址,{"headers":{…}}` 要拆开（见 [LegadoMediaRef]），但本地封面
/// （导入书、主题包、`file://`）不是 HTTP 地址：交给 [LegadoMediaRef] 会被
/// 判成空地址，书架就一直停在占位图上。所以这里只对 http(s) 走书源解析，
/// 其余按纯路径原样使用；真正的「空地址 + 选项」仍然算空封面。
LegadoMediaRef shelfCoverRef(String raw) {
  final text = raw.trim();
  if (isRemoteCover(text)) {
    final ref = LegadoMediaRef.parse(text);
    return ref.isNotEmpty ? ref : LegadoMediaRef(url: text);
  }
  if (text.isEmpty || text.startsWith(',{')) return LegadoMediaRef.empty;
  return LegadoMediaRef(url: text);
}

/// The [ImageProvider] used for remote and raster file covers.
///
/// SVG covers cannot be decoded by `Image`; [ShelfCoverImage] renders those
/// with `SvgPicture.file`.
///
/// Throws [ArgumentError] when [url] is empty or names an `.svg`: callers that
/// handle arbitrary covers must use [ShelfCoverImage] (which branches first),
/// or check [isRemoteCover]/the extension themselves. Never call this for a
/// blank placeholder.
ImageProvider<Object> shelfCoverImageProvider(
  String url,
  double width,
  double devicePixelRatio, {
  int? decodeWidth,
  @visibleForTesting bool? useHeifBridge,
  @visibleForTesting HeifBytesLoader? heifLoader,
  @visibleForTesting HeifPngDecoder? heifDecoder,
}) {
  // 书源封面是 `地址,{"headers":{…}}` 的写法（Legado 约定）：直接当 URL 用会
  // 在 `{`、引号和空格上让 `Uri.parse` 抛异常，书架只剩占位图。
  final value = shelfCoverRef(url).url;
  final resolvedWidth =
      decodeWidth ?? shelfCoverDecodeWidth(width, devicePixelRatio);
  if (isRemoteCover(value)) {
    if (useHeifBridge ?? shouldUseHeifBridge(value)) {
      return HeifIllustrationProvider(
        value,
        maxWidth: resolvedWidth,
        maxHeight: shelfCoverHeifMaxHeight(resolvedWidth),
        loader: heifLoader,
        decoder: heifDecoder,
      );
    }
    // 与 [ShelfCoverImage] 的 CachedNetworkImage(memCacheWidth) 保持同一个
    // provider 形状：磁盘缓存键只看 URL，内存缓存键才会带上解码宽度。
    // 直接用 `maxWidth:` 会改掉磁盘键，预热写进去的文件显示时再下一遍。
    return ResizeImage.resizeIfNeeded(
      resolvedWidth,
      null,
      CachedNetworkImageProvider(value, cacheManager: PosterCache.instance),
    );
  }
  if (value.isEmpty || _isSvgPath(value)) {
    throw ArgumentError.value(
      url,
      'url',
      'No image provider for an empty or SVG cover',
    );
  }
  return ResizeImage.resizeIfNeeded(
    resolvedWidth,
    null,
    FileImage(File(value)),
  );
}

/// Warms the poster for [url] at the same resolution the face will use.
/// Local covers and SVGs are skipped: there is no cache entry to warm.
Future<void> precacheShelfCover(
  BuildContext context,
  String url,
  double width, {
  double? devicePixelRatio,
}) async {
  final value = shelfCoverRef(url).url;
  if (!isRemoteCover(value)) return;
  final ratio = devicePixelRatio ?? MediaQuery.devicePixelRatioOf(context);
  try {
    await precacheImage(
      shelfCoverImageProvider(value, width, ratio),
      context,
      onError: (_, _) {},
    );
  } catch (_) {
    // The visible face keeps its normal error/retry path.
  }
}

File? _coverFile(String value) {
  final path = value.toLowerCase().startsWith('file://')
      ? Uri.tryParse(value)?.toFilePath() ?? ''
      : value;
  return path.isEmpty ? null : File(path);
}

bool _isSvgPath(String value) {
  final path = value.toLowerCase().startsWith('file://')
      ? Uri.tryParse(value)?.path ?? value
      : value;
  return path.toLowerCase().endsWith('.svg');
}

/// Archive fallback face for books without a usable cover.
///
/// Matches upstream `NovelCover`'s fallback (`W/lib/app_ui.dart:1624-1662`
/// with the `accent` container at `:1714-1733`): a flat `#202020` plate, the
/// shared 3dp cover radius, `width * .11` padding, a white `width * .16` title
/// and a `width * .085` author. No per-kind tint: decisions #10 asks for the
/// upstream archive look on every shelf surface.
class ShelfCoverFallback extends StatelessWidget {
  const ShelfCoverFallback({
    super.key,
    required this.item,
    required this.width,
    required this.height,
    this.applyThemeStyle = true,
  });
  final MediaItem item;
  final double width, height;
  final bool applyThemeStyle;

  static const Key coverKey = Key('shelf-cover-fallback');

  @override
  Widget build(BuildContext context) {
    final title = item.title.trim();
    final content = ColoredBox(
      color: WenkuTheme.accent,
      child: Padding(
        padding: EdgeInsets.all(width * .11),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisAlignment: MainAxisAlignment.end,
          children: [
            Text(
              title.isEmpty ? '未命名作品' : title,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              textScaler: TextScaler.noScaling,
              style: TextStyle(
                color: Colors.white,
                fontWeight: FontWeight.w700,
                fontSize: width * .16,
                height: 1.25,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              item.author.trim(),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              textScaler: TextScaler.noScaling,
              style: TextStyle(
                color: Colors.white.withValues(alpha: .75),
                fontSize: width * .085,
              ),
            ),
          ],
        ),
      ),
    );
    return SizedBox(
      key: coverKey,
      width: width,
      height: height,
      child: applyThemeStyle
          ? applyThemeCoverStyle(
              context,
              content,
              radius: ArchiveDesign.coverRadius,
            )
          : content,
    );
  }
}

/// Renders one shelf cover: remote posters through [PosterCache], local
/// raster files, SVG files, the e-ink grayscale filter and a caller-provided
/// fallback.
class ShelfCoverImage extends StatelessWidget {
  const ShelfCoverImage({
    super.key,
    required this.item,
    required this.width,
    required this.height,
    this.fallback,
    this.fit = BoxFit.cover,
    this.radius = 0,
    this.decodeWidth,
    @visibleForTesting this.useHeifBridge,
    @visibleForTesting this.heifLoader,
    @visibleForTesting this.heifDecoder,
  });
  final MediaItem item;
  final double width, height;
  final Widget? fallback;
  final BoxFit fit;
  final double radius;
  final int? decodeWidth;
  @visibleForTesting
  final bool? useHeifBridge;
  @visibleForTesting
  final HeifBytesLoader? heifLoader;
  @visibleForTesting
  final HeifPngDecoder? heifDecoder;

  @override
  Widget build(BuildContext context) {
    final baseFallback = fallback ?? _fallback();
    // 书源封面可能写成 `地址,{"method":"GET","headers":{…}}`：地址要剥出来，
    // 请求头要真的带上（有些站不带 Referer 就 403）。
    final coverRef = shelfCoverRef(item.cover);
    final value = coverRef.url;
    final coverHeaders = coverRef.headers;
    final ratio = MediaQuery.devicePixelRatioOf(context);
    final decode = decodeWidth ?? shelfCoverDecodeWidth(width, ratio);
    final coverSpec = einkModeNotifier.value
        ? null
        : Theme.of(context).extension<ThemePresentation>()?.covers;
    final seedKey = item.id.trim().isNotEmpty
        ? '${item.kind}:${item.id.trim()}'
        : item.title.trim();
    final themeCoverPath = coverSpec?.resolveCoverPath(seedKey);
    final Widget placeholder =
        themeCoverPath != null && themeCoverPath.isNotEmpty
        ? Image.file(
            File(themeCoverPath),
            key: const ValueKey('theme-shelf-cover'),
            fit: fit,
            cacheWidth: decode,
            gaplessPlayback: true,
            excludeFromSemantics: true,
            errorBuilder: (_, _, _) => baseFallback,
          )
        : baseFallback;
    final Widget art;
    if (value.isEmpty) {
      art = placeholder;
    } else if (isRemoteCover(value)) {
      if (useHeifBridge ?? shouldUseHeifBridge(value)) {
        art = Image(
          image: shelfCoverImageProvider(
            value,
            width,
            ratio,
            decodeWidth: decode,
            useHeifBridge: true,
            heifLoader: heifLoader,
            heifDecoder: heifDecoder,
          ),
          fit: fit,
          gaplessPlayback: true,
          excludeFromSemantics: true,
          frameBuilder: (_, child, frame, wasSynchronouslyLoaded) {
            if (wasSynchronouslyLoaded || frame != null) return child;
            return placeholder;
          },
          errorBuilder: (_, _, _) => placeholder,
        );
      } else {
        art = CachedNetworkImage(
          cacheManager: PosterCache.instance,
          imageUrl: value,
          httpHeaders: coverHeaders.isEmpty ? null : coverHeaders,
          fit: fit,
          memCacheWidth: decode,
          // New grid cells enter the viewport continuously while scrolling.
          // A fade on every cache miss reads as a flash and keeps compositing
          // work on the scroll path; paint the cached result as soon as ready.
          fadeInDuration: Duration.zero,
          fadeOutDuration: Duration.zero,
          placeholderFadeInDuration: Duration.zero,
          useOldImageOnUrlChange: true,
          placeholder: (_, _) => placeholder,
          errorWidget: (_, _, _) => placeholder,
        );
      }
    } else {
      final file = _coverFile(value);
      if (file == null) {
        art = placeholder;
      } else if (_isSvgPath(value)) {
        art = SvgPicture.file(
          file,
          fit: fit,
          placeholderBuilder: (_) => placeholder,
        );
      } else {
        art = Image.file(
          file,
          fit: fit,
          cacheWidth: decode,
          gaplessPlayback: true,
          errorBuilder: (_, _, _) => placeholder,
        );
      }
    }
    Widget result = SizedBox(width: width, height: height, child: art);
    if (einkModeNotifier.value) {
      result = ColorFiltered(colorFilter: einkCoverFilter, child: result);
    }
    return applyThemeCoverStyle(context, result, radius: radius);
  }

  Widget _fallback() => ShelfCoverFallback(
    item: item,
    width: width,
    height: height,
    applyThemeStyle: false,
  );
}
