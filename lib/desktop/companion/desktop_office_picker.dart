part of 'desktop_office.dart';

class _Picker extends StatefulWidget {
  const _Picker({
    required this.leads,
    required this.current,
    required this.labels,
  });
  final DesktopWorkspaceLabels labels;
  final List<Lead> leads;
  final RpcValues? current;

  @override
  State<_Picker> createState() => _PickerState();
}

class _PickerState extends State<_Picker> {
  String? get _activeWorkspace {
    final ref = widget.current?['workspaceId'] as String?;
    return ref != null && widget.labels.available(ref) ? ref : null;
  }

  late String? _workspace = _activeWorkspace;
  bool _people = false;

  @override
  Widget build(BuildContext context) {
    final groups = <String, List<Lead>>{};
    for (final lead in widget.leads) {
      for (final ref in lead.workspaceRefs.toSet()) {
        if (widget.labels.available(ref)) (groups[ref] ??= []).add(lead);
      }
    }
    final choices = _people || groups.isEmpty;
    final current = widget.current;
    final currentId = current?['leadId'];
    final name = _workspace == null ? null : widget.labels.label(_workspace!);
    return AppCenterDialog(
      formWidth: true,
      title: choices ? '选择主办' : '工作区与主办',
      subtitle: choices ? name : '按长期分工交办，也可以为这件事单独指定主办。',
      onBack: _people && groups.isNotEmpty
          ? () => setState(() => _people = false)
          : null,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.leads.isEmpty)
            const Text('还没有可选的负责人。先到负责人名册里添加一位。')
          else if (choices)
            for (final lead in widget.leads)
              PartnerActionRow(
                title: lead.name,
                leading: LeadAvatar(paletteKey: lead.avatarKey),
                subtitle: lead.workspaceRefs.isEmpty
                    ? null
                    : lead.workspaceRefs.map(widget.labels.label).join(' · '),
                trailing:
                    lead.id == currentId &&
                        current?['workspaceId'] == _workspace
                    ? Icon(AppIcons.check, color: context.tokenColors.primary)
                    : const SizedBox.shrink(),
                selected:
                    lead.id == currentId &&
                    current?['workspaceId'] == _workspace,
                onTap: () => Navigator.of(context).pop(<String, Object?>{
                  'leadId': lead.id,
                  'workspaceId': ?_workspace,
                }),
              )
          else ...[
            for (final group in groups.entries)
              PartnerActionRow(
                title: widget.labels.label(group.key),
                subtitle: group.value.map((e) => e.name).join('、'),
                icon: AppIcons.folder,
                selected: current?['workspaceId'] == group.key,
                onTap: () {
                  if (group.value.length == 1) {
                    Navigator.of(context)
                        .pop(<String, Object?>{'workspaceId': group.key});
                  } else {
                    setState(() {
                      _workspace = group.key;
                      _people = true;
                    });
                  }
                },
              ),
            const SizedBox(height: AppSpacing.md),
            PartnerActionRow(
              title: '单独指定主办',
              icon: AppIcons.user,
              subtitle: _activeWorkspace == null ? null : '保留当前工作区',
              onTap: () => setState(() {
                _workspace = _activeWorkspace;
                _people = true;
              }),
            ),
          ],
        ],
      ),
    );
  }
}
