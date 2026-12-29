import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/config/dsh_provider_profile.dart';
import '../../core/config/router_model_config.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import 'app_button.dart';
import 'app_center_dialog.dart';
import 'app_confirm_dialog.dart';
import 'app_dialog_actions.dart';
import 'app_input.dart';
import 'app_loading_state.dart';

typedef ModelValues = Map<String, Object?>;
typedef ModelCommand = Future<ModelValues> Function(ModelValues);
typedef ModelOption = ({RouterModelConfig config, String label});

List<ModelValues> sourcesOf(ModelValues? directory) =>
    (directory?['sources'] as List? ?? const []).cast<ModelValues>();

List<ModelOption> modelsOf(ModelValues? source) {
  final options = <ModelOption>[];
  for (final raw in (source?['models'] as List? ?? const [])) {
    final config = RouterModelConfig.tryParse(raw);
    if (config == null) continue;
    final label = raw is Map ? raw['modelLabel'] : null;
    options.add((
      config: config,
      label: label is String && label.trim().isNotEmpty
          ? label
          : config.defaultModelId,
    ));
  }
  return options;
}

String sourceName(ModelValues data) {
  final name = data['name'];
  if (name is String && name.trim().isNotEmpty) return name;
  return modelsOf(data).firstOrNull?.config.providerDisplayName ?? '模型服务';
}

String _protocolName(DshProviderApi api) => switch (api) {
  DshProviderApi.openaiCompletions => 'OpenAI Chat Completions',
  DshProviderApi.openaiResponses => 'OpenAI Responses',
  DshProviderApi.anthropicMessages => 'Anthropic Messages',
};

/// 供应商与当前对话选择分开。这里仅维护服务和目录。
class PartnerModelManager extends StatefulWidget {
  const PartnerModelManager({
    super.key,
    required this.command,
    this.localMagpie,
    this.onSaved,
    this.initialSource,
    this.add = false,
  });
  final ModelCommand command;
  final Uri? localMagpie;
  final VoidCallback? onSaved;
  final ModelValues? initialSource;
  final bool add;
  static Future<bool> open(
    BuildContext context,
    ModelCommand command, {
    Uri? localMagpie,
    ModelValues? initialSource,
    bool add = false,
  }) async {
    var saved = false;
    await AppCenterDialog.showSteps<void>(
      context,
      builder: (_) => PartnerModelManager(
        command: command,
        localMagpie: localMagpie,
        initialSource: initialSource,
        add: add,
        onSaved: () {
          saved = true;
        },
      ),
    );
    return saved;
  }

  @override
  State<PartnerModelManager> createState() => _ProvidersState();
}

class _ProvidersState extends State<PartnerModelManager> {
  ModelValues? _book, _source;
  final _name = TextEditingController(),
      _url = TextEditingController(),
      _key = TextEditingController(),
      _manual = TextEditingController();
  final _scroll = ScrollController();
  List<ModelOption> _items = [];
  String? _error, _message;
  bool _failedProbe = false;
  bool _editing = false,
      _busy = false,
      _magpie = false,
      _refresh = false,
      _manualOpen = false,
      _showAll = false;
  DshProviderApi _protocol = DshProviderApi.openaiCompletions;
  bool get _standalone => widget.initialSource != null || widget.add;
  List<String> get _ids => _manual.text
      .split(RegExp(r'[\n,，]'))
      .map((id) => id.trim())
      .where((id) => id.isNotEmpty)
      .toSet()
      .toList();
  bool get _same =>
      _source?['protocol'] == _protocol.wire &&
      _url.text.trim() ==
          modelsOf(_source).firstOrNull?.config.baseUrl.toString();
  bool get _retain => _same && _source?['hasKey'] == true;
  bool get _local => {
    'localhost',
    '127.0.0.1',
    '::1',
  }.contains(Uri.tryParse(_url.text.trim())?.host);
  @override
  void initState() {
    super.initState();
    _read();
  }

  @override
  void dispose() {
    for (final c in [_name, _url, _key, _manual, _scroll]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<ModelValues?> _call(ModelValues params) async {
    if (_busy) return null;
    setState(() {
      _busy = true;
      _error = null;
      _message = null;
    });
    try {
      final response = await widget.command(params);
      if (!mounted) return null;
      if (response['error'] case final String reason) {
        setState(() => _error = reason);
        return null;
      }
      return response;
    } catch (_) {
      if (mounted) setState(() => _error = '电脑没有确认这次操作，请重新连接后再试。');
      return null;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _read() async {
    final data = await _call({'action': 'read'});
    if (data == null || !mounted) return;
    setState(() => _book = data);
    if (widget.add) {
      _edit(null);
    } else if (widget.initialSource case final initial?) {
      final existing = sourcesOf(data)
          .where((s) => s['id'] == initial['id'])
          .firstOrNull;
      if (existing == null) {
        setState(() => _error = '这家供应商已经移除。');
        return;
      }
      _edit(existing);
    }
  }

  void _top() {
    if (_scroll.hasClients) _scroll.jumpTo(0);
  }

  void _back() {
    _key.clear();
    if (_standalone) {
      Navigator.of(context).pop();
      return;
    }
    _top();
    setState(() {
      _editing = false;
      _error = null;
      _message = null;
    });
  }

  void _edit(ModelValues? source, {bool magpie = false}) {
    _top();
    setState(() {
      _source = source;
      _failedProbe = false;
      _editing = true;
      _error = null;
      _message = null;
      _refresh = false;
      _manualOpen = false;
      _showAll = false;
      _items = modelsOf(source);
      _name.text = source == null
          ? (magpie ? 'Magpie' : '')
          : sourceName(source);
      _url.text = magpie
          ? widget.localMagpie.toString()
          : _items.firstOrNull?.config.baseUrl.toString() ?? '';
      _magpie = magpie || source?['magpie'] == true;
      _protocol =
          DshProviderApi.tryParse(source?['protocol']) ??
          DshProviderApi.openaiCompletions;
      _key.clear();
      _manual.clear();
    });
  }

  void _changed({bool addressChanged = false}) {
    if (addressChanged) _key.clear();
    _error = null;
    _message = null;
    _refresh = false;
    _items = [];
    _showAll = false;
  }

  ModelValues _request(String action) => {
    'action': action,
    'version': _book?['version'],
    if (_source != null) ...{
      'source': _source!['id'],
      'revision': _source!['revision'],
    },
    'name': _name.text.trim().isNotEmpty
        ? _name.text.trim()
        : Uri.tryParse(_url.text.trim())?.authority,
    'address': _url.text.trim(),
    'protocol': _protocol.wire,
    if (!_retain || _key.text.isNotEmpty) 'key': _key.text.trim(),
    if (_magpie) 'magpie': true,
    if (_ids.isNotEmpty) 'manualIds': _ids,
  };
  Widget? _modelDetails(ModelOption option, bool duplicate) {
    final m = option.config;
    final parameters = [
      if (m.multimodal) '看图',
      if (m.supportsTools == true) '工具',
      if (m.supportedEfforts.isNotEmpty) '推理 ${m.supportedEfforts.length} 档',
      if (m.protocol != null && m.protocol != _protocol)
        _protocolName(m.protocol!),
    ];
    final limits = [
      if (m.contextWindow != null) '上下文 ${m.contextWindow}',
      if (m.maxOutputTokens != null) '输出 ${m.maxOutputTokens}',
    ];
    if (!duplicate && parameters.isEmpty && limits.isEmpty) return null;
    return Text(
      [
        if (duplicate) m.defaultModelId,
        if (limits.isNotEmpty) limits.join(' · '),
        if (parameters.isNotEmpty) parameters.join(' · '),
      ].join('\n'),
    );
  }

  Future<void> _fetch() async {
    final result = await _call(_request('fetch'));
    _failedProbe = result == null;
    if (result == null || !mounted) return;
    setState(() {
      _items = modelsOf(result);
      _refresh = true;
      _showAll = false;
      _message = '已获取 ${_items.length} 个模型';
    });
  }

  Future<void> _test(ModelOption option) async {
    final ok = await AppConfirmDialog.show(
      context,
      title: '测试对话',
      content: '将通过这家供应商向 ${option.label} 发送一条测试消息，可能产生费用。',
      confirmLabel: '发送测试',
    );
    if (ok != true || !mounted) return;
    final done = await _call({
      ..._request('test'),
      'model': option.config.defaultModelId,
      if (_refresh) 'discover': true,
    });
    _failedProbe = done?['tested'] != true;
    if (mounted && done?['tested'] == true) {
      setState(() => _message = '${option.label} 对话测试通过');
    }
  }

  Future<void> _save() async {
    if (_failedProbe && _source != null && (_key.text.isNotEmpty || !_same)) {
      setState(() => _error = '新连接未通过验证，请重新获取模型或测试成功后再保存。');
      return;
    }
    final needsDirectory =
        _refresh ||
        (!_same && _ids.isEmpty) ||
        (_same &&
            _key.text.isNotEmpty &&
            _items.length >
                (_source?['manualIds'] as List? ?? const []).length);
    final result = await _call({
      ..._request('provider'),
      'discover': needsDirectory,
      if (!needsDirectory && _same)
        'manualIds': {
          ..._items.map((e) => e.config.defaultModelId),
          ..._ids,
        }.toList(),
      if (needsDirectory && _ids.isNotEmpty)
        'manualIds': {
          ...(_source?['manualIds'] as List? ?? const []),
          ..._ids,
        }.toList(),
    });
    if (!mounted || result == null) return;
    if (result['version'] is! int || result['sources'] is! List) {
      setState(() => _error = '暂未收到供应商保存结果，请重新读取。');
      return;
    }
    _book = result;
    widget.onSaved?.call();
    _back();
  }

  Future<void> _remove() async {
    final old = _source;
    if (old == null) return;
    final current = _book?['current'] == old['id'];
    final ok = await AppConfirmDialog.show(
      context,
      title: '移除${sourceName(old)}？',
      content: current
          ? '移除后会删除已保存的密钥。当前对话记录保留，请在下次发送前选择其他模型。'
          : '这家供应商和已保存的密钥将从电脑移除。',
      confirmLabel: '移除',
      destructive: true,
      irreversible: true,
    );
    if (!mounted || ok != true) return;
    final result = await _call({
      'action': 'removeProvider',
      'version': _book?['version'],
      'source': old['id'],
      'revision': old['revision'],
    });
    if (!mounted || result == null || result['version'] is! int) return;
    _book = result;
    widget.onSaved?.call();
    _back();
  }

  Widget _catalog() {
    final sources = sourcesOf(_book);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.localMagpie != null &&
            !sources.any((s) => s['magpie'] == true))
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(AppIcons.monitor),
            title: const Text('接入本机 Magpie'),
            subtitle: const Text('获取 Codex 可见的模型'),
            trailing: const Icon(AppIcons.chevronRight),
            onTap: () => _edit(null, magpie: true),
          ),
        for (final source in sources)
          SupplierRow(source: source, onTap: () => _edit(source)),
        if (sources.isEmpty && widget.localMagpie == null)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: AppSpacing.lg),
            child: Text('添加供应商后，可在对话输入框选择它提供的模型。'),
          ),
      ],
    );
  }

  Widget _editor() {
    final labels = <String>{};
    final duplicates = <String>{};
    for (final option in _items) {
      if (!labels.add(option.label)) duplicates.add(option.label);
    }
    final theme = Theme.of(context).textTheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AppInput(
          label: '供应商名称',
          controller: _name,
          hint: '选填，默认使用服务地址',
          enabled: !_busy,
        ),
        const SizedBox(height: AppSpacing.md),
        Text('协议', style: theme.bodySmall),
        const SizedBox(height: AppSpacing.xs),
        DropdownButtonFormField<DshProviderApi>(
          key: ValueKey(_source?['id']),
          initialValue: _protocol,
          isExpanded: true,
          items: [
            for (final p in DshProviderApi.values)
              DropdownMenuItem(value: p, child: Text(_protocolName(p))),
          ],
          onChanged: _busy
              ? null
              : (p) {
                  if (p != null && p != _protocol) {
                    setState(() {
                      _protocol = p;
                      _changed();
                    });
                  }
                },
        ),
        const SizedBox(height: AppSpacing.md),
        AppInput(
          label: '服务地址',
          controller: _url,
          hint: 'https://example.com/v1',
          enabled: !_busy && !_magpie,
          helper: _magpie ? '由本机 Magpie 提供。请使用免密服务或独立密钥。' : '由电脑连接',
          onChanged: (_) => setState(() => _changed(addressChanged: true)),
        ),
        const SizedBox(height: AppSpacing.md),
        AppInput(
          label: 'API Key',
          controller: _key,
          hint: _retain
              ? '已设置，输入可替换'
              : _source?['hasKey'] == true
              ? '连接已变更，请重新输入密钥'
              : _local
              ? '本机免密服务可留空'
              : '填写服务密钥',
          enabled: !_busy,
          obscureText: true,
          keyboardType: TextInputType.visiblePassword,
          onChanged: (_) => setState(() {
            _message = null;
            _error = null;
            _refresh = false;
          }),
        ),
        const SizedBox(height: AppSpacing.lg),
        Row(
          children: [
            Expanded(
              child: Text(
                _items.isEmpty ? '模型清单' : '模型清单 · ${_items.length}',
                style: theme.titleSmall,
              ),
            ),
            AppButton(
              label: _items.isEmpty ? '获取模型' : '刷新',
              onPressed: _busy ? null : _fetch,
              variant: AppButtonVariant.secondary,
              size: AppButtonSize.small,
            ),
          ],
        ),
        for (final option in _items.take(_showAll ? _items.length : 4))
          ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: Tooltip(
              message: option.config.defaultModelId,
              child: Text(option.label),
            ),
            subtitle: _modelDetails(option, duplicates.contains(option.label)),
            trailing: AppButton(
              label: '测试',
              variant: AppButtonVariant.text,
              size: AppButtonSize.small,
              onPressed: _busy ? null : () => _test(option),
            ),
          ),
        if (_items.length > 4)
          AppButton(
            label: _showAll ? '收起清单' : '查看全部 ${_items.length} 个模型',
            variant: AppButtonVariant.text,
            onPressed: () => setState(() => _showAll = !_showAll),
          ),
        if (!_magpie) ...[
          if (_manualOpen)
            AppInput(
              label: '补充模型标识',
              hint: '每行一个完整标识',
              controller: _manual,
              minLines: 2,
              maxLines: 4,
              enabled: !_busy,
            )
          else
            Align(
              alignment: Alignment.centerLeft,
              child: AppButton(
                label: '手动添加模型',
                variant: AppButtonVariant.text,
                size: AppButtonSize.small,
                onPressed: _busy
                    ? null
                    : () => setState(() => _manualOpen = true),
              ),
            ),
        ],
        if (_source != null)
          Align(
            alignment: Alignment.centerLeft,
            child: AppButton(
              label: '移除供应商',
              variant: AppButtonVariant.neutralText,
              onPressed: _busy ? null : _remove,
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => PopScope<void>(
    canPop: !_busy,
    child: AppCenterDialog(
      title: _editing ? (_source == null ? '添加供应商' : '编辑供应商') : '模型供应商',
      maxHeightFraction: AppCenterDialog.heightTall,
      scrollController: _scroll,
      showClose: !_busy && !_editing,
      onBack: _editing && !_busy ? _back : null,
      actions: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_error != null || _message != null)
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.sm),
              child: Text(
                _error ?? _message!,
                style: TextStyle(
                  color: _error == null
                      ? null
                      : Theme.of(context).colorScheme.error,
                ),
              ),
            ),
          if (_editing)
            AppDialogActions(
              confirmLabel: '保存供应商',
              onConfirm: _busy ? null : _save,
              onCancel: _back,
              cancelEnabled: !_busy,
              confirmLoading: _busy,
            )
          else if (_book != null)
            AppButton(
              label: '添加供应商',
              icon: AppIcons.add,
              onPressed: () => _edit(null),
            )
          else if (!_busy)
            AppButton(label: '重新读取', onPressed: _read),
        ],
      ),
      child: _book == null
          ? (_busy
                ? const AppLoadingState(message: '正在读取供应商…')
                : const SizedBox.shrink())
          : _editing
          ? _editor()
          : _catalog(),
    ),
  );
}

class SupplierRow extends StatelessWidget {
  const SupplierRow({super.key, required this.source, required this.onTap});
  final ModelValues source;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) {
    final models = modelsOf(source);
    final name = sourceName(source);
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: AppSpacing.xs),
      leading: Icon(
        source['magpie'] == true ? AppIcons.monitor : AppIcons.globe,
      ),
      title: Text(name),
      subtitle: Text(
        '${models.length} 个模型 · ${models.firstOrNull?.config.baseUrl.authority ?? ''}',
      ),
      trailing: const Icon(AppIcons.chevronRight),
      onTap: onTap,
    );
  }
}
