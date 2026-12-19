import 'dart:io';

import 'package:js_interpreter/js_interpreter.dart';

/// 书源脚本求值用的运行时抽象。
///
/// 之前引擎直接吃 `js_interpreter` 的 `JSInterpreter`，一个纯 Dart 的 ES6+
/// 解释器：一条番茄正文规则光跑 JS 就要 570ms（72 轮 Feistel 分组加密 429ms、
/// SM3 10 次 1488ms），只能靠「把热函数搬进 Dart」和「把求值搬进 isolate」
/// 绕着走。
///
/// 这里把引擎用到的那点表面积（eval / evalAsync / setGlobal / onMessage）
/// 收成一个接口，让 QuickJS（原生 C 引擎，实测同一段 JS 快两个数量级）能直接
/// 换进来，`js_interpreter` 保留为兜底实现。
///
/// 约定：返回值一律是 Dart 原生值（num/String/bool/null/List/Map）。
/// `js_interpreter` 那套 `JSValue` 由调用方通过 [isInterpreterValue] 判断，
/// 引擎里的 `_jsToDart` 已同时兼容两种形态。
abstract class LegadoJsRuntime {
  /// 全局开关：为 true 时新建会话走 QuickJS。
  ///
  /// 默认 QuickJS；`LEGADO_JS_ENGINE=interpreter` 可强制退回纯 Dart 解释器
  /// （排障、以及 `flutter test` 没编原生库的机器）。
  static bool preferQuickJs =
      Platform.environment['LEGADO_JS_ENGINE'] != 'interpreter';

  /// 执行一段脚本，返回 Dart 值。
  ///
  /// 抛出的异常统一是 [LegadoJsRuntimeException]。
  dynamic eval(String code);

  /// 执行一段脚本并等待 Promise。
  ///
  /// 书源里 `await java.ajax(...)` 形式的代码走这里。
  Future<dynamic> evalAsync(String code);

  /// 设一个全局变量。
  void setGlobal(String name, Object? value);

  /// 读一个全局变量（脚本 `baseUrl = ...` 这类就地改写的回传）。
  dynamic getGlobal(String name);

  /// 注册一个 JS 可 `sendMessage(channel, ...)` 的同步回调。
  dynamic onMessage(String channel, dynamic Function(dynamic) handler);

  /// 释放原生资源；`js_interpreter` 无需处理。
  void dispose();

  /// 是否 QuickJS 实现（日志/指标用）。
  bool get isQuickJs;
}

/// 运行时异常。
class LegadoJsRuntimeException implements Exception {
  LegadoJsRuntimeException(this.message, {this.cause});

  final String message;
  final Object? cause;

  @override
  String toString() => message;
}

/// 判断一个值是不是解释器的 JS 对象（不是 Dart 原生值）。
bool isInterpreterValue(dynamic value) =>
    value is JSValue || value is JSObject || value is JSArray;

/// `js_interpreter` 实现：直接转给 [JSInterpreter]。
class InterpreterJsRuntime implements LegadoJsRuntime {
  InterpreterJsRuntime([JSInterpreter? interpreter])
    : _interpreter = interpreter ?? JSInterpreter();

  final JSInterpreter _interpreter;

  JSInterpreter get interpreter => _interpreter;

  @override
  bool get isQuickJs => false;

  @override
  dynamic eval(String code) => _interpreter.eval(code);

  @override
  Future<dynamic> evalAsync(String code) => _interpreter.evalAsync(code);

  @override
  void setGlobal(String name, Object? value) =>
      _interpreter.setGlobal(name, value);

  @override
  dynamic getGlobal(String name) => _interpreter.getGlobal(name);

  @override
  dynamic onMessage(String channel, dynamic Function(dynamic) handler) =>
      _interpreter.onMessage(channel, handler);

  @override
  void dispose() {}
}