/// 电脑会话导出与跨电脑转移弹窗（V1.6-W5）：
/// - 本地导出当前会话完整 Markdown 或 JSON 到应用私有 `exports/` 目录并通过系统分享发出；
/// - 一键复制完整 Markdown 文本；
/// - 跨电脑迁移上下文：列出其余在线电脑，把当前对话归档迁移并在目标电脑开启衔接新会话。
library;

import 'dart:async';
import 'dart:io';

import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_remote/dsh_remote.dart' show RemoteHost;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_spacing.dart';
import '../../core/theme/partner_token_colors.dart';
import '../../core/theme/partner_typography.dart';
import '../../widgets/common/app_bottom_sheet.dart';
import '../../widgets/common/app_toast.dart';
import '../../widgets/common/partner_surface.dart';
import 'remote_detail_widgets.dart';
import 'remote_workbench_models.dart';

import 'package:dshpartner/core/theme/app_icons.dart';

/// 导出或跨电脑转移后的回调结果。
class RemoteSessionTransferResult {
  const RemoteSessionTransferResult({this.switchedToHost, this.newSessionId});

  final RemoteHost? switchedToHost;
  final String? newSessionId;
}

/// 打开会话导出与跨电脑转移弹窗。
Future<RemoteSessionTransferResult?> showRemoteSessionTransferSheet(
  BuildContext context, {
  required String sessionId,
  required String sessionTitle,
  required ChatTranscript transcript,
  required RemoteWorkbenchGateway gateway,
  required List<RemoteHost> hosts,
  Future<Directory> Function()? exportDirProvider,
  Future<void> Function(File file)? fileSharer,
}) {
  return AppBottomSheet.show<RemoteSessionTransferResult>(
    context,
    title: '导出与跨电脑转移',
    subtitle: sessionTitle,
    child: _RemoteSessionTransferBody(
      sessionId: sessionId,
      sessionTitle: sessionTitle,
      transcript: transcript,
      gateway: gateway,
      hosts: hosts,
      exportDirProvider: exportDirProvider,
      fileSharer: fileSharer,
    ),
  );
}

class _RemoteSessionTransferBody extends StatefulWidget {
  const _RemoteSessionTransferBody({
    required this.sessionId,
    required this.sessionTitle,
    required this.transcript,
    required this.gateway,
    required this.hosts,
    this.exportDirProvider,
    this.fileSharer,
  });

  final String sessionId;
  final String sessionTitle;
  final ChatTranscript transcript;
  final RemoteWorkbenchGateway gateway;
  final List<RemoteHost> hosts;
  final Future<Directory> Function()? exportDirProvider;
  final Future<void> Function(File file)? fileSharer;

  @override
  State<_RemoteSessionTransferBody> createState() =>
      _RemoteSessionTransferBodyState();
}

class _RemoteSessionTransferBodyState
    extends State<_RemoteSessionTransferBody> {
  bool _busy = false;
  String? _statusNote;

  Future<Directory> _resolveExportDir() async {
    if (widget.exportDirProvider != null) {
      return widget.exportDirProvider!();
    }
    final Directory docs = await getApplicationDocumentsDirectory();
    final Directory out = Directory(p.join(docs.path, 'exports'));
    if (!out.existsSync()) out.createSync(recursive: true);
    return out;
  }

  Future<void> _exportFile({required bool asJson}) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _statusNote = null;
    });
    try {
      final Directory dir = await _resolveExportDir();
      final String safeName = widget.sessionId.replaceAll(
        RegExp(r'[^A-Za-z0-9_-]+'),
        '_',
      );
      final String ext = asJson ? 'json' : 'md';
      final File file = File(p.join(dir.path, 'session_$safeName.$ext'));
      final String content = asJson
          ? formatTranscriptJson(
              widget.sessionId,
              widget.sessionTitle,
              widget.transcript,
            )
          : formatTranscriptMarkdown(widget.sessionTitle, widget.transcript);
      file.writeAsStringSync(content, flush: true);
      if (widget.fileSharer != null) {
        await widget.fileSharer!(file);
      } else {
        await SharePlus.instance.share(
          ShareParams(
            files: <XFile>[XFile(file.path)],
            title: p.basename(file.path),
          ),
        );
      }
      if (!mounted) return;
      setState(() {
        _busy = false;
        _statusNote = '已保存至 ${p.basename(file.path)}';
      });
    } on Object {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _statusNote = '导出文件失败，请重试';
      });
    }
  }

  Future<void> _transferToHost(RemoteHost target) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _statusNote = '正在将对话上下文迁移到「${target.name}」…';
    });
    try {
      final String md = formatTranscriptMarkdown(
        widget.sessionTitle,
        widget.transcript,
      );
      final String clipped = md.length > 8000 ? md.substring(0, 8000) : md;
      final String newSessionId = await widget.gateway.transferTranscriptToHost(
        targetHost: target,
        title: '${widget.sessionTitle}（迁移）',
        summaryPrompt: '以下是从另一台电脑迁移过来的历史会话记录，请先记住上下文并等待我继续指示：\n\n$clipped',
      );
      if (!mounted) return;
      Navigator.of(context).pop(
        RemoteSessionTransferResult(
          switchedToHost: target,
          newSessionId: newSessionId,
        ),
      );
    } on Object {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _statusNote = '迁移到「${target.name}」失败，请确认对方在线';
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final List<RemoteHost> otherOnlineHosts = widget.hosts
        .where(
          (RemoteHost h) => h.online && h.id != widget.gateway.activeHostId,
        )
        .toList(growable: false);

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        PartnerActionRow(
          title: '导出并分享 Markdown',
          icon: AppIcons.fileText,
          onTap: _busy ? null : () => unawaited(_exportFile(asJson: false)),
        ),
        PartnerActionRow(
          title: '导出并分享 JSON 归档',
          icon: AppIcons.fileCode,
          onTap: _busy ? null : () => unawaited(_exportFile(asJson: true)),
        ),
        PartnerActionRow(
          title: '复制完整 Markdown',
          icon: AppIcons.copy,
          trailing: const SizedBox.shrink(),
          onTap: () {
            final String md = formatTranscriptMarkdown(
              widget.sessionTitle,
              widget.transcript,
            );
            Clipboard.setData(ClipboardData(text: md));
            AppToast.show(context, message: '已复制完整对话记录');
          },
        ),
        if (_statusNote != null) ...<Widget>[
          const SizedBox(height: AppSpacing.xs),
          Semantics(
            liveRegion: true,
            child: Text(
              _statusNote!,
              style: TextStyle(
                fontSize: PartnerTypography.caption,
                color: tokens.textSecondary,
              ),
            ),
          ),
        ],
        const SizedBox(height: AppSpacing.sm),
        const RemoteDivider(),
        const SizedBox(height: AppSpacing.lg),
        Text(
          '迁移上下文到其他在线电脑',
          style: TextStyle(
            fontSize: PartnerTypography.bodySmall,
            fontWeight: FontWeight.w600,
            color: tokens.textPrimary,
          ),
        ),
        const SizedBox(height: AppSpacing.xs),
        if (otherOnlineHosts.isEmpty)
          Text(
            '当前没有其他在线电脑可迁移，连入多台电脑后可在此一键转移会话。',
            style: TextStyle(
              fontSize: PartnerTypography.caption,
              color: tokens.textSecondary,
            ),
          )
        else
          for (final RemoteHost host in otherOnlineHosts)
            PartnerActionRow(
              title: host.name,
              icon: AppIcons.monitor,
              onTap: _busy ? null : () => unawaited(_transferToHost(host)),
            ),
      ],
    );
  }
}
