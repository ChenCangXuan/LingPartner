import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import '../../../../core/extensions/context_extension.dart';
import '../../../../core/theme/app_icon_size.dart';
import '../../../../core/theme/app_icons.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/partner_theme.dart';
import '../../../../core/theme/partner_typography.dart';
import '../../../../widgets/common/app_button.dart';
import '../../../../widgets/common/app_center_dialog.dart';
import '../../../../widgets/common/app_chat_composer_field.dart';
import '../../../../widgets/common/app_choice_field.dart';
import '../../../../widgets/common/app_dialog_actions.dart';
import '../../../../widgets/common/app_input.dart';
import '../../../../widgets/common/app_segmented_control.dart';
import '../../../../widgets/common/app_toast.dart';
import '../../../../widgets/common/primary_page_scaffold.dart';
import '../../../../desktop/local_rpc_types.dart';
import '../../../leads/presentation/lead_avatar.dart';

part 'work_discussion_group_page.dart';
part 'work_discussion_group_messages.dart';

List<RpcValues> _rows(Object? value) => (value as List).cast<RpcValues>();
const _replyModes = {'mention': '公开点名', 'first': '指定一人先答', 'all': '全员各答一次'};

final class WorkGroup {
  WorkGroup._(RpcValues row)
    : id = row['room'] as String,
      name = row['name'] as String,
      workId = row['workId'] as String?,
      topicId = row['id'] as String,
      title = row['title'] as String,
      reply = row['reply'] as String;
  final String id, name, topicId, title, reply;
  final String? workId;
}

final class WorkGroups {
  WorkGroups(this.request, {this.allowed, this.accessChanges, this.mark});
  WorkGroups.phone(
    Future<RpcValues> Function(RpcValues) call, {
    this.allowed,
    this.accessChanges,
    this.mark,
  }) : request = ((_, params) => call({'action': 'discussion', ...params}));
  final DesktopWorkCall request;
  final bool Function()? allowed;
  final Listenable? accessChanges;
  final WidgetBuilder? mark;
  final _drafts = <String, _TopicDraft>{};
  bool get _ok => allowed?.call() ?? true;
  Future<RpcValues> _call(String action, [RpcValues params = const {}]) async {
    if (!_ok) throw LocalRpcError.denied;
    final result = await request('discussion.groups', {
      'request': {'action': action, ...params},
    });
    if (!_ok) throw LocalRpcError.denied;
    return result;
  }

  Future<List<WorkGroup>> list() async {
    final seen = <String>{};
    return _rows((await _call('list'))['topics'])
        .map(WorkGroup._)
        .where((g) => seen.add(g.id))
        .toList();
  }

  Future<WorkGroup?> forWork(String workId) async =>
      _rows((await _call('list'))['topics'])
          .map(WorkGroup._)
          .where((g) => g.workId == workId)
          .firstOrNull;
  Future<WorkGroup?> create(
    BuildContext context, {
    String? workId,
    WorkGroup? group,
  }) async {
    try {
      if (workId != null) {
        final existing = await forWork(workId);
        if (existing != null) return existing;
      }
      final data = await _call('choices');
      if (!context.mounted || !_ok) return null;
      return await AppCenterDialog.showBuilder<WorkGroup>(
        context,
        builder: (_) => _CreateGroup(this, data, group, workId),
      );
    } catch (_) {
      if (context.mounted) _notice(context, '无法读取群聊，请检查连接和权限。');
      return null;
    }
  }

  Widget page(WorkGroup group, {VoidCallback? onBack}) => _GroupPage(
    key: ValueKey(group.topicId),
    api: this,
    initial: group,
    onBack: onBack,
  );
  Future<void> open(BuildContext context, WorkGroup group) =>
      Navigator.of(context)
          .push<void>(MaterialPageRoute(builder: (_) => page(group)));
}

void _notice(BuildContext context, String message) {
  AppToast.show(context, message: message, type: ToastType.info);
}

// 群聊服务把负责人名册的 avatarKey 序列化为 avatar。
String? _avatarKey(RpcValues? person) {
  for (final key in ['avatarKey', 'avatar']) {
    final value = person?[key];
    if (value is String && value.trim().isNotEmpty) return value;
  }
  return null;
}

class _RosterLabel extends StatelessWidget {
  const _RosterLabel(this.person);
  final RpcValues person;
  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        LeadAvatar(
          paletteKey: _avatarKey(person),
          size: LeadAvatar.signatureSize,
        ),
        const SizedBox(width: AppSpacing.md),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '${person['name']}',
                style: context.textTheme.titleSmall,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              if (person['mandate'] case final String mandate
                  when mandate.trim().isNotEmpty)
                Text(
                  mandate,
                  style: context.textTheme.bodySmall?.copyWith(
                    color: context.tokenColors.textSecondary,
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _GroupHint extends StatelessWidget {
  const _GroupHint(this.text);
  final String text;
  @override
  Widget build(BuildContext context) {
    final color = context.tokenColors.textSecondary;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(AppIcons.security, size: AppIconSize.sm, color: color),
        const SizedBox(width: AppSpacing.s1_5),
        Expanded(
          child: Text(
            text,
            style: context.textTheme.bodySmall?.copyWith(color: color),
          ),
        ),
      ],
    );
  }
}

class _CreateGroup extends StatefulWidget {
  const _CreateGroup(this.api, this.data, this.group, this.workId);
  final WorkGroups api;
  final RpcValues data;
  final WorkGroup? group;
  final String? workId;
  @override
  State<_CreateGroup> createState() => _CreateGroupState();
}

class _CreateGroupState extends State<_CreateGroup> {
  final members = <String>{};
  String name = '', title = '', reply = 'mention';
  late String? work = widget.workId;
  bool saving = false;
  String? issue;
  @override
  void initState() {
    super.initState();
    widget.api.accessChanges?.addListener(_check);
  }

  void _check() {
    if (!widget.api._ok && mounted) Navigator.pop(context);
  }

  @override
  void dispose() {
    widget.api.accessChanges?.removeListener(_check);
    super.dispose();
  }

  Future<void> submit() async {
    setState(() {
      saving = true;
      issue = null;
    });
    try {
      final result = await widget.api._call(
        widget.group == null ? 'create' : 'topic',
        {
          'operation': const Uuid().v4(),
          'id': ?widget.group?.topicId,
          'name': name.trim(),
          'title': title.trim(),
          'members': members.toList(),
          'reply': reply,
          'workId': ?work,
        },
      );
      if (mounted) Navigator.pop(context, WorkGroup._(result));
    } catch (_) {
      if (mounted) {
        setState(() {
          saving = false;
          issue = '未能保存，请核对成员状态和事项是否已关联。';
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final create = widget.group == null;
    final people = _rows(widget.data['people']);
    final works = _rows(widget.data['works']);
    final valid =
        title.trim().isNotEmpty &&
        (!create || name.trim().isNotEmpty && members.isNotEmpty);
    final titleText = create ? '发起群聊' : '新建话题';
    final mark = create ? widget.api.mark : null;
    final ink = context.tokenColors;
    return AppCenterDialog(
      formWidth: true,
      title: mark == null ? titleText : null,
      maxHeightFraction: AppCenterDialog.heightTall,
      actions: AppDialogActions(
        confirmLabel: create ? '创建群聊' : '创建话题',
        onCancel: () => Navigator.pop(context),
        cancelEnabled: !saving,
        confirmLoading: saving,
        onConfirm: saving || !valid ? null : submit,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: AppSpacing.md,
        children: [
          if (mark != null)
            Row(
              children: [
                mark(context),
                const SizedBox(width: AppSpacing.sm),
                Expanded(
                  child: Text(titleText, style: context.textTheme.titleMedium),
                ),
              ],
            ),
          if (create) ...[
            AppInput(
              label: '群名',
              hint: '填写群名',
              enabled: !saving,
              inputFormatters: [LengthLimitingTextInputFormatter(80)],
              onChanged: (v) => setState(() => name = v),
            ),
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '选择群成员',
                        style: context.textTheme.labelMedium?.copyWith(
                          color: ink.textSecondary,
                        ),
                      ),
                    ),
                    Text(
                      '已选 ${members.length} 人',
                      style: context.textTheme.labelMedium?.copyWith(
                        color: ink.textSecondary,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: AppSpacing.s1_5),
                if (people.isEmpty) const Text('请先在名册中添加在任负责人。'),
                for (final p in people)
                  Padding(
                    padding: const EdgeInsets.only(bottom: AppSpacing.half),
                    child: AppCheckRow(
                      title: _RosterLabel(p),
                      value: members.contains(p['id']),
                      onChanged: saving
                          ? null
                          : (yes) => setState(() {
                              if (yes) {
                                members.add(p['id'] as String);
                              } else {
                                members.remove(p['id']);
                              }
                            }),
                    ),
                  ),
              ],
            ),
          ],
          AppInput(
            label: create ? '首个话题' : '话题名称',
            hint: '这次想讨论什么？',
            enabled: !saving,
            inputFormatters: [LengthLimitingTextInputFormatter(80)],
            onChanged: (v) => setState(() => title = v),
          ),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: AppSpacing.sm,
            children: [
              if (works.isNotEmpty)
                Expanded(
                  child: AppChoiceField<String>(
                    label: '关联事项',
                    value: work ?? '',
                    options: {
                      '': '暂不关联',
                      for (final item in works)
                        item['id'] as String: '${item['title']}',
                    },
                    onChanged: saving || widget.workId != null
                        ? null
                        : (v) => setState(() => work = v.isEmpty ? null : v),
                  ),
                ),
              Expanded(
                child: AppChoiceField<String>(
                  label: '默认回复方式',
                  value: reply,
                  options: _replyModes,
                  onChanged: saving ? null : (v) => setState(() => reply = v),
                ),
              ),
            ],
          ),
          const _GroupHint('私聊和个人笔记不会发到群里。'),
          if (issue != null)
            Text(
              issue!,
              style: context.textTheme.bodySmall?.copyWith(
                color: context.colorScheme.error,
              ),
            ),
        ],
      ),
    );
  }
}
