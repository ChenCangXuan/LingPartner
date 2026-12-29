part of 'notes_editor_page.dart';

String _pairingMessage(NoteSharePlan plan) {
  if (plan.restoredNames.isEmpty) return '';
  return [
    '按编号恢复网页引用，请核对文件对应关系。',
    for (final file in plan.materials)
      if (plan.restoredNames[file.title] case final name?)
        '${file.title} · ${file.size} 字节 → $name',
  ].join('\n');
}

/// 只清理由本次原生选择器标为临时、且直接位于约定私有缓存目录下的文件。
Future<void> _removePickerCopies(Set<String> paths) async {
  try {
    final cache = p.join((await getTemporaryDirectory()).path, 'picked_temp');
    if (await FileSystemEntity.type(cache, followLinks: false) !=
        FileSystemEntityType.directory) {
      return;
    }
    for (final path in paths) {
      if (!p.equals(p.dirname(path), cache) ||
          !RegExp(r'^\d+_[\w.-]+$').hasMatch(p.basename(path))) {
        continue;
      }
      if (await FileSystemEntity.type(path, followLinks: false) ==
          FileSystemEntityType.file) {
        await File(path).delete();
      }
    }
  } on Exception {
    // 原生选择器也会按时清理过期副本。
  }
}

typedef _Insertion = ({int offset, bool paragraph});

Future<_Insertion?> _chooseInsertPosition(
  BuildContext context,
  String body,
  TextSelection? selection,
  String name,
) {
  final cursor =
      selection != null && selection.isValid && selection.end <= body.length
      ? selection
      : null;
  final paragraphs = RegExp(r'[^\r\n]+(?:\r?\n(?![ \t]*\r?\n)[^\r\n]+)*')
      .allMatches(body)
      .where((m) => m[0]!.trim().isNotEmpty)
      .toList();
  return AppCenterDialog.showWithTitle<_Insertion>(
    context,
    title: '插入位置',
    subtitle: name,
    child: Builder(
      builder: (dialog) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          PartnerActionRow(
            key: const ValueKey('notes.insert.cursor'),
            title: cursor == null
                ? (body.isEmpty ? '插在正文开头' : '插在正文末尾')
                : cursor.isCollapsed
                ? '插在光标处'
                : '插在选区后',
            onTap: () => Navigator.of(dialog)
                .pop((offset: cursor?.end ?? body.length, paragraph: false)),
          ),
          for (final (index, m) in paragraphs.indexed)
            PartnerActionRow(
              key: ValueKey('notes.insert.paragraph.${index + 1}'),
              title: '插在第 ${index + 1} 段后',
              subtitle: m[0]!
                  .trim()
                  .replaceAll(RegExp(r'\s+'), ' ')
                  .characters
                  .take(36)
                  .toString(),
              onTap: () =>
                  Navigator.of(dialog).pop((offset: m.end, paragraph: true)),
            ),
        ],
      ),
    ),
  );
}

Set<String> _inlineIds(String body) => {
  for (final item in PortableNoteAttachment.inlineReferences(body)) item.id,
};

Future<FileLibraryEntryV2Row?> _liveMaterial(RecordsDatabase db, String id) =>
    (db.select(db.fileLibraryEntriesV2)
          ..where((row) => row.id.equals(id))
          ..where((row) => row.deletedAt.isNull()))
        .getSingleOrNull();

class _NoteMaterialChanged implements Exception {
  const _NoteMaterialChanged();
}

/// 正文沿用记录写入链，只有主动选择且仍在草稿中的资料会新增引用。
/// 任何一项失败均回滚，不会因取消编辑、手写 ID 或失败重试多挂资料。
Future<RecordWriteResult> _saveWithMaterials({
  required RecordRepository repository,
  required RecordV2Row? existing,
  required String? recordId,
  required String title,
  required String folder,
  required String content,
  required String kind,
  required Map<String, FileLibraryEntryV2Row> picked,
}) async {
  final db = repository.database;
  final folderPath = folder.isEmpty ? null : folder;
  Future<RecordWriteResult> save() {
    if (recordId == null) {
      return repository.createRecord(
        typeKey: 'note',
        title: title,
        content: content,
        kind: kind,
        folderPath: folderPath,
      );
    }
    if (existing == null) {
      return Future.value(
        const RecordWriteResult(ok: false, code: 'not-found'),
      );
    }
    return repository.updateRecord(
      recordId,
      title: title,
      content: content,
      kind: existing.typeKey == 'note' ? kind : existing.kind,
      folderPath: folderPath,
      baseVersion: existing.version,
    );
  }

  if (existing != null && existing.typeKey != 'note') return save();
  final current = _inlineIds(content);
  final selected = picked.values
      .where((row) => current.contains(row.id))
      .toList();
  final removed = _inlineIds(existing?.content ?? '')
      .difference(PortableNoteAttachment.referenceIds(content));
  if (selected.isEmpty && removed.isEmpty) return save();
  return db.transaction(() async {
    for (final row in selected) {
      final fresh = await _liveMaterial(db, row.id);
      if (fresh == null ||
          fresh.contentSha256 != row.contentSha256 ||
          fresh.version != row.version) {
        throw const _NoteMaterialChanged();
      }
    }
    final result = await save();
    if (!result.ok) return result;
    final id = recordId ?? result.recordId;
    if (id == null) throw const _NoteMaterialChanged();
    final linker = NoteMaterialLinker(database: db);
    for (final row in selected) {
      final linked = await linker.attach(recordId: id, libraryId: row.id);
      if (!linked.ok) throw const _NoteMaterialChanged();
    }
    for (final old in removed) {
      if (!await linker.detach(recordId: id, libraryId: old)) {
        throw const _NoteMaterialChanged();
      }
    }
    return result;
  });
}

/// 仅向阅读器传入本篇已获授权的资料，绝不把 Markdown 目标交给系统打开。
class _NoteInlineBody extends StatefulWidget {
  const _NoteInlineBody({
    super.key,
    required this.body,
    required this.repository,
    required this.recordId,
    required this.picked,
  });
  final String body;
  final RecordRepository repository;
  final String? recordId;
  final Map<String, FileLibraryEntryV2Row> picked;
  @override
  State<_NoteInlineBody> createState() => _NoteInlineBodyState();
}

class _NoteInlineBodyState extends State<_NoteInlineBody> {
  late final _rows = _load();

  Future<Map<String, FileLibraryEntryV2Row>> _load() async {
    final db = widget.repository.database;
    final id = widget.recordId;
    final picked = widget.picked;
    final rows = <String, FileLibraryEntryV2Row>{};
    if (id != null) {
      if (await widget.repository.readRecord(id) == null) return rows;
      for (final file in await NoteMaterialLinker(
        database: db,
      ).referencedFiles(id)) {
        if (file.deletedAt == null) rows[file.id] = file;
      }
    }
    for (final file in picked.values) {
      final fresh = await _liveMaterial(db, file.id);
      if (fresh != null &&
          fresh.version == file.version &&
          fresh.contentSha256 == file.contentSha256) {
        rows[file.id] = fresh;
      }
    }
    return rows;
  }

  Future<void> _open(FileLibraryEntryV2Row row) async {
    var message = '资料已变动或原件不在本机，请重新打开笔记';
    try {
      final fresh = (await _load())[row.id];
      if (fresh != null &&
          fresh.version == row.version &&
          fresh.contentSha256 == row.contentSha256 &&
          fresh.originalFileUri.isNotEmpty &&
          await File(fresh.originalFileUri).exists() &&
          mounted) {
        final result = await FileOpenChannel().openFile(
          fresh.originalFileUri,
          title: fresh.title,
        );
        if (result.ok) return;
        message = result.message;
      }
    } on Exception {
      message = '暂时无法打开原件';
    }
    if (mounted) {
      AppToast.show(context, message: message, type: ToastType.warning);
    }
  }

  @override
  Widget build(BuildContext context) {
    final refs = PortableNoteAttachment.inlineReferences(widget.body).toList();
    final buffer = StringBuffer();
    var offset = 0;
    // 每一处替换都来自解析出的正文链接，原文中的相同字符不参与匹配。
    var prefix = '\uE101';
    while (widget.body.contains(prefix)) {
      prefix += '\uE101';
    }
    for (final (i, item) in refs.indexed) {
      buffer.write(widget.body.substring(offset, item.start));
      buffer.write('$prefix$i\uE102');
      offset = item.end;
    }
    buffer.write(widget.body.substring(offset));
    final pattern = RegExp('$prefix([0-9]+)\uE102');
    return FutureBuilder<Map<String, FileLibraryEntryV2Row>>(
      future: _rows,
      builder: (context, snapshot) {
        final rows = snapshot.data ?? const <String, FileLibraryEntryV2Row>{};
        return KeyedSubtree(
          key: ValueKey(snapshot.connectionState),
          child: partnerRichMarkdownText(
            context,
            buffer.toString(),
            key: AutomationKeys.notesEditorPreview,
            style: context.textTheme.bodyLarge?.copyWith(
              height: AppSpacing.textLineHeightRelaxed,
            ),
            inlinePatterns: [
              InlinePattern(
                pattern: pattern,
                builder: (context, match, style) {
                  final i = int.parse(match[1]!);
                  final ref = refs[i];
                  final row = rows[ref.id];
                  final text = ref.label.isEmpty
                      ? row?.title ?? '资料'
                      : ref.label;
                  if (row == null || row.originalFileUri.isEmpty) {
                    return TextSpan(
                      text: snapshot.connectionState == ConnectionState.done
                          ? '$text（原件不可用）'
                          : text,
                      style: style,
                    );
                  }
                  final image = ref.image && row.fileType == 'image';
                  final link = Text(
                    text,
                    style: style.copyWith(
                      color: context.colorScheme.primary,
                      decoration: TextDecoration.underline,
                    ),
                  );
                  return WidgetSpan(
                    alignment: PlaceholderAlignment.middle,
                    child: AppInlineTapTarget(
                      key: ValueKey('notes.inline.$i'),
                      onTap: () => unawaited(_open(row)),
                      child: image
                          ? Image.file(
                              File(row.originalFileUri),
                              semanticLabel: text,
                              fit: BoxFit.contain,
                              cacheWidth:
                                  (MediaQuery.sizeOf(context).width *
                                          MediaQuery.devicePixelRatioOf(
                                            context,
                                          ))
                                      .round(),
                              errorBuilder: (_, _, _) => link,
                            )
                          : link,
                    ),
                  );
                },
              ),
            ],
          ),
        );
      },
    );
  }
}
