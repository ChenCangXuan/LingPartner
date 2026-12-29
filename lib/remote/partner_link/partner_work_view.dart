import 'package:flutter/material.dart';

import '../../app/settings/settings_page_shell.dart' show SettingsPageBody;
import '../../app/settings/settings_rows.dart';
import '../../core/theme/app_icons.dart';
import '../../widgets/common/app_input.dart';
import '../../widgets/common/app_empty_state.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/common/primary_page_scaffold.dart';
import 'partner_work_action.dart';
import 'partner_work_editor.dart';
import 'partner_work_editor_store.dart';
import 'partner_work_preview.dart';

typedef PartnerWorkReader = Future<WorkPreviewDetail?> Function(String workId);

/// 挂在配对页已有的工作权限和当前配对检查之内。
class PartnerWorkCard extends StatefulWidget {
  const PartnerWorkCard({
    super.key,
    required this.preview,
    required this.loadDetail,
    this.busy = false,
    this.edits,
  });

  final WorkPreview preview;
  final PartnerWorkReader loadDetail;
  final bool busy;
  final PartnerWorkEdits? edits;

  @override
  State<PartnerWorkCard> createState() => _WorkCardState();
}

class _WorkCardState extends State<PartnerWorkCard> {
  final search = TextEditingController();
  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final preview = widget.preview;
    final edits = widget.edits;
    final busy = widget.busy;
    final loadDetail = widget.loadDetail;
    final searchable = preview.items.length > PartnerWorkPreview.limit;
    final query = searchable ? search.text.trim().toLowerCase() : '';
    final items = preview.items.where(
      (item) => [
        item.title,
        item.projectName,
        item.leadName,
        item.status,
      ].whereType<String>().any((s) => s.toLowerCase().contains(query)),
    );
    return SettingsCard(
      title: '电脑上的当前工作',
      rows: [
        if (searchable)
          AppInput(
            controller: search,
            hint: '搜索交办、项目或负责人',
            onChanged: (_) => setState(() {}),
          ),
        if (items.isEmpty)
          const AppEmptyState(
            size: EmptyStateSize.inline,
            showIcon: false,
            title: '没有匹配的工作',
          ),
        for (final item in items)
          SettingsRow(
            rowKey: ValueKey('partner.work.${item.workId}'),
            icon: AppIcons.navChecklist,
            title: item.title,
            subtitle: [?_project(item), ?_lead(item), item.status].join(' · '),
            onTap: busy
                ? null
                : () => Navigator.of(context).push(
                    MaterialPageRoute<void>(
                      builder: (_) => _DetailPage(
                        workId: item.workId,
                        load: loadDetail,
                        edits: edits,
                      ),
                    ),
                  ),
          ),
      ],
      footnote: '列表显示上次读取的进度。点开一件交办，查看电脑上的最新详情。',
    );
  }
}

String? _project(WorkPreviewItem item) => item.projectName;
String? _lead(WorkPreviewItem item) => item.leadName;

class _DetailPage extends StatefulWidget {
  const _DetailPage({
    required this.workId,
    required this.load,
    required this.edits,
  });

  final PartnerWorkEdits? edits;

  final String workId;
  final PartnerWorkReader load;

  @override
  State<_DetailPage> createState() => _DetailPageState();
}

class _DetailPageState extends State<_DetailPage> {
  late Future<WorkPreviewDetail?> _request = _read();

  Future<WorkPreviewDetail?> _read() async {
    final id = widget.workId;
    final detail = await widget.load(id);
    if (detail != null && detail.item.workId != id) {
      throw StateError('交办已变化');
    }
    return detail;
  }

  bool _changing = false;
  Future<void> _change(WorkPreviewDetail detail, bool pause) async {
    if (_changing) return;
    setState(() => _changing = true);
    try {
      await widget.edits!.control(detail, pause: pause);
    } on Object {
      if (mounted) AppToast.show(context, message: '未确认操作结果，正在重新核对进度。');
    } finally {
      if (mounted) {
        setState(() {
          _changing = false;
          _request = _read();
        });
      }
    }
  }

  Future<void> _visit(Future<void> route) async {
    await route;
    if (!mounted) return;
    setState(() {
      _request = _read();
    });
  }

  @override
  Widget build(BuildContext context) => PrimaryPageScaffold(
    title: '电脑交办详情',
    showBack: true,
    // SettingsPageBody 自带设置页边距。
    contentPadding: PageInset.none,
    body: FutureBuilder<WorkPreviewDetail?>(
      future: _request,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(child: Text('正在向电脑核对进度…'));
        }
        final detail = snapshot.data;
        return SettingsPageBody(
          children: [
            if (detail != null)
              ..._sections(detail)
            else
              SettingsCard(
                rows: [
                  SettingsInfoRow(
                    label: snapshot.hasError
                        ? '未能读取详情。请检查配对和查看权限，并确认两台设备连在同一局域网。'
                        : '这件交办已不在电脑的当前列表中。请返回刷新列表。',
                    value: '',
                  ),
                ],
              ),
            SettingsCard(
              rows: [
                SettingsRow(
                  rowKey: const ValueKey('partner.work.refresh'),
                  title: detail == null ? '重新读取' : '刷新进度',
                  icon: AppIcons.refresh,
                  onTap: () => setState(() {
                    _request = _read();
                  }),
                ),
              ],
              footnote: '请在电脑上回答问题和确认操作。',
            ),
          ],
        );
      },
    ),
  );

  List<Widget> _sections(WorkPreviewDetail detail) {
    final item = detail.item;
    // 电脑把待确认数量、受阻等信息附在状态名之后。
    final paused = widget.edits?.owner == true
        ? widget.edits!.paused(item.workId)
        : item.status.startsWith('已暂停');
    return [
      SettingsCard(
        title: '第 ${detail.rev} 版',
        rows: [
          SettingsInfoRow(label: item.title, value: ''),
          SettingsInfoRow(label: '状态', value: item.status),
          SettingsInfoRow(label: '所属项目', value: _project(item) ?? '电脑未提供'),
          if (_lead(item) case final lead?)
            SettingsInfoRow(label: '负责人', value: lead),
          SettingsInfoRow(label: '最近更新', value: _time(detail.updatedAt)),
          if (detail.dueAt case final due?)
            SettingsInfoRow(label: '截止时间', value: _time(due)),
        ],
      ),
      if (widget.edits case final edits? when edits.actions != null)
        SettingsCard(
          rows: [
            if (edits.owner)
              SettingsRow(
                icon: paused ? AppIcons.play : AppIcons.pause,
                title: paused ? '继续办理' : '暂停这件事',
                onTap: _changing ? null : () => _change(detail, !paused),
              )
            else if (paused)
              const SettingsInfoRow(label: '请先在电脑上继续办理，再刷新进度。', value: ''),
            if (!paused)
              for (final kind in [
                WorkActionKind.update,
                if (!edits.owner) WorkActionKind.pause,
              ])
                SettingsRow(
                  rowKey: ValueKey('partner.work.${kind.name}'),
                  icon: kind == WorkActionKind.update
                      ? AppIcons.edit
                      : AppIcons.pause,
                  title: workActionTitle(kind),
                  subtitle: kind == WorkActionKind.update
                      ? '重新写一份完整要求'
                      : '在电脑上同意后暂停',
                  onTap: () => _visit(
                    openPartnerWorkEditor(
                      context,
                      edits,
                      kind: kind,
                      detail: detail,
                    ),
                  ),
                ),
            SettingsRow(
              rowKey: const ValueKey('partner.work.receipts'),
              icon: AppIcons.receipt,
              title: '请求与回执',
              onTap: () => _visit(
                openPartnerWorkHistory(context, edits, workId: item.workId),
              ),
            ),
          ],
        ),
      SettingsCard(
        title: '处理进度',
        rows: [
          SettingsInfoRow(label: '待答问题', value: '${detail.questions} 个'),
          SettingsInfoRow(
            label: '待确认操作',
            value: '${detail.pendingOperations} 项',
          ),
          SettingsInfoRow(
            label: '工作要求',
            value: '第 ${detail.rev} 版 · ${detail.requirements} 项',
          ),
          if (detail.requirements > 0)
            SettingsInfoRowStacked(
              label: '材料核对',
              value:
                  '缺少 ${detail.missing} 项 · 待核对 ${detail.checking} 项 · 未通过 ${detail.rejected} 项',
            ),
        ],
      ),
    ];
  }
}

String _time(int millis) {
  final d = DateTime.fromMillisecondsSinceEpoch(millis);
  String two(int n) => n.toString().padLeft(2, '0');
  return '${d.year}年${d.month}月${d.day}日 ${two(d.hour)}:${two(d.minute)}';
}

Future<void> openPartnerWorkHistory(
  BuildContext context,
  PartnerWorkEdits edits, {
  String? workId,
}) => Navigator.of(context).push(
  MaterialPageRoute<void>(
    builder: (_) => _WorkHistory(edits: edits, workId: workId),
  ),
);

class _WorkHistory extends StatefulWidget {
  const _WorkHistory({required this.edits, required this.workId});

  final PartnerWorkEdits edits;
  final String? workId;

  @override
  State<_WorkHistory> createState() => _WorkHistoryState();
}

class _WorkHistoryState extends State<_WorkHistory> {
  late Future<WorkEditLog> _request = widget.edits.open();

  void _refresh() => setState(() {
    _request = widget.edits.open();
  });

  Future<void> _open(WorkSubmission row) async {
    await openPartnerWorkEditor(
      context,
      widget.edits,
      kind: row.request.kind,
      requestId: row.request.id,
    );
    if (mounted) _refresh();
  }

  @override
  Widget build(BuildContext context) => PrimaryPageScaffold(
    title: '请求与回执',
    showBack: true,
    // SettingsPageBody 统一设置页边距。
    contentPadding: PageInset.none,
    body: FutureBuilder<WorkEditLog>(
      future: _request,
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const Center(child: Text('正在核对配对…'));
        }
        final data = snapshot.data;
        if (data == null) {
          return SettingsPageBody(
            children: [
              SettingsCard(
                rows: [
                  SettingsRow(
                    icon: AppIcons.refresh,
                    title: '重新读取',
                    subtitle: '请检查账号、配对和工作查看权限。',
                    onTap: _refresh,
                  ),
                ],
              ),
            ],
          );
        }
        final rows = data.sent.where(
          (row) =>
              widget.workId == null ||
              (row.request.workId ?? row.receipt?.workId) == widget.workId,
        );
        return SettingsPageBody(
          children: [
            if (rows.isEmpty)
              const SettingsCard(
                rows: [SettingsInfoRow(label: '还没有从这台手机发出的请求', value: '')],
              ),
            for (final resolved in [false, true])
              if (rows.any((row) => row.resolved == resolved))
                SettingsCard(
                  title: resolved ? '已有结果' : '待核对',
                  rows: [
                    for (final row in rows.where((r) => r.resolved == resolved))
                      _row(row),
                  ],
                  footnote: resolved
                      ? '回执记录当次操作的结果。最新进度请查看电脑工作。'
                      : '这里显示上次收到的结果。点开请求可向电脑查询。',
                ),
          ],
        );
      },
    ),
  );

  Widget _row(WorkSubmission row) {
    final id = row.request.workId ?? row.receipt?.workId;
    return SettingsRow(
      rowKey: ValueKey('partner.work.receipt.${row.request.id}'),
      icon: row.resolved ? AppIcons.receipt : AppIcons.clock,
      title: workActionTitle(row.request.kind),
      subtitle: [
        if (id != null) '交办 ${id.substring(0, 8)}',
        _time(row.at),
      ].join(' · '),
      value: row.label,
      onTap: () => _open(row),
    );
  }
}
