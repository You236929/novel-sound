/// M3U8 播放列表解析（Legado 听书 / 视频书源常用）。
///
/// 只做一件事：把分段地址解成绝对地址（本地代理要把每个分段也换成代理
/// 地址，否则分段请求带不上书源要求的请求头）。
///
/// 注意：**不要**按扩展名判断分段是不是图片。实测 这类的
/// `000.jpg` 分段其实是 MPEG-TS（首字节 `0x47`、内容声明却是
/// `image/jpeg`），按扩展名当成图集播放会直接黑屏。
class LegadoPlaylistSegment {
  const LegadoPlaylistSegment({required this.url, required this.duration});

  final String url;
  final Duration duration;
}

class LegadoPlaylist {
  const LegadoPlaylist({required this.segments});

  final List<LegadoPlaylistSegment> segments;

  Duration get totalDuration =>
      segments.fold(Duration.zero, (sum, s) => sum + s.duration);

  /// 解析播放列表。返回 null 表示这根本不是 m3u8（比如直接给了 mp4 直链）。
  static LegadoPlaylist? parse(String text, {required String baseUrl}) {
    if (!text.contains('#EXTM3U')) return null;
    final segments = <LegadoPlaylistSegment>[];
    var pending = Duration.zero;
    for (final raw in text.split('\n')) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      if (line.startsWith('#EXTINF:')) {
        final value = line.substring(8).split(',').first.trim();
        final seconds = double.tryParse(value);
        if (seconds != null) {
          pending = Duration(milliseconds: (seconds * 1000).round());
        }
        continue;
      }
      if (line.startsWith('#')) continue;
      segments.add(
        LegadoPlaylistSegment(
          url: _absolute(line, baseUrl),
          duration: pending == Duration.zero
              ? const Duration(seconds: 3)
              : pending,
        ),
      );
      pending = Duration.zero;
    }
    if (segments.isEmpty) return null;
    return LegadoPlaylist(segments: segments);
  }

  static String _absolute(String line, String baseUrl) {
    final uri = Uri.tryParse(line);
    if (uri != null && uri.hasScheme) return line;
    final base = Uri.tryParse(baseUrl);
    if (base == null) return line;
    return base.resolve(line).toString();
  }

  /// 播放到 [position] 时应该是第几个分段。
  int indexAt(Duration position) {
    var acc = Duration.zero;
    for (var i = 0; i < segments.length; i++) {
      acc += segments[i].duration;
      if (position < acc) return i;
    }
    return segments.length - 1;
  }

  /// 第 [index] 个分段开始的时间点。
  Duration startOf(int index) {
    var acc = Duration.zero;
    for (var i = 0; i < index && i < segments.length; i++) {
      acc += segments[i].duration;
    }
    return acc;
  }
}
