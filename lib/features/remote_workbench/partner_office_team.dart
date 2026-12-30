part of 'partner_office.dart';

/// Retain the source route when appointing a lead. Closing the chat returns
/// to the original directory rather than reopening the appointment form.
class _OfficeLeadSetup extends StatefulWidget {
  const _OfficeLeadSetup({
    required this.root,
    required this.request,
    this.preview,
    this.onProfile,
  });
  final OfficeData root;
  final OfficeRequest request;
  final PartnerWorkPreview? preview;
  final ValueChanged<String>? onProfile;

  @override
  State<_OfficeLeadSetup> createState() => _OfficeLeadSetupState();
}

class _OfficeLeadSetupState extends State<_OfficeLeadSetup> {
  OfficeData? _person;
  @override
  Widget build(BuildContext context) {
    final person = _person;
    if (person == null) {
      return WorkspaceLeadPage(
        request: widget.request,
        workspace: widget.root,
        onAppointed: (person) => setState(() => _person = person),
      );
    }
    return _OfficeThread(
      root: {
        ...widget.root,
        'leads': [person],
      },
      request: widget.request,
      preview: widget.preview,
      id: person['id'] as String,
      onProfile: widget.onProfile,
      lead: PersonalWorkspaceLead(
        id: person['id'] as String,
        name: person['name'] as String,
        paletteKey: person['avatarKey'] as String,
        mandate: person['mandate'] as String? ?? '',
      ),
    );
  }
}

extension _DirectoryTeam on _OfficeDirectoryState {
  Future<void> _assignLead() async {
    final request = _request;
    if (request == null || _error != null || _loading) return;
    if (_roots.isEmpty) {
      await _show(
        PartnerOfficeFolderPicker(request: request, preview: this._preview),
      );
      return;
    }
    final root = _roots.length == 1
        ? _roots.single
        : await AppCenterDialog.showBuilder<OfficeData>(
            context,
            builder: (dialog) => AppCenterDialog(
              title: '选择负责的工作区',
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final item in _roots)
                    PartnerActionRow(
                      icon: AppIcons.folder,
                      title: item['name'] as String,
                      subtitle: item['path'] as String?,
                      onTap: () => Navigator.pop(dialog, item),
                    ),
                ],
              ),
            ),
          );
    if (!mounted ||
        root == null ||
        _request != request ||
        !_roots.contains(root)) {
      return;
    }
    await _show(
      _OfficeLeadSetup(
        root: root,
        request: request,
        preview: this._preview,
        onProfile: widget.onLead,
      ),
    );
  }

  WorkGroups _groupClient(OfficeRequest request) {
    Widget mark(BuildContext context) => const PartnerGroupMark();
    if (widget.desktopCall case final call?) {
      return WorkGroups(call, mark: mark);
    }
    return WorkGroups.phone((params) => _call(request, params), mark: mark);
  }

  Future<void> _loadGroups(int epoch, OfficeRequest request) async {
    try {
      final client = _groupClient(request);
      final groups = await client.list();
      if (mounted && epoch == _epoch) _setGroups(client, groups, null);
    } catch (_) {
      if (mounted && epoch == _epoch) _setGroups(null, const [], '未能读取群聊，点击重试');
    }
  }

  Future<void> _createGroup() async {
    final client = _groupService;
    if (client == null) return;
    final group = await client.create(context);
    if (!mounted || group == null || client != _groupService) return;
    await _show(client.page(group));
  }
}
