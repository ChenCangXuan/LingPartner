import 'package:flutter/material.dart';

import '../../app/settings/settings_page_shell.dart' show SettingsPageBody;
import '../../app/settings/settings_rows.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_input.dart';
import '../../widgets/common/primary_page_scaffold.dart';
import 'partner_link_base.dart';
import 'partner_link_identity.dart';
import 'partner_result_origin.dart';
import 'partner_work_action.dart';
import 'partner_work_editor_store.dart';
import 'partner_work_preview.dart';

Future<void> openPartnerWorkEditor(
  BuildContext context,
  PartnerWorkEdits edits, {
  WorkActionKind kind = WorkActionKind.create,
  WorkPreviewDetail? detail,
  String? requestId,
}) => Navigator.of(context).push(
  MaterialPageRoute<void>(
    builder: (_) =>
        _Editor(edits: edits, kind: kind, detail: detail, requestId: requestId),
  ),
);

Future<void> openPartnerFileRevision(
  BuildContext context,
  PartnerWorkEdits edits, {
  required PartnerResultOrigin origin,
  required String digest,
  required String title,
}) => Navigator.of(context).push(
  MaterialPageRoute<void>(
    builder: (_) => _Editor(
      edits: edits,
      kind: WorkActionKind.update,
      detail: null,
      requestId: null,
      origin: origin,
      originalDigest: digest,
      subject: title,
    ),
  ),
);

Widget newPartnerWorkEditor(PartnerWorkEdits edits, {String initial = ''}) =>
    _Editor(
      edits: edits,
      kind: WorkActionKind.create,
      detail: null,
      requestId: null,
      initial: initial,
    );

class _Editor extends StatefulWidget {
  const _Editor({
    this.initial = '',
    required this.edits,
    required this.kind,
    required this.detail,
    required this.requestId,
    this.origin,
    this.originalDigest,
    this.subject,
  });

  final String initial;
  final PartnerWorkEdits edits;
  final WorkActionKind kind;
  final WorkPreviewDetail? detail;
  final String? requestId;
  final PartnerResultOrigin? origin;
  final String? originalDigest;
  final String? subject;

  @override
  State<_Editor> createState() => _EditorState();
}

class _EditorState extends State<_Editor> {
  final _text = TextEditingController();
  late WorkPreviewDetail? _detail = widget.detail;
  late PartnerResultOrigin? _origin = widget.origin;
  late String? _originalDigest = widget.originalDigest;
  WorkEditLog? _log;
  WorkSubmission? _row;
  bool _busy = false;
  bool _saveFailed = false;
  // 发送前先保存原请求。等电脑回应时可以离开，之后从配对页查回执。
  bool get _saving => _busy && _log != null && _row == null;
  String? _note;

  bool get _pause => widget.kind == WorkActionKind.pause;
  bool get _create => widget.kind == WorkActionKind.create;
  bool get _reviseFile => _origin != null;
  String get _slot {
    if (_create) return 'create';
    if (_reviseFile) {
      final origin = _origin!;
      return 'file.${origin.workId}.${origin.version}.${origin.rev}.$_originalDigest';
    }
    return 'update.${_detail!.item.workId}';
  }

  bool get _dirty =>
      _log != null &&
      _row == null &&
      !_pause &&
      _text.text != _log!.draft(_slot);

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _note = null;
    });
    try {
      final log = await widget.edits.open();
      if (!mounted) return;
      if (widget.requestId case final id?) {
        _row = log.sent.singleWhere(
          (r) => r.request.id == id && r.request.kind == widget.kind,
        );
        final request = _row!.request;
        if (request.originalDigest case final digest?) {
          final workId = request.workId;
          final version = request.version;
          final rev = request.rev;
          if (workId != null && version != null && rev != null) {
            _origin = PartnerResultOrigin(
              workId: workId,
              version: version,
              rev: rev,
            );
            _originalDigest = digest;
          }
        }
      } else if (!_pause) {
        _text.text = [
          log.draft(_slot),
          widget.initial,
        ].where((s) => s.trim().isNotEmpty).join('\n');
      }
      _log = log;
    } on Object {
      _note = '暂时读不到本机记录，请核对账号与配对后重试。';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _back() async {
    if (_saving) return;
    if (_dirty) {
      setState(() => _busy = true);
      try {
        await _log!.save(_slot, _text.text);
      } on Object {
        if (mounted) {
          setState(() {
            _busy = false;
            _saveFailed = true;
            _note = '草稿未保存，请检查账号和手机安全存储后重试。';
          });
        }
        return;
      }
    }
    if (!mounted) return;
    Navigator.of(context).pop();
  }

  Future<void> _send() async {
    if (_busy || _row != null) return;
    final link = widget.edits.actions;
    if (link == null) return;
    final text = _text.text;
    if (!_pause && text.trim().isEmpty) {
      setState(() => _note = '请先写下完整要求。');
      return;
    }
    final WorkActionRequest request;
    try {
      request = _reviseFile
          ? link.reviseFile(
              origin: _origin!,
              digest: _originalDigest!,
              text: text,
            )
          : switch (widget.kind) {
              WorkActionKind.create => link.create(text),
              WorkActionKind.update => link.update(_detail!, text),
              WorkActionKind.pause => link.pause(_detail!),
            };
    } on PartnerLinkRefusal {
      setState(() => _note = '内容过长或含有不支持的字符，请精简后再试。');
      return;
    }
    FocusScope.of(context).unfocus();
    setState(() {
      _busy = true;
      _note = null;
    });
    try {
      final saved = await _log!.prepare(request, _pause ? 'pause' : _slot);
      if (!mounted) return;
      setState(() => _row = saved);
      if (saved.request.id != request.id) {
        _note = '已有相同请求，请先查看原回执。';
        return;
      }
      await _exchange(saved, query: false);
    } on Object {
      _note = '请求未发出。请检查配对和手机安全存储，内容还在本页。';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _exchange(WorkSubmission row, {required bool query}) async {
    try {
      final next = await _log!.exchange(row, query: query);
      if (mounted) setState(() => _row = next);
    } on PartnerLinkStorageFailure {
      _note = '这次回执未能保存，请稍后再查。';
    } on PartnerLinkRefusal catch (error) {
      _note = error.code == PartnerLinkCode.invalidFrame
          ? '未能核对回执，请稍后再查。'
          : '未能确认结果，请检查配对和工作查看权限。';
    } on Object {
      _note = '没收到新回执。请打开电脑版，连接同一局域网后再查。';
    }
  }

  Future<void> _again({required bool query}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _note = null;
    });
    await _exchange(_row!, query: query);
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _revise() async {
    if (_busy) return;
    final request = _row!.request;
    setState(() {
      _busy = true;
      _note = null;
    });
    try {
      await widget.edits.check();
      if (!_reviseFile) {
        if (request.workId case final id?) {
          final current = await widget.edits.detail(id);
          if (!mounted) return;
          if (current == null || current.item.workId != id) {
            _note = '这件交办已不在当前列表中，请在电脑上核对。';
            return;
          }
          _detail = current;
        }
      }
      if (!mounted) return;
      if (!_pause) {
        final draft = _log!.draft(_slot);
        if (draft.isNotEmpty && draft != request.text) {
          _note = '还有一份未发送的草稿，请先返回处理。原要求仍保留在此。';
          return;
        }
        _text.text = request.text!;
      }
      _saveFailed = false;
      _row = null;
    } on Object {
      _note = '未能核对最新情况，原请求已保留，请稍后重试。';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  List<Widget> _body() => [
    if (_log == null)
      SettingsCard(
        rows: [
          if (_busy)
            const SettingsInfoRow(label: '正在核对本机记录…', value: '')
          else
            SettingsRow(
              icon: AppIcons.refresh,
              title: '重新读取',
              subtitle: _note,
              onTap: _load,
            ),
        ],
      )
    else if (_row case final row?)
      ..._receipt(row)
    else
      ..._compose(),
  ];

  @override
  Widget build(BuildContext context) {
    final body = _body();
    return PopScope<void>(
      canPop: !_dirty && !_saving,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) _back();
      },
      child: PrimaryPageScaffold(
        title: _row == null
            ? (_reviseFile ? '修改要求' : workActionTitle(widget.kind))
            : '请求回执',
        showBack: true,
        onBack: _back,
        // SettingsPageBody 统一设置页边距。
        contentPadding: PageInset.none,
        body: SettingsPageBody(children: body),
      ),
    );
  }

  List<Widget> _compose() {
    final paired = widget.edits.actions != null;
    final detail = _detail;
    return [
      if (_reviseFile)
        SettingsCard(
          rows: [
            SettingsInfoRowStacked(
              label: widget.subject ?? '这份成品',
              value: '基于第 ${_origin!.rev} 版修改',
            ),
          ],
        )
      else if (detail != null)
        SettingsCard(
          rows: [
            SettingsInfoRowStacked(
              label: detail.item.title,
              value: [
                ?detail.item.projectName,
                '第 ${detail.rev} 版',
                detail.item.status,
              ].join(' · '),
            ),
          ],
        ),
      if (!_pause)
        AppInput(
          key: const ValueKey('partner.work.text'),
          controller: _text,
          label: _reviseFile
              ? '修改要求'
              : _create
              ? '交办内容'
              : '完整的新要求',
          hint: _reviseFile
              ? '写清要改什么，保留哪些内容'
              : _create
              ? '要做什么，什么时候交付？'
              : '请写全要保留和要改变的内容',
          minLines: 5,
          maxLines: 9,
          autofocus: _reviseFile,
          keyboardType: TextInputType.multiline,
          textInputAction: TextInputAction.newline,
          enabled: !_busy,
          onChanged: (_) => setState(() => _note = null),
        ),
      SettingsCard(
        rows: [
          SettingsInfoRow(
            label: !paired
                ? '草稿只存本机。配对时选择「工作与交付」，再回来发送。'
                : _pause
                ? '电脑上同意后才会暂停这件交办。'
                : _create
                ? '你在电脑上同意后，交办才会建立。'
                : _reviseFile
                ? '电脑上同意后，才会基于这份成品生成新版本。'
                : '电脑上同意后，整份要求会被替换。手机看不到原文，请写全。',
            value: '',
          ),
          if (_note case final note?)
            SettingsInfoRow(
              label: note,
              value: '',
              valueColor: Theme.of(context).colorScheme.error,
            ),
        ],
      ),
      Wrap(
        alignment: WrapAlignment.end,
        spacing: AppSpacing.sm,
        runSpacing: AppSpacing.sm,
        children: [
          if (_saveFailed && _dirty)
            AppButton(
              key: const ValueKey('partner.work.discard'),
              label: '放弃本次修改',
              variant: AppButtonVariant.neutralText,
              onPressed: _busy ? null : () => Navigator.of(context).pop(),
            ),
          if (!_pause)
            AppButton(
              key: const ValueKey('partner.work.save'),
              label: _saveFailed && _dirty ? '重试保存' : '保存并返回',
              variant: paired
                  ? AppButtonVariant.neutral
                  : AppButtonVariant.primary,
              onPressed: _busy ? null : _back,
            ),
          if (paired)
            AppButton(
              key: const ValueKey('partner.work.submit'),
              label: _pause ? '请求暂停' : '发给电脑确认',
              icon: _pause ? AppIcons.pause : AppIcons.send,
              onPressed: _busy ? null : _send,
            ),
        ],
      ),
    ];
  }

  List<Widget> _receipt(WorkSubmission row) {
    final request = row.request;
    final id = request.workId ?? row.receipt?.workId;
    final note = switch (row.status) {
      WorkActionStatus.pending => '请在电脑上查看并决定是否同意。',
      WorkActionStatus.applied => '这是当次操作的回执，最新进度请查看电脑工作。',
      WorkActionStatus.declined => '没有更改电脑工作。原请求仍在本机。',
      WorkActionStatus.stale =>
        request.revisesFile ? '这份原稿已无法修改，请回到「已接收」查看新版。' : '请核对最新详情，再决定是否重新发送。',
      WorkActionStatus.failed => '请在电脑上核对原因后再试。',
      WorkActionStatus.conflict => '请在电脑上核对，手机不会重新发送。',
      WorkActionStatus.busy => '请先在电脑上处理待确认的请求。',
      WorkActionStatus.missing || null => '请先查回执。重试时仍会使用这条请求。',
    };
    return [
      SettingsCard(
        title: request.revisesFile ? '修改成品' : workActionTitle(request.kind),
        rows: [
          SettingsInfoRowStacked(
            label: _busy ? '正在等电脑回应…' : row.label,
            value: _busy ? '可以先返回，稍后到「请求与回执」查看。' : _note ?? note,
          ),
          if (request.revisesFile)
            SettingsInfoRowStacked(
              label: '原稿',
              value: [?widget.subject, '第 ${request.rev} 版'].join(' · '),
            )
          else if (id != null)
            SettingsInfoRow(label: '交办', value: id.substring(0, 8)),
          if (row.receipt?.rev case final rev?)
            SettingsInfoRow(label: '当时的要求', value: '第 $rev 版'),
        ],
      ),
      Wrap(
        alignment: WrapAlignment.end,
        spacing: AppSpacing.sm,
        runSpacing: AppSpacing.sm,
        children: [
          if (row.canRetry)
            AppButton(
              key: const ValueKey('partner.work.retry'),
              label: '重试原请求',
              variant: AppButtonVariant.secondary,
              onPressed: _busy ? null : () => _again(query: false),
            ),
          if (!row.resolved)
            AppButton(
              key: const ValueKey('partner.work.query'),
              label: '查回执',
              icon: AppIcons.refresh,
              onPressed: _busy ? null : () => _again(query: true),
            ),
          if (row.canRevise &&
              !(request.revisesFile && row.status == WorkActionStatus.stale))
            AppButton(
              key: const ValueKey('partner.work.revise'),
              label: _pause ? '重新核对交办' : '重新编辑',
              onPressed: _busy ? null : _revise,
            ),
        ],
      ),
      if (request.text case final text?)
        SettingsCard(
          rows: [SettingsInfoRowStacked(label: '本次要求', value: text)],
        ),
    ];
  }
}
