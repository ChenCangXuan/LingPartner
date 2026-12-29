/// 会话详情：文件树浏览、路径导航、图片上传与文件及 Office 预览标签。
part of '../remote_session_detail_page.dart';

extension _RemoteSessionDetailFilesTab on _RemoteSessionDetailPageState {
  Future<void> _loadMaterials({bool manual = false}) async {
    final access = _materialAccess;
    final read = access.start(manual: manual);
    if (read == null) return;
    bool current() => mounted && identical(access, _materialAccess);
    try {
      final result = await access.gateway.listSessionAttachments(
        access.sessionId,
      );
      if (current() && access.accept(read, result)) _updateState(() {});
    } on Object catch (error) {
      if (current() && access.forbid(read, error)) _updateState(() {});
    } finally {
      access.finish(read);
    }
  }

  void _insertMaterialReference(SessionAttachmentItem item) {
    final ValueChanged<String>? inserter = widget.onInsertReference;
    if (inserter == null) return;
    final String mention = formatMaterialMention(item);
    inserter(mention);
    AppToast.show(
      context,
      message: '已插入引用 ${item.name}',
      type: ToastType.success,
    );
    final Route<dynamic>? workbenchRoute = widget.workbenchRoute;
    if (workbenchRoute != null) {
      Navigator.of(context).popUntil((Route<dynamic> r) => r == workbenchRoute);
    } else if (Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
  }

  void _enterDirectory(String dirName) {
    final String next = _currentPath == '.'
        ? dirName
        : '$_currentPath/$dirName';
    _updateState(() => _pathStack = <String>[..._pathStack, next]);
    unawaited(_loadDirectory(next));
  }

  void _navigateToPathIndex(int index) {
    if (index < 0 || index >= _pathStack.length) return;
    final String target = _pathStack[index];
    _updateState(() => _pathStack = _pathStack.sublist(0, index + 1));
    unawaited(_loadDirectory(target));
  }

  Future<void> _previewFile(String filePath, {bool fromListing = false}) async {
    final valid = _fileSourceCheck();
    if (!valid()) return;
    final String resolvedPath =
        fromListing &&
            _currentPath != '.' &&
            !filePath.startsWith('/') &&
            !RegExp(r'^[A-Za-z]:[\\/]').hasMatch(filePath)
        ? '$_currentPath/$filePath'
        : filePath;
    final RemoteOpenFilePreview? opener = _effectivePreviewOpener;
    if (opener != null) {
      await opener(
        context,
        RemoteFilePreviewRequest(
          sessionId: widget.sessionId,
          hostId: widget.gateway.activeHostId ?? '',
          path: resolvedPath,
          displayName: p.basename(resolvedPath),
          label: p.basename(resolvedPath),
          mimeType: remoteArtifactMimeOf(resolvedPath),
        ),
      );
      return;
    }
    if (isOfficePreviewablePath(resolvedPath)) {
      await _renderOfficeDocument(resolvedPath);
      return;
    }
    try {
      final DshWorkspaceText text = await widget.gateway.readWorkspaceText(
        widget.sessionId,
        resolvedPath,
        limit: 600,
      );
      if (!mounted || !valid()) return;
      final String ext = p.extension(filePath).replaceFirst('.', '');
      await AppBottomSheet.show<void>(
        context,
        title: p.basename(filePath),
        subtitle: text.absolutePath.isNotEmpty ? text.absolutePath : filePath,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            CodeBlock(
              code: text.text,
              language: ext.isEmpty ? null : ext,
              showLineNumbers: true,
              firstLineNumber: text.offset,
              maxHeight: AppSpacing.space12 * 8,
            ),
            if (!text.eof) ...<Widget>[
              const SizedBox(height: AppSpacing.xs),
              Text(
                '当前预览前 ${text.lines} 行，文件仍有后续内容',
                style: TextStyle(
                  fontSize: PartnerTypography.caption,
                  color: context.tokenColors.textTertiary,
                ),
              ),
            ],
            const SizedBox(height: AppSpacing.sm),
            Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: <Widget>[
                AppButton(
                  label: '复制正文',
                  icon: AppIcons.copy,
                  variant: AppButtonVariant.text,
                  size: AppButtonSize.small,
                  corner: AppButtonCorner.dialog,
                  onPressed: () async {
                    if (!valid()) return;
                    if (text.text.trim().isEmpty) {
                      AppToast.show(
                        context,
                        message: '暂无可复制的正文内容',
                        type: ToastType.warning,
                      );
                      return;
                    }
                    await Clipboard.setData(ClipboardData(text: text.text));
                    if (!mounted || !valid()) return;
                    AppToast.show(
                      context,
                      message: '已复制正文',
                      type: ToastType.success,
                    );
                  },
                ),
                const SizedBox(width: AppSpacing.xs),
                AppButton(
                  label: '全屏查看',
                  icon: AppIcons.maximize,
                  variant: AppButtonVariant.text,
                  size: AppButtonSize.small,
                  corner: AppButtonCorner.dialog,
                  onPressed: () {
                    if (!valid()) return;
                    final Route<dynamic>? workbenchRoute =
                        widget.workbenchRoute ?? ModalRoute.of(context);
                    Navigator.of(context).pop();
                    unawaited(
                      openRemoteLongText(
                        context,
                        title: p.basename(filePath),
                        subtitle: text.absolutePath.isNotEmpty
                            ? text.absolutePath
                            : filePath,
                        text: text.text,
                        monospace: true,
                        onQuote: widget.onQuote,
                        workbenchRoute: workbenchRoute,
                      ),
                    );
                  },
                ),
              ],
            ),
          ],
        ),
      );
    } on Object catch (error) {
      if (mounted && valid()) {
        AppToast.show(
          context,
          message: describeRemotePreviewError(error, fallback: '无法读取该文件文本内容'),
          type: ToastType.error,
        );
      }
    }
  }

  Future<void> _renderOfficeDocument(String filePath) async {
    final valid = _fileSourceCheck();
    if (!valid()) return;
    AppToast.show(context, message: '正在由电脑端转换为 PDF…');
    try {
      final ({Uint8List pdf, List<String> missingFonts}) rendered = await widget
          .gateway
          .renderOfficePdf(widget.sessionId, filePath);
      final Directory dir = await getApplicationDocumentsDirectory();
      if (!valid()) return;
      final Directory outDir = Directory(p.join(dir.path, 'exports'));
      if (!outDir.existsSync()) {
        outDir.createSync(recursive: true);
      }
      final String safeBase = p
          .basenameWithoutExtension(filePath)
          .replaceAll(RegExp(r'[^A-Za-z0-9_\u4e00-\u9fa5-]+'), '_');
      final File pdfFile = File(p.join(outDir.path, '$safeBase.pdf'));
      await pdfFile.writeAsBytes(rendered.pdf, flush: true);
      if (!mounted || !valid()) return;
      final String fontNote = rendered.missingFonts.isEmpty
          ? '已保存并准备就绪，可调用系统阅读器打开或分享。'
          : '已生成 PDF（电脑端缺少部分字体：${rendered.missingFonts.take(3).join('、')}）。';
      await AppBottomSheet.show<void>(
        context,
        title: '${p.basenameWithoutExtension(filePath)}.pdf',
        subtitle: '${(rendered.pdf.length / 1024).toStringAsFixed(1)} KB',
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text(
              fontNote,
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                color: context.tokenColors.textSecondary,
              ),
            ),
            const SizedBox(height: AppSpacing.md),
            AppButton(
              label: '使用系统应用打开或分享 PDF',
              icon: AppIcons.share,
              variant: AppButtonVariant.primary,
              width: AppButtonWidth.fill,
              corner: AppButtonCorner.dialog,
              onPressed: () async {
                if (!valid()) return;
                await SharePlus.instance.share(
                  ShareParams(
                    files: <XFile>[XFile(pdfFile.path)],
                    title: p.basename(pdfFile.path),
                  ),
                );
              },
            ),
          ],
        ),
      );
    } on Object catch (error) {
      if (mounted && valid()) {
        AppToast.show(
          context,
          message: describeRemotePreviewError(
            error,
            fallback: '电脑端暂不支持或未能完成该文档转换',
          ),
          type: ToastType.error,
        );
      }
    }
  }

  /// 电脑端支持时通过系统文件选择器选取任意本地文件并上传。
  Future<void> _pickAndUploadFile() async {
    final valid = _fileSourceCheck();
    if (_uploading || !valid()) return;
    final PickedDocument picked = await pickRemoteLocalFile();
    if (!mounted || !valid()) return;
    if (ModalRoute.of(context)?.isCurrent == false ||
        !widget.gateway.supportsWorkspaceUpload) {
      return;
    }
    final String? pickFailure = describePickedDocumentFailure(picked);
    if (pickFailure != null) {
      AppToast.show(context, message: pickFailure, type: ToastType.warning);
      return;
    }
    final Uint8List? bytes = picked.bytes;
    if (!picked.ok || bytes == null) return;
    _updateState(() {
      _uploading = true;
      _uploadReceipt = null;
      _uploadReceiptIsError = false;
    });
    try {
      final WorkspaceUploadedFile uploaded = await widget.gateway
          .uploadWorkspaceFile(
            widget.sessionId,
            bytes,
            name: picked.name,
            placement: widget.gateway.supportsScopedUpload ? 'scoped' : null,
          );
      if (!mounted || !valid()) return;
      final String receipt = uploaded.instant
          ? '已秒传 ${uploaded.name}'
          : '已上传 ${uploaded.name}';
      _updateState(() {
        _uploadReceipt = receipt;
        _uploadReceiptIsError = false;
      });
      AppToast.show(context, message: receipt, type: ToastType.success);
      await Future.wait<void>(<Future<void>>[
        _loadDirectory(_currentPath),
        _loadMaterials(),
      ]);
    } on Object catch (error) {
      if (!mounted || !valid()) return;
      final String reason = describeRemoteUploadError(error);
      _updateState(() {
        _uploadReceipt = '$reason（${picked.name}）';
        _uploadReceiptIsError = true;
      });
      AppToast.show(context, message: reason, type: ToastType.error);
    } finally {
      if (valid()) _updateState(() => _uploading = false);
    }
  }

  /// Paths from this conversation's change records are not delivery status.
  List<String> _sessionArtifacts() {
    final Set<String> paths = <String>{};
    for (final RemoteChangedFile file in extractSessionChangedFiles(
      widget.transcript,
    )) {
      if (!file.filePath.startsWith('改动片段')) paths.add(file.filePath);
    }
    return paths.toList(growable: false);
  }

  Future<void> _refreshFiles() async {
    await Future.wait<void>(<Future<void>>[
      _loadDirectory(_currentPath),
      _loadMaterials(manual: true),
    ]);
  }

  Widget _filesHeading(String title, {String? note}) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Wrap(
      spacing: AppSpacing.sm,
      runSpacing: AppSpacing.xs,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: <Widget>[
        Semantics(
          header: true,
          child: Text(
            title,
            style: TextStyle(
              fontSize: PartnerTypography.bodyMedium,
              fontWeight: FontWeight.w600,
              color: tokens.textPrimary,
            ),
          ),
        ),
        if (note != null)
          Text(
            note,
            style: TextStyle(
              fontSize: PartnerTypography.caption,
              color: tokens.textSecondary,
            ),
          ),
      ],
    );
  }

  Widget _buildFilesTab() {
    final PartnerTokenColors tokens = context.tokenColors;
    final List<String> artifacts = _sessionArtifacts();
    final source = _materialAccess._link;
    final sameSource = source != null && _filesSource == source;
    final bool initialLoading = sameSource && _loadingFiles && _listing == null;
    final bool showSections =
        sameSource && !initialLoading && _filesError == null;
    final String sessionTitle = widget.sessionTitle.trim();
    final materialLease = _materialAccess.visible;
    final List<DshWorkspaceEntry> workspace = sameSource
        ? _listing?.entries ?? const <DshWorkspaceEntry>[]
        : const [];

    return RefreshIndicator(
      onRefresh: _refreshFiles,
      child: ListView(
        key: PageStorageKey<String>('detail.files.${widget.sessionId}'),
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.fromLTRB(
          AppSpacing.pageMargin,
          AppSpacing.sm,
          AppSpacing.pageMargin,
          AppSpacing.xl,
        ),
        children: <Widget>[
          if (showSections) ...<Widget>[
            if (sessionTitle.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: AppSpacing.md),
                child: Text(
                  '当前会话 · $sessionTitle',
                  style: TextStyle(
                    fontSize: PartnerTypography.caption,
                    color: tokens.textSecondary,
                  ),
                ),
              ),
            _filesHeading(
              '本会话改动',
              note: artifacts.isEmpty ? '无文件记录' : '${artifacts.length} 个文件',
            ),
            const SizedBox(height: AppSpacing.sm),
            if (artifacts.isEmpty)
              Text(
                '没有带路径的改动，仍可浏览下方目录。',
                style: TextStyle(
                  fontSize: PartnerTypography.bodySmall,
                  color: tokens.textSecondary,
                ),
              )
            else
              for (int i = 0; i < artifacts.length; i++) ...<Widget>[
                if (i > 0) const RemoteDivider(),
                _buildChangedFile(artifacts[i]),
              ],
            const RemoteDivider(height: AppSpacing.xl),
            if (_materialAccess.denied)
              Semantics(liveRegion: true, child: _filesHeading('无权读取传入素材'))
            else
              DetailMaterialsSection(
                readableFilesTabRows: true,
                supported: widget.gateway.supportsAttachmentsList,
                result: materialLease?.result,
                onPreviewItem: _materialAction(
                  materialLease,
                  (item) => unawaited(_previewFile(item.path)),
                ),
                onInsertReference: widget.onInsertReference == null
                    ? null
                    : _materialAction(materialLease, _insertMaterialReference),
              ),
          ],
          _buildWorkspaceToolbar(),
          if (sameSource && _pathStack.length > 1) _buildFileBreadcrumbs(),
          if (showSections && _uploadReceipt != null) _buildUploadReceipt(),
          if (initialLoading) ...<Widget>[
            const AppLoadingState(message: '正在读取工作区文件'),
          ] else if (_filesError != null) ...<Widget>[
            const SizedBox(height: AppSpacing.xxl),
            AppEmptyState(
              size: EmptyStateSize.section,
              icon: AppIcons.folderOff,
              title: _filesError!,
              description: '请检查连接，再刷新目录',
            ),
          ] else if (workspace.isEmpty)
            const AppEmptyState(
              size: EmptyStateSize.section,
              icon: AppIcons.folderOpen,
              title: '当前目录为空',
              description: '工作区内暂无可展示文件',
            )
          else
            for (int i = 0; i < workspace.length; i++) ...<Widget>[
              if (i > 0) const RemoteDivider(height: AppSpacing.sm),
              _buildListingEntry(workspace[i]),
            ],
        ],
      ),
    );
  }

  Widget _buildWorkspaceToolbar() => Wrap(
    alignment: WrapAlignment.spaceBetween,
    runSpacing: AppSpacing.xs,
    spacing: AppSpacing.sm,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: <Widget>[
      _filesHeading(_currentPath == '.' ? '工作区根目录' : '工作区目录'),
      Wrap(
        spacing: AppSpacing.xs,
        children: <Widget>[
          if (_materialAccess._link != null &&
              widget.gateway.supportsWorkspaceUpload)
            AppButton(
              label: _uploading ? '上传中' : '上传文件',
              icon: AppIcons.upload,
              variant: AppButtonVariant.neutralText,
              size: AppButtonSize.small,
              onPressed: _uploading
                  ? null
                  : () => unawaited(_pickAndUploadFile()),
            ),
          AppButton(
            label: '刷新',
            icon: AppIcons.refresh,
            variant: AppButtonVariant.neutralText,
            size: AppButtonSize.small,
            onPressed: _loadingFiles ? null : () => unawaited(_refreshFiles()),
          ),
        ],
      ),
    ],
  );

  Widget _buildFileBreadcrumbs() {
    final PartnerTokenColors tokens = context.tokenColors;
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      child: Row(
        children: <Widget>[
          for (int i = 0; i < _pathStack.length; i++) ...<Widget>[
            if (i > 0)
              Icon(
                AppIcons.chevronRight,
                size: AppIconSize.xs,
                color: tokens.textTertiary,
              ),
            MinTouchTarget(
              tooltip: i == 0 ? '回到工作区根目录' : '跳到 ${p.basename(_pathStack[i])}',
              child: InkWell(
                onTap: () => _navigateToPathIndex(i),
                child: Padding(
                  padding: const EdgeInsets.all(AppSpacing.xs),
                  child: Text(
                    i == 0 ? '工作区根目录' : p.basename(_pathStack[i]),
                    style: TextStyle(
                      fontSize: PartnerTypography.bodySmall,
                      fontWeight: i == _pathStack.length - 1
                          ? FontWeight.w600
                          : FontWeight.w400,
                      color: tokens.textSecondary,
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildUploadReceipt() => Padding(
    padding: const EdgeInsets.only(bottom: AppSpacing.sm),
    child: Semantics(
      liveRegion: true,
      child: Row(
        children: <Widget>[
          Icon(
            _uploadReceiptIsError ? AppIcons.error : AppIcons.checkCircle,
            size: AppIconSize.sm,
            color: _uploadReceiptIsError
                ? context.colorScheme.error
                : SemanticColors.successOf(context),
          ),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Text(
              _uploadReceipt!,
              style: TextStyle(
                fontSize: PartnerTypography.bodySmall,
                color: context.tokenColors.textPrimary,
              ),
            ),
          ),
        ],
      ),
    ),
  );

  Widget _buildChangedFile(String path) {
    // Keep the exact original path for preview.
    final String labelled = path.replaceAll('\\', '/');
    final String parent = p.posix.dirname(labelled);
    return RemotePaperItem(
      key: ValueKey<String>('detail.files.changed.$path'),
      onTap: () => unawaited(_previewFile(path)),
      child: _fileLine(
        name: p.posix.basename(labelled),
        subtitle: parent == '.' ? null : '路径 · $parent',
        icon: AppIcons.fileCode,
        featured: true,
      ),
    );
  }

  Widget _buildListingEntry(DshWorkspaceEntry entry) => MinTouchTarget(
    child: InkWell(
      key: ValueKey<String>('detail.files.entry.${entry.name}'),
      onTap: entry.isDirectory
          ? () => _enterDirectory(entry.name)
          : () => unawaited(_previewFile(entry.name, fromListing: true)),
      customBorder: SmoothRectangleBorder(
        borderRadius: BorderRadius.circular(context.shape.listItemRadius),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(
          minHeight: PartnerTheme.sizeTouchTarget,
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
          child: _fileLine(
            name: entry.name,
            subtitle: entry.size == null ? null : _formatBytes(entry.size!),
            icon: entry.isDirectory
                ? AppIcons.folder
                : isOfficePreviewablePath(entry.name)
                ? AppIcons.fileSheet
                : AppIcons.fileCode,
            directory: entry.isDirectory,
          ),
        ),
      ),
    ),
  );

  Widget _fileLine({
    required String name,
    required IconData icon,
    String? subtitle,
    bool featured = false,
    bool directory = false,
  }) {
    final PartnerTokenColors tokens = context.tokenColors;
    final TextStyle style =
        (directory
                ? TextStyle(color: tokens.textPrimary)
                : PartnerTypography.monoLabel(tokens.textPrimary))
            .copyWith(
              fontSize: featured
                  ? PartnerTypography.bodyMedium
                  : PartnerTypography.bodySmall,
              fontWeight: featured ? FontWeight.w600 : FontWeight.w400,
            );
    return Row(
      children: <Widget>[
        ExcludeSemantics(
          child: Icon(icon, size: AppIconSize.sm, color: tokens.textSecondary),
        ),
        const SizedBox(width: AppSpacing.sm),
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(name, style: style),
              if (subtitle != null)
                Text(
                  subtitle,
                  style: TextStyle(
                    fontSize: PartnerTypography.caption,
                    color: tokens.textSecondary,
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(width: AppSpacing.xs),
        ExcludeSemantics(
          child: Icon(
            AppIcons.chevronRight,
            size: AppIconSize.xs,
            color: tokens.textTertiary,
          ),
        ),
      ],
    );
  }
}

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) {
    return '${(bytes / 1024).toStringAsFixed(1)} KB';
  }
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}
