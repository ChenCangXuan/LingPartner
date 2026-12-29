/// Excel (`.xlsx`) 与 CSV / TSV 冻结首行首列表格预览面板（总方案 §2.1 #3）。
library;

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/extensions/context_extension.dart';
import '../../../core/theme/app_icons.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/palette/palette_slots.dart';
import '../../../core/theme/partner_token_colors.dart';
import '../../../core/theme/partner_theme.dart';
import '../../../core/theme/partner_typography.dart';
import '../../../remote/remote_file_preview_client.dart';
import '../../../widgets/common/app_center_dialog.dart';
import '../../../widgets/common/app_empty_state.dart';
import '../../../widgets/common/app_loading_state.dart';
import '../../../widgets/common/app_segmented_control.dart';
import '../../../widgets/common/app_tap_target.dart';
import '../../../widgets/common/app_toast.dart';
import '../remote_detail_widgets.dart';
import 'remote_file_preview_error.dart' show describeRemotePreviewError;
import 'spreadsheet_parser.dart';

/// 冻结首行表头、冻结首列行号、带多工作表标签与底部完整单元格查看栏的表格直览面板。
class SheetTablePane extends StatefulWidget {
  const SheetTablePane({
    super.key,
    required this.client,
    required this.sessionId,
    required this.path,
    required this.isSpreadsheet,
    this.initialLocalFile,
    this.onFallbackToPdf,
    this.onOpenExternal,
  });

  final RemoteFilePreviewClient client;
  final String sessionId;
  final String path;
  final bool isSpreadsheet;
  final File? initialLocalFile;
  final VoidCallback? onFallbackToPdf;
  final VoidCallback? onOpenExternal;

  @override
  State<SheetTablePane> createState() => _SheetTablePaneState();
}

typedef _SheetReadPlace = ({
  double horizontal,
  double vertical,
  String? label,
  String? value,
});

typedef _SheetColumn = ({
  String heading,
  String letter,
  bool compact,
  double width,
});

class _SheetTablePaneState extends State<SheetTablePane> {
  static const int _kCsvWindowBytes = 2 * 1024 * 1024;
  static const int _kMaxXlsxBytes = 24 * 1024 * 1024;

  final ScrollController _headerH = ScrollController();
  final ScrollController _bodyH = ScrollController();
  final ScrollController _rowNumV = ScrollController();
  final ScrollController _bodyV = ScrollController();

  bool _syncingH = false;
  bool _syncingV = false;
  bool _loading = true;
  String? _errorText;
  List<SheetGrid> _sheets = const <SheetGrid>[];
  int _activeSheet = 0;
  String? _selectedCellLabel;
  String? _selectedCellValue;
  final Map<int, _SheetReadPlace> _places = {};
  int _sheetGeneration = 0;
  bool _restoringSheet = false;
  static final _digits = RegExp(r'^[0-9]+$');
  static final _columnPrefix = RegExp(r'^[A-Z]+');
  Object? _columnMetricsKey;
  List<_SheetColumn> _columnMetrics = const [];

  void _switchSheet(int index) {
    if (index == _activeSheet || index < 0 || index >= _sheets.length) return;
    if (!_restoringSheet) {
      _places[_activeSheet] = (
        horizontal: _bodyH.hasClients ? _bodyH.offset : 0.0,
        vertical: _bodyV.hasClients ? _bodyV.offset : 0.0,
        label: _selectedCellLabel,
        value: _selectedCellValue,
      );
    }
    final place = _places[index];
    final generation = ++_sheetGeneration;
    setState(() {
      _activeSheet = index;
      _selectedCellLabel = place?.label;
      _selectedCellValue = place?.value;
      _restoringSheet = true;
    });
    // A blank worksheet may detach all four clients; a populated one may have
    // different extents. Restore only after the selected grid has laid out.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || generation != _sheetGeneration) return;
      _restoringSheet = false;
      void restore(ScrollController controller, double pixels) {
        if (!controller.hasClients ||
            !controller.position.hasContentDimensions) {
          return;
        }
        controller.jumpTo(
          pixels.clamp(0.0, controller.position.maxScrollExtent),
        );
      }

      _syncingH = _syncingV = true;
      try {
        restore(_bodyH, place?.horizontal ?? 0);
        restore(_headerH, place?.horizontal ?? 0);
        restore(_bodyV, place?.vertical ?? 0);
        restore(_rowNumV, place?.vertical ?? 0);
      } finally {
        _syncingH = _syncingV = false;
      }
    });
  }

  void _installSheets(List<SheetGrid> sheets) {
    _places.clear();
    _columnMetricsKey = null;
    _columnMetrics = const [];
    _sheetGeneration++;
    _restoringSheet = false;
    _selectedCellLabel = _selectedCellValue = null;
    _sheets = sheets;
    _activeSheet = 0;
    _loading = false;
  }

  @override
  void initState() {
    super.initState();
    _bodyH.addListener(_syncHorizontalFromBody);
    _headerH.addListener(_syncHorizontalFromHeader);
    _bodyV.addListener(_syncVerticalFromBody);
    _rowNumV.addListener(_syncVerticalFromRowNum);
    unawaited(_load());
  }

  @override
  void dispose() {
    _headerH.dispose();
    _bodyH.dispose();
    _rowNumV.dispose();
    _bodyV.dispose();
    super.dispose();
  }

  void _syncHorizontalFromBody() {
    if (_syncingH || !_headerH.hasClients) return;
    _syncingH = true;
    _headerH.jumpTo(_bodyH.offset.clamp(0, _headerH.position.maxScrollExtent));
    _syncingH = false;
  }

  void _syncHorizontalFromHeader() {
    if (_syncingH || !_bodyH.hasClients) return;
    _syncingH = true;
    _bodyH.jumpTo(_headerH.offset.clamp(0, _bodyH.position.maxScrollExtent));
    _syncingH = false;
  }

  void _syncVerticalFromBody() {
    if (_syncingV || !_rowNumV.hasClients) return;
    _syncingV = true;
    _rowNumV.jumpTo(_bodyV.offset.clamp(0, _rowNumV.position.maxScrollExtent));
    _syncingV = false;
  }

  void _syncVerticalFromRowNum() {
    if (_syncingV || !_bodyV.hasClients) return;
    _syncingV = true;
    _bodyV.jumpTo(_rowNumV.offset.clamp(0, _bodyV.position.maxScrollExtent));
    _syncingV = false;
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _errorText = null;
    });
    try {
      if (widget.isSpreadsheet) {
        final Uint8List bytes = widget.initialLocalFile != null
            ? await widget.initialLocalFile!.readAsBytes()
            : await widget.client.readWholeBytes(
                widget.sessionId,
                widget.path,
                maxBytes: _kMaxXlsxBytes,
              );
        final List<SheetGrid> parsed = await parseXlsxInBackground(bytes);
        if (!mounted) return;
        setState(() => _installSheets(parsed));
      } else {
        final Uint8List bytes;
        bool partial = false;
        if (widget.initialLocalFile != null) {
          final int len = await widget.initialLocalFile!.length();
          if (len > _kCsvWindowBytes) {
            final RandomAccessFile raf = await widget.initialLocalFile!.open();
            try {
              bytes = await raf.read(_kCsvWindowBytes);
            } finally {
              await raf.close();
            }
            partial = true;
          } else {
            bytes = await widget.initialLocalFile!.readAsBytes();
          }
        } else {
          final RemoteFileStat info = await widget.client.stat(
            widget.sessionId,
            widget.path,
          );
          final int? total = info.bytes;
          partial = total != null && total > _kCsvWindowBytes;
          bytes = await widget.client.readRange(
            widget.sessionId,
            widget.path,
            offset: 0,
            length: total == null
                ? _kCsvWindowBytes
                : math.min(total, _kCsvWindowBytes),
          );
        }
        final String delim = widget.path.toLowerCase().endsWith('.tsv')
            ? '\t'
            : ',';
        final SheetGrid grid = await parseDelimitedInBackground(
          bytes,
          delimiter: delim,
          partial: partial,
        );
        if (!mounted) return;
        setState(() => _installSheets([grid]));
      }
    } on SheetFormatException {
      if (!mounted) return;
      if (widget.isSpreadsheet && widget.onFallbackToPdf != null) {
        widget.onFallbackToPdf!();
        return;
      }
      setState(() {
        _loading = false;
        _errorText = '这份表格采用加密或特殊压缩方式，建议改用外部应用打开。';
      });
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _errorText = describeRemotePreviewError(
          error,
          fallback: '表格内容暂时无法解析，可以稍后重试或用其他应用打开。',
        );
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    final double radiusSm = PaletteShape.of(context).radiusSm;
    if (_loading) {
      return const AppLoadingState(message: '正在读取表格');
    }
    if (_errorText != null || _sheets.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.lg),
          child: AppEmptyState(
            icon: AppIcons.fileSheet,
            title: '表格暂时无法预览',
            description: _errorText ?? '表格为空或格式不受支持。',
            primaryActionLabel: widget.onOpenExternal != null
                ? '用其他应用打开'
                : '重新加载',
            onPrimaryAction: widget.onOpenExternal ?? _load,
          ),
        ),
      );
    }

    final sheet = _sheets[_activeSheet];
    return Column(
      children: <Widget>[
        if (_sheets.length > 1) _buildSheetSelector(context),
        Expanded(
          child: sheet.rows.isEmpty
              ? const Center(
                  child: AppEmptyState(
                    icon: AppIcons.fileSheet,
                    title: '工作表为空',
                    description: '当前工作表没有数据行。',
                  ),
                )
              : _buildGrid(sheet, tokens, radiusSm),
        ),
      ],
    );
  }

  Widget _buildSheetSelector(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final style = Theme.of(context).textTheme.bodyMedium
          ?.copyWith(fontWeight: FontWeight.w500);
      final measure = TextPainter(
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
        locale: Localizations.maybeLocaleOf(context),
        maxLines: 1,
      );
      var widest = PartnerTheme.sizeTouchTarget;
      try {
        for (final sheet in _sheets) {
          measure.text = TextSpan(text: sheet.name, style: style);
          measure.layout();
          widest = math.max(widest, measure.width.ceil() + 2 * AppSpacing.sm);
        }
      } finally {
        measure.dispose();
      }
      final available =
          constraints.maxWidth - 2 * (AppSpacing.pageMargin + AppSpacing.half);
      if (widest * _sheets.length <= available) {
        return AppSegmentedControl.singleValue<int>(
          key: const ValueKey('workbook.sheets.rail'),
          segments: [
            for (var i = 0; i < _sheets.length; i++)
              SegmentItem<int>(value: i, label: _sheets[i].name),
          ],
          selectedValue: _activeSheet,
          onValueChanged: _switchSheet,
          placement: SegmentedPlacement.pageToolbar,
        );
      }
      final colors = context.tokenColors;
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: AppSpacing.pageMargin),
        child: AppTapTarget(
          key: const ValueKey('workbook.sheets.open'),
          onTap: () => unawaited(_pickSheet()),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpacing.sm),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '工作表 ${_activeSheet + 1} / ${_sheets.length}',
                        style: PartnerTypography.metricLabel.copyWith(
                          color: colors.textSecondary,
                        ),
                      ),
                      Text(
                        _sheets[_activeSheet].name,
                        style: PartnerTypography.fieldValue.copyWith(
                          color: colors.textPrimary,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: AppSpacing.sm),
                const Icon(AppIcons.chevronDown),
              ],
            ),
          ),
        ),
      );
    },
  );

  Future<void> _pickSheet() async {
    final workbook = _sheets;
    final choice = await AppCenterDialog.showWithTitle<int>(
      context,
      title: '选择工作表',
      child: Builder(
        builder: (context) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var i = 0; i < workbook.length; i++)
              RemotePickerOption(
                key: ValueKey(('workbook.sheet', i)),
                label: workbook[i].name,
                selected: i == _activeSheet,
                onTap: () => Navigator.of(context).pop(i),
              ),
          ],
        ),
      ),
    );
    if (mounted && identical(workbook, _sheets) && choice != null) {
      _switchSheet(choice);
    }
  }

  TextStyle _gridText(PartnerTokenColors tokens, bool header, bool muted) =>
      PartnerTypography.metricLabel.copyWith(
        color: muted ? tokens.textSecondary : tokens.textPrimary,
        fontWeight: header ? FontWeight.w600 : null,
      );

  List<_SheetColumn> _measureColumns(
    SheetGrid sheet,
    TextStyle header,
    TextStyle body,
  ) {
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    final locale = Localizations.maybeLocaleOf(context);
    final key = (sheet, scaler, direction, locale, header, body);
    if (_columnMetricsKey == key) return _columnMetrics;

    final count = math.max(1, sheet.columns);
    // Bounded samples: nearby rows first, then evenly across longer sheets.
    final rows = sheet.rows;
    final sample = math.min(48, math.max(1, 2048 ~/ count));
    final first = math.min(rows.length - 1, (sample * 2) ~/ 3);
    final numbers = <int>{
      for (var i = 1; i <= first; i++) i,
      for (var i = 1; i <= sample - first; i++)
        first + ((rows.length - 1 - first) * i ~/ (sample - first)),
    };
    final painter = TextPainter(
      textDirection: direction,
      textScaler: scaler,
      locale: locale,
      maxLines: 1,
      ellipsis: '…',
    );
    double measure(String value, TextStyle style) {
      if (value.isEmpty) return 0;
      // Bound pathological input without changing the actual cell value.
      if (value.length > 64) return 148;
      painter.text = TextSpan(text: value, style: style);
      painter.layout(maxWidth: 148);
      return painter.width;
    }

    try {
      _columnMetrics = List.generate(count, (i) {
        final letter = _columnLetters(i);
        final heading = i < rows.first.length ? rows.first[i] : letter;
        var width = measure(heading.isEmpty ? letter : heading, header);
        var onlyDigits = true;
        var hasValue = false;
        for (final r in numbers) {
          final row = rows[r];
          if (r == 0 || i >= row.length || row[i].isEmpty) continue;
          final value = row[i];
          hasValue = true;
          onlyDigits = onlyDigits && _digits.hasMatch(value);
          width = math.max(width, measure(value, body));
        }
        final compact = hasValue && onlyDigits;
        return (
          heading: heading,
          letter: letter,
          compact: compact,
          width: (width.ceilToDouble() + 2 * AppSpacing.sm)
              .clamp(compact ? 44.0 : 76.0, 148.0)
              .toDouble(),
        );
      });
      _columnMetricsKey = key;
      return _columnMetrics;
    } finally {
      painter.dispose();
    }
  }

  Widget _buildGrid(
    SheetGrid sheet,
    PartnerTokenColors tokens,
    double radiusSm,
  ) {
    final headStyle = _gridText(tokens, true, false);
    final bodyStyle = _gridText(tokens, false, false);
    final columns = _measureColumns(sheet, headStyle, bodyStyle);
    final tableWidth = columns.fold(0.0, (sum, column) => sum + column.width);
    final headingFill = Color.lerp(
      tokens.surfaceBase,
      tokens.surfaceRaised,
      .7,
    );
    final gutterFill = Color.lerp(tokens.surfaceBase, tokens.surfaceRaised, .4);
    final titleRule = BorderSide(color: tokens.dividerLine);
    final rowRule = BorderSide(
      color: tokens.dividerSubtle,
      width: AppSpacing.dividerWidth,
    );
    final rowCount = sheet.rows.length - 1;
    const rowHeight = 38.0;
    const gutter = AppSpacing.xxl + AppSpacing.xs;
    final pickedRow = int.tryParse(
      _selectedCellLabel?.replaceFirst(_columnPrefix, '') ?? '',
    );
    Color? rowFill(int r) => r == pickedRow
        ? Color.lerp(tokens.surfaceBase, tokens.primarySubtle, .16)
        : null;

    Widget gridCell(int c, int r, String value) {
      final col = columns[c];
      final header = r == 1;
      final address = '${col.letter}$r';
      final picked = address == _selectedCellLabel;
      return InkWell(
        key: ValueKey(('workbook.cell', address)),
        onTap: () => setState(() {
          _selectedCellLabel = address;
          _selectedCellValue = value;
        }),
        child: Container(
          width: col.width,
          height: rowHeight,
          alignment: col.compact
              ? AlignmentDirectional.centerEnd
              : AlignmentDirectional.centerStart,
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.sm),
          color: picked ? tokens.primarySubtle : null,
          foregroundDecoration: picked
              ? BoxDecoration(
                  border: Border.all(
                    color: tokens.primary.withValues(alpha: .4),
                  ),
                )
              : null,
          child: Text(
            header && value.isEmpty ? col.letter : value,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: _gridText(tokens, header, col.compact && !picked),
          ),
        ),
      );
    }

    Widget rowNumber(int r, String value) => Container(
      width: gutter,
      height: rowHeight,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: r == 1 ? null : rowFill(r) ?? gutterFill,
        border: BorderDirectional(
          end: rowRule,
          bottom: r == 1 ? BorderSide.none : rowRule,
        ),
      ),
      child: Text(
        value,
        style: bodyStyle.copyWith(
          color: r == pickedRow ? tokens.primary : tokens.textSecondary,
        ),
      ),
    );

    return Column(
      children: [
        if (sheet.truncated)
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.md,
              vertical: AppSpacing.xs,
            ),
            color: tokens.surfaceRaised,
            child: Text(
              '表格较大，仅展示前 ${sheet.rows.length} 行预览；完整数据请保存或用其他应用打开。',
              style: bodyStyle.copyWith(color: tokens.textSecondary),
            ),
          ),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.pageMargin,
            ),
            child: LayoutBuilder(
              builder: (context, constraints) => Stack(
                fit: StackFit.expand,
                children: [
                  Column(
                    children: [
                      DecoratedBox(
                        decoration: BoxDecoration(
                          color: headingFill,
                          border: Border(bottom: titleRule),
                        ),
                        child: Row(
                          children: [
                            rowNumber(1, '#'),
                            Expanded(
                              child: SingleChildScrollView(
                                controller: _headerH,
                                scrollDirection: Axis.horizontal,
                                child: Row(
                                  children: [
                                    for (var c = 0; c < columns.length; c++)
                                      gridCell(c, 1, columns[c].heading),
                                  ],
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      Expanded(
                        child: Row(
                          children: [
                            SizedBox(
                              width: gutter,
                              child: ListView.builder(
                                controller: _rowNumV,
                                itemCount: rowCount,
                                itemExtent: rowHeight,
                                itemBuilder: (_, i) =>
                                    rowNumber(i + 2, '${i + 2}'),
                              ),
                            ),
                            Expanded(
                              child: SingleChildScrollView(
                                controller: _bodyH,
                                scrollDirection: Axis.horizontal,
                                child: SizedBox(
                                  width: tableWidth,
                                  child: ListView.builder(
                                    controller: _bodyV,
                                    itemCount: rowCount,
                                    itemExtent: rowHeight,
                                    itemBuilder: (_, i) {
                                      final r = i + 2;
                                      final values = sheet.rows[i + 1];
                                      return DecoratedBox(
                                        decoration: BoxDecoration(
                                          color: rowFill(r),
                                          border: Border(bottom: rowRule),
                                        ),
                                        child: Row(
                                          children: [
                                            for (
                                              var c = 0;
                                              c < columns.length;
                                              c++
                                            )
                                              gridCell(
                                                c,
                                                r,
                                                c < values.length
                                                    ? values[c]
                                                    : '',
                                              ),
                                          ],
                                        ),
                                      );
                                    },
                                  ),
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  _moreColumnsHint(
                    tableWidth - (constraints.maxWidth - gutter),
                    tokens,
                  ),
                ],
              ),
            ),
          ),
        ),
        if (_selectedCellLabel != null) _selectionBar(tokens, radiusSm),
      ],
    );
  }

  Widget _moreColumnsHint(double extent, PartnerTokenColors tokens) =>
      PositionedDirectional(
        top: 0,
        bottom: 0,
        end: 0,
        width: AppSpacing.xs,
        child: IgnorePointer(
          child: ListenableBuilder(
            listenable: _bodyH,
            builder: (_, _) {
              final offset = _bodyH.hasClients ? _bodyH.offset : 0.0;
              if (extent - offset <= 1) return const SizedBox.shrink();
              return DecoratedBox(
                key: const ValueKey('workbook.columns.more'),
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: AlignmentDirectional.centerStart,
                    end: AlignmentDirectional.centerEnd,
                    colors: [
                      tokens.surfaceBase.withValues(alpha: 0),
                      tokens.textTertiary.withValues(alpha: .22),
                    ],
                  ),
                ),
              );
            },
          ),
        ),
      );

  Widget _selectionBar(PartnerTokenColors tokens, double radiusSm) => Container(
    width: double.infinity,
    padding: const EdgeInsets.symmetric(
      horizontal: AppSpacing.pageMargin,
      vertical: AppSpacing.sm,
    ),
    decoration: BoxDecoration(
      color: tokens.surfaceCard,
      border: Border(top: BorderSide(color: tokens.dividerLine)),
    ),
    child: Row(
      children: [
        Container(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.xs,
            vertical: AppSpacing.half,
          ),
          decoration: BoxDecoration(
            color: tokens.primarySubtle,
            borderRadius: BorderRadius.circular(radiusSm),
          ),
          child: Text(
            _selectedCellLabel!,
            style: PartnerTypography.metricLabel.copyWith(
              color: tokens.textPrimary,
            ),
          ),
        ),
        const SizedBox(width: AppSpacing.sm),
        Expanded(
          child: Text(
            (_selectedCellValue ?? '').isEmpty ? '空单元格' : _selectedCellValue!,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: PartnerTypography.fieldValue.copyWith(
              color: tokens.textPrimary,
            ),
          ),
        ),
        RemoteIconAction(
          label: '复制单元格',
          icon: AppIcons.copy,
          onPressed: () {
            Clipboard.setData(ClipboardData(text: _selectedCellValue ?? ''));
            AppToast.show(context, message: '已复制单元格内容');
          },
        ),
      ],
    ),
  );

  static String _columnLetters(int index) {
    int n = index;
    final StringBuffer buf = StringBuffer();
    do {
      buf.writeCharCode(65 + (n % 26));
      n = (n ~/ 26) - 1;
    } while (n >= 0);
    return buf.toString().split('').reversed.join();
  }
}
