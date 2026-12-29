part of 'desktop_results.dart';

/// 发送到手机和提问时附带原稿共用一套勾选行。文件名保留完整后缀。
class _FileChoices extends StatelessWidget {
  const _FileChoices({
    required this.files,
    required this.selected,
    required this.onChanged,
  });

  final List<DesktopResultFile> files;
  final bool Function(String id) selected;
  final void Function(DesktopResultFile file, bool checked)? onChanged;

  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      for (final file in files)
        AppCheckRow(
          title: Text(file.name),
          subtitle: Text('${file.kind} · ${file.sizeLabel}'),
          value: selected(file.id),
          onChanged: onChanged == null
              ? null
              : (checked) => onChanged!(file, checked),
        ),
    ],
  );
}

class _SendToPhone extends StatefulWidget {
  const _SendToPhone({required this.source, required this.files});
  final _Results source;
  final List<DesktopResultFile> files;

  @override
  State<_SendToPhone> createState() => _SendToPhoneState();
}

class _SendToPhoneState extends State<_SendToPhone> {
  final _chosen = <String>{};
  bool _busy = false, _offered = false;
  int? _generation;
  String? _error;

  Future<void> _submit({bool revoke = false}) async {
    if (_busy || (!revoke && _chosen.isEmpty)) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    final request = widget.source.request;
    final work = widget.source.workId;
    try {
      final version = revoke
          ? _generation
          : (await request('work.read', {'workId': work}))['version'];
      if (!mounted) return;
      final op = const Uuid().v4();
      final reply = await request(revoke ? 'results.revoke' : 'results.offer', {
        'operationId': op,
        'expectedVersion': version,
        if (!revoke) 'workId': work,
        if (!revoke) 'fileIds': _chosen.toList(),
      });
      if (!mounted) return;
      if (reply['receiptId'] != op) throw LocalRpcError.invalidResult;
      if (revoke) {
        Navigator.pop(context);
        return;
      }
      _generation = reply['selection'] as int;
      _offered = true;
    } on LocalRpcError catch (error) {
      _error = switch (error) {
        LocalRpcError.unavailable => '请先配对手机，并在同一局域网内开启工作与交付。',
        LocalRpcError.conflict => '这件事已经更新，请重新打开成果再选择。',
        _ => '未能核对发送状态，请检查配对和文件后重试。',
      };
    } catch (_) {
      _error = '连接暂不可用，请稍后再试。';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return AppCenterDialog(
      title: _offered ? '等待手机接收' : '发送到手机',
      formWidth: true,
      showClose: false,
      maxHeightFraction: AppCenterDialog.heightTall,
      actions: DesktopDialogFooter(
        error: _error,
        message: _offered
            ? null
            : '已选 ${_chosen.length} / ${widget.files.length} 份',
        actions: AppDialogActions(
          confirmLabel: _offered ? '知道了' : '允许接收',
          onConfirm: _busy
              ? null
              : _offered
              ? () => Navigator.pop(context)
              : _chosen.isEmpty
              ? null
              : () => _submit(),
          cancelEnabled: !_busy,
          confirmLoading: _busy,
          cancelLabel: _offered ? '撤回授权' : '取消',
          onCancel: _offered
              ? () => _submit(revoke: true)
              : () => Navigator.pop(context),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            _offered
                ? '在已配对的手机上打开“接收成品”。电脑保持在线即可，先前的文件也会保留。'
                : '只发送勾选的文件。再次发送同一版本时，仅更新这一批。',
            style: context.textTheme.bodySmall?.copyWith(
              color: context.tokenColors.textSecondary,
            ),
          ),
          const SizedBox(height: AppSpacing.sm),
          if (_offered)
            for (final file in widget.files.where(
              (file) => _chosen.contains(file.id),
            ))
              PartnerActionRow(
                title: file.name,
                subtitle: file.sizeLabel,
                icon: file.icon,
              )
          else ...[
            _FileChoices(
              files: widget.files,
              selected: _chosen.contains,
              onChanged: _busy
                  ? null
                  : (file, checked) => setState(() {
                      if (checked) {
                        _chosen.add(file.id);
                      } else {
                        _chosen.remove(file.id);
                      }
                    }),
            ),
            DesktopShareReceipt(request: widget.source.request),
          ],
        ],
      ),
    );
  }
}

/// 配对页和再次打开发送窗口时，共用各批成品的签收状态。
class DesktopShareReceipt extends StatefulWidget {
  const DesktopShareReceipt({super.key, required this.request});
  final Future<RpcValues> Function(String, RpcValues) request;

  @override
  State<DesktopShareReceipt> createState() => _DesktopShareReceiptState();
}

class _DesktopShareReceiptState extends State<DesktopShareReceipt> {
  late Future<RpcValues> _status = widget.request('results.sharing', {});
  bool _busy = false;

  void _reload() => setState(() {
    _status = widget.request('results.sharing', {});
  });

  Future<void> _stop(int version) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await widget.request('results.revoke', {
        'operationId': const Uuid().v4(),
        'expectedVersion': version,
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _failed = true;
      });
    } finally {
      if (mounted) {
        _busy = false;
        _reload();
      }
    }
  }

  bool _failed = false;

  @override
  Widget build(BuildContext context) => FutureBuilder<RpcValues>(
    future: _status,
    builder: (context, snapshot) {
      if (snapshot.hasError || _failed) {
        return PartnerActionRow(
          title: _failed ? '未能撤回，请重新核对' : '未能读取手机签收状态',
          icon: AppIcons.refresh,
          onTap: () {
            _failed = false;
            _reload();
          },
        );
      }
      final data = snapshot.data;
      final rows =
          (data?['items'] as List?)?.cast<RpcValues>() ?? const <RpcValues>[];
      if (rows.isEmpty) return const SizedBox.shrink();
      return PartnerSection(
        title: '发送到手机的成品',
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final row in rows)
              PartnerActionRow(
                icon: row['received'] == true
                    ? AppIcons.checkCircle
                    : AppIcons.fileDoc,
                title: row['name'] as String,
                subtitle: [
                  if (row['title'] is String) row['title'] as String,
                  row['available'] == false
                      ? '请核对后重新发送'
                      : row['received'] == true
                      ? '手机已签收'
                      : '等待手机签收',
                ].join(' · '),
              ),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                AppButton(
                  variant: AppButtonVariant.neutralText,
                  label: '刷新',
                  onPressed: _busy ? null : _reload,
                ),
                if (rows.any(
                  (r) => r['received'] != true && r['available'] != false,
                ))
                  AppButton(
                    variant: AppButtonVariant.neutralText,
                    label: '停止提供全部待收',
                    onPressed: _busy
                        ? null
                        : () => _stop(data!['version'] as int),
                  ),
              ],
            ),
          ],
        ),
      );
    },
  );
}

/// 在原事项点「问伙伴」时，只把明确选中的本版文件交给本轮模型。
Future<Map<String, String>?> chooseDesktopOriginals(
  BuildContext context,
  String workId,
  Future<RpcValues> Function(String, RpcValues) request,
) async {
  final files = await DesktopResultFile.list(workId, request);
  if (!context.mounted) return null;
  if (files.isEmpty) return const {};
  final chosen = <String, String>{};
  return AppCenterDialog.showBuilder<Map<String, String>>(
    context,
    builder: (dialog) => StatefulBuilder(
      builder: (context, update) => AppCenterDialog(
        formWidth: true,
        title: '要一起看这版成品吗？',
        showClose: false,
        maxHeightFraction: AppCenterDialog.heightTall,
        actions: DesktopDialogFooter(
          message: '已选 ${chosen.length} / ${files.length} 份',
          actions: AppDialogActions(
            confirmLabel: chosen.isEmpty ? '只发问题' : '带上所选文件',
            onConfirm: () => Navigator.pop(dialog, chosen),
            cancelLabel: '回去编辑',
            onCancel: () => Navigator.pop(dialog),
          ),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '选中的文件会发给当前对话模型。确认改稿后，伙伴会沿用这些原件。',
              style: context.textTheme.bodySmall?.copyWith(
                color: context.tokenColors.textSecondary,
              ),
            ),
            const SizedBox(height: AppSpacing.sm),
            _FileChoices(
              files: files,
              selected: chosen.containsKey,
              onChanged: (file, checked) => update(() {
                if (checked) {
                  chosen[file.id] = file.name;
                } else {
                  chosen.remove(file.id);
                }
              }),
            ),
          ],
        ),
      ),
    ),
  );
}
