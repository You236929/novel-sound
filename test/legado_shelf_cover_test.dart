import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

import 'package:cached_network_image/cached_network_image.dart';

import 'package:fqapp/models/media_item.dart';
import 'package:fqapp/services/legado_cover_refresh.dart';
import 'package:fqapp/services/shelf_store.dart';
import 'package:fqapp/widgets/shelf/shelf_cover_image.dart';

/// 番茄这类书源的封面是带签名的临时地址，过期后服务端回 403，书架存的是
/// 加入书架那一刻的快照，于是架上只剩占位图。这组用例盯两件事：
/// 1. 哪些地址算过期（决定要不要重取）；
/// 2. 重取到的封面能真正写回书架（但不动用户手改过的封面）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const signed =
      'https://p9-novel-sign.byteimg.com/novel-pic/p2o99ff~tplv-resize:225:300.image'
      '?lk3s=191c1ecc&x-expires=1797753989&x-signature=FGU6BW0g%2FFGY%3D';

  MediaItem itemWith(String cover) => MediaItem(
    id: 'legado_https://fanqienovel.com@7276384138653862966',
    title: '我不是戏神',
    cover: cover,
    author: '三九音域',
    badge: '番茄',
    ep: '',
    kind: 'book',
    source: 'legado_src',
  );

  group('签名封面过期判断', () {
    test('x-expires 解析成时间', () {
      expect(
        LegadoCoverRefresh.expiryOf(signed),
        DateTime.fromMillisecondsSinceEpoch(1797753989 * 1000),
      );
    });

    test('普通地址没有过期时间', () {
      expect(
        LegadoCoverRefresh.expiryOf(
          'https://p3-novel.byteimg.com/novel-pic/p2oabc.jpeg',
        ),
        isNull,
      );
      expect(LegadoCoverRefresh.expiryOf(''), isNull);
      expect(LegadoCoverRefresh.expiryOf('not a url'), isNull);
    });

    test('到期前不算过期，到期后算过期', () {
      final expiry = DateTime.fromMillisecondsSinceEpoch(1797753989 * 1000);
      expect(
        LegadoCoverRefresh.isExpired(
          signed,
          now: expiry.subtract(const Duration(hours: 1)),
        ),
        isFalse,
      );
      expect(
        LegadoCoverRefresh.isExpired(
          signed,
          now: expiry.add(const Duration(minutes: 5)),
        ),
        isTrue,
      );
    });

    test('空封面要刷新，有效签名不用，过期签名要', () {
      final expiry = DateTime.fromMillisecondsSinceEpoch(1797753989 * 1000);
      expect(LegadoCoverRefresh.needsRefresh(''), isTrue);
      expect(LegadoCoverRefresh.needsRefresh('   '), isTrue);
      expect(
        LegadoCoverRefresh.needsRefresh(
          signed,
          now: expiry.subtract(const Duration(hours: 2)),
        ),
        isFalse,
      );
      expect(
        LegadoCoverRefresh.needsRefresh(
          signed,
          now: expiry.add(const Duration(days: 1)),
        ),
        isTrue,
      );
    });
  });

  group('带请求头的封面地址', () {
    const withHeaders =
        'https://cdn.example.test/file/bucket-media/image/other/927a0.jpg,'
        '{"method":"GET","headers":{"Referer":"example.test","User-Agent":"Mozilla/5.0"}}';

    test('洗掉 ,{headers} 后缀只留地址', () {
      expect(
        LegadoCoverRefresh.cleanUrlOf(withHeaders),
        'https://cdn.example.test/file/bucket-media/image/other/927a0.jpg',
      );
      expect(LegadoCoverRefresh.cleanUrlOf(signed), isNull);
      expect(LegadoCoverRefresh.cleanUrlOf(''), isNull);
    });

    testWidgets('书架封面按纯地址渲染，请求头带进下载器', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Center(
            child: ShelfCoverImage(
              item: itemWith(withHeaders),
              width: 56,
              height: 76,
            ),
          ),
        ),
      );
      final cached = tester.widget<CachedNetworkImage>(
        find.byType(CachedNetworkImage),
      );
      expect(
        cached.imageUrl,
        'https://cdn.example.test/file/bucket-media/image/other/927a0.jpg',
      );
      expect(cached.httpHeaders, containsPair('Referer', 'example.test'));
    });
  });

  group('书架封面写回', () {
    late Directory directory;

    setUp(() async {
      directory = await Directory.systemTemp.createTemp('legado-cover-');
      Hive.init(directory.path);
      await ShelfStore.instance.init();
    });

    tearDown(() async {
      await Hive.close();
      await directory.delete(recursive: true);
    });

    test('过期封面会被替换成新地址', () async {
      final item = itemWith(signed);
      await ShelfStore.instance.add(item);
      final fresh =
          'https://p9-novel-sign.byteimg.com/novel-pic/p2onew~tplv.image'
          '?x-expires=1999999999&x-signature=NEW';
      expect(await ShelfStore.instance.replaceCover(item, fresh), isTrue);
      final stored = ShelfStore.instance
          .records()
          .firstWhere((r) => r.item.id == item.id)
          .item;
      expect(stored.cover, fresh);
    });

    test('同一个地址不重复写', () async {
      final item = itemWith(signed);
      await ShelfStore.instance.add(item);
      expect(await ShelfStore.instance.replaceCover(item, signed), isFalse);
    });

    test('用户手改过的封面不被覆盖', () async {
      final item = itemWith(signed);
      await ShelfStore.instance.add(item);
      final record = ShelfStore.instance
          .records()
          .firstWhere((r) => r.item.id == item.id);
      await ShelfStore.instance.updateRecord(
        record.copyWith(
          item: item.copyWith(cover: 'file:///mine.png'),
          editedFields: const {'cover'},
        ),
      );
      expect(
        await ShelfStore.instance.replaceCover(item, 'https://x/new.jpg'),
        isFalse,
      );
      final stored = ShelfStore.instance
          .records()
          .firstWhere((r) => r.item.id == item.id)
          .item;
      expect(stored.cover, 'file:///mine.png');
    });
  });
}