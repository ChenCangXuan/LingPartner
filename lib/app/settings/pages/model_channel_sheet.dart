part of 'settings_models_page.dart';

/// 渠道详情：连接信息与这条渠道的模型目录入口。
Future<void> _showChannelSheet(
  BuildContext context,
  _SettingsModelsPageState page,
  ModelChannel channel,
) async {
  final opening = page._sourceRevision.value;
  bool valid() =>
      page.mounted &&
      opening == page._sourceRevision.value &&
      page._channels.contains(channel);
  final pick = await AppBottomSheet.show<bool>(
    context,
    title: '渠道详情',
    child: ListenableBuilder(
      listenable: Listenable.merge([
        page._sourceRevision,
        page._catalogController?.revision,
      ]),
      builder: (sheetContext, _) {
        if (!valid()) {
          return const SettingsCaption('渠道配置已更新，请重新打开。', live: true);
        }
        final state = page._catalogController?.ownerChannelOf(channel.route);
        final current =
            page._selectedChannel(page._activeConfig)?.route == channel.route;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SettingsInfoRowStacked(label: channel.name, value: channel.baseUrl),
            const SettingsRule(),
            SettingsInfoRow(label: '标识', value: channel.route),
            const SettingsInfoRow(label: '协议', value: 'openai-completions'),
            if (current)
              SettingsInfoRow(
                label: '当前连接',
                value: page._hasKey ? '密钥已保存' : '还没有密钥',
              ),
            SettingsCaption(
              state == null || !state.hasModels
                  ? '这条渠道还没有可用目录。点下面的刷新。'
                  : '目录里有 ${state.models.length} 个模型${state.complete ? '' : '（上次没取全）'}',
              live: true,
            ),
            const SizedBox(height: AppSpacing.md),
            SettingsActions(
              secondary: AppButton(
                label: state?.loading == true ? '正在刷新…' : '刷新目录',
                variant: AppButtonVariant.secondary,
                width: AppButtonWidth.fill,
                corner: AppButtonCorner.dialog,
                onPressed: state?.loading == true
                    ? null
                    : () => page._catalogController?.refreshChannel(
                        channel.route,
                      ),
              ),
              primary: AppButton(
                label: '挑模型',
                width: AppButtonWidth.fill,
                corner: AppButtonCorner.dialog,
                onPressed: () {
                  if (ModalRoute.isCurrentOf(sheetContext) == true) {
                    Navigator.of(sheetContext).pop(true);
                  }
                },
              ),
            ),
          ],
        );
      },
    ),
  );
  if (pick == true && valid()) await page._openCatalog();
}
