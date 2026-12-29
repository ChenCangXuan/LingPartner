import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:uuid/uuid.dart';

import '../../core/extensions/context_extension.dart';
import '../leads/presentation/lead_avatar.dart';
import '../../core/theme/app_icons.dart';
import '../../core/theme/app_spacing.dart';
import '../../remote/partner_link/partner_office_reads.dart';
import '../../remote/partner_link/partner_work_cache.dart';
import '../../remote/partner_link/partner_link_base.dart';
import '../../remote/partner_link/partner_link_runtime.dart';
import '../../remote/partner_link/partner_link_transport.dart';
import '../../remote/partner_link/partner_work_preview.dart';
import '../../widgets/common/partner_file_cards.dart';
import '../../widgets/common/connected_computer_line.dart';
import '../../ui/partner/partner_chat_view_models.dart';
import '../../ui/partner/partner_message_bubble.dart';
import '../../widgets/common/app_button.dart';
import '../../widgets/common/app_choice_field.dart';
import '../../widgets/common/app_chat_composer_field.dart';
import '../../widgets/common/app_input.dart';
import '../../widgets/common/app_overflow_menu.dart';
import '../../widgets/common/partner_surface.dart';
import '../../widgets/common/primary_page_scaffold.dart';
import 'personal_work_directory.dart';

part 'partner_office_thread.dart';

typedef OfficeData = Map<String, Object?>;
typedef OfficeRequest = Future<OfficeData> Function(OfficeData);

class OfficeProblem implements Exception {
  const OfficeProblem(this.message);
  final String message;
}

String? _toolLabel(Object? provider) => switch (provider) {
  'codex' => 'Codex',
  'agy' => 'Antigravity',
  String name when name.trim().isNotEmpty => name,
  _ => null,
};

String _notice(Object e) => e is OfficeProblem
    ? e.message
    : e is PartnerLinkRefusal
    ? e.message
    : '暂时无法核实电脑上的结果，请检查连接。';

Future<PartnerWorkPreview> _phonePreview([String? session]) async {
  final context = await PartnerLinkRuntime.accountProvider();
  if (context == null) {
    throw const OfficeProblem('还没连接电脑。');
  }
  final service = PartnerLinkRuntime.service;
  final current = await service.current(
    account: context.account,
    origin: context.origin,
  );
  if (current == null) {
    throw const OfficeProblem('还没连接电脑。');
  }
  if (session != null && current.sessionId != session) {
    throw const OfficeProblem('配对已变化，请重新打开工作区。');
  }
  if (!current.scopes.containsAll(PartnerLinkScopes.all)) {
    throw const OfficeProblem('已有连接仅支持部分操作，请用新版电脑重新配对。');
  }
  return PartnerWorkPreview(
    service,
    current,
    accountProvider: PartnerLinkRuntime.presenceProvider,
  );
}

Future<OfficeData> _call(OfficeRequest request, OfficeData data) async {
  final result = await request(data);
  if (result['error'] case final String message) {
    throw OfficeProblem(message);
  }
  return result;
}

/// Both navigation shells present the very same workspaces and threads.
/// Retain the paired request instance while a detail is open: a new pairing
/// cannot receive a draft composed for a previous computer.
class PartnerOfficeDirectory extends StatefulWidget {
  const PartnerOfficeDirectory({
    super.key,
    required this.pageContext,
    this.close,
    this.request,
    this.onPair,
    this.onOpenAll,
    this.onAdd,
    this.session,
    this.onLead,
  });
  final BuildContext pageContext;
  final OfficeRequest? request;
  final Future<void> Function(OfficeRequest)? onAdd;
  final String? session;
  final VoidCallback? close, onPair, onOpenAll;
  final ValueChanged<String>? onLead;
  @override
  State<PartnerOfficeDirectory> createState() => _OfficeDirectoryState();
}

class _OfficeDirectoryState extends State<PartnerOfficeDirectory> {
  OfficeRequest? _request;
  PartnerWorkPreview? _preview;
  List<OfficeData> _roots = [];
  String? _error;
  bool _loading = false;
  int _epoch = 0;
  @override
  void initState() {
    super.initState();
    _refresh();
  }

  @override
  void didUpdateWidget(PartnerOfficeDirectory old) {
    super.didUpdateWidget(old);
    if (old.session != widget.session ||
        (old.request == null) != (widget.request == null)) {
      _roots = [];
      _request = null;
      _preview = null;
      _refresh();
    }
  }

  Future<void> _refresh() async {
    final epoch = ++_epoch;
    _loading = true;
    try {
      final preview = widget.request == null
          ? await _phonePreview(widget.session)
          : null;
      if (!mounted || epoch != _epoch) return;
      if (_preview != null &&
          preview != null &&
          !preview.credential.isSameCredential(_preview!.credential)) {
        _roots = [];
        _request = null;
      }
      _preview = preview;
      final OfficeRequest request =
          widget.request ??
          (params) => PartnerOfficeReads.request(
            preview!,
            const PartnerLinkTcpTransportConnector(),
            params,
          );
      final stamp = DateTime.now().microsecondsSinceEpoch;
      if (preview != null && _roots.isEmpty) {
        unawaited(_restoreDirectory(preview, request, epoch));
      }
      final data = await _call(request, {'action': 'list'});
      if (!mounted || epoch != _epoch) {
        return;
      }
      _roots = [
        for (final item in (data['roots'] as List).cast<OfficeData>())
          Map.of(item),
      ];
      _request = request;
      if (preview != null) {
        unawaited(
          PartnerWorkCache.instance
              .writeOfficeRoots(preview, _roots, order: stamp)
              .catchError((Object _) {}),
        );
      }
      _error = null;
    } catch (e) {
      if (mounted && epoch == _epoch) {
        _error = _notice(e);
      }
    } finally {
      if (mounted && epoch == _epoch) {
        setState(() => _loading = false);
      }
    }
  }

  Future<void> _restoreDirectory(
    PartnerWorkPreview preview,
    OfficeRequest request,
    int epoch,
  ) async {
    try {
      final archive = await PartnerLinkRuntime.libraryFor(preview);
      final last =
          await archive?.roots() ??
          (await PartnerWorkCache.instance.readOfficeRoots(preview))?.value;
      if (!mounted ||
          epoch != _epoch ||
          last == null ||
          (!_loading && _error == null) ||
          _roots.isNotEmpty) {
        return;
      }
      setState(() {
        _roots = last;
        _request = request;
      });
    } on Object {
      // 本地快照不可读时仍使用正在进行的实时请求。
    }
  }

  Future<void> _show(Widget page) async {
    final navigator = Navigator.of(widget.pageContext);
    widget.close?.call();
    await navigator.push(MaterialPageRoute<void>(builder: (_) => page));
    if (mounted) {
      await _refresh();
    }
  }

  final _loadingMore = <String>{};
  Future<void> _more(PersonalWorkspaceGroup group) async {
    if (!_loadingMore.add(group.id)) return;
    final data = _find(group);
    final epoch = _epoch;
    try {
      final visible = (data['sessions'] as List).cast<OfficeData>();
      final reply = await _call(_request!, {
        'action': 'threads',
        'root': group.id,
        'cursor': visible.length,
      });
      if (!mounted || epoch != _epoch) return;
      final page = (reply['sessions'] as List).cast<OfficeData>();
      final merged = {
        for (final item in [...visible, ...page]) item['id']: item,
      };
      setState(() {
        data['sessions'] = merged.values.toList();
        data['more'] = page.length == 40 && merged.length > visible.length;
        _error = null;
      });
    } catch (e) {
      if (mounted && epoch == _epoch) setState(() => _error = _notice(e));
    } finally {
      _loadingMore.remove(group.id);
    }
  }

  OfficeData _find(PersonalWorkspaceGroup g) =>
      _roots.singleWhere((root) => root['rootId'] == g.id);
  List<PersonalWorkspaceGroup> _groups() => [
    for (final r in _roots)
      PersonalWorkspaceGroup(
        id: r['rootId'] as String,
        hasMore: r['more'] == true,
        title: r['name'] as String,
        path: r['path'] as String?,
        leads: [
          for (final lead
              in (r['leads'] as List? ?? const []).whereType<OfficeData>())
            PersonalWorkspaceLead(
              id: lead['id'] as String,
              name: lead['name'] as String,
              paletteKey: lead['avatarKey'] as String,
              mandate: lead['mandate'] as String? ?? '',
            ),
        ],
        sessions: [
          for (final row in (r['sessions'] as List).cast<OfficeData>())
            PersonalWorkSession(
              id: row['id'] as String,
              title: row['title'] as String,
              executorLabel: _toolLabel(row['provider']),
              mark: switch (row['state']) {
                'waiting' || 'unknown' => PersonalSessionMark.pending,
                'running' ||
                'sending' ||
                'starting' => PersonalSessionMark.running,
                _ => PersonalSessionMark.none,
              },
            ),
        ],
      ),
  ];

  @override
  Widget build(BuildContext context) {
    final request = _request;
    if (_loading && request == null) {
      return const LinearProgressIndicator();
    }
    if (request == null) {
      return PartnerActionRow(
        title: '工作区',
        subtitle: _error,
        icon: AppIcons.folder,
        onTap: () {
          if (widget.onPair != null) {
            widget.close?.call();
            widget.onPair!();
          } else {
            _refresh();
          }
        },
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (_preview case final work?) ConnectedComputerLine(preview: work),
        PersonalWorkDirectory(
          groups: _groups(),
          onOpenAllWorkspaces: widget.onOpenAll,
          connection: _loading
              ? PersonalDirectoryConnection.connecting
              : _error == null
              ? PersonalDirectoryConnection.online
              : PersonalDirectoryConnection.offline,
          connectionNote: _error,
          onRetry: _refresh,
          onBrowseComputer: () async {
            final add = widget.onAdd;
            if (add == null) {
              await _show(
                PartnerOfficeFolderPicker(request: request, preview: _preview),
              );
            } else {
              await add(request);
              if (mounted) await _refresh();
            }
          },
          onNewSession: (g) => _show(
            _OfficeThread(request: request, root: _find(g), preview: _preview),
          ),
          onOpenWorkspaceFiles: (g) => _show(
            PartnerOfficeFolderPicker(request: request, root: _find(g)),
          ),
          onMoreSessions: _more,
          onOpenLead: (g, lead) => _show(
            _OfficeThread(
              request: request,
              root: _find(g),
              id: lead.id,
              lead: lead,
              preview: _preview,
              onProfile: widget.onLead,
            ),
          ),
          onOpenSession: (g, session) => _show(
            _OfficeThread(
              request: request,
              root: _find(g),
              id: session.id,
              preview: _preview,
            ),
          ),
        ),
      ],
    );
  }
}

class PartnerOfficeFolderPicker extends StatefulWidget {
  const PartnerOfficeFolderPicker({
    super.key,
    required this.request,
    this.root,
    this.preview,
  });
  final PartnerWorkPreview? preview;
  final OfficeRequest request;
  final OfficeData? root;
  @override
  State<PartnerOfficeFolderPicker> createState() => _FoldersState();
}

class _FoldersState extends State<PartnerOfficeFolderPicker> {
  final _items = <OfficeData>[];
  String _operation = const Uuid().v4();
  final _parents = <String?>[];
  String? _path;
  OfficeData? _chosen;
  int _generation = 0;
  bool _creating = false;

  void _visit(String? path) {
    _generation++;
    _path = path;
    _folder = null;
    _items.clear();
    _next = null;
    _truncated = false;
    _busy = false;
    _operation = const Uuid().v4();
    _load();
  }

  void _back() {
    if (_creating) return;
    if (_parents.isEmpty) {
      Navigator.of(context).pop();
    } else {
      _visit(_parents.removeLast());
    }
  }

  OfficeData? _folder;
  int? _next;
  String? _error;
  bool _busy = false;
  bool _truncated = false;
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    if (_busy) {
      return;
    }
    final generation = _generation;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final root = widget.root;
      final page = await _call(
        widget.request,
        root == null
            ? {'action': 'browse', 'path': ?_path, 'cursor': ?_next}
            : {
                'action': 'files',
                'root': root['rootId'],
                'identity': root['identityDigest'],
                'cursor': ?_next,
              },
      );
      if (!mounted || generation != _generation) {
        return;
      }
      if (_next == null) {
        _items.clear();
      }
      _items.addAll((page['items'] as List).cast<OfficeData>());
      _next = page['nextCursor'] as int?;
      _truncated = page['truncated'] == true;
    } catch (e) {
      if (generation == _generation) _error = _notice(e);
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _use() async {
    if (_busy) return;
    setState(() {
      _error = null;
      _creating = _busy = true;
    });
    try {
      if (_path != null && _folder == null) {
        _folder = await _call(widget.request, {
          'action': 'inspect',
          'path': _path,
        });
        if (!mounted) {
          return;
        }
      }
      final workspace =
          widget.root ??
          await _call(widget.request, {
            'action': 'create',
            'operation': _operation,
            'path': _path,
            'identity': _folder!['identityDigest'],
          });
      if (!mounted) {
        return;
      }
      _chosen = workspace;
    } on TimeoutException {
      _error = _folder == null
          ? '电脑还没确认这个目录，请检查连接后重试。'
          : '暂时没收到创建结果，请返回工作区刷新确认。';
    } catch (e) {
      _error = _notice(e);
    } finally {
      if (mounted) {
        setState(() => _creating = _busy = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    // Selection completes this route. Back from the new conversation goes
    // straight to its caller, even after browsing deep folder trees.
    final chosen = _chosen;
    if (chosen != null) {
      return _OfficeThread(
        request: widget.request,
        root: chosen,
        preview: widget.preview,
      );
    }
    final path = _path ?? widget.root?['path'] as String?;
    return PopScope<void>(
      canPop: !_creating && _parents.isEmpty,
      onPopInvokedWithResult: (popped, _) {
        if (!popped && !_creating && _parents.isNotEmpty) _back();
      },
      child: PrimaryPageScaffold(
        onBack: _back,
        title: widget.root == null ? '选择电脑文件夹' : '工作区文件',
        showBack: true,
        contentPadding: PageInset.pageMargin,
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (path != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
                child: Text(
                  path,
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
            if (_folder?['writeReason'] case final String reason) Text(reason),
            if (_busy) const LinearProgressIndicator(),
            if (_error != null)
              PartnerActionRow(
                title: _error!,
                icon: AppIcons.refresh,
                onTap: _load,
              ),
            Expanded(
              child: ListView(
                key: PageStorageKey(_path ?? ''),
                children: [
                  if (!_busy && _error == null && _items.isEmpty)
                    Text(widget.root == null ? '这里没有子文件夹。' : '这个工作区还没有文件。'),
                  for (final item in _items)
                    PartnerActionRow(
                      title: item['name'] as String,
                      subtitle: item['link'] == true ? '链接位置不可选' : null,
                      icon: item['folder'] == true
                          ? AppIcons.folder
                          : AppIcons.noteDoc,
                      onTap: _busy || item['link'] == true
                          ? null
                          : item['folder'] == true
                          ? () {
                              _parents.add(_path);
                              _visit(item['path'] as String);
                            }
                          : widget.root == null
                          ? null
                          : () => _preview(
                              context,
                              widget.request,
                              widget.root!,
                              item['name'] as String,
                            ),
                    ),
                  if (_next != null)
                    AppButton(
                      variant: AppButtonVariant.text,
                      label: '加载更多',
                      onPressed: _busy ? null : _load,
                    ),
                  if (_truncated) const Text('项目较多，未能全部列出。'),
                ],
              ),
            ),
            if (path != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
                child: AppButton(
                  label: widget.root == null ? '选定并新建会话' : '新建会话',
                  onPressed: _busy ? null : _use,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

Future<void> _preview(
  BuildContext context,
  OfficeRequest request,
  OfficeData root,
  String name, {
  String? digest,
  String? id,
}) => Navigator.of(context).push<void>(
  MaterialPageRoute(
    builder: (_) {
      final load = _call(request, {
        'action': 'preview',
        'id': ?id,
        'root': root['rootId'],
        'identity': root['identityDigest'],
        'name': name,
        'digest': ?digest,
      });
      return PrimaryPageScaffold(
        title: name,
        showBack: true,
        contentPadding: PageInset.pageMargin,
        body: FutureBuilder<OfficeData>(
          future: load,
          builder: (context, snap) {
            if (snap.hasError) {
              return Text(_notice(snap.error!));
            }
            if (!snap.hasData) {
              return const Center(child: CircularProgressIndicator());
            }
            try {
              final bytes = base64Decode(snap.data!['data'] as String);
              if (sha256.convert(bytes).toString() != snap.data!['digest']) {
                throw const FormatException();
              }
              if (RegExp(
                r'\.(png|webp|jpg|jpeg)$',
                caseSensitive: false,
              ).hasMatch(name)) {
                return InteractiveViewer(
                  child: Image.memory(
                    bytes,
                    errorBuilder: (_, _, _) => const Text('无法显示这份图片。'),
                  ),
                );
              }
              return SingleChildScrollView(
                child: SelectableText(utf8.decode(bytes)),
              );
            } catch (_) {
              return const Text('文件内容未通过校验，请重新打开。');
            }
          },
        ),
      );
    },
  ),
);
