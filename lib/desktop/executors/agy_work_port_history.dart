part of 'agy_work_port.dart';

/// 命令、目标和警告仅供当次审阅，不把请求内容或原始载荷加入历史。
WorkToolAsk _ask(AcpPermission permission) {
  final options = <WorkToolOption>[];
  final description = <String>[
    if (permission.warning case final warning?) '安全提示\n$warning',
    for (final entry in permission.details.entries)
      '${_detailLabel(entry.key)}  ${entry.value}',
  ];
  for (final option in permission.options) {
    // 语义由协议 kind 决定。若同类选项有多个，用编号对应工具给出的说明。
    final label = option.allow ? '允许一次' : '拒绝一次';
    final multiple = permission.options.any(
      (other) =>
          other.allow == option.allow && other.optionId != option.optionId,
    );
    final name = multiple ? '$label（${options.length + 1}）' : label;
    if (multiple) description.add('$name  ${option.name}');
    options.add((id: option.optionId, label: name));
  }
  return WorkToolAsk(
    id: permission.requestRef,
    kind: WorkToolQuestion.permission,
    title: permission.title,
    description: description.join('\n'),
    options: List.unmodifiable(options),
  );
}

String _detailLabel(String key) => switch (key) {
  'CommandLine' || 'command_line' || 'commandLine' || 'command' => '命令',
  'Cwd' ||
  'WorkingDirectory' ||
  'working_dir' ||
  'workingDir' ||
  'cwd' => '工作目录',
  'Path' || 'AbsolutePath' || 'TargetFile' || 'path' || 'file_path' => '文件路径',
  'Action' => '操作',
  'Target' => '目标',
  'Reason' => '原因',
  _ => '工具说明',
};

String _status(TimelineStatus status) => switch (status) {
  TimelineStatus.pending => '等待中',
  TimelineStatus.running => '进行中',
  TimelineStatus.completed => '已完成',
  TimelineStatus.failed => '失败',
  _ => '状态未知',
};

/// 按首次出现的位置更新工具和计划。正文只保留在该会话的本机内存中。
final class _History {
  final _rows = <WorkToolLine?>[];
  final _tools =
      <(String?, String), ({int index, String title, TimelineStatus status})>{};
  final _plans = <String, int>{};
  final _chunk = StringBuffer();
  WorkToolSpeaker? _speaker;
  bool _replay = false;
  bool _hasReply = false;
  List<WorkToolLine>? _snapshot;

  List<WorkToolLine> get lines => _snapshot ??= List.unmodifiable([
    ..._rows.whereType<WorkToolLine>(),
    if (_speaker != null) WorkToolLine(_speaker!, _chunk.toString()),
  ]);

  void clear() {
    _rows.clear();
    _tools.clear();
    _plans.clear();
    _chunk.clear();
    _speaker = null;
    _snapshot = null;
  }

  void _flush() {
    if (_speaker == null) return;
    _rows.add(WorkToolLine(_speaker!, _chunk.toString()));
    _speaker = null;
    _chunk.clear();
  }

  void _append(WorkToolSpeaker speaker, String text) {
    _flush();
    _snapshot = null;
    _rows.add(WorkToolLine(speaker, text));
  }

  void user(String text) {
    _hasReply = false;
    _append(WorkToolSpeaker.user, text);
  }

  void failure(String text) => _append(WorkToolSpeaker.failure, text);

  void add(AcpEvent event) {
    _snapshot = null;
    switch (event.kind) {
      case TimelineKind.userMessage:
      case TimelineKind.assistantMessage:
        final text = event.text;
        if (text == null || text.isEmpty) return;
        final speaker = event.kind == TimelineKind.userMessage
            ? WorkToolSpeaker.user
            : WorkToolSpeaker.assistant;
        if (_speaker != speaker || _replay != event.replay) {
          _flush();
          if (event.replay && speaker == WorkToolSpeaker.user) {
            _plans.remove('');
          }
        }
        _speaker = speaker;
        _replay = event.replay;
        _chunk.write(text);
        if (!event.replay && text.trim().isNotEmpty) _hasReply = true;
      case TimelineKind.toolCall:
        _tool(event);
      case TimelineKind.plan:
        _plan(event);
      case TimelineKind.approval:
      case TimelineKind.question:
        switch (event.issue) {
          case 'question-unsupported':
            failure('此工具的提问方式暂不支持，已取消本次提问。');
          case 'permission-unsupported':
            failure('无法核实这次权限请求，已取消请求。');
          case 'permission-timeout':
            _append(WorkToolSpeaker.notice, '权限请求已超时，未授权。');
        }
      case TimelineKind.turn:
        _flush();
        _tools.removeWhere((key, _) => key.$1 == event.turnId);
        _plans.remove(event.turnId);
        switch (event.status) {
          case TimelineStatus.completed:
            if (!_hasReply) {
              _append(WorkToolSpeaker.notice, '本轮已结束，工具未返回文字回复。');
            }
          case TimelineStatus.cancelled:
            _append(WorkToolSpeaker.notice, '本轮已中断。');
          case TimelineStatus.rejected:
            failure('工具拒绝了本次请求。');
          case TimelineStatus.interrupted:
            failure('已达到本轮处理上限，回复提前结束。');
          default:
            failure(
              event.issue == 'empty-output'
                  ? '本轮没有收到工具输出，执行结果未知。'
                  : '工具已停止回复，执行结果未知。',
            );
        }
      default:
        return;
    }
  }

  void _tool(AcpEvent event) {
    final id = event.toolCallId;
    if (id == null) return;
    final key = (event.turnId, id);
    final old = _tools[key];
    final title =
        event.text ??
        old?.title ??
        switch (event.toolCategory) {
          ToolCategory.command => '运行命令',
          ToolCategory.file => '文件操作',
          ToolCategory.search => '搜索',
          ToolCategory.external => '访问外部资源',
          _ => '工具调用',
        };
    final status = event.status == TimelineStatus.unknown
        ? old?.status ?? TimelineStatus.unknown
        : event.status;
    if (old == null) _flush();
    final index = old?.index ?? _rows.length;
    _tools[key] = (index: index, title: title, status: status);
    _put(index, '$title · ${_status(status)}');
  }

  void _plan(AcpEvent event) {
    // 标准 plan 没有 planId，按回合替换。带标识的计划可跨回合更新或撤回。
    final key = event.planId ?? event.turnId ?? '';
    if (event.status == TimelineStatus.cancelled) {
      final index = _plans.remove(key);
      if (index != null) _rows[index] = null;
      return;
    }
    final text =
        event.text ??
        [
          for (final entry in event.entries)
            '${_status(entry.status)} · ${entry.content}',
        ].join('\n');
    final index = _plans.putIfAbsent(key, () {
      _flush();
      return _rows.length;
    });
    _put(index, text.isEmpty ? '计划已清空' : '计划\n$text');
  }

  void _put(int index, String text) {
    final line = WorkToolLine(WorkToolSpeaker.tool, text);
    if (index == _rows.length) {
      _rows.add(line);
    } else {
      _rows[index] = line;
    }
  }
}
