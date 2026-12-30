import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_spacing.dart';
import '../../remote/partner_link/partner_check_pages.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_overflow_menu.dart';
import '../../widgets/common/partner_surface.dart';
import '../../widgets/common/work_threads.dart';
import '../desktop_works_page.dart';
import '../executors/work_tool_port.dart';
import '../local_rpc.dart';
import 'desktop_tool_conversation.dart';
import 'desktop_tool_launch.dart';
import 'desktop_tool_practice_offer.dart';

part 'desktop_check_thread.dart';
part 'desktop_tool_session.dart';

typedef ToolPicker = Future<ToolApproval?> Function(
  BuildContext context,
  RpcValues detail, {
  required Future<void> Function() remoteReady,
  RpcValues? previous,
  DesktopToolPracticeOffer? practices,
});

/// The shell keeps ports alive across navigation and minimize-to-tray.
/// Persistent links never grant permission to restart a tool.
class DesktopTools {
  DesktopTools(
    this.request,
    this.changed,
    this.remoteReady, {
    this.pick = requestDesktopTool,
  });
  final DesktopWorkCall request;
  final VoidCallback changed;
  final Future<void> Function() remoteReady;
  final ToolPicker pick;
  final _live = <String, _Session>{};
  final _checks = <(String, String), _CheckDraft>{};
  final _opening = <String>{};
  final _links = <String, List<RpcValues>>{};
  final _loaded = <String, int>{};
  final _drafts = <String, String>{};
  int _readTicket = 0;
  bool _closed = false;

  bool get busy =>
      _live.values.any((s) => s.port.running) ||
      _opening.isNotEmpty ||
      _checks.values.any((d) => d.sending);

  Future<void> load(String work) async {
    final ticket = ++_readTicket;
    final page = await request('tools.read', {'workId': work});
    if (_closed || ticket < (_loaded[work] ?? 0)) return;
    _links[work] = (page['items'] as List).cast<RpcValues>();
    _loaded[work] = ticket;
  }

  /// Only a fresh read of this particular work may retire its grants.
  void observe(RpcValues state) {
    if (_closed || _live.isEmpty) return;
    final rows = state['items'];
    final updates = rows is List ? rows.whereType<RpcValues>() : [state];
    for (final row in updates) {
      final work = row['workId'];
      for (final session in _live.values.toList()) {
        if (work == session.work) session.observe(row);
      }
    }
  }

  Iterable<WorkThread> threads(
    BuildContext context,
    RpcValues detail, {
    void Function(RpcValues link, String title)? openLocal,
  }) sync* {
    final work = detail['workId'] as String;
    final links = _links[work] ?? const <RpcValues>[];
    for (final (index, link) in links.indexed) {
      final id = link['linkId'] as String;
      if (link['check'] == true) {
        yield WorkThread(
          id: id,
          title: 'Codex · 只读检查',
          assignee: link['leadName'] as String?,
          status: _checkStatus(link['state']),
          builder: (_) {
            final draft = _checks.putIfAbsent((work, id), _CheckDraft.new);
            return _CheckThread(
              key: ObjectKey(draft),
              tools: this,
              work: work,
              id: id,
              draft: draft,
            );
          },
        );
        continue;
      }
      final name = desktopToolName(link['provider'] as String);
      if (link['localOrigin'] is String) {
        yield WorkThread(
          id: id,
          title: 'Codex · 关联会话',
          assignee: '第 ${link['rev']} 版',
          status: '仅关联',
          builder: (_) => Center(
            child: SingleChildScrollView(
              child: PartnerActionRow(
                title: '在原会话中继续',
                subtitle: '只在本机记录关联。打开时会重新核对原目录、模型和权限。',
                onTap: openLocal == null
                    ? null
                    : () => openLocal(
                        link,
                        (detail['topic'] ?? detail['title'] ?? '这件事') as String,
                      ),
              ),
            ),
          ),
        );
        continue;
      }
      final session = _live[id];
      final port = session?.port;
      final eligible =
          detail['stage'] == 'open' &&
          detail['phase'] == 'active' &&
          detail['blocked'] != true &&
          detail['stopped'] != true;
      final changed = session != null && session.version != detail['version'];
      final locked = !eligible
          ? '这件事当前不能执行，仍可查看会话记录。'
          : changed
          ? '交办已更新，请核对当前要求后继续。'
          : null;
      final question = locked == null && port?.requests.isNotEmpty == true;
      final label = '$name · 会话 ${links.length - index}';
      yield WorkThread(
        id: id,
        title: label,
        assignee: '第 ${link['rev']} 版',
        status: locked != null && port?.running != true
            ? '查看记录'
            : port == null
            ? '查看记录'
            : !port.connected
            ? '已断开'
            : question
            ? '等你决定'
            : port.running
            ? '执行中'
            : '已连接',
        needsDecision: question,
        decisionTitle: question && port?.requests.length == 1
            ? port!.requests.single.title.trim()
            : null,
        builder: (local) => port == null
            ? _Archive(
                key: ValueKey(id),
                name: name,
                load: () =>
                    request('tools.history', {'workId': work, 'linkId': id}),
                reopen: !eligible
                    ? null
                    : () => start(context, detail, previous: link),
              )
            : Column(
                children: [
                  if (eligible &&
                      (!port.connected || (changed && !port.running)))
                    AppButton(
                      label: changed ? '核对当前要求' : '重新连接',
                      variant: AppButtonVariant.neutralText,
                      onPressed: () => start(context, detail, previous: link),
                    ),
                  Expanded(
                    key: ValueKey(id),
                    child: DesktopToolConversation(
                      port: port,
                      name: name,
                      readOnlyReason: locked,
                      beforeSubmit: session!.ensureCurrent,
                      initialDraft: _drafts[id] ?? '',
                      onDraft: (value) {
                        if (_closed || !identical(_live[id], session)) return;
                        if (value.isEmpty) {
                          _drafts.remove(id);
                        } else {
                          _drafts[id] = value;
                        }
                      },
                    ),
                  ),
                ],
              ),
      );
    }
  }

  Future<String?> start(
    BuildContext context,
    RpcValues detail, {
    RpcValues? previous,
    RpcValues? assignment,
  }) async {
    final work = detail['workId'] as String;
    if (_closed || previous?['check'] == true || !_opening.add(work)) {
      return null;
    }
    ToolApproval? choice;
    WorkToolPort? port;
    bool retained = false;
    try {
      final lead = assignment?['leadId'];
      final space = assignment?['workspaceId'];
      final practices = previous == null && lead is String && space is String
          ? DesktopToolPracticeOffer(
              request,
              work: work,
              lead: lead,
              workspace: space,
              version: detail['version'] as int,
              revision: detail['rev'] as int,
            )
          : null;
      choice = pick == requestDesktopTool
          ? await requestDesktopTool(
              context,
              detail,
              request: request,
              remoteReady: remoteReady,
              previous: previous,
              practices: practices,
            )
          : await pick(
              context,
              detail,
              remoteReady: remoteReady,
              previous: previous,
              practices: practices,
            );
      if (choice == null || _closed || !context.mounted) return null;
      final selected = choice;
      bool granted = true;
      bool current() => !_closed && granted;
      await practices?.checkSelection();
      if (!current() || !context.mounted) return null;
      final real = port = await selected.open(current);
      if (!current() ||
          !real.connected ||
          (previous != null && real.sessionId != previous['sessionId'])) {
        throw const WorkToolFailure('未能恢复指定会话。');
      }
      final binding = await request('tools.bind', {
        'operationId': const Uuid().v4(),
        'expectedVersion': detail['version'],
        'workId': work,
        'provider': selected.provider,
        'sourceId': selected.sourceId,
        'sessionId': real.sessionId,
      });
      final id = binding['linkId'] as String;
      if (!current() || (previous != null && previous['linkId'] != id)) {
        throw const WorkToolFailure('会话归属已经变化，未发送消息。');
      }
      await load(work);
      if (_closed || !(_links[work]?.any((e) => e['linkId'] == id) ?? false)) {
        throw const WorkToolFailure('未能核对这件事的会话，暂未发送。');
      }
      final latest = await request('work.read', {'workId': work});
      if (latest['found'] != true ||
          latest['workId'] != work ||
          latest['stopped'] == true ||
          latest['version'] != detail['version'] ||
          latest['stage'] != 'open' ||
          latest['phase'] != 'active' ||
          latest['blocked'] == true) {
        throw const WorkToolFailure('这件事已经变化，尚未发送。请按最新要求重新授权。');
      }
      final prompt = selected.prompt;
      final text = practices == null || prompt == null
          ? prompt
          : await practices.approvedText(prompt);
      await _live.remove(id)?.close();
      if (_closed || !real.connected) return null;
      final session = _Session(
        port: real,
        work: work,
        id: id,
        request: request,
        version: binding['version'] as int,
        changed: () {
          if (!_closed) changed();
        },
        revoke: () {
          granted = false;
          selected.release();
        },
      );
      retained = true;
      _live[id] = session;
      changed();
      if (text != null) {
        unawaited(
          session.sendFirst(text, (message) {
            if (context.mounted) _notice(context, message);
          }),
        );
      }
      return id;
    } on WorkToolFailure catch (error) {
      if (context.mounted) _notice(context, error.message);
    } on LocalRpcError {
      if (context.mounted) _notice(context, '未能核对工作版本，请刷新后重试。');
    } catch (_) {
      if (context.mounted) _notice(context, '无法连接所选工具，请检查安装位置、登录状态和当前目录。');
    } finally {
      _opening.remove(work);
      if (!retained) {
        choice?.release();
        await port?.close();
      }
    }
    return null;
  }

  void _notice(BuildContext context, String message) {
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await Future.wait(_live.values.map((s) => s.close()));
    _live.clear();
    _links.clear();
    _loaded.clear();
    _drafts.clear();
    _checks.clear();
  }
}

class _Archive extends StatefulWidget {
  const _Archive({
    super.key,
    required this.name,
    required this.load,
    this.reopen,
  });
  final String name;
  final Future<RpcValues> Function() load;
  final VoidCallback? reopen;
  @override
  State<_Archive> createState() => _ArchiveState();
}

class _ArchiveState extends State<_Archive> {
  late final _history = widget.load();
  @override
  Widget build(BuildContext context) {
    final subdued = Theme.of(context).textTheme.bodySmall
        ?.copyWith(color: context.tokenColors.textSecondary);
    return Column(
      children: [
        Expanded(
          child: FutureBuilder<RpcValues>(
            future: _history,
            builder: (context, snapshot) {
              if (snapshot.connectionState != ConnectionState.done) {
                return const Center(child: Text('正在读取…'));
              }
              final lines =
                  (snapshot.data?['lines'] as List?)?.cast<RpcValues>() ??
                  const <RpcValues>[];
              if (lines.isEmpty) {
                return Center(
                  child: Text(
                    snapshot.hasError ? '暂时无法读取记录。' : '暂无本机摘要。',
                    style: subdued,
                  ),
                );
              }
              return _toolHistory(
                lines,
                name: widget.name,
                heading: '上次会话的最近片段',
                subdued: subdued,
              );
            },
          ),
        ),
        if (widget.reopen != null)
          Padding(
            padding: const EdgeInsets.all(AppSpacing.lg),
            child: AppButton(label: '继续会话', onPressed: widget.reopen),
          ),
      ],
    );
  }
}

Widget _toolHistory(
  List<RpcValues> lines, {
  required String name,
  required String heading,
  required TextStyle? subdued,
  bool check = false,
}) {
  final rows = <Widget>[
    Text(heading, style: subdued),
    for (final line in lines) ...[
      const SizedBox(height: AppSpacing.lg),
      Text(switch (line[check ? 'role' : 'speaker']) {
        'user' => '你',
        'tool' => '操作',
        'assistant' => name,
        _ => '提示',
      }, style: subdued),
      const SizedBox(height: AppSpacing.xs),
      SelectableText(line['text'] as String),
    ],
  ];
  return ListView(
    padding: const EdgeInsets.all(AppSpacing.lg),
    reverse: check,
    children: check ? rows.reversed.toList() : rows,
  );
}
