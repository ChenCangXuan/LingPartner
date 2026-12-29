/// 电脑工具箱：引擎权限档位、参数与能力端点子页及可编辑参数控件。
part of '../remote_toolbox_page.dart';

extension _RemoteToolboxEngineSettingsSubpages on _RemoteToolboxPageState {
  Widget _buildEnginePermissionsPage(PartnerTokenColors tokens) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        AppSpacing.sm,
        AppSpacing.pageMargin,
        AppSpacing.xl,
      ),
      children: <Widget>[RemotePaperItem(child: _permissionSummary(tokens))],
    );
  }

  Widget _permissionSummary(PartnerTokenColors tokens) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: <Widget>[
      Text(
        '权限档位说明',
        style: TextStyle(
          fontSize: PartnerTypography.titleMedium,
          fontWeight: FontWeight.w600,
          color: tokens.textPrimary,
        ),
      ),
      const SizedBox(height: AppSpacing.xs),
      Text(
        '电脑端默认档位：${_permissionCatalog?.defaultPreset ?? '未知'}',
        style: TextStyle(
          fontSize: PartnerTypography.bodySmall,
          color: tokens.textSecondary,
        ),
      ),
      const SizedBox(height: AppSpacing.sm),
      for (final opt
          in _permissionCatalog?.options ?? const <RemotePermissionOption>[])
        Padding(
          padding: const EdgeInsets.only(top: AppSpacing.sm),
          child: Text(
            '${opt.name}：${opt.description ?? opt.value}',
            style: context.textTheme.bodySmall?.copyWith(
              color: tokens.textSecondary,
            ),
          ),
        ),
    ],
  );

  Widget _buildEngineSettingsPage(PartnerTokenColors tokens) {
    final SettingsDescription? desc = _settings;
    if (desc == null || !desc.writable || !desc.hasDocument) {
      return AppEmptyState(
        size: EmptyStateSize.section,
        icon: AppIcons.settingsAlt,
        title: desc == null ? '暂未读取到引擎参数' : '当前电脑端引擎参数由电脑端统一管理',
      );
    }
    return ListView(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        AppSpacing.sm,
        AppSpacing.pageMargin,
        AppSpacing.xl,
      ),
      children: <Widget>[
        Text(
          '引擎参数可供配置，具体命名空间如下',
          style: TextStyle(
            fontSize: PartnerTypography.bodySmall,
            color: tokens.textSecondary,
          ),
        ),
        const SizedBox(height: AppSpacing.xs),
        for (final (i, view) in desc.namespaces.values.indexed)
          RemotePaperItem(
            key: ValueKey(view.ns),
            divided: i > 0,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        view.ns,
                        style: PartnerTypography.cardTitle(tokens),
                      ),
                    ),
                    const SizedBox(width: AppSpacing.sm),
                    Text(
                      '${view.value.length} 项${view.writable ? '' : ' · 只读'}',
                      style: context.textTheme.bodySmall?.copyWith(
                        color: tokens.textSecondary,
                      ),
                    ),
                  ],
                ),
                if (view.writable)
                  for (final MapEntry<String, SchemaNode> field
                      in view.schema.fields?.entries ??
                          const <MapEntry<String, SchemaNode>>[])
                    if (!field.value.isSecret &&
                        !field.value.isCredentialRef &&
                        field.key.isNotEmpty)
                      Padding(
                        key: ValueKey(field.key),
                        padding: const EdgeInsets.only(top: AppSpacing.md),
                        child: _EditableSettingField(
                          label: field.key,
                          path: <String>[field.key],
                          value: view.value[field.key],
                          schema: field.value,
                          revision: view.revision,
                          ns: view.ns,
                          onSave: _mutateSetting,
                        ),
                      ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildEngineCapabilitiesPage(PartnerTokenColors tokens) {
    const List<String> items = <String>[
      '定时任务：读取、编辑标题正文、删除、执行历史',
      '智能体预设：列表、读取定义、设为默认',
      '技能：列表与详情；有活跃会话时可插入当前会话',
      '插件：查看套件与条目；管理端允许时可切换启停',
      '引擎：供应商与凭据、权限档位、参数设置',
      '网页入口：仅浏览器直达能力可用时显示；中继链路禁用',
      '后台任务：实时列表与日志；不支持启动、停止或强杀',
    ];
    return ListView(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        AppSpacing.sm,
        AppSpacing.pageMargin,
        AppSpacing.xl,
      ),
      children: <Widget>[
        RemotePaperItem(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                '能力与端点自检',
                style: TextStyle(
                  fontSize: PartnerTypography.titleMedium,
                  fontWeight: FontWeight.w600,
                  color: tokens.textPrimary,
                ),
              ),
              const SizedBox(height: AppSpacing.sm),
              for (final String item in items)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
                  child: Text(
                    item,
                    style: TextStyle(
                      fontSize: PartnerTypography.bodySmall,
                      color: tokens.textSecondary,
                    ),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

/// 引擎参数字段编辑控件。
class _EditableSettingField extends StatefulWidget {
  const _EditableSettingField({
    required this.label,
    required this.path,
    required this.value,
    required this.schema,
    required this.revision,
    required this.ns,
    required this.onSave,
  });

  final String label;
  final List<String> path;
  final Object? value;
  final SchemaNode schema;
  final int revision;
  final String ns;
  final Future<void> Function(
    String ns,
    List<String> path,
    Object? value,
    int revision,
  )
  onSave;

  @override
  State<_EditableSettingField> createState() => _EditableSettingFieldState();
}

class _EditableSettingFieldState extends State<_EditableSettingField> {
  late final TextEditingController _controller = TextEditingController(
    text: widget.value?.toString() ?? '',
  );

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final choices = widget.schema.enumValues;
    if (choices != null && choices.isNotEmpty) {
      // 用下标区分空值、字符串和数字。菜单打开后只提交当时展示的版本。
      final current = choices.indexOf(widget.value);
      final field = widget;
      return AppChoiceField<int>(
        label: field.label,
        value: current < 0 ? null : current,
        options: {
          for (final (index, choice) in choices.indexed)
            index: choice?.toString() ?? '空值',
        },
        onChanged: (index) {
          if (!mounted || field.revision != widget.revision) return;
          unawaited(
            field.onSave(field.ns, field.path, choices[index], field.revision),
          );
        },
      );
    }
    return AppInput(
      controller: _controller,
      label: widget.label,
      suffixIcon: ValueListenableBuilder<TextEditingValue>(
        valueListenable: _controller,
        builder: (context, value, _) {
          return AppButton(
            label: '保存',
            variant: AppButtonVariant.text,
            size: AppButtonSize.small,
            onPressed: _settingValue(value.text) == null ? null : _save,
          );
        },
      ),
    );
  }

  Object? _settingValue(String input) {
    final text = input.trim();
    if (text.isEmpty) return null;
    return switch (widget.schema.type) {
      'boolean' => bool.tryParse(text, caseSensitive: false),
      'number' => num.tryParse(text) ?? text,
      _ => text,
    };
  }

  void _save() {
    final next = _settingValue(_controller.text);
    if (next == null) return;
    unawaited(widget.onSave(widget.ns, widget.path, next, widget.revision));
  }
}
