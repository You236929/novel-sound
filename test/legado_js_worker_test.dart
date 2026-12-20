import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/legado_js_worker.dart';

/// 后台 isolate 里的求值必须和主线程一致，并且书源变量要能带回来。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const sourceJson = '{"bookSourceName":"iso","bookSourceUrl":"https://example.test",'
      '"bookSourceType":0,"ruleContent":{"content":"@js:\'\'"}}';
  const sourceKey = 'https://example.test';

  test('worker evaluates a rule and returns mutated source values', () async {
    final worker = await LegadoJsWorker.spawn();
    addTearDown(worker.close);

    const script =
        "(function(){"
        "var n=Number(source.get('n')||0)||0;"
        "source.put('n',String(n+1));"
        "return 'n='+(n+1)+';sum='+(2+3);"
        "})()";

    final first = await worker.eval(
      sourceJson: sourceJson,
      sourceKey: sourceKey,
      code: script,
      baseUrl: 'https://example.test/page/1',
      sourceValues: const <String, String>{'n': '0'},
    );
    expect(first.result, 'n=1;sum=5');
    expect(first.sourceValues['n'], '1');

    final second = await worker.eval(
      sourceJson: sourceJson,
      sourceKey: sourceKey,
      code: script,
      baseUrl: 'https://example.test/page/2',
      sourceValues: first.sourceValues,
    );
    expect(second.result, 'n=2;sum=5');
    expect(second.sourceValues['n'], '2');
  });

  test('worker keeps the host shim available', () async {
    final worker = await LegadoJsWorker.spawn();
    addTearDown(worker.close);

    // 原生 SM3 / 分组加密入口只在解释器下注入（QuickJS 里纯 JS 更快，引擎会
    // 删掉它们），所以这里断言的是「shim 能在后台 isolate 里跑通」，用两边
    // 都有的能力：SM3 的 JS 实现 + 大数通道。
    final r = await worker.eval(
      sourceJson: sourceJson,
      sourceKey: sourceKey,
      code: "String(java.base64Encode('abc')) + '|' + (2+3)",
      baseUrl: 'https://example.test/page/1',
    );
    expect(r.result, 'YWJj|5');

    final keys = await worker.eval(
      sourceJson: sourceJson,
      sourceKey: sourceKey,
      code: "JSON.stringify({a:1,b:'x'})",
      baseUrl: 'https://example.test/page/1',
    );
    expect(keys.result, jsonEncode({'a': 1, 'b': 'x'}));
  });
}
