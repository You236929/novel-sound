import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:fqapp/pages/audio_page.dart';
import 'package:fqapp/pages/player_page.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_fanqie.dart';
import 'package:fqapp/services/legado_media_registry.dart';
import 'package:fqapp/services/legado_source_store.dart';

import 'support/controlled_player.dart';

/// 书源听书 / 视频的两条链路：
///
/// * 类型判定要认书源声明的类型（听书源里 `book.type` 写成纯文本时不能当小说）；
/// * 播放页复用番茄的（听书 → `AudioPage`，视频 → `PlayerPage`）；
/// * 播放与下载共用同一份「章节 → 地址」解析。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    LegadoSourceStore.instance.resetForTest();
    await LegadoMediaRegistry.instance.resetForTest();
    // 播放页会调原生播放器通道；测试里给一个空实现，别让 MissingPlugin
    // 变成悬挂的定时器。
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('fqapp/native_player'),
          (_) async => null,
        );
  });

  tearDown(() {
    LegadoMediaRegistry.instance.debugContentLoader = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(const MethodChannel('fqapp/native_player'), null);
  });

  test('书源声明视频、脚本把 type 写成文本：仍按视频打开', () {
    final source = _source(bookSourceType: 4);
    final book = _book(type: 8);
    expect(legadoKindOfBook(source, book), LegadoBookKind.video);
  });

  test('听书源里 type 为空/纯文本：按听书打开', () {
    final source = _source(bookSourceType: 1);
    expect(legadoKindOfBook(source, _book()), LegadoBookKind.audio);
    expect(legadoKindOfBook(source, _book(type: 8)), LegadoBookKind.audio);
  });

  test('多类型源仍按 book.type 走', () {
    final source = _source(bookSourceType: 0);
    expect(legadoKindOfBook(source, _book(type: 64)), LegadoBookKind.comic);
    expect(legadoKindOfBook(source, _book(type: 8)), LegadoBookKind.novel);
  });

  test('章节地址由书源正文解析，播放与下载共用', () async {
    final source = _source(bookSourceType: 1);
    final book = _book();
    final chapter = LegadoChapterItem(
      index: 0,
      title: '第一章',
      url: 'https://example.com/play/1',
    );
    LegadoMediaRegistry.instance.debugContentLoader = (_, _, _) async =>
        const LegadoChapterContent(
          title: '第一章',
          paragraphs: [],
          rawText: '播放地址：https://cdn.example.com/a.mp3',
        );

    await LegadoMediaRegistry.instance.remember(
      chapters: [chapter],
      bookId: book.scopedBookId,
      book: book,
      source: source,
    );

    expect(
      await LegadoMediaRegistry.instance.playableUrl(chapter.chapterId),
      'https://cdn.example.com/a.mp3',
    );
    final audio = await LegadoMediaRegistry.instance.audioSource(
      chapter.chapterId,
    );
    expect(audio?.url, 'https://cdn.example.com/a.mp3');
  });

  test('解析不到媒体地址时明确报错，而不是给空地址', () async {
    final source = _source(bookSourceType: 4);
    final book = _book(type: 4);
    final chapter = LegadoChapterItem(
      index: 0,
      title: '第一集',
      url: 'https://example.com/play/1',
    );
    LegadoMediaRegistry.instance.debugContentLoader = (_, _, _) async =>
        const LegadoChapterContent(
          title: '第一集',
          paragraphs: ['只有文字，没有视频'],
          rawText: '只有文字，没有视频',
        );

    await LegadoMediaRegistry.instance.remember(
      chapters: [chapter],
      bookId: book.scopedBookId,
      book: book,
      source: source,
    );

    await expectLater(
      LegadoMediaRegistry.instance.playableUrl(chapter.chapterId),
      throwsA(isA<StateError>()),
    );
  });

  testWidgets('视频：播放页复用番茄短剧 PlayerPage', (tester) async {
    final book = _book(type: 4);
    final chapters = [
      LegadoChapterItem(
        index: 0,
        title: '第一集',
        url: 'https://example.com/play/1',
      ),
    ];
    LegadoMediaRegistry.instance.debugContentLoader = (_, _, _) async =>
        const LegadoChapterContent(
          title: '第一集',
          paragraphs: [],
          rawText: 'https://cdn.example.com/a.m3u8',
        );

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => LegadoFanqie.openVideo(
                context,
                source: _source(bookSourceType: 4),
                book: book,
                chapters: chapters,
                playerFactory: () => ControlledNativePlayer(),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    final page = tester.widget<PlayerPage>(find.byType(PlayerPage));
    expect(page.eps, hasLength(1));
    expect(page.eps.first.itemId, chapters.first.chapterId);
    expect(page.shortSeries, isTrue);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
  });

  testWidgets('听书：播放页复用番茄 AudioPage', (tester) async {
    final book = _book(type: 32);
    final chapters = [
      LegadoChapterItem(
        index: 0,
        title: '第一章',
        url: 'https://example.com/play/1',
      ),
    ];
    LegadoMediaRegistry.instance.debugContentLoader = (_, _, _) async =>
        const LegadoChapterContent(
          title: '第一章',
          paragraphs: [],
          rawText: 'https://cdn.example.com/a.mp3',
        );

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => LegadoFanqie.openAudio(
                context,
                source: _source(bookSourceType: 1),
                book: book,
                chapters: chapters,
                playerFactory: () => ControlledNativePlayer(),
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    final page = tester.widget<AudioPage>(find.byType(AudioPage));
    expect(page.chapters, hasLength(1));
    expect(page.chapters.first.itemId, chapters.first.chapterId);
    // 取流口换成书源解析：下载器与播放页用的是同一份实现。
    final loaded = await page.sourceLoader!(chapters.first.chapterId);
    expect(loaded.url, 'https://cdn.example.com/a.mp3');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 2));
  });
}

LegadoBookSource _source({required int bookSourceType}) {
  return LegadoBookSource.tryFromJson({
    'bookSourceUrl': 'test-source',
    'bookSourceName': '测试源',
    'bookSourceType': bookSourceType,
    'ruleBookInfo': {'name': r'$.name', 'tocUrl': 'https://example.com/toc'},
    'ruleToc': {
      'chapterList': r'$.rows[*]',
      'chapterName': r'$.name',
      'chapterUrl': r'https://example.com/chapter/{{$.id}}',
    },
    'ruleContent': {'content': r'$.text'},
  })!;
}

LegadoBookItem _book({int type = 0}) => LegadoBookItem(
  sourceUrl: 'test-source',
  sourceName: '测试源',
  bookUrl: 'https://example.com/info?bid=42',
  name: '测试书',
  type: type,
);