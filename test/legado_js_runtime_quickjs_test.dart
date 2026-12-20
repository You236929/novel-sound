import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fqapp/services/legado_js_runtime.dart';
import 'package:fqapp/services/legado_js_runtime_quickjs.dart';

/// QuickJS（`flutter_qjs_next`）与纯 Dart 解释器的对拍。
///
/// 没有原生库时（没跑 `tool/build_quickjs_native.sh`、或平台不支持）整组跳过，
/// 引擎本身也会自动回落到解释器，所以缺库不影响其它用例。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  QuickJsJsRuntime? probe;
  try {
    probe = QuickJsJsRuntime();
  } catch (_) {
    probe = null;
  }
  probe?.dispose();
  final quickJsMissing = probe == null;

  test('同步/异步语义与解释器一致', () async {
    final script = r'''
(function(){
  var out = [];
  out.push(String(1+1));
  out.push([3,1,2].sort().join(','));
  var re = /(\d+)-(\d+)/g;
  out.push(JSON.stringify('a1-2b3-4'.match(re)));
  out.push(String(sendMessage('echo','ping')));
  return out.join('|');
})()
''';
    String run(LegadoJsRuntime rt) {
      rt.onMessage('echo', (args) => 'got:$args');
      final value = rt.eval(script);
      rt.dispose();
      return value.toString();
    }

    final interpreter = run(InterpreterJsRuntime());
    final quick = run(QuickJsJsRuntime());
    // 单参数宿主调用的包装形式不同：解释器给 `[msg]`，QuickJS 直接给 msg
    // （引擎的 `_args` 两种都收），比较时把包装去掉。
    String norm(String v) => v.replaceAll('[', '').replaceAll(']', '');
    expect(norm(quick), norm(interpreter));
  }, skip: quickJsMissing ? '缺少 QuickJS 原生库：先跑 tool/build_quickjs_native.sh' : null);

  final fixture = File('.fixtures/src/s13.json');
  test('jsLib 的 FQ_sEnc 在 QuickJS 上逐字节一致', () {
    final raw = jsonDecode(File('.fixtures/src/s13.json').readAsStringSync());
    final src = (raw is List ? raw.first : raw) as Map<String, dynamic>;
    final jsLib = src['jsLib'] as String;
    const script = r'''
(function(){
  var rounds = FQ_srk(FQ_unhex(FQ_SK));
  var blk = '';
  for (var j=0;j<16;j++) blk += String.fromCharCode((4*37+j*11)&255);
  var o = __fqSEncJs(blk, rounds), h = '';
  for (var i=0;i<16;i++){ var v = o.charCodeAt(i)&255; h += (v<16?'0':'')+v.toString(16); }
  return h;
})()
''';
    final rt = QuickJsJsRuntime();
    try {
      rt.eval('var java = {log:function(){}};\n$jsLib');
      expect(rt.eval(script), '2fd8a41713c9d508f995ef9fc91835cf');
    } finally {
      rt.dispose();
    }
  }, skip: quickJsMissing
          ? '缺少 QuickJS 原生库'
          : (fixture.existsSync() ? null : '.fixtures/src/s13.json 不在（样例素材不入库）'));

  /// 大字符串（目录/正文回包）走「JS 函数调用 + 原生字符串」进 JS，不再拼进
  /// 源码字面量：1.2MB 的回包原来光注入就要 80~120ms，现在是几十毫秒。
  /// 各类型语义必须和以前一致（数字/布尔/null/对象/数组/字符串）。
  test('setGlobal 大字符串与各类型都能原样进 JS', () {
    final rt = QuickJsJsRuntime();
    try {
      final big = List<String>.filled(100000, '章节标题').join('|');
      rt.setGlobal('big', big);
      expect(rt.eval('String(big.length)').toString(), '${big.length}');
      expect(
        rt.eval('(function(){return big.slice(-4);})()').toString(),
        '章节标题',
      );

      rt.setGlobal('obj', {
        'name': '书1',
        'list': [1, 2],
      });
      expect(
        rt.eval('(function(){return obj.name+"/"+obj.list.length;})()').toString(),
        '书1/2',
      );
      rt.setGlobal('num', 42);
      expect(rt.eval('String(num)').toString(), '42');
      rt.setGlobal('flag', true);
      expect(rt.eval('String(flag)').toString(), 'true');
      rt.setGlobal('nothing', null);
      expect(rt.eval('String(nothing)').toString(), 'null');
    } finally {
      rt.dispose();
    }
  }, skip: quickJsMissing ? '缺少 QuickJS 原生库：先跑 tool/build_quickjs_native.sh' : null);
}