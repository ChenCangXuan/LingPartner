part of 'desktop_workspaces_window.dart';

extension _WorkspaceActivity on _DesktopWorkspacesPageState {
  Widget _todayHeading(ThemeData theme, {String? day, bool? complete}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Wrap(
          spacing: AppSpacing.md,
          runSpacing: AppSpacing.xs,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            Text('今日变化', style: theme.textTheme.titleLarge),
            if (widget.onChanges != null)
              AppButton(
                label: '查看变动文件',
                variant: AppButtonVariant.neutralText,
                size: AppButtonSize.small,
                onPressed: widget.onChanges,
              ),
            if (day != null) Text(day, style: theme.textTheme.bodyMedium),
            if (complete != null)
              Text(
                complete ? '已核对到现在' : '尚未核对到现在',
                key: const ValueKey<String>('workspace.today.coverage'),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
          ],
        ),
        const SizedBox(height: AppSpacing.xs),
      ],
    );
  }

  Widget _todaySection(ThemeData theme) {
    final RpcValues? today = _view?['today'] as RpcValues?;
    if (today == null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          _todayHeading(theme),
          Text(
            _statusLine(),
            key: const ValueKey<String>('workspace.today.status'),
          ),
        ],
      );
    }
    final String day = today['day'] as String;
    final String text = today['text'] as String;
    final int newVersions = today['newVersions'] as int;
    final int pending = today['pendingCount'] as int;
    final entries = (today['entries'] as List? ?? const []).cast<RpcValues>();
    final rootIds = entries.map((e) => e['rootId']).toSet();
    final folders = (_view!['roots'] as List).cast<RpcValues>();
    final labels = [
      for (final root in folders)
        if (rootIds.contains(root['rootId'])) root['name'] as String,
    ];
    final bool complete = today['coverageComplete'] as bool;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        _todayHeading(theme, day: day, complete: complete),
        if (newVersions > 0 && (pending > 0 || labels.isNotEmpty))
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.sm),
            child: Text(
              [
                if (labels.isNotEmpty)
                  '来自 ${labels.take(3).join('、')}${labels.length > 3 ? '等文件夹' : ''}',
                if (pending > 0) '$pending 份待核对',
              ].join('  ·  '),
              style: theme.textTheme.titleSmall,
            ),
          ),
        const SizedBox(height: AppSpacing.sm),
        Text(text, key: const ValueKey<String>('workspace.today.summary')),
        if (newVersions > 0) ...<Widget>[
          const SizedBox(height: AppSpacing.xs),
          Text(
            '文件名只表示本机出现了新版本，不代表已提交或已完成。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: context.tokenColors.textSecondary,
            ),
          ),
        ],
      ],
    );
  }

  Widget _gapsSection(ThemeData theme) {
    if (_view == null) return const SizedBox.shrink();
    final List<RpcValues> gaps = (_view!['gaps'] as List).cast<RpcValues>();
    if (gaps.isEmpty) return const SizedBox.shrink();
    final List<RpcValues> roots = (_view!['roots'] as List).cast<RpcValues>();
    final Map<String, String> names = <String, String>{
      for (final RpcValues root in roots)
        root['rootId'] as String: root['name'] as String,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        const SizedBox(height: AppSpacing.xl),
        Text('未能观察的时段', style: theme.textTheme.titleMedium),
        const SizedBox(height: AppSpacing.xs),
        for (int index = 0; index < gaps.length; index++) ...<Widget>[
          if (index > 0) const Divider(height: AppSpacing.xl),
          _gapTile(theme, gaps[index], names),
        ],
        if (_view!['gapsTruncated'] == true)
          const Padding(
            padding: EdgeInsets.only(top: AppSpacing.sm),
            child: Text('还有更多未能观察的时段没有展开。'),
          ),
      ],
    );
  }

  Widget _gapTile(ThemeData theme, RpcValues gap, Map<String, String> names) {
    final String end = gap['endedAt'] == null
        ? '现在'
        : _time(gap['endedAt'] as int);
    final String status = gap['open'] == true
        ? '这段还没核对完整，之后会补查，未见部分仍待核对。'
        : '这段后来补查过，期间变化仍需核对。';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          names[gap['rootId']] ?? '已授权文件夹',
          style: theme.textTheme.titleSmall,
        ),
        const SizedBox(height: AppSpacing.xs),
        Text(_gapKind(gap['kind'])),
        Text('${_time(gap['startedAt'] as int)} 至 $end'),
        Text(status),
      ],
    );
  }

  String _gapKind(Object? kind) {
    return switch (kind) {
      'overflow' => '变化太多，中间的过程没能逐项确认。',
      'disconnected' => '文件夹连接中断，断开期间的变化还没核对。',
      'scanIncomplete' => '部分位置没能读取，文件清单不齐全。',
      'boundaryRejected' => '有链接、联接或越界位置被拒绝，没有读取。',
      _ => '这段时间没能核对完整。',
    };
  }

  String _time(int milliseconds) {
    final DateTime value = DateTime.fromMillisecondsSinceEpoch(milliseconds);
    final String hour = value.hour.toString().padLeft(2, '0');
    final String minute = value.minute.toString().padLeft(2, '0');
    return '$hour:$minute';
  }
}
