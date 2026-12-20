import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import 'package:http/http.dart' as http;

import '../models/legado_book_source.dart';
import 'legado_http_client.dart';
import 'legado_js_engine.dart';
import 'legado_source_store.dart';

/// 把书源 JS 求值放到一个长驻后台 isolate 里跑。
///
/// > 现状（2026-12）：**默认不启用，仅作兜底保留**。
/// > JS 引擎切到 QuickJS（`flutter_qjs_next`）后，番茄正文 `runOnce` 从 565ms
/// > 降到 19ms、整章 777ms→184ms，isolate 能省的已不足一帧，代价（变量进出
/// > 序列化、后台 isolate 无平台通道）反而更显眼。入口开关见
/// > `LegadoBookService.useIsolateForContent`，只有「纯 JS 仍很重」的源才建议打开。
///
/// 目的：`js_interpreter` 是纯 Dart 的解释器，正常一条规则的求值要几百毫秒，
/// 番茄正文这种带签名/解密的更要 500ms 以上。跑在 UI isolate 上就是掉帧；
/// 搬到后台 isolate，主线程这段时间可以照常渲染。
///
/// 边界很硬，也因此接口只能是「数据进、数据出」：
/// - 进去：书源 JSON、书源变量、上下文（baseUrl/book/chapter）、规则代码；
/// - 出来：结果（字符串 / 字符串数组）、被脚本改写过的书源变量、baseUrl。
/// - UI 回调（toast、登录弹窗、浏览器）不跨 isolate，在 worker 里是空实现；
///   需要的地方由主 isolate 自己处理。
///
/// 书源变量在 worker 里只留内存（[LegadoSourceStore.isolateMode]），求值结束
/// 后随结果一起回传，由主 isolate 落盘——后台 isolate 没有平台通道，写不了
/// SharedPreferences。
class LegadoJsWorker {
  LegadoJsWorker._(this._isolate, this._inbox);

  final Isolate _isolate;
  final ReceivePort _inbox;
  final Map<int, Completer<LegadoJsWorkerResult>> _pending = {};
  final Completer<SendPort> _ready = Completer<SendPort>();
  int _nextId = 1;
  bool _closed = false;

  /// 启动一个常驻 worker。整个 App 复用一个即可：解释器、jsLib 编译结果都留在
  /// isolate 里，第二条规则不用重新 bootstrap。
  static Future<LegadoJsWorker> spawn() async {
    final inbox = ReceivePort();
    final isolate = await Isolate.spawn(_workerMain, inbox.sendPort);
    final worker = LegadoJsWorker._(isolate, inbox);
    worker._listen();
    return worker;
  }

  void _listen() {
    _inbox.listen((dynamic message) {
      if (message is SendPort) {
        if (!_ready.isCompleted) _ready.complete(message);
        return;
      }
      if (message is! Map) return;
      final id = message['id'];
      final completer = _pending.remove(id);
      if (completer == null) return;
      final error = message['error'];
      if (error != null) {
        completer.completeError(StateError(error.toString()));
        return;
      }
      completer.complete(
        LegadoJsWorkerResult(
          result: message['result'],
          sourceValues: <String, String>{
            for (final e
                in (message['sourceValues'] as Map? ?? const {}).entries)
              e.key.toString(): e.value?.toString() ?? '',
          },
          baseUrl: message['baseUrl']?.toString() ?? '',
        ),
      );
    });
  }

  /// 在 worker 里求值一条规则。
  Future<LegadoJsWorkerResult> eval({
    required String sourceJson,
    required String sourceKey,
    required String code,
    required String baseUrl,
    Map<String, String> sourceValues = const <String, String>{},
    Map<String, dynamic> book = const <String, dynamic>{},
    Map<String, dynamic> chapter = const <String, dynamic>{},
  }) async {
    if (_closed) {
      throw StateError('LegadoJsWorker 已关闭');
    }
    final outbox = await _ready.future;
    final id = _nextId++;
    final completer = Completer<LegadoJsWorkerResult>();
    _pending[id] = completer;
    outbox.send(<String, dynamic>{
      'id': id,
      'code': code,
      'sourceJson': sourceJson,
      'sourceKey': sourceKey,
      'baseUrl': baseUrl,
      'sourceValues': sourceValues,
      'book': book,
      'chapter': chapter,
      // 回包走主 isolate 的端口：worker 自己的端口只用来收指令，回给自己会死循环。
      'replyTo': _inbox.sendPort,
    });
    return completer.future;
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _isolate.kill(priority: Isolate.immediate);
    _inbox.close();
  }
}

/// worker 返回的一次求值结果。
class LegadoJsWorkerResult {
  const LegadoJsWorkerResult({
    required this.result,
    required this.sourceValues,
    required this.baseUrl,
  });

  final dynamic result;
  final Map<String, String> sourceValues;
  final String baseUrl;
}

Future<void> _workerMain(SendPort setup) async {
  final commands = ReceivePort();
  setup.send(commands.sendPort);
  LegadoSourceStore.isolateMode = true;
  final engine = LegadoJsEngine(
    httpClient: LegadoHttpClient(client: http.Client()),
  );
  await for (final dynamic message in commands) {
    if (message is! Map) continue;
    final reply = (message['replyTo'] as SendPort?) ?? setup;
    final id = message['id'];
    try {
      final source = LegadoBookSource.parseJsonText(
        message['sourceJson'].toString(),
      ).first;
      // 书源变量按引擎认的 key 存：`LegadoBookSource.sourceKey` 才是引擎写读
      // 用的那个（由 bookSourceUrl 规范化而来），直接传进来的字符串可能对不上。
      final sourceKey = source.sourceKey;
      final values = <String, String>{
        for (final e in (message['sourceValues'] as Map? ?? const {}).entries)
          e.key.toString(): e.value?.toString() ?? '',
      };
      LegadoSourceStore.instance.seedSourceValues(sourceKey, values);
      final ctx = LegadoJsContext(
        source: source,
        baseUrl: message['baseUrl']?.toString() ?? '',
        book: <String, dynamic>{
          for (final e in (message['book'] as Map? ?? const {}).entries)
            e.key.toString(): e.value,
        },
        chapter: <String, dynamic>{
          for (final e in (message['chapter'] as Map? ?? const {}).entries)
            e.key.toString(): e.value,
        },
      );
      final result = await engine.eval(message['code'].toString(), ctx);
      reply.send(<String, dynamic>{
        'id': id,
        'result': _encodeResult(result),
        'sourceValues': LegadoSourceStore.instance.getSourceValuesSync(
          sourceKey,
        ),
        'baseUrl': ctx.baseUrl,
      });
    } catch (error) {
      reply.send(<String, dynamic>{'id': id, 'error': error.toString()});
    }
  }
}

/// 结果只回传可跨 isolate 的原语：字符串 / 字符串数组 / JSON 文本。
dynamic _encodeResult(dynamic value) {
  if (value == null || value is String || value is num || value is bool) {
    return value;
  }
  if (value is List) {
    return value.map((e) => e?.toString() ?? '').toList(growable: false);
  }
  try {
    return jsonEncode(value);
  } catch (_) {
    return value.toString();
  }
}