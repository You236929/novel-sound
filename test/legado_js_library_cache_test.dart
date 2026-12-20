import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:fqapp/models/legado_book_source.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'package:fqapp/services/legado_http_client.dart';
import 'package:fqapp/services/legado_js_engine.dart';

/// jsLib 的处理结果会落盘复用。覆盖安装会保留这份缓存，所以缓存里必须
/// 带上「改写算法版本」：旧版本算出来的代码（`java.ajax` 还是同步语义）
/// 遇到新解释器时，规则一求值就抛错，被 `tolerant` 吞成空列表 —— 用户看到
/// 的就是「发现、搜索都没数据」，而同一个包全新安装却一切正常。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const jsLib = "function libEcho(v) { return 'lib:' + v; }";
  // 第二个用例必须用另一段 jsLib：内存里按文本哈希记忆化，同一段文本不会
  // 再走一遍磁盘缓存。
  const jsLibAlt = "function libEcho(v) { return 'alt:' + v; }";

  LegadoBookSource source(String lib) => LegadoBookSource(
    bookSourceUrl: 'https://novel.example.test',
    bookSourceName: '缓存版本测试源',
    jsLib: lib,
  );

  File cacheFile(String version, String lib) {
    final digest = sha256.convert(utf8.encode(lib)).toString();
    return File(
      '${Directory.systemTemp.path}/legado_files/library/$version/$digest.json',
    );
  }

  Future<String> evalOnce(String lib) async {
    final engine = LegadoJsEngine(
      httpClient: LegadoHttpClient(
        client: MockClient((_) async => http.Response('', 200)),
      ),
    );
    final ctx = LegadoJsContext(
      source: source(lib),
      baseUrl: 'https://novel.example.test',
      page: 1,
    );
    final out = await engine.eval('libEcho("a")', ctx);
    return '$out';
  }

  test('writes the processed jsLib into a versioned cache directory', () async {
    final existing = cacheFile('v${LegadoJsEngine.libraryCacheVersion}', jsLib);
    if (existing.existsSync()) existing.deleteSync();
    expect(await evalOnce(jsLib), 'lib:a');
    final f = cacheFile('v${LegadoJsEngine.libraryCacheVersion}', jsLib);
    expect(f.existsSync(), isTrue);
    final decoded = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
    expect(decoded['v'], LegadoJsEngine.libraryCacheVersion);
  });

  test('ignores a cache entry written by another algorithm version', () async {
    final dir = Directory('${Directory.systemTemp.path}/legado_files/library');
    if (dir.existsSync()) dir.deleteSync(recursive: true);
    final current = cacheFile('v${LegadoJsEngine.libraryCacheVersion}', jsLibAlt);
    current.parent.createSync(recursive: true);
    // 旧版本写下的结果：没有 `v`，代码也是坏的。
    current.writeAsStringSync(
      jsonEncode({
        'code': 'function libEcho(){ return "stale"; }',
        'async': <String>[],
      }),
    );
    expect(await evalOnce(jsLibAlt), 'alt:a');
    final decoded =
        jsonDecode(current.readAsStringSync()) as Map<String, dynamic>;
    expect(decoded['v'], LegadoJsEngine.libraryCacheVersion);
    expect(decoded['code'], isNot(contains('stale')));
  });
}