part of 'desktop_results.dart';

/// Reuse the results reader before adoption. It has no save or send action.
Future<void> previewDesktopSelection(
  BuildContext context, {
  required String name,
  required Future<String> text,
  required bool workbook,
  required bool markdown,
}) => AppCenterDialog.showSteps<void>(
  context,
  builder: (dialog) => AppCenterDialog(
    title: name,
    maxHeightFraction: AppCenterDialog.heightTall,
    onBack: () => Navigator.of(dialog).pop(),
    child: SizedBox(
      height: _bodyHeight(dialog),
      child: FutureBuilder<String>(
        future: text,
        builder: (context, snapshot) {
          if (snapshot.hasError) {
            return const Center(child: Text('文件已变化或无法读取，请返回重新选择。'));
          }
          if (!snapshot.hasData) {
            return const Center(child: AppLoadingState(message: '正在读取并核对文件…'));
          }
          final body = snapshot.requireData;
          if (body.trim().isEmpty) {
            return const Center(child: Text('这份文稿没有正文。'));
          }
          return workbook
              ? _Sheet(text: body)
              : _Document(text: body, markdown: markdown);
        },
      ),
    ),
  ),
);

class _Document extends StatefulWidget {
  const _Document({required this.text, required this.markdown});
  final String text;
  final bool markdown;

  @override
  State<_Document> createState() => _DocumentState();
}

class _DocumentState extends State<_Document> {
  late final _blocks = _prepare();

  List<String> _prepare() {
    final text = widget.text.replaceAll('\r\n', '\n');
    if (!widget.markdown) return text.split('\n');
    // 只展示获准读取的正文。图片保留替代文字，不请求图片或本地引用。
    final local = text
        .replaceAll('![', '[')
        .replaceAll(RegExp(r'<img\b', caseSensitive: false), '&lt;img');
    return MarkdownBlockSplit(
      html: GptMarkdownConfig(htmlTags: const {}).markdownHtml,
      minLength: PartnerChatMetrics.markdownBlockMinLength,
    ).update(local);
  }

  @override
  Widget build(BuildContext context) {
    final style = context.textTheme.bodyLarge?.copyWith(
      height: AppSpacing.textLineHeightRelaxed,
      color: context.tokenColors.textPrimary,
    );
    return SelectionArea(
      contextMenuBuilder: AppTextSelectionMenu.region,
      child: ListView.builder(
        key: const ValueKey('desktop.results.document'),
        primary: false,
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.lg,
          vertical: AppSpacing.sm,
        ),
        itemCount: _blocks.length,
        itemBuilder: (context, i) {
          if (!widget.markdown) return Text(_blocks[i], style: style);
          return Padding(
            padding: const EdgeInsets.only(
              bottom: PartnerChatMetrics.markdownBlockSpacing,
            ),
            child: partnerRichMarkdownText(
              context,
              _blocks[i],
              style: style,
              codeLineNumbers: false,
            ),
          );
        },
      ),
    );
  }
}

/// 在有界的阅读区域复用成果表格。CSV 和首表文本只展示单元格值，不执行公式。
Widget desktopSheetPreview(String text, {bool csv = false}) =>
    _Sheet(key: ObjectKey(text), text: text, csv: csv);

/// DesktopDocuments.read 的首表文本遵循双引号转义；引号内的分隔符和换行
/// 属于同一个单元格，连续的分隔符则保留空白列和空行。
List<List<String>> _rows(String text, {required bool csv}) {
  final separator = csv ? 44 : 9;
  final rows = <List<String>>[];
  var row = <String>[];
  var quoted = false;
  var start = 0;
  var cells = 0;
  for (var i = 0; i <= text.length; i++) {
    if (i == text.length && start == i && row.isEmpty) break;
    final c = i == text.length ? 10 : text.codeUnitAt(i);
    if (c == 34 && (quoted || i == start)) {
      if (quoted && i + 1 < text.length && text.codeUnitAt(i + 1) == 34) {
        i++;
        continue;
      }
      quoted = !quoted;
      continue;
    }
    if (quoted || (c != separator && c != 10 && c != 13)) continue;
    if (rows.length >= 20000 || row.length >= 16384 || ++cells > 1048576) {
      return const [];
    }
    final value = text.substring(start, i);
    if (value.startsWith('"') && !value.endsWith('"')) return const [];
    row.add(
      value.startsWith('"')
          ? value.substring(1, value.length - 1).replaceAll('""', '"')
          : value,
    );
    if (c != separator) {
      rows.add(row);
      row = <String>[];
      if (c == 13 && i + 1 < text.length && text.codeUnitAt(i + 1) == 10) i++;
    }
    start = i + 1;
  }
  return quoted ? const [] : rows;
}

class _Sheet extends StatefulWidget {
  const _Sheet({super.key, required this.text, this.csv = false});
  final bool csv;
  final String text;

  @override
  State<_Sheet> createState() => _SheetState();
}

class _SheetState extends State<_Sheet> {
  final _horizontal = ScrollController();
  final _vertical = ScrollController();
  late final _data = _rows(widget.text, csv: widget.csv);
  late final _columns = _data.fold<int>(
    0,
    (count, row) => math.max(count, row.length),
  );

  // 表头与内容共用列对齐。空白不改变列类型，混排文字与数字时整列靠左。
  final _numeric = <int, bool>{};

  bool _numericColumn(int column) => _numeric.putIfAbsent(column, () {
    var found = false;
    for (final row in _data.skip(1)) {
      if (column >= row.length) continue;
      final value = row[column].trim();
      if (value.isEmpty) continue;
      if (double.tryParse(value)?.isFinite != true) return false;
      found = true;
    }
    return found;
  });

  // 稀疏工作表可能跨上万列。限制同时构建的列数，仍可逐组查阅全部列。
  static const _span = 24;
  int _first = 0;
  int get _end => math.min(_first + _span, _columns);

  @override
  void dispose() {
    _horizontal.dispose();
    _vertical.dispose();
    super.dispose();
  }

  void _move(int by) {
    if (_horizontal.hasClients) _horizontal.jumpTo(0);
    setState(() => _first += by);
  }

  Widget _pages() => Row(
    children: [
      AppButton.iconButton(
        semanticLabel: '上一组列',
        iconData: AppIcons.chevronLeft,
        onPressed: _first == 0 ? null : () => _move(-_span),
      ),
      Expanded(
        child: Text(
          '第 ${_first + 1}–$_end 列，共 $_columns 列',
          textAlign: TextAlign.center,
          style: context.textTheme.bodySmall,
        ),
      ),
      AppButton.iconButton(
        semanticLabel: '下一组列',
        iconData: AppIcons.chevronRight,
        onPressed: _end == _columns ? null : () => _move(_span),
      ),
    ],
  );

  @override
  Widget build(BuildContext context) {
    if (_data.isEmpty) {
      return const Center(child: Text('表格为空、格式有误或超出预览范围。'));
    }
    return Column(
      children: [
        if (_columns > _span) _pages(),
        Expanded(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(context.shape.radiusMd),
            child: LayoutBuilder(builder: _grid),
          ),
        ),
      ],
    );
  }

  Widget _grid(BuildContext context, BoxConstraints bounds) {
    final count = _end - _first;
    const minColumn = PartnerTheme.sizeTouchTarget * 3 - AppSpacing.md;
    final width = math.max(bounds.maxWidth, minColumn * count);
    final overflow = width > bounds.maxWidth;
    final pin =
        bounds.maxHeight >= PartnerTheme.sizeTouchTarget * 4 &&
        _data.first.every((v) => v.length <= 24 && !v.contains('\n'));
    final top = pin ? 1 : 0;
    return ScrollConfiguration(
      behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
      child: Scrollbar(
        controller: _vertical,
        notificationPredicate: (n) => n.metrics.axis == Axis.vertical,
        child: Scrollbar(
          controller: _horizontal,
          thumbVisibility: overflow,
          notificationPredicate: (n) => n.metrics.axis == Axis.horizontal,
          child: SingleChildScrollView(
            key: const ValueKey('desktop.results.columns'),
            controller: _horizontal,
            scrollDirection: Axis.horizontal,
            child: SizedBox(
              width: width,
              child: SelectionArea(
                contextMenuBuilder: AppTextSelectionMenu.region,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (pin) _row(0),
                    Expanded(
                      child: ListView.builder(
                        key: const ValueKey('desktop.results.rows'),
                        controller: _vertical,
                        padding: const EdgeInsets.only(bottom: AppSpacing.md),
                        itemCount: _data.length - top,
                        itemBuilder: (context, i) => _row(i + top),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _row(int i) {
    final row = _data[i];
    final ink = context.tokenColors;
    final header = i == 0;
    return Container(
      constraints: const BoxConstraints(
        minHeight: AppSpacing.dateFieldRowHeight,
      ),
      decoration: BoxDecoration(
        color: header
            ? ink.primaryTint2
            : i.isEven
            ? ink.surfaceBase
            : ink.surfaceCard,
        border: Border(
          bottom: BorderSide(
            color: ink.dividerLine,
            width: AppSpacing.dividerWidth,
          ),
        ),
      ),
      child: Row(
        children: [
          for (var j = _first; j < _end; j++)
            Expanded(
              child: _cell(
                j < row.length ? row[j] : '',
                header,
                _numericColumn(j),
              ),
            ),
        ],
      ),
    );
  }

  Widget _cell(String value, bool header, bool number) {
    final ink = context.tokenColors;
    return Padding(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.s2_5,
      ),
      child: Text(
        value,
        textAlign: number ? TextAlign.end : TextAlign.start,
        style: header
            ? context.textTheme.titleSmall?.copyWith(color: ink.primaryText)
            : number
            ? PartnerTypography.monoNum(
                ink.textPrimary,
                size: PartnerTypography.bodyMedium,
              )
            : context.textTheme.bodyMedium,
      ),
    );
  }
}
