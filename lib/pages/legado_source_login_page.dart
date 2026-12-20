import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../models/legado_book_source.dart';
import '../models/legado_login_ui.dart';
import '../services/legado_login_service.dart';

/// Login UI for a Legado book source.
///
/// Rendering follows Legado's `loginUi` protocol:
/// * v1 — a JSON array of rows (`text` / `password` / `toggle` / `select` /
///   `label` / `button`); buttons run `loginUrl` JS with `result` = form values.
/// * v2 — `loginUi` is `{"version":2}`; rows come from `loginUi(state)` and
///   buttons dispatch `loginAction(action, state, form)`.
///
/// "登录" stores the form as `loginInfo` and then executes the source's
/// `login()` function, exactly like Legado's `SourceLoginDialog`.
class LegadoSourceLoginPage extends StatefulWidget {
  const LegadoSourceLoginPage({super.key, required this.source});

  final LegadoBookSource source;

  @override
  State<LegadoSourceLoginPage> createState() => _LegadoSourceLoginPageState();
}

class _LegadoSourceLoginPageState extends State<LegadoSourceLoginPage> {
  final LegadoLoginService _service = LegadoLoginService();
  final Map<String, TextEditingController> _controllers = {};
  final Map<String, String> _values = {};
  final List<String> _logs = [];

  List<LegadoLoginField> _rows = const [];

  /// 动态显示名缓存（键为行 `name`，值由 `viewName` 表达式求出）。
  final Map<String, String> _labels = {};
  bool _isV2 = false;
  bool _loading = true;
  bool _busy = false;
  String _error = '';
  String _stateJson = '{}';

  LegadoBookSource get _source => widget.source;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    for (final c in _controllers.values) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _load({List<String>? extraLogs}) async {
    setState(() {
      _loading = true;
      _error = '';
    });
    final stored = await _service.storedForm(_source);
    final ui = await _service.loadUi(
      _source,
      stateJson: _stateJson,
      form: stored,
      initialLogs: extraLogs ?? const [],
    );
    if (!mounted) return;
    _logs
      ..clear()
      ..addAll(ui.logs);
    final rows = ui.rows ?? const <LegadoLoginField>[];
    _isV2 = LegadoLoginUi.detectV2(_source.loginUi);
    _rows = rows;
    for (final row in rows) {
      if (!row.isInput) continue;
      final key = row.formKey;
      final existing = _values[key];
      final renderValue = row.initialValue;
      final value = (renderValue.isNotEmpty)
          ? renderValue
          : (existing != null && existing.isNotEmpty)
          ? existing
          : (stored[key] ?? '');
      _values[key] = value;
      if (row.type != 'toggle' && row.type != 'select') {
        final controller = _controllers.putIfAbsent(
          key,
          () => TextEditingController(),
        );
        controller.text = value;
      }
    }
    setState(() {
      _loading = false;
      _error = ui.error;
    });
    unawaited(_refreshLabels());
  }

  /// 求值所有带 `viewName` 的行（Legado 用它把按钮名换成线路名、延迟等
  /// 动态文案；`java.reLoginView` 之后也要重新求值）。
  Future<void> _refreshLabels() async {
    final form = _collectForm();
    final pending = _rows.where(
      (row) => (row.viewName ?? '').trim().isNotEmpty,
    );
    if (pending.isEmpty) return;
    final resolved = <String, String>{};
    for (final row in pending) {
      final label = await _service.evaluateLabel(
        _source,
        row.viewName!,
        form: form,
        initialLogs: _logs,
      );
      if (label.isNotEmpty) resolved[row.name] = label;
    }
    if (!mounted || resolved.isEmpty) return;
    setState(() => _labels.addAll(resolved));
  }

  Map<String, String> _collectForm() {
    final form = <String, String>{};
    for (final row in _rows) {
      if (!row.isInput) continue;
      final key = row.formKey;
      if (row.type == 'text' || row.type == 'password') {
        form[key] = _controllers[key]?.text ?? _values[key] ?? '';
      } else {
        form[key] = _values[key] ?? row.initialValue;
      }
    }
    return form;
  }

  void _addLogs(List<String> lines) {
    if (!mounted) return;
    setState(() {
      for (final line in lines) {
        if (!_logs.contains(line)) _logs.add(line);
      }
    });
  }

  Future<void> _submit() async {
    if (_busy) return;
    setState(() => _busy = true);
    final form = _collectForm();
    if (_isV2) {
      final outcome = await _service.runActionV2(
        _source,
        'login',
        _stateJson,
        form,
        initialLogs: _logs,
      );
      if (!mounted) return;
      setState(() => _busy = false);
      _addLogs(outcome.logs);
      await _applyV2Result(outcome.result, form);
      return;
    }
    final result = await _service.submit(_source, form, initialLogs: _logs);
    if (!mounted) return;
    setState(() => _busy = false);
    _addLogs(result.logs);
    if (!result.ok) {
      _snack(result.message.isEmpty ? '登录失败' : result.message, error: true);
      return;
    }
    _snack(result.message.isEmpty ? '登录成功' : result.message);
  }

  Future<void> _applyV2Result(
    LegadoLoginActionResult parsed,
    Map<String, String> form,
  ) async {
    if (parsed.malformed) {
      _snack('loginAction 返回值不符合协议', error: true);
      return;
    }
    if (parsed.stateJson != null) {
      _stateJson = parsed.stateJson!;
      await _load();
    }
    if (parsed.error != null && parsed.error!.isNotEmpty) {
      _snack(parsed.error!.values.join('；'), error: true);
      return;
    }
    if (parsed.loginJson != null) {
      final saved = await _service.submit(_source, form, initialLogs: _logs);
      _addLogs(saved.logs);
      if (!saved.ok) {
        _snack(saved.message, error: true);
        return;
      }
      _snack('登录成功');
    }
    if (parsed.close && mounted) Navigator.of(context).maybePop();
  }

  Future<void> _runAction(LegadoLoginField row) async {
    if (_busy) return;
    final action = row.action?.trim() ?? '';
    if (action.isEmpty) return;
    setState(() => _busy = true);
    final form = _collectForm();
    if (_isV2) {
      final outcome = await _service.runActionV2(
        _source,
        action,
        _stateJson,
        form,
        initialLogs: _logs,
      );
      if (!mounted) return;
      setState(() => _busy = false);
      _addLogs(outcome.logs);
      await _applyV2Result(outcome.result, form);
      return;
    }
    final result = await _service.runAction(
      _source,
      action,
      form,
      isLongClick: false,
      initialLogs: _logs,
    );
    if (!mounted) return;
    setState(() => _busy = false);
    _addLogs(result.logs);
    // 书源常用 `java.reLoginView` 让面板按新状态重绘（例如测速后按钮名要换成
    // 「线路名 + 延迟」），这里重新求值 viewName。
    unawaited(_refreshLabels());
    if (!result.ok) {
      _snack(result.message.isEmpty ? '按钮脚本执行失败' : result.message, error: true);
    }
  }

  Future<void> _checkLogin() async {
    if (_busy) return;
    setState(() => _busy = true);
    final result = await _service.checkLogin(_source, initialLogs: _logs);
    if (!mounted) return;
    setState(() => _busy = false);
    _addLogs(result.logs);
    if (!result.ok) {
      _snack(result.message.isEmpty ? '检测脚本执行失败' : result.message, error: true);
      return;
    }
    final value = result.value.trim();
    if (value.isEmpty) {
      _snack('loginCheckJs 为空，无法检测');
    } else {
      _snack('loginCheckJs 返回：$value');
    }
  }

  Future<void> _logout() async {
    await _service.logout(_source);
    _values.clear();
    _stateJson = '{}';
    if (!mounted) return;
    _snack('已清除登录信息与 Cookie');
    await _load(extraLogs: ['[logout] 已清除登录信息、登录头与 Cookie']);
  }

  void _snack(String message, {bool error = false}) {
    if (!mounted) return;
    final theme = Theme.of(context);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: error ? theme.colorScheme.error : null,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text(
          '登录 · ${_source.bookSourceName}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: [
          PopupMenuButton<String>(
            onSelected: (value) {
              switch (value) {
                case 'check':
                  _checkLogin();
                  break;
                case 'copy_info':
                  Clipboard.setData(
                    ClipboardData(text: jsonEncode(_collectForm())),
                  );
                  _snack('已复制登录信息 JSON');
                  break;
                case 'copy_logs':
                  Clipboard.setData(ClipboardData(text: _logs.join('\n')));
                  _snack('已复制执行日志');
                  break;
                case 'logout':
                  _logout();
                  break;
              }
            },
            itemBuilder: (_) => [
              if (_source.loginCheckJs.trim().isNotEmpty)
                const PopupMenuItem(value: 'check', child: Text('检测登录态')),
              const PopupMenuItem(value: 'copy_info', child: Text('复制登录信息')),
              const PopupMenuItem(value: 'copy_logs', child: Text('复制执行日志')),
              const PopupMenuItem(value: 'logout', child: Text('清除登录信息')),
            ],
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
              children: [
                _buildHeader(theme),
                if (_error.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  _buildNotice(theme, _error, theme.colorScheme.error),
                ],
                if (_rows.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  _buildForm(theme),
                ],
                if (_rows.isEmpty) ...[
                  const SizedBox(height: 12),
                  _buildNotice(
                    theme,
                    '该书源未提供 loginUi 表单，可直接点「登录」执行 loginUrl 中的 login() 脚本。',
                    theme.colorScheme.primary,
                  ),
                ],
                const SizedBox(height: 20),
                _buildLogs(theme),
              ],
            ),
      bottomNavigationBar: SafeArea(
        minimum: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        child: Row(
          children: [
            Expanded(
              child: FilledButton.icon(
                onPressed: _busy ? null : _submit,
                icon: _busy
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.login, size: 18),
                label: Text(_isV2 ? '保存并登录' : '登录'),
              ),
            ),
            const SizedBox(width: 12),
            OutlinedButton(
              onPressed: _busy ? null : () => Navigator.of(context).maybePop(),
              child: const Text('完成'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader(ThemeData theme) {
    final mode = _isV2 ? 'loginUi v2（动态界面）' : 'loginUi v1';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          _source.bookSourceName,
          style: theme.textTheme.titleMedium?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 4),
        Text(
          '$mode · ${_source.bookSourceUrl}',
          style: theme.textTheme.bodySmall,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        if (_source.loginUrl.trim().isNotEmpty)
          Text(
            'loginUrl：${_source.loginUrl.trim().split('\n').first}',
            style: theme.textTheme.bodySmall,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
      ],
    );
  }

  Widget _buildNotice(ThemeData theme, String text, Color color) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: color.withValues(alpha: 0.3)),
      ),
      child: Text(text, style: theme.textTheme.bodySmall),
    );
  }

  /// 按书源的 flex 排版渲染整张表单。
  ///
  /// Legado 的登录界面是**一个** wrap flex 容器（`FlexboxLayout`）：所有行依次
  /// 流入，`layout_flexBasisPercent` 决定宽度占比（0.32 → 一行三个按钮），
  /// `layout_wrapBefore` 强制换行，`layout_flexGrow` 分配剩余空间。这里用
  /// `LegadoLoginLayout.lines` 先断行，再逐行用 `Row` 排布。
  Widget _buildForm(ThemeData theme) {
    const gap = 8.0;
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxWidth = constraints.maxWidth;
        final lines = LegadoLoginLayout.lines(_rows);
        final rendered = <Widget>[];
        for (final line in lines) {
          final usable = maxWidth - gap * (line.length - 1);
          final hasAuto = line.any((row) => !row.layout.hasBasis);
          final children = <Widget>[];
          for (var i = 0; i < line.length; i++) {
            final row = line[i];
            if (i > 0) children.add(const SizedBox(width: gap));
            final layout = row.layout;
            if (layout.hasBasis) {
              children.add(
                SizedBox(
                  width: (usable * layout.flexBasisPercent).clamp(0.0, usable),
                  child: _buildRow(theme, row),
                ),
              );
            } else if (hasAuto && line.length > 1) {
              final grow = layout.flexGrow > 0
                  ? (layout.flexGrow * 100).round()
                  : 1;
              children.add(Expanded(flex: grow, child: _buildRow(theme, row)));
            } else if (row.isButton) {
              // 没写宽度的按钮自己撑开一整行会很宽，也挤掉了后面还能并排的
              // 按钮：按文字宽度摆放，剩余空间留给对齐方式决定。
              children.add(
                Align(
                  alignment: _alignmentOf(layout),
                  child: _buildRow(theme, row, fillWidth: false),
                ),
              );
            } else {
              children.add(
                SizedBox(width: usable, child: _buildRow(theme, row)),
              );
            }
          }
          rendered.add(
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: children,
            ),
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var i = 0; i < rendered.length; i++) ...[
              if (i > 0) const SizedBox(height: 10),
              rendered[i],
            ],
          ],
        );
      },
    );
  }

  Alignment _alignmentOf(LegadoFlexChildStyle layout) {
    if (layout.isRightAligned) return Alignment.centerRight;
    if (layout.isCenterAligned) return Alignment.center;
    return Alignment.centerLeft;
  }

  String _labelOf(LegadoLoginField row) {
    final dynamicLabel = _labels[row.name];
    if (dynamicLabel != null && dynamicLabel.isNotEmpty) return dynamicLabel;
    return row.name;
  }

  /// [fillWidth] 为 false 时按钮按文字宽度渲染（书源没指定宽度的情况），
  /// 输入类控件始终占满可用宽度（Legado 里它们是 `match_parent`）。
  Widget _buildRow(
    ThemeData theme,
    LegadoLoginField row, {
    bool fillWidth = true,
  }) {
    final layout = row.layout;
    final label = _labelOf(row);
    final textAlign = layout.isRightAligned
        ? TextAlign.right
        : layout.isCenterAligned
        ? TextAlign.center
        : TextAlign.start;
    switch (row.type) {
      case 'label':
        return Text(
          label,
          textAlign: textAlign,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        );
      case 'button':
        final clickable = row.isClickable;
        final button = OutlinedButton(
          onPressed: !clickable || _busy ? null : () => _runAction(row),
          style: OutlinedButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
            visualDensity: VisualDensity.compact,
          ),
          child: Text(
            label,
            textAlign: textAlign,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodyMedium,
          ),
        );
        // 书源给了宽度（basis）时格子已经定好，按钮填满格子；没给就按文字
        // 宽度，一行里能并排就并排，不再独占一整行。
        return fillWidth
            ? SizedBox(width: double.infinity, child: button)
            : button;
      case 'toggle':
        final value = _values[row.formKey] == 'true';
        return InkWell(
          borderRadius: BorderRadius.circular(8),
          onTap: _busy
              ? null
              : () => setState(
                  () => _values[row.formKey] = value ? 'false' : 'true',
                ),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              children: [
                if (!layout.isRightAligned)
                  Expanded(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textAlign: textAlign,
                    ),
                  )
                else
                  const Spacer(),
                Switch(
                  value: value,
                  onChanged: _busy
                      ? null
                      : (v) => setState(
                          () => _values[row.formKey] = v ? 'true' : 'false',
                        ),
                ),
                if (layout.isRightAligned)
                  Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
              ],
            ),
          ),
        );
      case 'select':
        final choices = row.choices;
        final current = _values[row.formKey];
        return DropdownButtonFormField<String>(
          initialValue: choices.contains(current) ? current : null,
          isExpanded: true,
          decoration: InputDecoration(
            labelText: row.name,
            hintText: row.hint,
            border: const OutlineInputBorder(),
            isDense: true,
          ),
          items: [
            for (final choice in choices)
              DropdownMenuItem(
                value: choice,
                child: Text(choice, overflow: TextOverflow.ellipsis),
              ),
          ],
          onChanged: _busy
              ? null
              : (v) => setState(() => _values[row.formKey] = v ?? ''),
        );
      case 'password':
      case 'text':
      default:
        return TextField(
          controller: _controllers.putIfAbsent(
            row.formKey,
            () => TextEditingController(text: _values[row.formKey] ?? ''),
          ),
          enabled: !_busy,
          obscureText: row.type == 'password',
          textAlign: textAlign,
          decoration: InputDecoration(
            labelText: row.name,
            hintText: row.hint,
            border: const OutlineInputBorder(),
            isDense: true,
            suffixIcon: row.type == 'password'
                ? const Icon(Icons.lock_outline, size: 18)
                : null,
          ),
        );
    }
  }

  Widget _buildLogs(ThemeData theme) {
    return ExpansionTile(
      tilePadding: EdgeInsets.zero,
      initiallyExpanded: _logs.isNotEmpty,
      title: Text('执行日志（${_logs.length}）'),
      children: [
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(10),
          ),
          child: SelectableText(
            _logs.isEmpty ? '暂无输出' : _logs.join('\n'),
            style: theme.textTheme.bodySmall?.copyWith(fontFamily: 'monospace'),
          ),
        ),
      ],
    );
  }
}
