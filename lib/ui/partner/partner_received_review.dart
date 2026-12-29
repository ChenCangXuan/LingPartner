import 'dart:convert';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import '../../app/settings/settings_page_shell.dart';
import '../../app/settings/settings_rows.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../features/remote_workbench/preview/preview_format_classifier.dart';
import '../../remote/partner_link/partner_received_diff.dart';
import '../../remote/partner_link/partner_received_preview.dart';
import '../../remote/partner_link/partner_received_store.dart';
import '../../remote/partner_link/partner_work_editor.dart';
import '../../remote/partner_link/partner_work_editor_store.dart';
import '../../widgets/common/app_loading_state.dart';
import '../../widgets/common/primary_page_scaffold.dart';

/// 从一条已接收记录进入的正式详情。只有当前配对明确标出同一交办的版本才比较。
class PartnerReceivedDetailPage extends StatefulWidget {
  const PartnerReceivedDetailPage({
    super.key,
    required this.files,
    required this.file,
    required this.store,
    required this.revision,
    required this.initialRevision,
    required this.pair,
    this.workEdits,
  });

  final List<PartnerReceivedFile> files;
  final PartnerReceivedFile file;
  final PartnerReceivedStore store;
  final ValueListenable<int> revision;
  final int initialRevision;
  final String? pair;
  final PartnerWorkEdits? workEdits;

  @override
  State<PartnerReceivedDetailPage> createState() =>
      _PartnerReceivedDetailPageState();
}

class _PartnerReceivedDetailPageState extends State<PartnerReceivedDetailPage> {
  late PartnerReceivedFile _selected = widget.file;
  late final List<PartnerReceivedFile> _versions = _versionHistory();
  Future<ReceivedDiffResult>? _diff;

  bool get _current =>
      mounted && widget.revision.value == widget.initialRevision;

  bool get _canManage {
    final pair = widget.pair;
    return widget.workEdits?.actions != null &&
        pair != null &&
        !_selected.awaitingReceipt &&
        _selected.belongsTo(pair) &&
        _selected.origin != null;
  }

  @override
  void initState() {
    super.initState();
    _diff = _canManage ? _compare(_selected) : null;
  }

  List<PartnerReceivedFile> _versionHistory() {
    final pair = widget.pair;
    final origin = widget.file.origin;
    if (pair == null ||
        origin == null ||
        widget.file.awaitingReceipt ||
        !widget.file.belongsTo(pair)) {
      return [widget.file];
    }
    final unique = <String, PartnerReceivedFile>{};
    for (final file in widget.files) {
      final candidate = file.origin;
      if (candidate == null ||
          file.awaitingReceipt ||
          !file.belongsTo(pair) ||
          candidate.workId != origin.workId ||
          file.name != widget.file.name) {
        continue;
      }
      final key = '${candidate.rev}:${file.digest}';
      final old = unique[key];
      if (old == null || file.receivedAt.isAfter(old.receivedAt)) {
        unique[key] = file;
      }
    }
    String? selectedKey;
    for (final entry in unique.entries) {
      if (_sameCopy(entry.value, widget.file)) {
        selectedKey = entry.key;
        break;
      }
    }
    unique[selectedKey ?? 'selected'] = widget.file;
    final versions = unique.values.toList()
      ..sort((a, b) {
        final left = a.origin!;
        final right = b.origin!;
        final version = left.version.compareTo(right.version);
        if (version != 0) return version;
        final rev = left.rev.compareTo(right.rev);
        if (rev != 0) return rev;
        return a.receivedAt.compareTo(b.receivedAt);
      });
    return List<PartnerReceivedFile>.unmodifiable(versions);
  }

  void _openVersion(PartnerReceivedFile file) {
    if (!_current || _sameFile(file, _selected)) return;
    setState(() {
      _selected = file;
      _diff = _compare(file);
    });
  }

  Future<void> _openOriginal() async {
    if (!_current) return;
    final file = _selected;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => PartnerReceivedPreview(
          file: file,
          store: widget.store,
          revision: widget.revision,
          initialRevision: widget.initialRevision,
        ),
      ),
    );
  }

  Future<ReceivedDiffResult> _compare(PartnerReceivedFile selected) async {
    final origin = selected.origin;
    if (origin == null || _versions.length < 2) {
      return const ReceivedDiffResult.unsupported('这份交办目前只收到一个明确版本。');
    }
    final index = _versions.indexWhere((file) => _sameFile(file, selected));
    if (index < 0) {
      return const ReceivedDiffResult.unsupported('找不到相邻版本，请返回后重新打开。');
    }
    PartnerReceivedFile? before;
    PartnerReceivedFile? after;
    for (var i = index - 1; i >= 0; i--) {
      if (_versions[i].origin!.version != origin.version &&
          _versions[i].name == selected.name) {
        before = _versions[i];
        after = selected;
        break;
      }
    }
    if (before == null) {
      for (var i = index + 1; i < _versions.length; i++) {
        if (_versions[i].origin!.version != origin.version &&
            _versions[i].name == selected.name) {
          before = selected;
          after = _versions[i];
          break;
        }
      }
    }
    if (before == null || after == null) {
      return const ReceivedDiffResult.unsupported('没有找到这份文件的相邻明确版本。');
    }
    if (!_textComparable(before.name) || !_textComparable(after.name)) {
      return const ReceivedDiffResult.unsupported('这类文件暂不能在本机逐行比较，请分别打开核对。');
    }
    try {
      final oldFile = await widget.store.open(before);
      final newFile = await widget.store.open(after);
      if (!_current) return const ReceivedDiffResult.stale();
      return compareReceivedText(
        utf8.decode(oldFile.data),
        utf8.decode(newFile.data),
        '第 ${before.origin!.rev} 版 → 第 ${after.origin!.rev} 版',
      );
    } on FormatException {
      return const ReceivedDiffResult.unsupported('文稿编码暂不支持逐行比较，请分别打开核对。');
    } on Object {
      return const ReceivedDiffResult.error('暂时无法核对这两份本机副本，请返回后重试。');
    }
  }

  bool get _hasNewer => widget.files.any(
    (file) =>
        !file.awaitingReceipt &&
        file.belongsTo(widget.pair!) &&
        file.origin?.workId == _selected.origin!.workId &&
        file.origin!.version > _selected.origin!.version,
  );

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<int>(
    valueListenable: widget.revision,
    builder: (context, revision, _) {
      if (revision != widget.initialRevision) {
        return const PrimaryPageScaffold(
          title: '成品详情',
          showBack: true,
          contentPadding: PageInset.pageMargin,
          body: Center(child: Text('账号已变化，请返回后重新打开。')),
        );
      }
      final manage = _canManage;
      return PrimaryPageScaffold(
        title: '成品详情',
        showBack: true,
        contentPadding: PageInset.none,
        body: SettingsPageBody(
          children: [
            _fileCard(context, manage),
            if (manage && _versions.length > 1) _versionsCard(context),
            if (manage && _versions.length > 1) _diffCard(context),
          ],
        ),
      );
    },
  );

  Widget _fileCard(BuildContext context, bool manage) {
    final origin = manage ? _selected.origin : null;
    return SettingsCard(
      title: _selected.title,
      rows: [
        SettingsRow(
          rowKey: const ValueKey('partner.received.detail.open'),
          icon: AppIcons.fileDoc,
          title: _selected.name,
          subtitle: [
            if (origin != null) '第 ${origin.rev} 版',
            formatPreviewFileSize(_selected.bytes),
            _time(_selected.receivedAt),
          ].join(' · '),
          value: '打开原件',
          onTap: _openOriginal,
        ),
        if (origin != null && !_hasNewer)
          SettingsRow(
            rowKey: ValueKey('partner.received.revise.${_selected.digest}'),
            icon: AppIcons.edit,
            title: '用这份修改',
            subtitle: '写下修改要求，电脑确认后生成新版',
            onTap: () => openPartnerFileRevision(
              context,
              widget.workEdits!,
              origin: origin,
              digest: _selected.digest,
              title: _selected.name,
            ),
          ),
      ],
      footnote: origin != null && _hasNewer ? '已收到更新版本。请在新版上提出修改。' : null,
    );
  }

  Widget _versionsCard(BuildContext context) => SettingsCard(
    title: '已收到的版本',
    rows: [
      for (final file in _versions.reversed)
        SettingsRow(
          rowKey: ValueKey(
            'partner.received.detail.version.${file.origin!.rev}.${file.digest}',
          ),
          icon: AppIcons.history,
          title: '第 ${file.origin!.rev} 版',
          subtitle: _time(file.receivedAt),
          value: _sameFile(file, _selected) ? '正在查看' : '查看',
          onTap: _sameFile(file, _selected) ? null : () => _openVersion(file),
        ),
    ],
  );

  Widget _diffCard(BuildContext context) => SettingsCard(
    title: '版本变化',
    rows: [
      Padding(
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.md,
          AppSpacing.sm,
          AppSpacing.md,
          AppSpacing.md,
        ),
        child: FutureBuilder<ReceivedDiffResult>(
          future: _diff,
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return const AppLoadingState(message: '正在核对相邻版本');
            }
            final result = snapshot.data;
            if (result == null || result.status != ReceivedDiffStatus.ready) {
              return Text(
                result?.message ?? '暂时无法核对这两份本机副本，请返回后重试。',
                style: _secondary(context),
              );
            }
            return _diffBody(context, result);
          },
        ),
      ),
    ],
  );
}

bool _sameCopy(PartnerReceivedFile left, PartnerReceivedFile right) =>
    left.digest == right.digest && left.origin == right.origin;

bool _sameFile(PartnerReceivedFile left, PartnerReceivedFile right) =>
    _sameCopy(left, right) && left.receivedAt == right.receivedAt;

Widget _diffBody(BuildContext context, ReceivedDiffResult result) {
  final tokens = context.tokenColors;
  if (result.lines.every((line) => line.kind == ReceivedDiffKind.same)) {
    return Text('两份副本内容相同，没有发现文字变化。', style: _secondary(context));
  }
  return Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Row(
        children: [
          Expanded(
            child: Text(
              result.label,
              style: _secondary(context)?.copyWith(
                color: tokens.textPrimary,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          Text(
            '新增 ${result.added} 行 · 删除 ${result.removed} 行',
            style: _secondary(context),
          ),
        ],
      ),
      const SizedBox(height: AppSpacing.sm),
      SelectionArea(
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: tokens.surfaceSunken,
            borderRadius: BorderRadius.circular(context.shape.card),
            border: Border.all(color: tokens.borderHairline),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.xs,
              vertical: AppSpacing.xs,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [for (final line in result.lines) _RowView(line: line)],
            ),
          ),
        ),
      ),
    ],
  );
}

bool _textComparable(String name) => switch (classifyPreviewFormat(name)) {
  PreviewFormat.markdown ||
  PreviewFormat.code ||
  PreviewFormat.html ||
  PreviewFormat.svg ||
  PreviewFormat.mermaid ||
  PreviewFormat.csv => true,
  _ => false,
};

class _RowView extends StatelessWidget {
  const _RowView({required this.line});

  final ReceivedDiffLine line;

  @override
  Widget build(BuildContext context) {
    final tokens = context.tokenColors;
    final (background, foreground, prefix) = switch (line.kind) {
      ReceivedDiffKind.added => (
        tokens.statusSuccessTint,
        tokens.textPrimary,
        '+',
      ),
      ReceivedDiffKind.removed => (
        tokens.statusErrorTint,
        tokens.textPrimary,
        '-',
      ),
      ReceivedDiffKind.same => (null, tokens.textSecondary, ' '),
    };
    final style = Theme.of(context).textTheme.bodySmall
        ?.copyWith(color: foreground, height: AppSpacing.textLineHeightCompact);
    return ColoredBox(
      color: background ?? Colors.transparent,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.xs,
          vertical: 1,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: AppSpacing.md,
              child: Text(prefix, style: style),
            ),
            Expanded(
              child: Text(line.text.isEmpty ? ' ' : line.text, style: style),
            ),
          ],
        ),
      ),
    );
  }
}

TextStyle? _secondary(BuildContext context) =>
    Theme.of(context).textTheme.bodySmall
        ?.copyWith(color: context.tokenColors.textSecondary);

String _time(DateTime value) {
  final local = value.toLocal();
  String two(int number) => number.toString().padLeft(2, '0');
  return '${local.year}-${two(local.month)}-${two(local.day)} '
      '${two(local.hour)}:${two(local.minute)}:${two(local.second)}';
}
