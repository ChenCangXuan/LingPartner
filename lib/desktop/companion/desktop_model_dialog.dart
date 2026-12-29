part of 'desktop_model.dart';

final class _ModelDialog extends StatefulWidget {
  const _ModelDialog(this.access);
  final DesktopModelAccess access;

  @override
  State<_ModelDialog> createState() => _ModelDialogState();
}

class _ModelDialogState extends State<_ModelDialog> {
  final _address = TextEditingController();
  final _model = TextEditingController();
  final _key = TextEditingController();
  final _addressFocus = FocusNode();
  final _modelFocus = FocusNode();
  final _keyFocus = FocusNode();

  RouterModelConfig? _previous;
  int _version = 0;
  _Values? _source;
  Uri? _url;
  bool _hasKey = false;
  bool _removeKey = false;
  bool _loading = true;
  bool _loadFailed = false;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _address.dispose();
    _model.dispose();
    _key.dispose();
    _addressFocus.dispose();
    _modelFocus.dispose();
    _keyFocus.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (_loadFailed) {
      setState(() {
        _loading = true;
        _loadFailed = false;
      });
    }
    try {
      final current = (await widget.access._book()).view();
      if (!mounted) return;
      _previous = RouterModelConfig.tryParse(current['selected']);
      _version = current['version'] as int;
      _source = (current['sources'] as List)
          .cast<_Values>()
          .where((s) => s['id'] == current['current'])
          .firstOrNull;
      _hasKey = _source?['hasKey'] == true;
      _url = _previous?.baseUrl;
      _address.text = _url?.toString() ?? '';
      _address.addListener(_addressChanged);
      _model.text = _previous?.defaultModelId ?? '';
      setState(() => _loading = false);
    } on Object {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _loadFailed = true;
      });
    }
  }

  void _addressChanged() {
    final next = _baseUrl(_address.text);
    if (next == _url) return;
    // 切换服务也要解除尚未提交的密钥与旧地址的关联。
    if (_url != null && _key.text.isNotEmpty) _key.clear();
    setState(() {
      _url = next;
      _removeKey = false;
      _error = null;
    });
  }

  bool _canRetain(Uri? url) =>
      _hasKey && url != null && url == _previous?.baseUrl;

  void _invalid(FocusNode field, String message) {
    field.requestFocus();
    setState(() => _error = message);
  }

  Future<void> _save() async {
    if (_loading || _loadFailed || _saving) return;
    final url = _url;
    if (url == null) {
      _invalid(_addressFocus, '请填写不带账号或参数的 HTTPS 地址。只有本机服务可用 HTTP。');
      return;
    }
    final model = _model.text.trim();
    if (model.isEmpty) {
      _invalid(_modelFocus, '请填写服务提供的模型名称。');
      return;
    }
    final key = _key.text.trim();
    final retain = _canRetain(url) && key.isEmpty && !_removeKey;
    if (!retain && key.isEmpty && !_loopback(url)) {
      _invalid(_keyFocus, _hasKey ? '服务地址已更改，请填写新地址的密钥。' : '请填写服务密钥。');
      return;
    }
    if (!_validKey(key)) {
      _invalid(_keyFocus, '请检查密钥，去掉空格或多余字符。');
      return;
    }
    final previous = _previous;
    final config =
        previous != null &&
            previous.baseUrl == url &&
            previous.defaultModelId == model
        ? previous
        : RouterModelConfig(
            providerDisplayName: url.host,
            baseUrl: url,
            defaultModelId: model,
          );
    setState(() {
      _saving = true;
      _error = null;
    });
    bool saved;
    try {
      final same = _source != null && previous?.baseUrl == url;
      final result = await widget.access.manage({
        'action': 'save',
        'version': _version,
        if (same) ...{
          'source': _source!['id'],
          'revision': _source!['revision'],
        },
        'protocol': same
            ? _source!['protocol']
            : DshProviderApi.openaiCompletions.wire,
        'address': url.toString(),
        'model': config.defaultModelId,
        if (!retain) 'key': key,
      });
      saved = result['selected'] != null;
    } on Object {
      saved = false;
    }
    if (!mounted) return;
    if (saved) {
      _key.clear();
      Navigator.of(context).pop(true);
      return;
    }
    setState(() {
      _saving = false;
      _error = '未能确认模型设置已保存。请重试，或重新打开检查设置。';
    });
  }

  Widget _credentials(Uri? url) {
    final retain = _canRetain(url);
    final local = url != null && _loopback(url);
    final canRemove = local && retain;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DesktopPreferenceField(
          label: '密钥',
          hint: canRemove && _removeKey
              ? '免密连接'
              : retain
              ? '留空保留原密钥，输入新密钥可替换'
              : local
              ? '本机免密服务可留空'
              : '填写服务提供的密钥',
          controller: _key,
          focusNode: _keyFocus,
          icon: AppIcons.lock,
          obscureText: true,
          enabled: !_saving && !(canRemove && _removeKey),
          keyboardType: TextInputType.visiblePassword,
          onSubmitted: (_) => _save(),
        ),
        if (canRemove)
          DesktopPreferenceToggle(
            title: '改用免密连接',
            subtitle: '保存时移除原密钥',
            value: _removeKey,
            onChanged: _saving
                ? null
                : (value) {
                    if (value) _key.clear();
                    setState(() => _removeKey = value);
                  },
          ),
      ],
    );
  }

  Widget _form() => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      DesktopPreferenceField(
        label: '服务地址',
        hint: 'https://example.com/v1',
        icon: AppIcons.globe,
        controller: _address,
        focusNode: _addressFocus,
        enabled: !_saving,
        keyboardType: TextInputType.url,
        action: TextInputAction.next,
      ),
      const SizedBox(height: AppSpacing.md),
      DesktopPreferenceField(
        label: '模型名称',
        hint: '填写服务提供的模型名称',
        icon: AppIcons.aiModel,
        controller: _model,
        focusNode: _modelFocus,
        enabled: !_saving,
        action: TextInputAction.next,
      ),
      const SizedBox(height: AppSpacing.md),
      _credentials(_url),
      const SizedBox(height: AppSpacing.md),
      const DesktopPreferenceNotice(
        '密钥由当前 Windows 账号加密保存。本机免密服务可使用 localhost 或 127.0.0.1。',
      ),
    ],
  );

  @override
  Widget build(BuildContext context) => PopScope<bool>(
    canPop: !_saving,
    child: AppCenterDialog(
      title: '模型设置',
      subtitle: '连接兼容 OpenAI 的对话服务，保存后从下一条消息生效。',
      maxHeightFraction: AppCenterDialog.heightTall,
      showClose: !_saving,
      actions: _loading
          ? null
          : Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_error case final error?) ...[
                  DesktopPreferenceNotice(error, error: true),
                  const SizedBox(height: AppSpacing.md),
                ],
                AppDialogActions(
                  confirmLabel: _loadFailed ? '重试' : '保存',
                  onConfirm: _saving
                      ? null
                      : _loadFailed
                      ? _load
                      : _save,
                  confirmLoading: _saving,
                  confirmLoadingLabel: '正在保存…',
                  onCancel: () => Navigator.of(context).pop(false),
                  cancelEnabled: !_saving,
                ),
              ],
            ),
      child: _loading
          ? const AppLoadingState(message: '正在读取模型设置…')
          : _loadFailed
          ? const DesktopPreferenceNotice('无法读取这台电脑上的模型设置，请重试。', error: true)
          : _form(),
    ),
  );
}
