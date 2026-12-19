import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/pages/legado_book_pages.dart';

/// 书源发现 / 搜索列表的两处滚动开销优化（只影响 Legado 自己的页面）：
///
/// 1. 列表卡片不再用 Material 阴影（`elevation: 0` + 1dp 描边）。
/// 2. 封面统一走 `LegadoCover`：按显示尺寸解码、`RepaintBoundary` 隔开列表
///    重绘，列表复用回来时靠 `gaplessPlayback` 不闪占位色块。
void main() {
  testWidgets('列表卡片是 1dp 描边，不带阴影', (tester) async {
    late ShapeBorder shape;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            shape = legadoListCardShape(context);
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    expect(shape, isA<RoundedRectangleBorder>());
    final side = (shape as RoundedRectangleBorder).side;
    expect(side.width, 1);
  });

  testWidgets('书源封面用 RepaintBoundary 包住，并开启 gaplessPlayback', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Center(
            child: LegadoCover(
              url: 'https://cover.example.com/1.jpg',
              width: 44,
              height: 60,
            ),
          ),
        ),
      ),
    );
    // 测试环境没有网络，图片加载失败是预期的，这里只检查挂载的 widget。
    tester.takeException();
    expect(
      find.ancestor(
        of: find.byType(Image),
        matching: find.byType(RepaintBoundary),
      ),
      findsWidgets,
    );
    final image = tester.widget<Image>(find.byType(Image).first);
    expect(image.gaplessPlayback, isTrue);
    final resized = image.image as ResizeImage;
    expect(resized.width, greaterThan(44));
    expect(resized.height, greaterThan(60));
  });
}