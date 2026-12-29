part of 'desktop_tool_launch.dart';

typedef DesktopToolChoice = ({
  bool write,
  String text,
  Set<String> practiceIds,
});

Future<DesktopToolChoice?> showDesktopToolReview(
  BuildContext context,
  String provider,
  String directory,
  RpcValues detail, {
  required bool resume,
  String? program,
  List<DesktopToolPractice> practices = const [],
}) => AppCenterDialog.showBuilder<DesktopToolChoice>(
  context,
  builder: (_) => _Review(
    provider: provider,
    directory: directory,
    program: program,
    practices: resume ? const [] : practices,
    prompt: detail['text'] as String,
    revision: detail['rev'] as int?,
    resume: resume,
  ),
);

class _Review extends StatefulWidget {
  const _Review({
    required this.provider,
    required this.practices,
    required this.directory,
    required this.program,
    required this.prompt,
    required this.revision,
    required this.resume,
  });

  final String provider, directory, prompt;
  final int? revision;
  final List<DesktopToolPractice> practices;
  final String? program;
  final bool resume;
  @override
  State<_Review> createState() => _ReviewState();
}

class _ReviewState extends State<_Review> {
  late final _text = TextEditingController(text: widget.prompt);
  bool _write = false;
  Set<String> _practiceIds = const {};

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final style = Theme.of(context).textTheme;
    final label = desktopToolName(widget.provider);
    final resuming = widget.resume;
    final canOpen = resuming || _text.text.trim().isNotEmpty;
    return AppCenterDialog(
      title: resuming ? '继续 $label 会话' : '交给 $label',
      subtitle: resuming ? '只恢复连接，不会自动发送消息或重做已完成的步骤。' : '核对本次发送的内容与操作权限。',
      actions: AppDialogActions(
        confirmLabel: resuming ? '授权并继续' : '授权并发送',
        onCancel: () => Navigator.pop(context),
        onConfirm: canOpen
            ? () => Navigator.pop(context, (
                write: _write,
                text: _text.text.trim(),
                practiceIds: _practiceIds,
              ))
            : null,
      ),
      maxHeightFraction: AppCenterDialog.heightTall,
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (widget.program case final String program) ...[
              Text(
                widget.provider == 'dsh' ? '目标电脑' : '启动程序',
                style: style.titleSmall,
              ),
              SelectableText(program, style: style.bodyMedium),
              const SizedBox(height: AppSpacing.md),
            ],
            Text('工作目录', style: style.titleSmall),
            SelectableText(widget.directory, style: style.bodyMedium),
            const SizedBox(height: AppSpacing.md),
            if (resuming && widget.revision != null) ...[
              Text('当前要求 · 第 ${widget.revision} 版', style: style.titleSmall),
              const SizedBox(height: AppSpacing.xs),
              SelectableText(widget.prompt, style: style.bodyMedium),
              const SizedBox(height: AppSpacing.md),
            ],
            if (!resuming) ...[
              AppInput(
                controller: _text,
                minLines: 3,
                maxLines: 7,
                label: '发送给 $label 的内容',
                onChanged: (_) => setState(() {}),
              ),
              const SizedBox(height: AppSpacing.md),
            ],
            if (!resuming && widget.practices.isNotEmpty) ...[
              DesktopToolPractices(
                key: ValueKey((widget.provider, widget.directory)),
                items: widget.practices,
                onSelectionChanged: (ids) => _practiceIds = ids,
              ),
              const SizedBox(height: AppSpacing.md),
            ],
            if (widget.provider == 'codex') ...[
              AppChoiceField<bool>(
                label: '本次文件权限',
                value: _write,
                options: const {false: '只读', true: '允许在工作目录内写入'},
                onChanged: (value) => setState(() => _write = value),
              ),
            ],
            const SizedBox(height: AppSpacing.sm),
            Text(
              switch (widget.provider) {
                'codex' => '本次请求限制网络访问。额外权限由你逐项审批，外部工具可能使用各自的服务和账号。',
                'dsh' => '内容将送到这台电脑上的 DSH 排队执行，使用该主机的权限。需要审批时请在 DSH 处理。',
                _ => '仅启动你信任的程序。工作目录是启动位置，程序仍可使用本机账号权限。需要你批准的请求会显示在会话中。',
              },
              style: style.bodySmall?.copyWith(
                color: context.tokenColors.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
