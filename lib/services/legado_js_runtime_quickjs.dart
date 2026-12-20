import 'dart:convert';

import 'package:flutter_qjs_next/flutter_qjs.dart';

import 'legado_js_runtime.dart';

/// QuickJS（`flutter_qjs_next`，原生 C 引擎）实现。
///
/// 实测（本机、`flutter test`、同一份 90KB jsLib）：
///
/// | 环节 | js_interpreter | QuickJS |
/// |---|---|---|
/// | jsLib 编译 | ~400ms | 4ms |
/// | `FQ_sEnc` 20 块 | 429ms | 3ms |
/// | `FQ_sm3` 400B ×10 | 1488ms | 6.7ms |
/// | `JSON.parse` 23KB | 70~300ms | 1.3ms |
/// | 同步 `sendMessage` 一次 | — | 18µs |
///
/// 也就是说「把 SM3 / 分组加密搬进 Dart」这类优化在 QuickJS 下不再划算，
/// 纯 JS 反而更快（省掉通道往返与字符串转换）。
class QuickJsJsRuntime implements LegadoJsRuntime {
  QuickJsJsRuntime([JavascriptRuntime? runtime])
    : _js = runtime ?? getJavascriptRuntime() {
    _installAsyncBridge();
  }

  final JavascriptRuntime _js;

  /// async 求值时存放结果的全局槽位。
  static const String _doneSlot = '__legadoQjsAsyncDone';
  static const String _valueSlot = '__legadoQjsAsyncValue';
  static const String _errorSlot = '__legadoQjsAsyncError';

  final Map<String, dynamic Function(dynamic)> _handlers = {};
  final List<void Function()> _outbox = [];
  int _seq = 0;

  /// `sendMessageAsync` 是 `js_interpreter` 的内建（异步通道 → Promise），
  /// QuickJS 没有，这里用「同步登记 + 宿主异步完成后回调 resolve」补出来：
  ///
  ///   1. JS 调 `sendMessageAsync(ch, a, b)` → 同步 `sendMessage('__legado_async_begin')`
  ///      拿到一个 id，同时返回一个挂起的 Promise；
  ///   2. Dart 侧把 a、b 交给注册的异步 handler，完成后把结果排进 `_outbox`；
  ///   3. 求值循环每轮先清 `_outbox`（调 `__legadoQjsResolve`），再跑微任务。
  void _installAsyncBridge() {
    _js.onMessage('__legado_async_begin', (dynamic args) {
      // flutter_qjs 有时会把 JSON 文本直接解成 Map 再交过来，两种都收。
      final spec = args is String
          ? jsonDecode(args) as Map<String, dynamic>
          : Map<String, dynamic>.from(args as Map);
      final channel = spec['c'] as String;
      final rawArgs = spec['a'] as List? ?? const [];
      final id = '${++_seq}';
      final handler = _handlers[channel];
      if (handler == null) {
        _reject(id, 'no such host channel: $channel');
        return id;
      }
      dynamic result;
      try {
        result = handler(rawArgs.length == 1 ? rawArgs.first : rawArgs);
      } catch (error) {
        _reject(id, error.toString());
        return id;
      }
      if (result is Future) {
        result.then(
          (value) => _resolve(id, value),
          onError: (Object error) => _reject(id, error.toString()),
        );
      } else {
        _resolve(id, result);
      }
      return id;
    });

    _js.evaluate(r'''
(function () {
  var waiters = {};
  var raw = globalThis.sendMessage;
  globalThis.__legadoQjsRawSend = raw;
  globalThis.__legadoQjsResolve = function (id, json) {
    var w = waiters[id];
    if (!w) return;
    delete waiters[id];
    var value;
    try { value = JSON.parse(json); } catch (e) { value = json; }
    w.res(value);
  };
  globalThis.__legadoQjsReject = function (id, message) {
    var w = waiters[id];
    if (!w) return;
    delete waiters[id];
    w.rej(new Error(message));
  };
  globalThis.__legadoQjsPending = function () {
    var n = 0;
    for (var k in waiters) { if (waiters.hasOwnProperty(k)) n++; }
    return n;
  };
  // 宿主回包是「原样的字符串」时（`java.ajax` 的响应体就是），直接交过去，
  // 省掉一次 Dart `jsonEncode` + 一次 JS `JSON.parse`（1.2MB 目录回包约 30ms）。
  globalThis.__legadoQjsResolveStr = function (id, value) {
    var w = waiters[id];
    if (!w) return;
    delete waiters[id];
    w.res(String(value));
  };
  // 宿主注入全局值：参数是 JSON 文本，由 Dart 侧原生传进来（不走源码字面量，
  // 见 setGlobal 的说明）。
  globalThis.__legadoQjsSetGlobal = function (name, text) {
    var v;
    try { v = JSON.parse(text); } catch (e) { v = text; }
    globalThis[name] = v;
  };
  // 书源的 `sendMessage(ch, a, b, c)` 是变参：原生 sendMessage 只收两个参数，
  // 所以统一打包成参数数组，由 Dart 侧按「1 个参数就拆开、多个参数给 List」
  // 还原成 js_interpreter 的语义。
  globalThis.sendMessage = function (channel) {
    var args = [];
    for (var i = 1; i < arguments.length; i++) args.push(arguments[i]);
    return raw(channel, JSON.stringify(args));
  };
  globalThis.sendMessageAsync = function (channel) {
    var args = [];
    for (var i = 1; i < arguments.length; i++) args.push(arguments[i]);
    var id = String(raw('__legado_async_begin', JSON.stringify({c: String(channel), a: args})));
    return new Promise(function (res, rej) { waiters[id] = {res: res, rej: rej}; });
  };
})();
''');
    _setGlobalFn = _capture('__legadoQjsSetGlobal');
    _resolveFn = _capture('__legadoQjsResolve');
    _rejectFn = _capture('__legadoQjsReject');
    _resolveStrFn = _capture('__legadoQjsResolveStr');
  }

  JSInvokable? _setGlobalFn;
  JSInvokable? _resolveFn;
  JSInvokable? _rejectFn;
  JSInvokable? _resolveStrFn;

  /// 抓到 prelude 里的 JS 函数，之后用 [JSInvokable.invoke] 调用它：
  /// 参数走 FFI 的 Dart→JS 值转换（字符串是 `jsNewString`，一次 UTF8 拷贝），
  /// 不用把内容拼进源码再让 QuickJS 解析一遍字面量。
  JSInvokable? _capture(String name) {
    try {
      final v = _js.evaluate('globalThis.$name').rawResult;
      return v is JSInvokable ? v : null;
    } catch (_) {
      return null;
    }
  }

  void _resolve(String id, Object? value) {
    if (value is String) {
      final strFn = _resolveStrFn;
      if (strFn != null) {
        _outbox.add(() {
          if (_disposed) return;
          strFn.invoke([id, value]);
        });
        return;
      }
    }
    String json;
    try {
      json = jsonEncode(value);
    } catch (_) {
      json = jsonEncode(value?.toString());
    }
    _outbox.add(() {
      if (_disposed) return;
      final fn = _resolveFn;
      if (fn != null) {
        try {
          fn.invoke([id, json]);
          return;
        } catch (_) {}
      }
      _js.evaluate(
        '__legadoQjsResolve(${jsonEncode(id)}, ${jsonEncode(json)})',
      );
    });
  }

  void _reject(String id, String message) {
    _outbox.add(() {
      if (_disposed) return;
      final fn = _rejectFn;
      if (fn != null) {
        try {
          fn.invoke([id, message]);
          return;
        } catch (_) {}
      }
      _js.evaluate(
        '__legadoQjsReject(${jsonEncode(id)}, ${jsonEncode(message)})',
      );
    });
  }

  bool _disposed = false;

  @override
  bool get isQuickJs => true;

  @override
  dynamic eval(String code) {
    final result = _js.evaluate(_sanitize(code));
    if (result.isError) {
      throw LegadoJsRuntimeException(
        result.stringResult,
        cause: result.rawResult,
      );
    }
    return result.rawResult;
  }

  @override
  Future<dynamic> evalAsync(String code) async {
    var body = code.trimLeft();
    // 引擎传进来的是 `await (async function(){...})` 形态：QuickJS 的普通脚本
    // 求值不接受顶层 `await`，所以剥掉它再塞进一个 async IIFE。
    if (body.startsWith('await ')) body = body.substring(6).trimLeft();

    body = _sanitize(body);
    final boot = _js.evaluate('''
globalThis.$_doneSlot = false;
globalThis.$_valueSlot = null;
globalThis.$_errorSlot = null;
(async function () {
  try {
    globalThis.$_valueSlot = await ($body);
  } catch (e) {
    // `String(e)` 带上 TypeError / ReferenceError 这类名字，`e.stack` 带位置；
    // 只取其中一个都会让上层把「类型错误」显示成一句没有名字的堆栈。
    globalThis.$_errorSlot = (e && e.stack) ? (String(e) + '\\n' + e.stack) : String(e);
  }
  globalThis.$_doneSlot = true;
})();
0;
''');
    if (boot.isError) {
      throw LegadoJsRuntimeException(boot.stringResult, cause: boot.rawResult);
    }

    // 两件事轮流做：把宿主的异步回包送进 JS（`_outbox`），再跑 QuickJS 的
    // 微任务队列。网络类的 `sendMessageAsync` 是真异步，所以要真的让出
    // Dart 事件循环，不能像同步通道那样空转到队列为空。
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    var idle = 0;
    while (DateTime.now().isBefore(deadline)) {
      if (_read<bool>(_doneSlot) == true) break;
      final flushed = _flushOutbox();
      final jobs = _js.executePendingJobs();
      if (flushed || jobs > 0) {
        idle = 0;
        continue;
      }
      // 还有挂起的宿主回包：让出事件循环等它落地。
      final waiters = _pendingWaiterCount();
      if (waiters > 0) {
        await Future<void>.delayed(Duration.zero);
        idle = 0;
        continue;
      }
      if (++idle > 50) break;
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    if (_read<bool>(_doneSlot) != true) {
      throw LegadoJsRuntimeException('async 脚本求值超时（宿主通道未回来）');
    }
    final error = _read<Object?>(_errorSlot);
    if (error != null) {
      throw LegadoJsRuntimeException(error.toString());
    }
    return _read<Object?>(_valueSlot);
  }

  /// QuickJS 的源码是 C 字符串：NUL 会把脚本从中间截断（报
  /// `SyntaxError: unexpected end of string`）。书源里 `'\u0000\u00ff'` 这种
  /// 字符字面量会出现真的控制字符，这里把源里的控制字符改写成 `\uXXXX`
  /// 转义——在字符串字面量里语义完全等价。
  static String _sanitize(String code) {
    if (!code.contains(RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f]'))) {
      return code;
    }
    return code.replaceAllMapped(
      RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f]'),
      (m) => '\\u${m.group(0)!.codeUnitAt(0).toRadixString(16).padLeft(4, '0')}',
    );
  }

  bool _flushOutbox() {
    if (_outbox.isEmpty) return false;
    final pending = List<void Function()>.from(_outbox);
    _outbox.clear();
    for (final task in pending) {
      task();
    }
    return true;
  }

  int _pendingWaiterCount() {
    final r = _js.evaluate('__legadoQjsPending()');
    final v = r.rawResult;
    return v is num ? v.toInt() : 0;
  }

  T? _read<T>(String slot) {
    final result = _js.evaluate('globalThis.$slot');
    if (result.isError) {
      throw LegadoJsRuntimeException(result.stringResult);
    }
    final value = result.rawResult;
    return value is T ? value : null;
  }

  @override
  void setGlobal(String name, Object? value) {
    // 引擎灌进来的都是 JSON 形态的数据（书、章节、结果、页码等）。
    // 走 `__legadoQjsSetGlobal(name, text)`：文本由 FFI 原样传成 JS 字符串，
    // 再由 JS 自己 `JSON.parse`（1.2MB 约 10ms）。原来的写法是把它拼成
    // `globalThis["x"] = "…1.2MB…"` 让 QuickJS 解析源码字面量，实测单次
    // 80~120ms——目录这种大回包光是注入就要两三百毫秒。
    final text = _encode(value);
    final fn = _setGlobalFn;
    if (fn != null) {
      try {
        fn.invoke([name, text]);
        return;
      } catch (_) {}
    }
    _js.evaluate('globalThis[${jsonEncode(name)}] = $text');
  }

  static String _encode(Object? value) {
    if (value == null) return 'null';
    if (value is num || value is bool) return value.toString();
    if (value is String) return jsonEncode(value);
    try {
      return jsonEncode(value);
    } catch (_) {
      return jsonEncode(value.toString());
    }
  }

  @override
  dynamic getGlobal(String name) {
    final result = _js.evaluate('globalThis[${jsonEncode(name)}]');
    if (result.isError) {
      throw LegadoJsRuntimeException(result.stringResult);
    }
    return result.rawResult;
  }

  @override
  dynamic onMessage(String channel, dynamic Function(dynamic) handler) {
    _handlers[channel] = handler;
    _js.onMessage(channel, (dynamic payload) {
      // prelude 把 `sendMessage(ch, ...)` 的实参打包成数组送过来：一个参数
      // 就拆开（和 js_interpreter 的 `_args` 一致），多个原样给 List。
      if (payload is List) {
        return handler(payload.length == 1 ? payload.first : payload);
      }
      return handler(payload);
    });
    return null;
  }

  @override
  void dispose() {
    _disposed = true;
    _outbox.clear();
    _js.dispose();
  }
}