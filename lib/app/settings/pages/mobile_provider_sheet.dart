import 'package:flutter/material.dart';

import '../../../core/config/dsh_provider_profile.dart';
import '../../../core/config/router_model_config.dart';
import '../../../core/config/router_settings.dart';
import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../remote/partner_link/partner_device_exchange.dart';
import '../../../remote/partner_link/partner_link_base.dart';
import '../../../remote/partner_link/partner_link_transport.dart';
import '../../../widgets/common/app_bottom_sheet.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_input.dart';
import '../../../widgets/common/partner_model_manager.dart';
import '../../../widgets/common/partner_surface.dart';
import 'paired_computer.dart';

typedef PhoneOption = ({
  String session,
  String source,
  int revision,
  RouterModelConfig config,
});
typedef PhoneOptions = Future<List<PhoneOption>> Function();

/// Only the existing desktop public directory projection is accepted. The
/// remote manager cannot supply or reuse a phone credential.
Future<List<PhoneOption>> readPhoneOptions() async {
  final pc = await currentComputer();
  if (pc == null ||
      !pc.credential.scopes.containsAll(PartnerLinkScopes.modelScopes)) {
    return [];
  }
  final book = await PartnerDeviceExchange(pc).call(
    const PartnerLinkTcpTransportConnector(),
    'desktop.models',
    const {'action': 'read'},
  );
  if (book['error'] != null || book['sources'] is! List) {
    throw const FormatException();
  }
  final options = <PhoneOption>[];
  for (final row in sourcesOf(book)) {
    final id = row['id'], revision = row['revision'];
    final api = DshProviderApi.tryParse(row['protocol']);
    if (id is! String ||
        revision is! int ||
        api == null ||
        row['magpie'] == true) {
      continue;
    }
    for (final item in modelsOf(row)) {
      final model = item.config;
      if (!RouterSettings.acceptsPhoneEndpoint(model.baseUrl)) continue;
      options.add((
        session: pc.credential.sessionId,
        source: id,
        revision: revision,
        config: model.copyWith(protocol: model.protocol ?? api),
      ));
    }
  }
  return options;
}

Future<bool?> openMobileProvider(
  BuildContext context, {
  required RouterSettings settings,
  RouterModelConfig? active,
  PhoneOptions? options,
}) => AppBottomSheet.show<bool>(
  context,
  title: '手机直连',
  child: _PhoneDirect(
    settings: settings,
    active: active,
    options: options ?? readPhoneOptions,
  ),
);

class _PhoneDirect extends StatefulWidget {
  const _PhoneDirect({
    required this.settings,
    required this.options,
    this.active,
  });
  final RouterSettings settings;
  final PhoneOptions options;
  final RouterModelConfig? active;
  @override
  State<_PhoneDirect> createState() => _PhoneDirectState();
}

class _PhoneDirectState extends State<_PhoneDirect> {
  final _key = TextEditingController();
  final _filter = TextEditingController();
  List<PhoneOption> _rows = const [];
  PhoneOption? _selected;
  String? _error;
  bool _loading = true, _busy = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _key.dispose();
    _filter.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
      _selected = null;
      _key.clear();
    });
    try {
      final items = await widget.options().timeout(const Duration(seconds: 12));
      if (!mounted) return;
      setState(() {
        _rows = items;
        _loading = false;
      });
    } on Object {
      if (mounted) {
        setState(() {
          _error = '暂时联系不上电脑。可以稍后重试。';
          _loading = false;
        });
      }
    }
  }

  Future<void> _apply({bool stop = false}) async {
    if (_busy) return;
    final option = _selected;
    if (!stop && (option == null || _key.text.trim().isEmpty)) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      if (!stop) {
        final current = await widget.options().timeout(
          const Duration(seconds: 12),
        );
        if (!mounted) return;
        if (!current.contains(option)) {
          _key.clear();
          setState(() {
            _selected = null;
            _rows = current;
            _error = '配对或目录已更新，请重新选择。';
            _busy = false;
          });
          return;
        }
      }
      final ok = stop
          ? await widget.settings.clearPhoneDirect()
          : await widget.settings.setPhoneDirect(option!.config, _key.text);
      if (!mounted) return;
      if (ok) {
        Navigator.of(context).pop(true);
        return;
      }
    } on Object {
      // Never include endpoint errors or platform messages in feedback.
    }
    if (mounted) {
      setState(() {
        _busy = false;
        _error = '未能确认更改。请检查连接和手机存储后重试。';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = context.textTheme;
    final hint = theme.bodySmall?.copyWith(
      color: context.tokenColors.textSecondary,
    );
    final selected = _selected;
    final active = widget.active;
    final q = _filter.text.trim().toLowerCase();
    final choices = _rows.where(
      (item) => [
        item.config.providerDisplayName,
        item.config.defaultModelId,
        item.config.baseUrl.host,
      ].any((s) => s.toLowerCase().contains(q)),
    );
    return PopScope(
      canPop: !_busy,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('电脑关机后，手机仍可联网调用模型，费用计入手机密钥对应的账号。', style: theme.bodyMedium),
          if (active != null) ...[
            const SizedBox(height: AppSpacing.md),
            Text('当前使用 ${active.defaultModelId}', style: theme.titleSmall),
            Text('服务地址 ${active.baseUrl}', style: hint),
            Align(
              alignment: Alignment.centerLeft,
              child: AppButton(
                label: '停用并恢复原连接',
                variant: AppButtonVariant.neutralText,
                onPressed: _busy ? null : () => _apply(stop: true),
              ),
            ),
          ],
          const SizedBox(height: AppSpacing.md),
          if (_loading)
            const LinearProgressIndicator()
          else if (selected != null) ...[
            PartnerActionRow(
              title: selected.config.defaultModelId,
              subtitle: '${selected.config.providerDisplayName} · 换一个模型',
              icon: AppIcons.router,
              onTap: _busy
                  ? null
                  : () => setState(() {
                      _key.clear();
                      _selected = null;
                      _error = null;
                    }),
            ),
            Text('确认请求将发往', style: hint),
            SelectableText(
              selected.config.baseUrl.toString(),
              style: theme.bodyMedium,
            ),
            const SizedBox(height: AppSpacing.lg),
            AppInput(
              key: const ValueKey('phone.direct.key'),
              label: '手机专用密钥',
              hint: '请填写在服务商处申请的密钥',
              controller: _key,
              obscureText: true,
              enabled: !_busy,
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: AppSpacing.sm),
            Text('只保存在这台手机。不会读取电脑的密钥，也不会覆盖原来的手填连接。', style: hint),
            const SizedBox(height: AppSpacing.lg),
            AppButton(
              label: '保存并启用直连',
              loading: _busy,
              width: AppButtonWidth.fill,
              onPressed: _busy || _key.text.trim().isEmpty
                  ? null
                  : () => _apply(),
            ),
          ] else if (_rows.isEmpty) ...[
            if (_error == null)
              Text(
                active == null
                    ? '请先配对本人的电脑，并配置手机能访问的 HTTPS 模型服务。'
                    : '暂时没有可选模型，当前直连仍可使用。',
                style: hint,
              ),
            AppButton(
              label: '重新读取电脑目录',
              variant: AppButtonVariant.secondary,
              onPressed: _busy ? null : _load,
            ),
          ] else ...[
            Text('从电脑目录选择模型', style: theme.titleSmall),
            if (_rows.length > 4)
              AppInput(
                controller: _filter,
                hint: '搜索模型或服务商',
                onChanged: (_) => setState(() {}),
              ),
            for (final row in choices.take(30))
              PartnerActionRow(
                title: row.config.defaultModelId,
                subtitle:
                    '${row.config.providerDisplayName} · ${row.config.baseUrl.host}',
                icon: AppIcons.router,
                onTap: _busy
                    ? null
                    : () => setState(() {
                        _selected = row;
                        _key.clear();
                        _error = null;
                      }),
              ),
            if (choices.isEmpty) Text('未找到匹配的模型', style: hint),
            if (choices.length > 30) Text('已显示前 30 项，输入名称缩小范围。', style: hint),
          ],
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.sm),
              child: Text(
                _error!,
                style: theme.bodySmall?.copyWith(
                  color: context.tokenColors.statusError,
                ),
              ),
            ),
        ],
      ),
    );
  }
}
