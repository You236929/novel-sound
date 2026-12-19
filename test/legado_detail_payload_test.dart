import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/models/book_detail.dart';
import 'package:fqapp/services/legado_book_service.dart';
import 'package:fqapp/services/legado_fanqie.dart';

LegadoBookItem _book({
  String kind = '',
  String wordCount = '',
  String lastChapter = '',
  String author = '爱潜水的乌贼',
}) => LegadoBookItem(
  sourceUrl: 'https://example.com',
  sourceName: '测试源',
  bookUrl: 'https://example.com/book/1',
  name: '诡秘之主',
  author: author,
  kind: kind,
  wordCount: wordCount,
  lastChapter: lastChapter,
  intro: '简介',
);

void main() {
  group('parseKind', () {
    test('分类 / 状态 / 标签分开，顺序不乱', () {
      final meta = LegadoFanqie.parseKind('玄幻,连载中,热血,爽文');
      expect(meta.category, '玄幻');
      expect(meta.tags, ['玄幻', '热血', '爽文']);
      expect(meta.status, 1);
    });

    test('完结识别，且不会被「连载」误伤', () {
      expect(LegadoFanqie.parseKind('都市,已完结').status, 0);
      expect(LegadoFanqie.parseKind('都市,连载中').status, 1);
      expect(LegadoFanqie.parseKind('都市,停更').status, 4);
      expect(LegadoFanqie.parseKind('都市').status, -1);
    });

    test('中文逗号、斜杠、顿号都能拆', () {
      final meta = LegadoFanqie.parseKind('科幻／末世、无限流');
      expect(meta.tags, ['科幻', '末世', '无限流']);
    });

    test('状态不会混进标签', () {
      final meta = LegadoFanqie.parseKind('连载中');
      expect(meta.tags, isEmpty);
      expect(meta.category, '');
      expect(meta.status, 1);
    });
  });

  group('parseWordCount', () {
    test('展示串还原成字符数', () {
      expect(LegadoFanqie.parseWordCount('132.8万字'), 1328000);
      expect(LegadoFanqie.parseWordCount('132万字'), 1320000);
      expect(LegadoFanqie.parseWordCount('1.3亿字'), 130000000);
    });

    test('纯数字原样返回', () {
      expect(LegadoFanqie.parseWordCount('1328318'), 1328318);
      expect(LegadoFanqie.parseWordCount(''), 0);
    });
  });

  test('payload 落到 BookDetail：作者 / 状态 / 标签 / 字数 / 最新章节各归各位', () {
    final payload = LegadoFanqie.detailPayload(
      _book(
        kind: '玄幻,连载中,热血',
        wordCount: '132.8万字',
        lastChapter: '最新章节：第1432章 愚者',
      ),
    );
    final detail = BookDetail.fromPayload(payload);

    expect(detail.author.name, '爱潜水的乌贼');
    expect(detail.category, '玄幻');
    expect(detail.tags, ['玄幻', '热血'], reason: '标签不能带方括号');
    expect(detail.statusLabel, '连载中');
    expect(detail.wordLabel, '132.8万字');
    expect(detail.lastChapterTitle, '第1432章 愚者');
  });

  test('没有 kind / 字数时不塞空占位', () {
    final detail = BookDetail.fromPayload(LegadoFanqie.detailPayload(_book()));
    expect(detail.tags, isEmpty);
    expect(detail.creationStatus, -1);
    expect(detail.wordLabel, '');
  });
}
