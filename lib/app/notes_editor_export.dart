part of 'notes_editor_page.dart';

extension _NoteExports on _NotesEditorPageState {
  Future<void> _copyBody() async {
    final String body = _contentController.text;
    if (body.trim().isEmpty) {
      _toast('正文为空，暂无可复制内容', isError: true);
      return;
    }
    await Clipboard.setData(ClipboardData(text: body));
    if (!mounted) return;
    _toast('已复制正文');
  }

  Future<void> _share({bool portable = false}) async {
    final id = widget.recordId;
    if (_sharing || id == null || id.trim().isEmpty) return;
    _sharing = true;
    final temporary = <String>{};
    try {
      final exporter = NoteShareExporter(
        database: widget.repository.database,
        portable: portable,
      );
      final recovered = <String, Uint8List>{};
      final recoveredPaths = <String, String>{};
      while (mounted) {
        final plan = await exporter.plan(
          id,
          recovered: recovered,
          recoveredPaths: recoveredPaths,
        );
        if (!mounted) return;
        if (!plan.ok) {
          _toast(switch (plan.code) {
            'record_not_found' => '这篇笔记已移除或无法读取，请返回刷新',
            'not_a_note' => '这条记录暂不支持导出笔记',
            'no_content' => '这篇笔记还没有可导出的内容',
            _ => '暂时无法准备导出内容',
          }, isError: true);
          return;
        }

        _NoteExportChoice? choice;
        if (plan.missing.isNotEmpty) {
          choice = await _chooseMissing(plan, portable);
          if (!mounted || choice == null) return;
          if (choice == _NoteExportChoice.recover) {
            final picked = await const DocumentPickerChannel().pickFilePath();
            if (picked.temporary && picked.path.isNotEmpty) {
              temporary.add(picked.path);
            }
            if (!mounted || picked.isCancelled) return;
            if (!picked.ok) {
              _toast(
                picked.code == 'too_large'
                    ? '文件太大，请先保存到本机后重新选择'
                    : picked.message,
                isError: true,
              );
              continue;
            }
            final bytes = picked.bytes;
            final digest = bytes != null
                ? FileStorageService.computeSha256(bytes)
                : await PortableNoteExporter.verifyRecovery(plan, picked.path);
            if (!mounted) return;
            if (digest == null || !plan.recoverableHashes.contains(digest)) {
              _toast('所选文件和缺少的原件不一致或无法读取，请重新选择', isError: true);
              continue;
            }
            if (bytes != null) {
              recovered[digest] = bytes;
              recoveredPaths.remove(digest);
            } else {
              recoveredPaths[digest] = picked.path;
              recovered.remove(digest);
            }
            continue;
          }
        } else if (portable || plan.restoredNames.isNotEmpty) {
          final summary = !portable
              ? '请核对下方网页配套文件。'
              : plan.hasMaterials
              ? '正文和 ${plan.materials.length} 份附件将打成 ZIP，解压后打开 Markdown 即可阅读。'
              : '这篇笔记没有附件，将保存为一个 Markdown 文件。';
          final confirmed = await AppConfirmDialog.show(
            context,
            title: portable ? '导出 Markdown' : '分享这一篇',
            content: [
              if (_isDirty) '只导出已保存版本，草稿会保留。',
              summary,
              _pairingMessage(plan),
            ].where((s) => s.isNotEmpty).join('\n'),
            confirmLabel: portable ? '存到下载目录' : '继续分享',
            cancelLabel: '取消',
          );
          if (!mounted || confirmed != true) return;
        }

        final parent = await _shareParentDir();
        if (!mounted) return;
        if (parent == null) {
          _toast('没有可用的导出目录', isError: true);
          return;
        }
        final exported = await exporter.export(
          recordId: id,
          parentDir: parent,
          includeMaterials: choice != _NoteExportChoice.textOnly,
          allowPartial: choice == _NoteExportChoice.partial,
          confirmedPlan: plan,
          recovered: recovered,
          recoveredPaths: recoveredPaths,
          zip: portable,
        );
        if (!mounted) return;
        if (!exported.ok) {
          _toast(switch (exported.code) {
            'note_changed' ||
            'material_changed' ||
            'missing_materials' => '笔记或附件刚刚有变化，请重新导出',
            'record_not_found' => '这篇笔记已移除或无法读取，请返回刷新',
            _ => '导出失败，请检查可用空间后重试',
          }, isError: true);
          return;
        }
        if (portable) {
          await _saveMarkdown(exported, parent);
        } else {
          final result = await FileOpenChannel().shareDirectory(
            exported.directory!,
            title: plan.title,
          );
          if (!mounted) return;
          if (!result.ok) {
            _toast(result.message, isError: true);
          } else if (exported.missing.isNotEmpty) {
            _toast('已导出正文，${exported.missing.length} 份资料没有随包带上');
          }
        }
        return;
      }
    } on Exception {
      if (mounted) _toast('暂时无法导出这篇笔记，请稍后重试', isError: true);
    } finally {
      _sharing = false;
      if (temporary.isNotEmpty) await _removePickerCopies(temporary);
    }
  }

  Future<_NoteExportChoice?> _chooseMissing(NoteSharePlan plan, bool portable) {
    final remaining = plan.materials.length;
    return AppCenterDialog.showWithTitle<_NoteExportChoice>(
      context,
      title: '有 ${plan.missing.length} 份资料缺少原件',
      child: Builder(
        builder: (dialog) => Padding(
          padding: const EdgeInsets.all(AppSpacing.lg),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_isDirty) const Text('只导出已保存版本，草稿会保留。'),
              Text(plan.missing.join('\n')),
              if (portable) const Text('导出的文件会保存到下载目录。'),
              if (plan.restoredNames.isNotEmpty) Text(_pairingMessage(plan)),
              const SizedBox(height: AppSpacing.md),
              if (plan.recoverableHashes.isNotEmpty) ...[
                const Text('可从本机选择原件。核对通过后仅用于本次导出。'),
                const SizedBox(height: AppSpacing.md),
                AppButton(
                  label: '补选原件',
                  onPressed: () =>
                      Navigator.of(dialog).pop(_NoteExportChoice.recover),
                ),
              ],
              if (portable && remaining > 0)
                AppButton(
                  variant: AppButtonVariant.neutralText,
                  label: '仅导出正文和现有 $remaining 份附件',
                  onPressed: () =>
                      Navigator.of(dialog).pop(_NoteExportChoice.partial),
                ),
              AppButton(
                variant: AppButtonVariant.neutralText,
                label: portable ? '只导出正文' : '只分享正文',
                onPressed: () =>
                    Navigator.of(dialog).pop(_NoteExportChoice.textOnly),
              ),
              AppButton(
                variant: AppButtonVariant.neutralText,
                label: '取消',
                onPressed: () => Navigator.of(dialog).pop(),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _saveMarkdown(NoteShareExport exported, String parent) async {
    final file = File(exported.zipPath ?? exported.markdownPath!);
    try {
      final result = await PreviewFileActionsChannel().saveToDownloads(
        file.path,
        fileName: p.basename(file.path),
        mime: exported.zipPath == null ? 'text/markdown' : 'application/zip',
      );
      if (!mounted) return;
      if (!result.ok) {
        _toast('未能保存到下载目录，请检查存储空间和权限', isError: true);
        return;
      }
      final skipped = exported.missing.length;
      _toast(skipped == 0 ? '已保存到下载目录' : '已保存到下载目录，未包含 $skipped 份资料');
    } finally {
      // 原生复制已结束，只移除本次中转文件与空目录。
      if (p.equals(file.parent.parent.path, parent)) {
        try {
          await file.delete();
          await file.parent.delete();
        } on FileSystemException {
          // 中转文件留在应用私有导出目录，不影响下载结果。
        }
      }
    }
  }

  /// 单篇分享的落点：App 私有目录下的 `exports/notes/`。
  ///
  /// 复用 bundle 导出那层目录（`PartnerPaths.exportsDir`）而不是另立一个根：
  /// 用户的「导出」认知是一处，清理时也只有一处要管。
  Future<String?> _shareParentDir() async {
    try {
      final Directory base = await getApplicationSupportDirectory();
      final Directory dir = Directory(
        p.join(base.path, PartnerPaths.exportsDir, 'notes'),
      );
      if (!await dir.exists()) await dir.create(recursive: true);
      return dir.path;
    } on FileSystemException {
      return null;
    }
  }
}
