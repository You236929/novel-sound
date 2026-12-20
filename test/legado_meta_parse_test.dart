import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_fanqie.dart';

/// 评分 / 在读人数 / 最新章节常常只写在分类串或简介正文里，详情页
/// 这三处都要靠 [LegadoFanqie.bookMeta] 补出来。
void main() {
  LegadoBookItem book({String kind = '', String intro = '', String lastChapter = ''}) =>
      LegadoBookItem(
        sourceUrl: 'src',
        sourceName: '测试源',
        bookUrl: 'https://example.com/info',
        name: '测试书',
        kind: kind,
        intro: intro,
        lastChapter: lastChapter,
      );

  test('分类串里的评分与在读', () {
    final meta = LegadoFanqie.bookMeta(book(kind: '玄幻,连载中,8.62 分,34.7K 在读'));
    expect(meta.score, 8.62);
    expect(meta.reads, 34700);
    final parsed = LegadoFanqie.parseKind('玄幻,连载中,8.62 分,34.7K 在读');
    expect(parsed.category, '玄幻');
    expect(parsed.status, 1);
    // 评分与在读不算标签。
    expect(parsed.tags, ['玄幻']);
  });

  test('「34.7万人 在读」「34.7万人观看」都按万人换算', () {
    expect(LegadoFanqie.bookMeta(book(kind: '都市,34.7万人 在读')).reads, 347000);
    expect(LegadoFanqie.bookMeta(book(kind: '都市,34.7万人观看')).reads, 347000);
  });

  test('简介里的评分、观看、更新行', () {
    const intro = '''
　　字数：114万字
　　🗂️ 章节：134章
　　🥇 评分：8.73
　　🕘 更新：第135章 来迟了（上）（47分钟前）
　　📈 观看：34.7K
　　❤️ 收藏：9175
　　🥩 肉量：20.74%(中肉)
　　🌈 取向：直男文''';
    final meta = LegadoFanqie.bookMeta(book(kind: '都市', intro: intro));
    expect(meta.score, 8.73);
    expect(meta.reads, 34700);
    expect(meta.words, 1140000);
    expect(meta.lastChapter, '第135章 来迟了（上）');
  });

  test('简介里的更新行不要被「章节：134章」误判', () {
    final meta = LegadoFanqie.bookMeta(book(intro: '🗂️ 章节：134章\n🕘 更新：第9章 出发'));
    expect(meta.lastChapter, '第9章 出发');
  });

  test('payload 带出 score / read_count / 兜底的最新章节与字数', () {
    const intro = '🥇 评分：8.73\n🕘 更新：第135章 来迟了（上）（47分钟前）\n📈 观看：34.7K\n字数：114万字';
    final payload = LegadoFanqie.detailPayload(book(kind: '都市,连载中', intro: intro));
    expect(payload['score'], '8.73');
    expect(payload['read_count'], '34700');
    expect(payload['last_chapter_title'], '第135章 来迟了（上）');
    expect(payload['word_number'], 1140000);
    expect(payload['creation_status'], 1);
    expect(payload['category'], '都市');
  });

  test('书源自己给了 lastChapter 时优先用它', () {
    final payload = LegadoFanqie.detailPayload(
      book(intro: '🕘 更新：简介里的章节', lastChapter: '最新章节：第140章 归途'),
    );
    expect(payload['last_chapter_title'], '第140章 归途');
  });

  test('没有评分/在读时不写这两个键', () {
    final payload = LegadoFanqie.detailPayload(book(kind: '玄幻,完结', intro: '普通简介'));
    expect(payload.containsKey('score'), isFalse);
    expect(payload.containsKey('read_count'), isFalse);
    expect(payload['creation_status'], 0);
  });
}
