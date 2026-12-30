part of 'lead_editor_page.dart';

extension _LeadEditorForm on _LeadEditorPageState {
  Widget _buildForm(BuildContext context, Lead? current, bool canEdit) {
    final tokens = context.tokenColors;
    final bool knownPalette = LeadPaletteCatalog.contains(_avatarKey);
    final LeadPalette palette = LeadPaletteCatalog.byKey(
      LeadPaletteCatalog.displayKey(_avatarKey),
    );
    final String paletteLabel = knownPalette
        ? '头像配色：${palette.name}'
        : '头像配色：${palette.name}（沿用原设置）';
    return SingleChildScrollView(
      key: const ValueKey<String>('leads.editor.list'),
      padding: const EdgeInsets.only(top: AppSpacing.md, bottom: AppSpacing.xl),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (widget.workspace case final label?)
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.md),
              child: Text('工作区 · $label', style: context.textTheme.titleSmall),
            ),
          Row(
            children: [
              Expanded(
                child: LeadEditorAvatarHeader(
                  avatarKey: _avatarKey,
                  paletteExpanded: _paletteExpanded,
                  colorLabel: paletteLabel,
                  canEdit: canEdit,
                  onToggle: _togglePalette,
                ),
              ),
              if (canEdit)
                AppButton(
                  label: '一句话生成',
                  size: AppButtonSize.small,
                  variant: AppButtonVariant.secondary,
                  onPressed: _generate,
                ),
            ],
          ),
          if (_impact != null)
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.sm),
              child: Text(_impact!, style: context.textTheme.bodySmall),
            ),
          if (_notice != null)
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.sm),
              child: Text(_notice!, style: context.textTheme.bodySmall),
            ),
          if (_paletteExpanded) ...<Widget>[
            const SizedBox(height: AppSpacing.md),
            LeadAvatarPicker(
              key: const ValueKey<String>('leads.editor.avatarPicker'),
              selectedKey: _avatarKey,
              busy: !canEdit,
              onPicked: _pickAvatar,
              onReroll: _rerollAvatar,
              onConfirm: _confirmPalette,
              onCancel: _cancelPalette,
            ),
          ],
          if (_error != null) ...<Widget>[
            const SizedBox(height: AppSpacing.lg),
            Container(
              padding: const EdgeInsets.all(AppSpacing.md),
              decoration: smoothDecoration(
                color: tokens.statusErrorTint,
                borderRadius: BorderRadius.circular(context.shape.radiusSm),
              ),
              child: Text(
                _error!,
                style: context.textTheme.bodySmall?.copyWith(
                  color: SemanticColors.errorOf(context),
                ),
              ),
            ),
          ],
          const SizedBox(height: AppSpacing.xl),
          AppInput(
            key: const ValueKey<String>('leads.editor.name'),
            label: '姓名',
            hint: '例如：网络负责人',
            controller: _name,
            isRequired: true,
            enabled: canEdit,
            errorText: _nameError,
            onChanged: (_) {
              _refreshProfile();
            },
          ),
          if (widget.names.contains(_name.text.trim()) ||
              widget.existingLeads.any(
                (l) => l.id != current?.id && l.name == _name.text.trim(),
              ))
            const Text('名册中已有同名负责人，请核对姓名和分工。'),
          if (leadModelTarget(current, widget.modelTarget)
              case final target?) ...[
            const SizedBox(height: AppSpacing.md),
            PartnerModelUsageRow(
              target: target,
              workspace: current!.workspaceRefs
                  .map((ref) => widget.folderLabel?.call(ref) ?? ref)
                  .join('、'),
              desktop: widget.desktop,
              onClosed: widget.onModelClosed,
              enabled: canEdit,
            ),
          ],
          const SizedBox(height: AppSpacing.lg),
          AppInput(
            key: const ValueKey<String>('leads.editor.mandate'),
            label: '职责',
            hint: '写清长期负责什么，例如：维护办公室网络，每月核对工会回执',
            controller: _mandate,
            maxLines: 3,
            minLines: 2,
            isRequired: true,
            enabled: canEdit,
            errorText: _mandateError,
            onChanged: (_) => _onProfileChanged(),
          ),
          const SizedBox(height: AppSpacing.lg),
          AppInput(
            key: const ValueKey<String>('leads.editor.exclusions'),
            label: '边界',
            hint: '例如：不替本人对外发送材料',
            controller: _exclusions,
            maxLines: 2,
            minLines: 1,
            enabled: canEdit,
            onChanged: (_) => _onProfileChanged(),
          ),
          const SizedBox(height: AppSpacing.lg),
          for (final ref in current?.workspaceRefs ?? const <String>[])
            if (widget.folderLabel?.call(ref) case final label?)
              Padding(
                padding: const EdgeInsets.only(bottom: AppSpacing.sm),
                child: Text('已关联目录 · $label'),
              ),
          if (widget.workspace == null) ...[
            AppInput(
              key: const ValueKey<String>('leads.editor.workspaces'),
              label: widget.folderLabel == null ? '常用目录' : '其他工作区名称',
              hint: '多个目录用逗号分开，可留空',
              controller: _workspaces,
              enabled: canEdit,
              onChanged: (_) => _onProfileChanged(),
            ),
            const SizedBox(height: AppSpacing.lg),
            AppInput(
              key: const ValueKey<String>('leads.editor.skills'),
              label: '能力标签',
              hint: '例如：网络诊断，预算核对；用逗号分开',
              controller: _skills,
              enabled: canEdit,
              onChanged: (_) => _onProfileChanged(),
            ),
            const SizedBox(height: AppSpacing.lg),
          ],
          Text(
            widget.workspace == null ? '默认工具' : '主控工具 · 仅作偏好，不增加权限',
            style: context.textTheme.bodySmall?.copyWith(
              color: tokens.textSecondary,
            ),
          ),
          const SizedBox(height: AppSpacing.xs),
          if (widget.workspace != null && widget.tools.isEmpty)
            const Text('当前没有可用工具，可先任命负责人。')
          else
            AbsorbPointer(
              absorbing: !canEdit,
              child: Opacity(
                opacity: canEdit ? 1 : 0.55,
                child: AppSegmentedControl.single(
                  key: const ValueKey<String>('leads.editor.engine'),
                  placement: SegmentedPlacement.formField,
                  segments: <SegmentItem<String>>[
                    SegmentItem<String>(value: '', label: '未指定'),
                    for (final id
                        in widget.workspace == null
                            ? {'codex', 'dsh', 'agy', ?_defaultEngine}
                            : widget.tools)
                      SegmentItem<String>(value: id, label: leadToolLabel(id)),
                  ],
                  selectedValue: _defaultEngine ?? '',
                  onValueChanged: _selectEngine,
                ),
              ),
            ),
          ..._profile.build(context, canEdit, _refreshProfile),
          if (current != null) ...<Widget>[
            const SizedBox(height: AppSpacing.lg),
            LeadStatusSection(
              current: current,
              busy: _busy,
              onPause: () => _changeStatus(LeadStatusAction.pause),
              onResume: () => _changeStatus(LeadStatusAction.resume),
              onRetire: () => _changeStatus(LeadStatusAction.retire),
            ),
          ],
        ],
      ),
    );
  }
}
