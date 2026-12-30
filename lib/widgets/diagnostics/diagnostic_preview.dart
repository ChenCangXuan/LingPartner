part of 'diagnostic_page.dart';

class _DiagnosticPreview extends StatefulWidget {
  const _DiagnosticPreview({required this.report, required this.windows});
  final DiagnosticReport report;
  final bool windows;

  @override
  State<_DiagnosticPreview> createState() => _DiagnosticPreviewState();
}

class _DiagnosticPreviewState extends State<_DiagnosticPreview> {
  String? _message;
  bool _busy = false;
  String? _saved;
  static const _repo = String.fromEnvironment(
    'LING_ISSUE_REPOSITORY',
    defaultValue: 'ChenCangXuan/LingPartner',
  );
  static final _hasRepo = RegExp(r'^[A-Za-z0-9_-]+/[A-Za-z0-9_-]+$')
      .hasMatch(_repo);

  Future<void> _run(Future<String> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _message = null;
    });
    String message;
    try {
      message = await action();
    } on Object {
      message = '暂时无法完成，请重试或直接复制下方摘要。';
    }
    if (mounted) {
      setState(() {
        _message = message;
        _busy = false;
      });
    }
  }

  Future<String> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.report.summary));
    return '已复制摘要，可粘贴到问题描述。';
  }

  Future<String> _export() async {
    final base = widget.windows
        ? await getDownloadsDirectory()
        : await getTemporaryDirectory();
    if (base == null) throw const FileSystemException();
    final file = await widget.report.saveAttachment(base);
    final dir = file.parent;
    if (widget.windows) {
      _saved = dir.path;
      return '已保存到下载文件夹中的 ${p.basename(dir.path)}。';
    }
    final share = await SharePlus.instance.share(
      ShareParams(files: [XFile(file.path)], title: '公开诊断报告'),
    );
    return share.status == ShareResultStatus.dismissed ? '已取消分享。' : '已交给系统分享。';
  }

  @override
  Widget build(BuildContext context) {
    final report = widget.report;
    final ink = context.tokenColors;
    return _DiagnosticFrame(
      title: '公开报告预览',
      children: [
        const SizedBox(height: AppSpacing.lg),
        Text('确认要分享的内容', style: context.textTheme.titleLarge),
        const SizedBox(height: AppSpacing.sm),
        Text(
          '公开问题和附件任何人都能看到。以下内容由你决定是否发送，不会自动上传。',
          style: context.textTheme.bodyMedium?.copyWith(
            color: ink.textSecondary,
          ),
        ),
        PartnerSection(
          title: '问题摘要',
          child: _Panel(
            child: SelectableText(
              report.summary,
              style: context.textTheme.bodyMedium,
            ),
          ),
        ),
        const SizedBox(height: AppSpacing.md),
        Wrap(
          spacing: AppSpacing.sm,
          runSpacing: AppSpacing.sm,
          children: [
            AppButton(
              label: '复制摘要',
              icon: AppIcons.copy,
              onPressed: _busy ? null : () => _run(_copy),
            ),
            if (report.count > 0)
              AppButton(
                label: widget.windows ? '保存附件' : '分享附件',
                icon: widget.windows ? AppIcons.download : AppIcons.share,
                variant: AppButtonVariant.secondary,
                onPressed: _busy ? null : () => _run(_export),
              ),
          ],
        ),
        if (_message != null)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.sm),
            child: Text(_message!, style: context.textTheme.bodySmall),
          ),
        if (_saved != null)
          PartnerActionRow(
            icon: AppIcons.folderOpen,
            title: '打开保存位置',
            onTap: () => _run(
              () async =>
                  await launchUrl(
                    Uri.directory(_saved!),
                    mode: LaunchMode.externalApplication,
                  )
                  ? '已打开文件夹。'
                  : '未能打开文件夹。',
            ),
          ),
        if (report.count > 0)
          PartnerSection(
            title: '附件 · diagnostic.txt',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '${report.available > report.count ? '从 ${report.available} 条中选取${report.centered ? '定位点附近' : '最近的'} ${report.count} 条。' : '包含 ${report.count} 条技术记录。'}只保留相对时间和临时编号，排除聊天、密钥、地址和路径。',
                  style: context.textTheme.bodyMedium,
                ),
                PartnerDisclosure(
                  title: '查看附件全文',
                  icon: AppIcons.diagnostics,
                  child: _Panel(
                    child: SelectableText(
                      report.attachment,
                      style: context.textTheme.bodySmall,
                    ),
                  ),
                ),
              ],
            ),
          ),
        PartnerSection(
          title: '提交给项目维护者',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('在 GitHub Issues 新建问题，粘贴摘要并写明操作步骤、预期和实际结果。附件可选。'),
              const SizedBox(height: AppSpacing.sm),
              Text(
                '请勿附上原始日志、数据备份或含私人内容的截图。安全问题请走私密反馈渠道。',
                style: context.textTheme.bodySmall?.copyWith(
                  color: ink.textSecondary,
                ),
              ),
              if (_hasRepo)
                PartnerActionRow(
                  icon: AppIcons.externalLink,
                  title: '复制摘要并打开 GitHub',
                  onTap: _busy
                      ? null
                      : () => _run(() async {
                          await _copy();
                          return await launchUrl(
                                Uri.https(
                                  'github.com',
                                  '/$_repo/issues/new/choose',
                                ),
                                mode: LaunchMode.externalApplication,
                              )
                              ? '已打开网页，尚未提交。'
                              : '已复制，请手动打开项目页面。';
                        }),
                ),
            ],
          ),
        ),
      ],
    );
  }
}
