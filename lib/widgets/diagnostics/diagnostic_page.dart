import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../core/config/app_edition.dart';
import '../../core/diagnostics/diagnostic_event.dart';
import '../../core/diagnostics/diagnostic_outbox.dart';
import '../../core/diagnostics/diagnostic_store.dart';
import '../../core/extensions/context_extension.dart';
import '../../core/theme/app_icon_size.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../common/app_button.dart';
import '../common/app_input.dart';
import '../common/app_confirm_dialog.dart';
import '../common/app_top_bar.dart';
import '../common/app_pill.dart';
import '../common/partner_surface.dart';

part 'diagnostic_preview.dart';
part 'diagnostic_timeline.dart';

class DiagnosticPage extends StatefulWidget {
  const DiagnosticPage({
    super.key,
    required this.windows,
    this.outbox,
    this.store,
    this.load,
    this.archive,
    this.management,
  });
  final Widget? archive;
  final Widget Function(
    Future<void> Function() refresh,
    Future<void> Function()? clearCopy,
  )?
  management;
  final bool windows;
  final DiagnosticOutbox? outbox;
  final DiagnosticStore? store;
  final Future<List<DiagnosticEvent>> Function(Duration)? load;

  @override
  State<DiagnosticPage> createState() => _DiagnosticPageState();
}

class _DiagnosticPageState extends State<DiagnosticPage> {
  static const _windows = ['10 分钟', '1 小时', '24 小时', '7 天'];
  static const _times = [
    Duration(minutes: 10),
    Duration(hours: 1),
    Duration(days: 1),
    Duration(days: 7),
  ];
  int _range = 0, _limit = 16, _generation = 0;
  bool _loading = true,
      _failed = false,
      _working = false,
      _onlyProblems = false;
  String? _session, _message, _target;
  String _search = '';
  bool _searching = false;
  DateTime? _updated;
  DiagnosticEvent? _focus;
  final _searchBox = TextEditingController();
  List<DiagnosticEvent> _events = const [];
  DiagnosticSource? _source;
  String? _device;
  List<String> _devices = const [];
  StreamSubscription<DeliveryStatus>? _subscription;
  DiagnosticStore? get _store =>
      widget.store ?? widget.outbox?.store ?? DiagnosticJournal.current;
  DiagnosticOutbox? get _box => widget.outbox;

  @override
  void initState() {
    super.initState();
    _subscription = _box?.changes.listen((value) {
      if (mounted) {
        setState(() {
          _message = _deliveryText(value);
        });
      }
    });
    unawaited(_refresh());
  }

  @override
  void dispose() {
    _subscription?.cancel();
    _searchBox.dispose();
    super.dispose();
  }

  Future<List<DiagnosticEvent>> _read(Duration selected) =>
      widget.load?.call(selected) ??
      _store?.read(window: selected) ??
      Future<List<DiagnosticEvent>>.error(StateError('storage'));

  Future<void> _refresh() async {
    final generation = ++_generation;
    setState(() {
      _loading = true;
      _failed = false;
      _limit = 16;
    });
    try {
      final selected = _times[_range];
      final rows = await _read(selected);
      String? session, label;
      try {
        final target = await _box?.target?.call();
        session =
            target?.session ??
            (_box?.target == null ? await _box?.session() : null);
        label = target?.label;
      } on Object {
        session = null;
      }
      if (!mounted || generation != _generation) return;
      setState(() {
        _events = rows;
        _focus = null;
        _target = label;
        _updated = DateTime.now();
        _devices = rows.reversed
            .where((e) => e.source == DiagnosticSource.phone)
            .map((e) => e.device)
            .toSet()
            .toList();
        if (!_devices.contains(_device)) _device = _devices.firstOrNull;
        _session = session;
        _loading = false;
      });
    } on Object {
      if (!mounted || generation != _generation) return;
      setState(() {
        _events = const [];
        _failed = true;
        _loading = false;
      });
    }
  }

  Future<void> _action(Future<String?> Function() operation) async {
    if (_working) return;
    setState(() {
      _working = true;
      _message = null;
    });
    String? message;
    try {
      message = await operation();
    } on Object {
      message = '操作未完成，请检查本机存储或连接后重试。';
    }
    if (mounted) {
      setState(() {
        _working = false;
        _message = message;
      });
    }
  }

  String? _deliveryText(DeliveryStatus state) => switch (state) {
    DeliveryStatus.cancelBlocked => '已暂停发送，未能删除待发副本。请重试清除。',
    DeliveryStatus.empty => null,
    DeliveryStatus.tooLarge => '记录过多，未发送。请缩短时间范围。',
    DeliveryStatus.pending => '电脑还未确认保存。本次运行期间会重试，最长 24 小时。',
    DeliveryStatus.awaitingConfirmation => '上次的记录尚未确认送达。仅在你确认后继续发送原副本。',
    DeliveryStatus.sent => '已送达，电脑已保存这份记录。',
    DeliveryStatus.cancelled => '已取消待发送的副本。',
    DeliveryStatus.revoked => '配对已变更，已停止发送。',
    DeliveryStatus.expired => '等待已超过 24 小时，待发副本已清除。',
    DeliveryStatus.unavailable => '未能确认发送状态，请检查本机存储和配对。',
  };

  Future<void> _mark() => _action(() async {
    await _store!.mark();
    if (!mounted) return null;
    setState(() {
      _onlyProblems = false;
      _source = null;
      _search = '';
      _searchBox.clear();
    });
    await _refresh();
    return _events.any((e) => e.state == DiagnosticState.marked)
        ? '已标记此刻，可从时间线查看前后经过。'
        : '未读到新标记，请刷新查看。';
  });

  Future<void> _send() => _action(() async {
    final session = _session!;
    final queue = _box!;
    final snapshot = await _read(_times[_range]);
    if (!mounted) return null;
    setState(() {
      _events = snapshot;
      _focus = null;
      _updated = DateTime.now();
    });
    if (snapshot.isEmpty) return '这个时段还没有记录，可扩大时间范围。';
    final data = await queue.enqueue(snapshot, session);
    if (data == DeliveryStatus.sent) {
      final partial =
          (_store?.original?.omitted ?? 0) > 0 || _store?.incomplete == true;
      return partial ? '电脑已保存可用部分，源日志存在缺口。' : '电脑已保存 ${snapshot.length} 条技术记录。';
    }
    return _deliveryText(data);
  });

  Future<void> _clear() async {
    final ok = await AppConfirmDialog.show(
      context,
      title: '清除这台设备的诊断记录？',
      content: widget.windows
          ? '删除电脑本机和已接收的手机技术记录。不会删除对话、笔记或另存的报告。'
          : '删除待发副本和附加诊断记录。原运行日志和手动标记会保留。',
      confirmLabel: '清除记录',
      destructive: true,
      irreversible: true,
    );
    if (ok != true || !mounted) return;
    await _action(() async {
      if (await _box?.cancel() == DeliveryStatus.cancelBlocked) {
        return _deliveryText(DeliveryStatus.cancelBlocked);
      }
      await _store!.clear();
      await _refresh();
      return widget.windows ? '本机诊断记录已清除。' : '已清除副本，原运行日志仍保留。';
    });
  }

  List<DiagnosticEvent> get _selection => _events
      .where(
        (e) =>
            e.source != DiagnosticSource.phone ||
            e.device == _device ||
            !widget.windows,
      )
      .toList();
  List<DiagnosticEvent> get _visible => _selection
      .where(
        (e) =>
            (!_onlyProblems || e.state.problem) &&
            (_source == null || e.source == _source) &&
            (_search.isEmpty ||
                [
                  e.description,
                  e.area.label,
                  e.state.label,
                  e.entry?.label ?? '',
                  e.ref.substring(0, e.ref.length.clamp(0, 6)),
                ].join(' ').toLowerCase().contains(_search)),
      )
      .toList();

  void _preview() {
    final DiagnosticReport report;
    try {
      report = DiagnosticReport.create(
        _selection,
        focus: _focus,
        windows: widget.windows,
        personal: AppEdition.personal,
      );
    } on FormatException {
      setState(() => _message = '记录过多或设备时间不一致，请缩短时间范围。');
      return;
    }
    Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (_) =>
            _DiagnosticPreview(report: report, windows: widget.windows),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final ink = context.tokenColors;
    final visible = _visible;
    final queue = _box;
    final pending =
        queue != null &&
        (queue.status == DeliveryStatus.awaitingConfirmation ||
            queue.status == DeliveryStatus.pending ||
            queue.status == DeliveryStatus.unavailable);
    final message =
        _message ?? (queue == null ? null : _deliveryText(queue.status));
    final selection = _selection;
    final phone = selection
        .where((e) => e.source == DiagnosticSource.phone)
        .length;
    final desktop = selection.length - phone;
    final canSend =
        !_working && !_loading && queue != null && _session != null && !_failed;
    final time = _updated;
    final stamp = time == null
        ? ''
        : '更新于 ${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
    final omitted = _store?.original?.omitted ?? 0;
    final reduced = _store?.original?.metadataOnly ?? 0;
    final muted = context.textTheme.bodySmall?.copyWith(
      color: ink.textSecondary,
    );
    return _DiagnosticFrame(
      title: '运行日志',
      children: [
        Row(
          children: [
            Expanded(child: Text('记录时段', style: context.textTheme.titleMedium)),
            Text(stamp, style: muted),
            AppButton.iconButton(
              iconData: AppIcons.refresh,
              semanticLabel: '刷新记录',
              onPressed: _loading || _working ? null : _refresh,
            ),
          ],
        ),
        Wrap(
          spacing: AppSpacing.sm,
          runSpacing: AppSpacing.xs,
          children: [
            for (final (index, label) in _windows.indexed)
              AppPill(
                label: label,
                tone: _range == index
                    ? AppPillTone.filterActive
                    : AppPillTone.filterIdle,
                onTap: () {
                  if (index == _range || _working) return;
                  setState(() {
                    _range = index;
                    _message = null;
                  });
                  unawaited(_refresh());
                },
              ),
          ],
        ),
        const SizedBox(height: AppSpacing.md),
        _Panel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_loading)
                const LinearProgressIndicator()
              else ...[
                Text(
                  _failed
                      ? '无法读取本机记录'
                      : selection.isEmpty
                      ? '这段时间没有记录'
                      : widget.windows
                      ? '电脑 $desktop 条  ·  手机 $phone 条'
                      : '手机 $phone 条记录',
                  style: context.textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: AppSpacing.sm),
                Text(
                  widget.windows
                      ? (phone == 0
                            ? '手机点「发到我的电脑」后，在这里刷新查看。'
                            : '按各自设备时间排列，时钟偏差会影响先后顺序。')
                      : (_session == null
                            ? _store == null
                                  ? '未连接本人电脑，可在本机预览报告。'
                                  : '未连接本人电脑，可先标记或预览报告。'
                            : '发给${_target ?? "已配对的电脑"}。包含正常记录和异常。'),
                  style: context.textTheme.bodyMedium?.copyWith(
                    color: ink.textSecondary,
                  ),
                ),
                if (_failed || _store?.incomplete == true || omitted > 0)
                  Text(
                    omitted > 0
                        ? '有 $omitted 处记录未能读取，发送只包含可用部分。'
                        : '部分记录可能缺失，请检查存储或等待传输完成。',
                    style: muted,
                  ),
                if (_store?.original?.sharedUnverified == true)
                  Text('仅能读取应用目录，手机共享存储中的旧日志未核实。', style: muted),
                if (reduced > 0)
                  Text('$reduced 条普通日志仅保留时间、模块和级别。', style: muted),
                const SizedBox(height: AppSpacing.md),
                if (!widget.windows) ...[
                  if (!pending &&
                      _session != null &&
                      queue?.status != DeliveryStatus.cancelBlocked)
                    AppButton(
                      label: '发到我的电脑',
                      icon: AppIcons.send,
                      width: AppButtonWidth.fill,
                      loading: _working,
                      onPressed: canSend ? _send : null,
                    ),
                  if (pending)
                    Wrap(
                      spacing: AppSpacing.sm,
                      children: [
                        AppButton(
                          label:
                              queue.status ==
                                  DeliveryStatus.awaitingConfirmation
                              ? '继续发送'
                              : '重试发送',
                          loading: _working,
                          onPressed: _working
                              ? null
                              : () => _action(
                                  () async => _deliveryText(
                                    await queue.retry(confirmed: true),
                                  ),
                                ),
                        ),
                        AppButton(
                          label: '取消发送',
                          variant: AppButtonVariant.neutralText,
                          onPressed: _working
                              ? null
                              : () => _action(
                                  () async =>
                                      _deliveryText(await queue.cancel()),
                                ),
                        ),
                      ],
                    ),
                ],
                if (_store != null)
                  Align(
                    alignment: widget.windows
                        ? Alignment.centerLeft
                        : Alignment.center,
                    child: AppButton(
                      label: '标记此刻',
                      icon: AppIcons.bookmarkAdd,
                      width: widget.windows
                          ? AppButtonWidth.hug
                          : AppButtonWidth.fill,
                      variant: AppButtonVariant.neutralText,
                      onPressed: _working ? null : _mark,
                    ),
                  ),
                if (message != null) Text(message, style: muted),
                if (!widget.windows && _session != null && message == null)
                  Text('不会发送聊天正文、密钥或原始文件。', style: muted),
              ],
            ],
          ),
        ),
        if (widget.archive case final archive?) ...[
          const SizedBox(height: AppSpacing.md),
          archive,
        ],
        const SizedBox(height: AppSpacing.md),
        _Panel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('向社区反馈', style: context.textTheme.titleMedium),
              const SizedBox(height: AppSpacing.xs),
              Text(
                _focus == null ? '先检查精简后的内容，是否公开由你决定。' : '已选中一条记录，将附带它前后的经过。',
                style: muted,
              ),
              const SizedBox(height: AppSpacing.sm),
              Align(
                alignment: widget.windows
                    ? Alignment.centerLeft
                    : Alignment.center,
                child: AppButton(
                  label: '预览公开报告',
                  icon: AppIcons.security,
                  variant: AppButtonVariant.secondary,
                  width: widget.windows
                      ? AppButtonWidth.hug
                      : AppButtonWidth.fill,
                  onPressed: _loading || _working ? null : _preview,
                ),
              ),
            ],
          ),
        ),
        if (widget.management case final management?)
          management(_refresh, _working || _store == null ? null : _clear),
        PartnerSection(
          title: '时间线',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (widget.windows && _devices.length > 1) ...[
                Text(
                  '选择一台手机，报告只包含这台手机和本机的所选记录。',
                  style: context.textTheme.bodySmall,
                ),
                const SizedBox(height: AppSpacing.sm),
                Wrap(
                  spacing: AppSpacing.sm,
                  runSpacing: AppSpacing.xs,
                  children: [
                    for (final (index, id) in _devices.indexed)
                      AppPill(
                        label: '手机 ${index + 1}',
                        tone: _device == id
                            ? AppPillTone.filterActive
                            : AppPillTone.filterIdle,
                        onTap: () => setState(() {
                          _device = id;
                          _focus = null;
                          _limit = 16;
                        }),
                      ),
                  ],
                ),
                const SizedBox(height: AppSpacing.md),
              ],
              Wrap(
                spacing: AppSpacing.sm,
                runSpacing: AppSpacing.xs,
                children: [
                  if (widget.windows)
                    for (final s in <DiagnosticSource?>[
                      null,
                      DiagnosticSource.desktop,
                      DiagnosticSource.phone,
                    ])
                      AppPill(
                        label: s == null
                            ? '两端'
                            : s == DiagnosticSource.phone
                            ? '手机'
                            : '电脑',
                        tone: _source == s
                            ? AppPillTone.filterActive
                            : AppPillTone.filterIdle,
                        onTap: () => setState(() {
                          _source = s;
                          _limit = 16;
                        }),
                      ),
                  AppPill(
                    label: '只看异常',
                    tone: _onlyProblems
                        ? AppPillTone.filterActive
                        : AppPillTone.filterIdle,
                    onTap: () => setState(() {
                      _onlyProblems = !_onlyProblems;
                      _limit = 16;
                    }),
                  ),
                  AppPill(
                    label: '搜索',
                    tone: _searching
                        ? AppPillTone.filterActive
                        : AppPillTone.filterIdle,
                    onTap: () => setState(() {
                      _searching = !_searching;
                      _searchBox.clear();
                      _search = '';
                      _limit = 16;
                    }),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.sm),
              if (_searching)
                AppInput(
                  controller: _searchBox,
                  hint: '搜索模块、状态或操作编号',
                  prefixIcon: AppIcons.search,
                  onChanged: (text) => setState(() {
                    _search = text.trim().toLowerCase();
                    _limit = 16;
                  }),
                ),
              if (_onlyProblems || _searching || _source != null)
                Text('筛选只影响查看，不改变发送范围。', style: muted),
              if (selection.length > DiagnosticReport.limit)
                Text('点选一条记录可定位公开报告的范围。', style: muted),
              if (!_loading) ...[
                if (visible.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: AppSpacing.lg),
                    child: Text('没有符合筛选条件的记录。'),
                  ),
                for (final row in visible.reversed.take(_limit))
                  if (selection.length > DiagnosticReport.limit)
                    InkWell(
                      onTap: () => setState(
                        () => _focus = identical(_focus, row) ? null : row,
                      ),
                      child: _EventRow(
                        row,
                        showDevice: widget.windows,
                        focused: identical(row, _focus),
                      ),
                    )
                  else
                    _EventRow(row, showDevice: widget.windows),
                if (visible.length > _limit)
                  AppButton(
                    label: '显示更多记录',
                    variant: AppButtonVariant.text,
                    onPressed: () => setState(() {
                      _limit += 24;
                    }),
                  ),
              ],
            ],
          ),
        ),
        if (widget.windows)
          PartnerSection(
            title: '本机存储',
            child: Column(
              children: [
                if (widget.windows && _store != null)
                  PartnerActionRow(
                    title: '打开记录文件夹',
                    subtitle: '仅供本人排查，请勿直接附到公开问题中',
                    icon: AppIcons.folderOpen,
                    onTap: () => _action(
                      () async =>
                          await launchUrl(
                            Uri.directory(_store!.root.path),
                            mode: LaunchMode.externalApplication,
                          )
                          ? null
                          : '未能打开文件夹。',
                    ),
                  ),
                PartnerActionRow(
                  title: widget.windows ? '清除本机诊断记录' : '清除诊断副本',
                  subtitle: widget.windows
                      ? '含收到的手机记录，约保留 7 天、100 MB'
                      : '保留原运行日志、标记和个人归档',
                  icon: AppIcons.delete,
                  onTap: _working || _store == null ? null : _clear,
                ),
              ],
            ),
          ),
      ],
    );
  }
}
