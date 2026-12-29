part of 'settings_models_page.dart';

/// 输入、展开状态和保存动作都由原页面持有，折叠后再次展开沿用同一份草稿。
class _ModelConnectionEditor extends StatelessWidget {
  const _ModelConnectionEditor({
    required this.page,
    required this.dirty,
    this.feedback,
  });

  final _SettingsModelsPageState page;
  final bool dirty;
  final Widget? feedback;

  @override
  Widget build(BuildContext context) {
    final effortChoices = page._supportedEfforts;
    final sameAddress =
        Uri.tryParse(page._baseUrl.text.trim()) == page._activeConfig?.baseUrl;
    final theme = Theme.of(context);
    final tokens = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.xs,
        vertical: AppSpacing.md,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AppInput(
            key: AutomationKeys.settingsProviderName,
            label: '供应商名字',
            hint: '只是给你自己看的，例如 DeepSeek',
            controller: page._provider,
            onChanged: (_) => page._editForm(),
          ),
          const SizedBox(height: AppSpacing.md),
          AppInput(
            key: AutomationKeys.settingsBaseUrl,
            label: '服务地址',
            hint: '兼容 OpenAI 的地址，通常以 /v1 结尾',
            controller: page._baseUrl,
            focusNode: page._baseUrlFocus,
            keyboardType: TextInputType.url,
            onChanged: (_) => page._editForm(page._apiKey.clear),
          ),
          const SizedBox(height: AppSpacing.md),
          AppInput(
            key: AutomationKeys.settingsApiKey,
            label: '密钥',
            hint: page._hasKey && !sameAddress
                ? '地址已更改，请填写对应的密钥'
                : page._hasKey
                ? '已保存（不回显）。要换就整个重填。'
                : '会加密存在系统密钥库里，不进日志',
            controller: page._apiKey,
            obscureText: true,
            onChanged: (_) => page._editForm(),
          ),
          const SizedBox(height: AppSpacing.md),
          AppInput(
            key: AutomationKeys.settingsModelId,
            label: '模型名',
            hint: '例如 deepseek-chat（在目录里选也行）',
            controller: page._modelId,
            onChanged: (_) => page._editForm(),
          ),
          if (effortChoices.isNotEmpty) ...<Widget>[
            const SizedBox(height: AppSpacing.md),
            Text(
              '推理强度',
              style: theme.textTheme.bodySmall?.copyWith(
                color: tokens.textSecondary,
              ),
            ),
            const SizedBox(height: AppSpacing.xs),
            Wrap(
              spacing: AppSpacing.sm,
              runSpacing: AppSpacing.xs,
              children: <Widget>[
                AppPill(
                  label: '由模型决定',
                  tone: page._reasoningEffort == null
                      ? AppPillTone.filterActive
                      : AppPillTone.filterIdle,
                  onTap: () => page._setEffort(null),
                ),
                for (final String level in effortChoices)
                  AppPill(
                    label: level,
                    tone: page._reasoningEffort == level
                        ? AppPillTone.filterActive
                        : AppPillTone.filterIdle,
                    onTap: () => page._setEffort(level),
                  ),
              ],
            ),
          ],
          const SizedBox(height: AppSpacing.md),
          SettingsRow(
            icon: AppIcons.sliders,
            title: '上下文与输出上限',
            subtitle: '网关没给时才需要手填',
            expanded: page._showAdvanced,
            onTap: page._toggleLimits,
          ),
          if (page._showAdvanced) ...<Widget>[
            const SizedBox(height: AppSpacing.md),
            AppInput(
              key: const ValueKey<String>('settings.models.contextWindow'),
              label: '上下文窗口（Tokens）',
              hint: '留空由系统按真实协议协商',
              controller: page._contextWindowCtrl,
              keyboardType: TextInputType.number,
              onChanged: (_) => page._editForm(),
            ),
            const SizedBox(height: AppSpacing.md),
            AppInput(
              key: const ValueKey<String>('settings.models.maxOutput'),
              label: '最大输出上限（Tokens）',
              hint: '留空不截断，有需要再填（如 128000）',
              controller: page._maxOutputCtrl,
              keyboardType: TextInputType.number,
              onChanged: (_) => page._editForm(),
            ),
          ],
          const SizedBox(height: AppSpacing.md),
          if (dirty) const SettingsCaption('测试连接使用已保存的配置。要测试这次修改，请先保存。'),
          SettingsActions(
            secondary: AppButton(
              key: AutomationKeys.settingsProbe,
              label: '测试连接',
              variant: AppButtonVariant.secondary,
              width: AppButtonWidth.fill,
              onPressed: page._busy ? null : page._probe,
            ),
            primary: AppButton(
              key: AutomationKeys.settingsSave,
              label: '保存',
              width: AppButtonWidth.fill,
              onPressed: page._busy ? null : page._save,
            ),
          ),
          ?feedback,
        ],
      ),
    );
  }
}
