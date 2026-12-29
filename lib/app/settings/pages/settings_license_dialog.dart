import 'package:flutter/foundation.dart'
    show LicenseEntry, LicenseEntryWithLineBreaks, LicenseRegistry;
import 'package:flutter/material.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../widgets/common/app_button.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../../../widgets/common/app_error_state.dart';
import '../../../widgets/common/app_input.dart';
import '../../../widgets/common/app_loading_state.dart';
import '../../../widgets/common/partner_surface.dart';

Future<void> showSettingsLicenses(
  BuildContext context, {
  required String version,
}) => AppCenterDialog.showSteps<void>(
  context,
  builder: (_) => _LicenseBrowser(version: version),
);

typedef _Index = Map<String, List<LicenseEntry>>;

/// 同一份声明可覆盖多个包，一个包也可能有多份独立声明。
/// 索引只保留引用，用户选中包时再读原文。
Future<({_Index entries, bool incomplete})> _loadLicenses() async {
  final entries = <String, List<LicenseEntry>>{};
  var incomplete = false;
  final licenses = LicenseRegistry.licenses.handleError((Object _) {
    incomplete = true;
  });
  await for (final entry in licenses) {
    final names = entry.packages
        .where((name) => name.trim().isNotEmpty)
        .toSet();
    if (names.isEmpty) names.add('未标明包名的许可');
    for (final name in names) {
      (entries[name] ??= []).add(entry);
    }
  }
  return (entries: entries, incomplete: incomplete);
}

class _LicenseBrowser extends StatefulWidget {
  const _LicenseBrowser({required this.version});
  final String version;

  @override
  State<_LicenseBrowser> createState() => _LicenseBrowserState();
}

class _LicenseBrowserState extends State<_LicenseBrowser> {
  static const _pageSize = 30;
  final _search = TextEditingController();
  var _index = _loadLicenses();
  int _limit = _pageSize;
  String? _selected;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _retry() {
    final request = _loadLicenses();
    setState(() {
      _index = request;
    });
  }

  @override
  Widget build(BuildContext context) {
    final selected = _selected;
    return FutureBuilder(
      future: _index,
      builder: (context, snapshot) {
        final data = snapshot.data;
        if (selected != null && data != null) {
          return AppCenterDialog(
            key: ValueKey(selected),
            title: '许可全文',
            onBack: () => setState(() => _selected = null),
            maxHeightFraction: AppCenterDialog.heightTall,
            child: _LicenseText(
              name: selected,
              entries: data.entries[selected]!,
            ),
          );
        }
        return AppCenterDialog(
          key: const PageStorageKey('settings.licenses'),
          title: '开源许可',
          subtitle: [
            'DSHPartner',
            if (widget.version.isNotEmpty) widget.version,
            'AGPL-3.0',
          ].join(' · '),
          maxHeightFraction: AppCenterDialog.heightTall,
          child: snapshot.connectionState != ConnectionState.done
              ? const AppLoadingState(message: '正在读取许可')
              : data == null || data.entries.isEmpty
              ? AppErrorState(
                  title: '未能读取开源许可',
                  description: '请重新加载随应用提供的许可文件。',
                  onRetry: _retry,
                )
              : _list(context, data.entries, data.incomplete),
        );
      },
    );
  }

  Widget _list(BuildContext context, _Index entries, bool incomplete) {
    final query = _search.text.trim().toLowerCase();
    final names =
        entries.keys
            .where((name) => name.toLowerCase().contains(query))
            .toList()
          ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    if (names.remove('DSHPartner')) names.insert(0, 'DSHPartner');
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AppInput(
          controller: _search,
          hint: '搜索包名或字体名称',
          prefixIcon: AppIcons.search,
          onChanged: (_) => setState(() => _limit = _pageSize),
        ),
        const SizedBox(height: AppSpacing.sm),
        if (incomplete) PartnerActionRow(title: '部分许可未能读取，点击重试', onTap: _retry),
        if (names.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpacing.lg),
            child: Text('没有匹配的许可', style: context.textTheme.bodyMedium),
          ),
        for (final name in names.take(_limit))
          PartnerActionRow(
            title: name,
            subtitle: entries[name]!.length > 1
                ? '${entries[name]!.length} 份许可'
                : null,
            onTap: () => setState(() => _selected = name),
          ),
        if (names.length > _limit)
          AppButton(
            variant: AppButtonVariant.neutralText,
            label: '显示更多（剩余 ${names.length - _limit} 项）',
            onPressed: () => setState(() => _limit += _pageSize),
          ),
      ],
    );
  }
}

class _LicenseText extends StatelessWidget {
  const _LicenseText({required this.name, required this.entries});
  final String name;
  final List<LicenseEntry> entries;

  // 带换行的登记项直接展示原文，保留版权行、缩进和换行。
  String _text(LicenseEntry entry) => entry is LicenseEntryWithLineBreaks
      ? entry.text
      : entry.paragraphs.map((p) => p.text).join('\n\n');

  @override
  Widget build(BuildContext context) => SelectionArea(
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(name, style: context.textTheme.titleMedium),
        for (final (index, entry) in entries.indexed) ...[
          const SizedBox(height: AppSpacing.md),
          if (entries.length > 1) ...[
            Text('第 ${index + 1} 份许可', style: context.textTheme.titleSmall),
            const SizedBox(height: AppSpacing.sm),
          ],
          Text(
            _text(entry),
            style: context.textTheme.bodyMedium?.copyWith(
              color: context.tokenColors.textPrimary,
            ),
          ),
        ],
      ],
    ),
  );
}
