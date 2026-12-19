import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/models/legado_book_source.dart';

void main() {
  Map<String, dynamic> base() => {
    'bookSourceName': '腾讯漫画-API',
    'bookSourceUrl': 'https://android.ac.site23.test',
    'bookSourceType': 2,
    'enabledExplore': true,
    'exploreUrl':
        '[{"title":"最热","url":"@js:get_url_with_post(url)","style":{}}]',
    'ruleSearch': {'bookList': '@js: JSON.parse(resp).data', 'name': 'title'},
    'ruleExplore': <String, dynamic>{},
  };

  test('ruleExplore 是空对象时，回退用 ruleSearch.bookList 判定支持发现', () {
    final source = LegadoBookSource.tryFromJson(base())!;
    expect(source.ruleExplore?.bookList.trim(), isEmpty);
    expect(source.supportsExplore, isTrue);
  });

  test('两边都没有 bookList 才算不支持发现', () {
    final json = base()..['ruleSearch'] = <String, dynamic>{'name': 'title'};
    final source = LegadoBookSource.tryFromJson(json)!;
    expect(source.supportsExplore, isFalse);
  });

  test('ruleExplore 自己的 bookList 优先命中', () {
    final json = base()
      ..['ruleExplore'] = <String, dynamic>{'bookList': '.item'}
      ..['ruleSearch'] = <String, dynamic>{'name': 'title'};
    final source = LegadoBookSource.tryFromJson(json)!;
    expect(source.supportsExplore, isTrue);
  });

  test('enabledExplore 关掉时不支持发现', () {
    final json = base()..['enabledExplore'] = false;
    final source = LegadoBookSource.tryFromJson(json)!;
    expect(source.supportsExplore, isFalse);
  });
}
