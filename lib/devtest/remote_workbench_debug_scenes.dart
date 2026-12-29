/// 远控工作台调试取证场景（仅调试构建可达）。
///
/// 从工作台标题药丸长按的「七态取证」面板底部进入。这里手工造事件流与假回调，
/// 直接复用生产部件（RemoteMessageStream / RemoteComposer / RemoteSessionDetailPage /
/// RemoteJobsPage）渲染，用来逐页拍对话流、输入栏、详情七标签与任务日志各状态。
/// 不接真实网关、不进产品路径；release 构建里没有调用点，整文件不可达。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_remote/dsh_remote.dart'
    show RemoteHost, SessionTransferData;
import 'package:flutter/material.dart';

import '../core/config/appearance_settings.dart';
import '../core/extensions/context_extension.dart';
import '../core/theme/app_icon_size.dart';
import '../core/theme/app_spacing.dart';
import '../core/theme/palette/palette_presets.dart';
import '../core/theme/palette/palette_slots.dart';
import '../core/theme/partner_token_colors.dart';
import '../core/theme/partner_typography.dart';
import '../remote/host_link.dart';
import '../remote/relay_models.dart';
import '../remote/remote_diagnostics.dart';
import '../features/remote_workbench/remote_composer.dart';
import '../features/remote_workbench/remote_composer_parts.dart';
import '../features/remote_workbench/remote_detail_tab_controller.dart';
import '../features/remote_workbench/remote_jobs_page.dart';
import '../features/remote_workbench/remote_long_text_page.dart';
import '../features/remote_workbench/remote_message_stream.dart';
import '../features/remote_workbench/remote_session_detail_page.dart';
import '../features/remote_workbench/remote_workbench_models.dart';
import '../widgets/common/app_button.dart';
import '../widgets/common/app_overflow_menu.dart';
import '../widgets/common/app_top_bar.dart';

import 'package:dshpartner/core/theme/app_icons.dart';
/// 输入栏上方的待办与目标 Dock：无待办不占位，数据全取现有会话状态。
/// 抽成顶层函数，工作台与取证场景页共用同一份渲染，避免两处样式走样。
Widget? buildRemoteComposerDock(
  PartnerTokenColors tokens,
  ChatTranscript transcript,
) {
  final List<TodoItem>? todos = transcript.todos;
  final GoalProjection? goal = transcript.goal;
  final bool hasTodos = todos != null && todos.isNotEmpty;
  if (!hasTodos && goal == null) return null;
  final Widget? todoLine = !hasTodos
      ? null
      : () {
          final List<TodoItem> open = <TodoItem>[
            for (final TodoItem todo in todos)
              if (todo.status != 'completed') todo,
          ];
          final TodoItem current = open.isNotEmpty ? open.first : todos.first;
          final String tail = open.isEmpty ? '全部完成' : '还剩 ${open.length} 项';
          return Row(
            children: <Widget>[
              Icon(
                AppIcons.listChecks,
                size: AppIconSize.xs,
                color: tokens.primary,
              ),
              const SizedBox(width: AppSpacing.xs),
              Expanded(
                child: Text(
                  current.content,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: PartnerTypography.label,
                    color: tokens.textSecondary,
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.xs),
              Text(
                tail,
                style: TextStyle(
                  fontSize: PartnerTypography.label,
                  color: tokens.textTertiary,
                ),
              ),
            ],
          );
        }();
  final Widget? goalLine = goal == null
      ? null
      : Row(
          children: <Widget>[
            Icon(
              AppIcons.target,
              size: AppIconSize.xs,
              color: tokens.primary,
            ),
            const SizedBox(width: AppSpacing.xs),
            Expanded(
              child: Text(
                goal.goal.objective,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: PartnerTypography.label,
                  color: tokens.textSecondary,
                ),
              ),
            ),
          ],
        );
  return Container(
    width: double.infinity,
    padding: const EdgeInsets.symmetric(
      horizontal: AppSpacing.pageMargin,
      vertical: AppSpacing.xs,
    ),
    color: tokens.surfaceBase,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        ?goalLine,
        if (goalLine != null && todoLine != null)
          const SizedBox(height: AppSpacing.xs),
        ?todoLine,
      ],
    ),
  );
}

// ---------------------------------------------------------------------------
// 调试取证场景（仅调试构建）
//
// 从标题药丸长按的「七态取证」面板底部进入。这里手工造事件流与假回调，直接
// 复用生产部件（RemoteMessageStream / RemoteComposer / AppSendButton）渲染，
// 用来逐页拍对话流与输入栏的各状态。不接网关、不进产品路径。
// ---------------------------------------------------------------------------

/// 取证场景清单。
enum RemoteWorkbenchDebugScene {
  conversation('对话流全场景', '单行/多行气泡、连发接缝、换轮、跨日、diff 与长文本、脚注、动作四项'),
  composerShapes('输入栏四形态', '可发送（有内容/空）、生成中、已排队、已禁用，一行到底'),
  attachments('附件条', '图片、工作区文件、上传失败三种附件'),
  history('历史三态', '加载更早消息 / 正在加载 / 已到最早'),
  approvals('审批与提问卡', '电脑执行审批、电脑澄清提问、等待批准的工具卡'),
  longText('长文本全文', '工具结果截断与全文页'),
  detailTrace('详情 · 轨迹时间条', '每轮模型与工具耗时、进行中段不给结束时间'),
  detailChanges('详情 · 改动汇总与翻页', '文件数、增删行、逐文件 diff、翻页'),
  detailContext('详情 · 上下文用量条', '最近若干轮输入输出与缓存命中'),
  jobsLog('任务日志 · 多行与裁剪提示', '实时多行输出、自动滚底、更早日志已丢弃'),
  revokedBanner('对话 · 撤回提示条', '审批卡在电脑端处理或失效时的说明条'),
  sevenTabs('详情 · 七标签同屏', '轨迹/改动/文件/进度/上下文/子代理/插件七个标签');

  const RemoteWorkbenchDebugScene(this.title, this.subtitle);

  final String title;
  final String subtitle;
}

/// 8x8 蓝灰 PNG（附件缩略图占位，避免依赖相册）。
const String _kDebugPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAgAAAAICAIAAABLbSncAAAAEUlEQVR4nGOI6tmCFTEMLQkA9pFmgacc/VMAAAAASUVORK5CYII=';

const String _kDebugModel = 'deepseek-v4.1-flash-max';

/// 按 seq 递增写入事件流的小工具：把「时间 + 类型 + 数据」变成可 apply 的事件。
class _DebugLog {
  _DebugLog(this.transcript);

  final ChatTranscript transcript;
  int _seq = 0;

  int next(DateTime time, String type, Map<String, Object?> data) {
    _seq += 1;
    transcript.apply(
      SessionLogEvent.fromJson(<String, Object?>{
        'seq': _seq,
        'time': time.millisecondsSinceEpoch,
        'type': type,
        'data': data,
      }),
    );
    return _seq;
  }

  void turnStart(DateTime time, int turn) {
    next(time, 'turn/start', <String, Object?>{'turn': turn});
  }

  void turnEnd(DateTime time, int turn, String kind) {
    next(time, 'turn/end', <String, Object?>{
      'turn': turn,
      'reason': <String, Object?>{'kind': kind},
    });
  }

  void user(DateTime time, String id, String text) {
    next(time, 'user/message', <String, Object?>{
      'id': id,
      'role': 'user',
      'content': <Object?>[
        <String, Object?>{'type': 'text', 'text': text},
      ],
      'source': <String, Object?>{'kind': 'user'},
    });
  }

  void assistant(
    DateTime time, {
    required int turn,
    required int step,
    required String id,
    required String text,
    String reasoning = '',
    bool interrupted = false,
    String model = _kDebugModel,
    Map<String, Object?>? usage,
  }) {
    next(time, 'assistant/message', <String, Object?>{
      'turn': turn,
      'step': step,
      'interrupted': interrupted,
      'usage': ?usage,
      'message': <String, Object?>{
        'id': id,
        'role': 'assistant',
        'content': <Object?>[
          if (reasoning.isNotEmpty)
            <String, Object?>{'type': 'reasoning', 'text': reasoning},
          <String, Object?>{'type': 'text', 'text': text},
        ],
        'source': <String, Object?>{
          'kind': 'model',
          'provider': 'deepseek',
          'model': model,
        },
      },
    });
  }

  void toolCall(
    DateTime time, {
    required int turn,
    required int step,
    required String callId,
    required String name,
    required String arguments,
  }) {
    next(time, 'tool/call', <String, Object?>{
      'turn': turn,
      'step': step,
      'callId': callId,
      'name': name,
      'arguments': arguments,
    });
  }

  void toolResult(
    DateTime time, {
    required int turn,
    required int step,
    required String callId,
    required String text,
    Map<String, Object?>? meta,
    bool isError = false,
    Map<String, Object?>? error,
  }) {
    next(time, 'tool/result', <String, Object?>{
      'turn': turn,
      'step': step,
      'meta': ?meta,
      'error': ?error,
      'message': <String, Object?>{
        'id': 'r-$callId',
        'role': 'tool',
        'toolCallId': callId,
        'isError': isError,
        'content': <Object?>[
          <String, Object?>{'type': 'text', 'text': text},
        ],
        'source': <String, Object?>{'kind': 'tool'},
      },
    });
  }

  void todos(DateTime time, List<List<String>> items) {
    next(time, 'todo/write', <String, Object?>{
      'todos': <Object?>[
        for (final List<String> item in items)
          <String, Object?>{'content': item[0], 'status': item[1]},
      ],
    });
  }

  void goal(DateTime time, {required String objective, int revision = 1}) {
    _seq += 1;
    transcript.apply(
      UnknownEvent(_seq, time, 'goal/change', <String, Object?>{
        'goal': <String, Object?>{
          'id': 'debug-goal',
          'revision': revision,
          'objective': objective,
          'phase': 'active',
        },
        'roundsStarted': 2,
      }),
    );
  }

  void inboxQueued(DateTime time, List<String> texts) {
    next(time, 'agent/inbox/spliced', <String, Object?>{
      'target': 'next-turn',
      'start': 0,
      'removedCount': 0,
      'inserted': <Object?>[
        for (int i = 0; i < texts.length; i++)
          <String, Object?>{
            'id': 'queued-$i',
            'role': 'user',
            'content': <Object?>[
              <String, Object?>{'type': 'text', 'text': texts[i]},
            ],
            'source': <String, Object?>{'kind': 'user'},
          },
      ],
    });
  }
}

/// 420 行测试输出：同时越过 200 行与 16000 字两条截断线。
String _debugLongResult() {
  final StringBuffer buffer = StringBuffer();
  for (int i = 1; i <= 420; i++) {
    buffer.writeln('line $i: test/features/remote_workbench/case_$i.dart 通过');
  }
  return buffer.toString();
}

ChatTranscript _debugConversationTranscript() {
  final ChatTranscript transcript = ChatTranscript();
  final _DebugLog log = _DebugLog(transcript);
  final DateTime now = DateTime.now();
  final DateTime yesterday = now.subtract(const Duration(days: 1));
  DateTime at(DateTime day, int hour, int minute, int second) =>
      DateTime(day.year, day.month, day.day, hour, minute, second);

  // 第 1 轮（昨天）：单行气泡 + 工具卡 + 完整回合。
  log.turnStart(at(yesterday, 21, 12, 0), 1);
  log.user(at(yesterday, 21, 12, 3), 'du1', '帮我看下今天的构建日志');
  log.assistant(
    at(yesterday, 21, 12, 9),
    turn: 1,
    step: 1,
    id: 'da1',
    reasoning: '先看最近一次构建记录，确认失败落在哪一步。',
    text: '最近一次构建失败在依赖解析这一步，下面是具体行。',
  );
  log.toolCall(
    at(yesterday, 21, 12, 11),
    turn: 1,
    step: 1,
    callId: 'dcall-log',
    name: 'run_code',
    arguments: '{"command":"flutter build apk --flavor x64"}',
  );
  log.toolResult(
    at(yesterday, 21, 12, 19),
    turn: 1,
    step: 1,
    callId: 'dcall-log',
    text: '构建失败：依赖解析错误\n  at pubspec.yaml:42',
  );
  log.turnEnd(at(yesterday, 21, 12, 20), 1, 'completed');

  // 第 2 轮（昨天）：电脑重启导致中断 —— 脚注 + 已中断标记 + 系统句。
  log.turnStart(at(yesterday, 21, 20, 0), 2);
  log.user(at(yesterday, 21, 20, 4), 'du2', '这次失败能自动修吗');
  log.assistant(
    at(yesterday, 21, 20, 12),
    turn: 2,
    step: 1,
    id: 'da2',
    text: '我准备把依赖版本固定到 1.2.0 再跑一遍，',
    interrupted: true,
  );
  log.turnEnd(at(yesterday, 21, 20, 40), 2, 'interrupted');

  // 第 3 轮（今天）：多行气泡 + 连发接缝（8）+ 换轮间距（24）+ diff 工具卡。
  log.turnStart(at(now, 9, 2, 0), 3);
  log.user(at(now, 9, 2, 6), 'du3', '把刚才那个依赖问题修一下，\n顺便把改动整理成 diff 给我看。');
  log.user(at(now, 9, 2, 21), 'du4', '还有，别动锁文件里的其他条目。');
  log.assistant(
    at(now, 9, 2, 30),
    turn: 3,
    step: 1,
    id: 'da3',
    text: '先改 pubspec.yaml 里的版本约束。',
  );
  log.toolCall(
    at(now, 9, 2, 33),
    turn: 3,
    step: 1,
    callId: 'dcall-edit',
    name: 'edit',
    arguments: '{"path":"pubspec.yaml"}',
  );
  log.toolResult(
    at(now, 9, 2, 51),
    turn: 3,
    step: 1,
    callId: 'dcall-edit',
    text: '已更新 1 处',
    meta: <String, Object?>{
      'path': 'pubspec.yaml',
      'diff': '@@ -40,7 +40,7 @@\n dependencies:\n-  http: ^0.13.0\n+  http: ^1.2.0\n   path: ^1.8.0\n',
    },
  );
  log.turnEnd(at(now, 9, 3, 2), 3, 'completed');

  // 第 4 轮（今天）：超长工具结果 —— 截断 + 查看全文。
  log.turnStart(at(now, 9, 10, 0), 4);
  log.user(at(now, 9, 10, 3), 'du5', '再跑一遍完整测试');
  log.assistant(
    at(now, 9, 10, 8),
    turn: 4,
    step: 1,
    id: 'da4',
    text: '我先把完整测试跑一遍。',
  );
  log.toolCall(
    at(now, 9, 10, 10),
    turn: 4,
    step: 1,
    callId: 'dcall-test',
    name: 'run_code',
    arguments: '{"command":"flutter test"}',
  );
  log.toolResult(
    at(now, 9, 12, 40),
    turn: 4,
    step: 1,
    callId: 'dcall-test',
    text: _debugLongResult(),
  );
  // 轮末收口回复挂动作四项；待办与目标必须排在最后一个 turn/start 之后。
  log.assistant(at(now, 9, 12, 42), turn: 4, step: 1, id: 'da4b', text: '测试跑完了，输出贴在下面。');
  log.turnEnd(at(now, 9, 12, 44), 4, 'completed');
  log.todos(at(now, 9, 12, 50), <List<String>>[
    <String>['修掉依赖解析失败', 'completed'],
    <String>['补一条依赖回归测试', 'in_progress'],
    <String>['把 diff 贴进会话', 'pending'],
  ]);
  log.goal(at(now, 9, 12, 52), objective: '把依赖解析失败修掉并补一条回归测试');
  return transcript;
}

ChatTranscript _debugApprovalTranscript() {
  final ChatTranscript transcript = ChatTranscript();
  final _DebugLog log = _DebugLog(transcript);
  final DateTime now = DateTime.now();
  DateTime at(int hour, int minute, int second) =>
      DateTime(now.year, now.month, now.day, hour, minute, second);

  log.turnStart(at(10, 5, 0), 1);
  log.user(at(10, 5, 3), 'au1', '把生成的 APK 装到测试机上看一眼');
  log.assistant(
    at(10, 5, 9),
    turn: 1,
    step: 1,
    id: 'aa1',
    text: '安装要动设备，先请你批一下。',
  );
  log.toolCall(
    at(10, 5, 11),
    turn: 1,
    step: 1,
    callId: 'acall-install',
    name: 'run_code',
    arguments: '{"command":"adb install -r build/app.apk"}',
  );

  // 独立审批卡：callId 不与任何工具卡匹配，才会单独成卡。
  transcript.apply(
    ApprovalRequestedEvent(
      ApprovalRequest(
        eventId: 'a-approval-1',
        sessionId: 'debug-scene',
        toolName: 'run_code',
        callId: 'acall-standalone',
        reason: '运行 adb install 会改动设备上的应用',
        displayReason: const <String, String>{
          'zh': '这条命令会卸载设备上现有的应用再装新的，确认继续吗？',
        },
      ),
    ),
  );

  // 澄清提问卡。
  transcript.apply(
    UserQuestionRequestedEvent(
      UserQuestionRequest(
        eventId: 'a-question-1',
        sessionId: 'debug-scene',
        waitCallId: 'acall-ask',
        questions: <UserQuestion>[
          UserQuestion(
            id: 'q1',
            header: '装哪一版',
            question: '要装刚构建的 x64 调试包，还是先出一版 arm64 正式包？',
            detail: '正式包需要重新签名，大约多花两分钟。',
            options: const <QuestionOption>[
              QuestionOption('x64 调试包', '直接装，马上能看'),
              QuestionOption('arm64 正式包', '重新签名后再装'),
            ],
          ),
        ],
      ),
    ),
  );
  return transcript;
}

ChatTranscript _debugShortTranscript({bool hasMoreHistory = false}) {
  final ChatTranscript transcript = ChatTranscript();
  final _DebugLog log = _DebugLog(transcript);
  final DateTime now = DateTime.now();
  final DateTime base = DateTime(now.year, now.month, now.day, 8, 30, 0);
  log.turnStart(base, 1);
  log.user(base.add(const Duration(seconds: 3)), 'hu1', '帮我把工作区里没提交的改动列一下');
  log.assistant(
    base.add(const Duration(seconds: 12)),
    turn: 1,
    step: 1,
    id: 'ha1',
    text: '有 3 个文件改了、1 个目录是新增的，需要我一并提交吗？',
  );
  log.turnEnd(base.add(const Duration(seconds: 20)), 1, 'completed');
  transcript.hasMoreHistory = hasMoreHistory;
  return transcript;
}

/// 取证场景页：手工造事件流，直接渲染生产部件。
class RemoteWorkbenchDebugPage extends StatefulWidget {
  const RemoteWorkbenchDebugPage({
    super.key,
    required this.scene,
    this.gateway,
    this.sessionId,
  });

  final RemoteWorkbenchDebugScene scene;

  /// 「详情 / 工具箱」类场景要用的网关；为 null 时退回内置假网关。
  final RemoteWorkbenchGateway? gateway;

  /// 详情页要的会话 id；为 null 时用固定的取证假 id。
  final String? sessionId;

  @override
  State<RemoteWorkbenchDebugPage> createState() =>
      _RemoteWorkbenchDebugPageState();
}

class _RemoteWorkbenchDebugPageState extends State<RemoteWorkbenchDebugPage> {
  final Map<int, RemoteComposerDraft> _drafts = <int, RemoteComposerDraft>{};

  late ChatTranscript _transcript;
  int _historyVariant = 0;
  bool _historyLoading = false;
  String _lastQuote = '';

  /// 内置假网关：详情页与任务日志场景用，纯本地数据，不碰网络。
  _DebugGateway? _fakeGateway;

  Timer? _revokeTimer;

  RemoteWorkbenchGateway get _fake =>
      _fakeGateway ??= _DebugGateway();

  String get _debugSessionId => widget.sessionId ?? 'debug-scene-session';

  @override
  void initState() {
    super.initState();
    _transcript = _buildTranscript();
    _scheduleRevokedBanner();
  }

  @override
  void dispose() {
    _revokeTimer?.cancel();
    super.dispose();
  }

  /// 撤回提示条场景：审批卡出现 1.2 秒后由「电脑端」撤卡。
  ///
  /// 走 RemoteMessageStream 既有的 _ApprovalHoldController 撤卡路径：
  /// 待办审批离场后先留 800ms，再冒出「已在电脑端处理或失效」提示条。
  void _scheduleRevokedBanner() {
    if (widget.scene != RemoteWorkbenchDebugScene.revokedBanner) return;
    _revokeTimer = Timer(const Duration(milliseconds: 1200), () {
      if (!mounted) return;
      _transcript.apply(const HostRequestCancelledEvent('a-approval-1'));
      setState(() {});
    });
  }

  ChatTranscript _buildTranscript() {
    switch (widget.scene) {
      case RemoteWorkbenchDebugScene.conversation:
      case RemoteWorkbenchDebugScene.longText:
        return _debugConversationTranscript();
      case RemoteWorkbenchDebugScene.composerShapes:
      case RemoteWorkbenchDebugScene.attachments:
        return _debugShortTranscript();
      case RemoteWorkbenchDebugScene.history:
        return _debugShortTranscript(hasMoreHistory: true);
      case RemoteWorkbenchDebugScene.approvals:
      case RemoteWorkbenchDebugScene.revokedBanner:
        return _debugApprovalTranscript();
      case RemoteWorkbenchDebugScene.jobsLog:
        return _debugShortTranscript();
      case RemoteWorkbenchDebugScene.detailTrace:
      case RemoteWorkbenchDebugScene.detailChanges:
      case RemoteWorkbenchDebugScene.detailContext:
        return _debugDataPlaneTranscript();
      case RemoteWorkbenchDebugScene.sevenTabs:
        return _debugDataPlaneTranscript(withDispatchAndPlugin: true);
    }
  }

  RemoteComposerDraft _draft(int slot) =>
      _drafts[slot] ?? RemoteComposerDraft.empty;

  /// 取证用：直接切外观，走与设置页相同的写盘路径，切完立刻重建。
  Future<void> _switchPalette(String presetId) async {
    final AppearanceSettings next = await appearanceNotifier.value
        .setPalettePreset(presetId);
    appearanceNotifier.value = next;
    if (mounted) setState(() {});
  }

  Future<void> _switchThemeMode(AppearanceThemeMode mode) async {
    final AppearanceSettings next = await appearanceNotifier.value.setThemeMode(
      mode,
    );
    appearanceNotifier.value = next;
    if (mounted) setState(() {});
  }

  Widget _debugPaletteBadge(PartnerTokenColors tokens, String presetId) {
    final PalettePreset preset = PalettePresets.byId(presetId);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        for (final String slot in const <String>[
          'primary',
          'surfaceBase',
          'textPrimary',
        ])
          Container(
            width: AppIconSize.xxxs,
            height: AppIconSize.xxxs,
            margin: const EdgeInsets.only(left: AppSpacing.half),
            decoration: BoxDecoration(
              color: preset.light[slot] ?? tokens.textTertiary,
              shape: BoxShape.circle,
            ),
          ),
      ],
    );
  }

  String _debugPaletteTitle(String presetId) =>
      PalettePresets.byId(presetId).name;

  void _onDraftChanged(int slot, RemoteComposerDraft draft) {
    setState(() => _drafts[slot] = draft);
  }

  /// 假回调：取证只看渲染，不产生任何真实动作。
  Future<void> _noopSend(
    String text,
    List<PromptImage> images,
    PromptMode mode,
  ) async {}

  Future<CommandResult> _noopCommand(String line) async =>
      const CommandResult('debug-cmd', true, '仅取证，不执行');

  Future<List<FileReferenceCandidate>> _noopFiles(String query) async =>
      const <FileReferenceCandidate>[
        FileReferenceCandidate(
          path: 'lib/features/remote_workbench', // endpoint-exempt: 仓库相对路径，非端点
          isDirectory: true,
        ),
        FileReferenceCandidate(
          path: 'lib/widgets/common/app_send_button.dart',
          isDirectory: false,
        ),
      ];

  Future<List<RemoteSlashCommand>> _noopCommands() async =>
      const <RemoteSlashCommand>[
        RemoteSlashCommand(name: 'compact', description: '压缩上下文'),
        RemoteSlashCommand(name: 'goal', description: '查看当前目标'),
      ];

  Future<WorkspaceUploadedFile> _noopUpload(Uint8List bytes, String name, {String? ownerId}) async =>
      WorkspaceUploadedFile(name: name, path: name, bytes: bytes.length, ownerId: ownerId);

  @override
  Widget build(BuildContext context) {
    final PartnerTokenColors tokens = context.tokenColors;
    return Scaffold(
      backgroundColor: tokens.surfaceBase,
      body: Column(
        children: <Widget>[
          AppTopBar(
            title: '取证 · ${widget.scene.title}',
            leading: AppTopBarButton.back(context),
            menuItems: <AppOverflowMenuItem>[
              for (final PalettePreset preset in PalettePresets.all)
                AppOverflowMenuItem(
                  icon: AppIcons.appearance,
                  label: '配色 · ${_debugPaletteTitle(preset.id)}',
                  trailing: _debugPaletteBadge(tokens, preset.id),
                  onTap: () => _switchPalette(preset.id),
                ),
              AppOverflowMenuItem(
                icon: AppIcons.sun,
                label: '浅色',
                dividerBefore: true,
                onTap: () => _switchThemeMode(AppearanceThemeMode.light),
              ),
              AppOverflowMenuItem(
                icon: AppIcons.moon,
                label: '深色',
                onTap: () => _switchThemeMode(AppearanceThemeMode.dark),
              ),
            ],
          ),
          Expanded(child: _buildBody(tokens)),
        ],
      ),
    );
  }

  Widget _buildBody(PartnerTokenColors tokens) {
    switch (widget.scene) {
      case RemoteWorkbenchDebugScene.conversation:
        return _buildConversation(tokens);
      case RemoteWorkbenchDebugScene.composerShapes:
        return _buildComposerShapes(tokens);
      case RemoteWorkbenchDebugScene.attachments:
        return _buildAttachments(tokens);
      case RemoteWorkbenchDebugScene.history:
        return _buildHistory(tokens);
      case RemoteWorkbenchDebugScene.approvals:
        return _buildApprovals(tokens);
      case RemoteWorkbenchDebugScene.longText:
        return _buildLongText(tokens);
      case RemoteWorkbenchDebugScene.detailTrace:
        return _buildDetailScene(tokens, RemoteDetailTabKind.trace);
      case RemoteWorkbenchDebugScene.detailChanges:
        return _buildDetailScene(tokens, RemoteDetailTabKind.changes);
      case RemoteWorkbenchDebugScene.detailContext:
        return _buildDetailScene(tokens, RemoteDetailTabKind.context);
      case RemoteWorkbenchDebugScene.sevenTabs:
        return _buildDetailScene(tokens, RemoteDetailTabKind.trace);
      case RemoteWorkbenchDebugScene.jobsLog:
        return _buildJobsLogScene(tokens);
      case RemoteWorkbenchDebugScene.revokedBanner:
        return _buildRevokedBannerScene(tokens);
    }
  }

  // ---------------------------------------------------------------- 对话流

  Widget _buildConversation(PartnerTokenColors tokens) {
    return Column(
      children: <Widget>[
        if (_lastQuote.isNotEmpty)
          Container(
            width: double.infinity,
            color: tokens.surfaceSunken,
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.pageMargin,
              vertical: AppSpacing.xs,
            ),
            child: Text(
              '「引用」已写入输入栏：$_lastQuote',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: PartnerTypography.label,
                color: tokens.textSecondary,
              ),
            ),
          ),
        Expanded(child: _buildStream()),
        ?buildRemoteComposerDock(tokens, _transcript),
        _buildComposer(slot: 0, shape: RemoteComposerShape.canSend),
      ],
    );
  }

  Widget _buildStream({String? readOnlyReason, bool loadingMore = false}) {
    return RemoteMessageStream(
      transcript: _transcript,
      feedbackByMessageId: const <String, MessageFeedback>{},
      loadingMore: loadingMore,
      onLoadMore: () async {},
      onDecideApproval: (
        ApprovalRequest request,
        ApprovalDecision decision,
      ) async {},
      onAnswerQuestion: (
        UserQuestionRequest request,
        List<QuestionAnswer> answers,
      ) async {},
      onRejectQuestion: (UserQuestionRequest request) async {},
      onToggleFeedback: (String messageId, FeedbackRating rating) async {},
      onForkFromSeq: (int seq) async {},
      onSteerPending: (String itemId) async {},
      onRemovePending: (String itemId) async {},
      onRegenerate: (int seq) async {},
      onQuote: (String text) => setState(() => _lastQuote = text),
      readOnlyReason: readOnlyReason,
    );
  }

  // ---------------------------------------------------------------- 输入栏

  Widget _buildComposer({
    required int slot,
    required RemoteComposerShape shape,
    String? disabledReason,
    int queuedCount = 0,
  }) {
    return RemoteComposer(
      sessionId: 'debug-scene-$slot',
      shape: shape,
      connected: shape != RemoteComposerShape.disabled,
      supportsWorkspaceUpload: true,
      draft: _draft(slot),
      queuedCount: queuedCount,
      disabledReason: disabledReason,
      onDraftChanged: (RemoteComposerDraft draft) =>
          _onDraftChanged(slot, draft),
      onSend: _noopSend,
      onCancel: () async {},
      onExecuteCommand: _noopCommand,
      onLoadFileReferences: _noopFiles,
      onLoadCommands: _noopCommands,
      onUploadWorkspaceFile: _noopUpload,
      onListWorkspaceFiles: (String path) async =>
          const DshWorkspaceListing(path: '', entries: <DshWorkspaceEntry>[]),
    );
  }

  Widget _buildComposerShapes(PartnerTokenColors tokens) {
    _drafts.putIfAbsent(
      2,
      () => const RemoteComposerDraft(text: '把刚才那条命令再跑一遍'),
    );
    _drafts.putIfAbsent(3, () => const RemoteComposerDraft(text: '生成中也能先打字'));
    _drafts.putIfAbsent(4, () => const RemoteComposerDraft(text: '排队中的下一条'));
    _drafts.putIfAbsent(
      6,
      () =>
          const RemoteComposerDraft(text: '第一行写点东西\n第二行继续写\n第三行看圆角是不是变成 26 了'),
    );
    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _label(tokens, '可发送 · 空输入（发送键灰态）'),
          _buildComposer(slot: 1, shape: RemoteComposerShape.canSend),
          _label(tokens, '可发送 · 有输入（发送键实底）'),
          _buildComposer(slot: 2, shape: RemoteComposerShape.canSend),
          _label(tokens, '生成中（发送键变停止）'),
          _buildComposer(slot: 3, shape: RemoteComposerShape.generating),
          _label(tokens, '已排队 2 条'),
          _buildComposer(
            slot: 4,
            shape: RemoteComposerShape.queued,
            queuedCount: 2,
          ),
          _label(tokens, '已禁用（断线常驻）'),
          _buildComposer(
            slot: 5,
            shape: RemoteComposerShape.disabled,
            disabledReason: '电脑重启了，恢复连接后可继续输入',
          ),
          _label(tokens, '多行输入（胶囊圆角变 26，仍一行到底）'),
          _buildComposer(slot: 6, shape: RemoteComposerShape.canSend),
        ],
      ),
    );
  }

  Widget _buildAttachments(PartnerTokenColors tokens) {
    _drafts.putIfAbsent(7, () {
      final PromptImage image = PromptImage.fromBytes(
        base64Decode(_kDebugPngBase64),
        mediaType: 'image/png',
        name: 'screenshot.png',
      );
      return RemoteComposerDraft(
        text: '这几张一起看',
        attachments: <RemoteAttachmentDraft>[
          RemoteAttachmentDraft(
            id: 'att-image',
            kind: RemoteComposerAttachmentKind.image,
            name: 'screenshot.png',
            image: image,
          ),
          const RemoteAttachmentDraft(
            id: 'att-file-ok',
            kind: RemoteComposerAttachmentKind.workspaceFile,
            name: 'remote_composer.dart',
            workspacePath: 'lib/features/remote_workbench/remote_composer.dart',
          ),
          const RemoteAttachmentDraft(
            id: 'att-file-bad',
            kind: RemoteComposerAttachmentKind.workspaceFile,
            name: '未命名截图.png',
            state: RemoteAttachmentUploadState.failed,
            errorText: '上传失败',
          ),
        ],
      );
    });
    _drafts.putIfAbsent(
      8,
      () => const RemoteComposerDraft(
        text: '只挂一个失败的附件',
        attachments: <RemoteAttachmentDraft>[
          RemoteAttachmentDraft(
            id: 'att-only-bad',
            kind: RemoteComposerAttachmentKind.workspaceFile,
            name: 'docs/evidence/未命名截图.png',
            state: RemoteAttachmentUploadState.failed,
            errorText: '上传失败',
          ),
        ],
      ),
    );
    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _label(tokens, '附件条：图片 / 工作区文件 / 上传失败'),
          _buildComposer(slot: 7, shape: RemoteComposerShape.canSend),
          const SizedBox(height: AppSpacing.xl),
          _label(tokens, '单文件失败（重试入口）'),
          _buildComposer(slot: 8, shape: RemoteComposerShape.canSend),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------- 历史三态

  Widget _buildHistory(PartnerTokenColors tokens) {
    final String label = switch (_historyVariant) {
      0 => '当前：还有更早消息',
      1 => '当前：正在加载更早消息…',
      _ => '当前：已到最早',
    };
    return Column(
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.all(AppSpacing.md),
          child: AppButton(
            label: '$label，点我切换',
            variant: AppButtonVariant.secondary,
            onPressed: () => setState(() {
              _historyVariant = (_historyVariant + 1) % 3;
              _historyLoading = _historyVariant == 1;
              _transcript.hasMoreHistory = _historyVariant != 2;
            }),
          ),
        ),
        Expanded(child: _buildStream(loadingMore: _historyLoading)),
      ],
    );
  }

  // ---------------------------------------------------------------- 审批与提问

  Widget _buildApprovals(PartnerTokenColors tokens) {
    return Column(
      children: <Widget>[
        Expanded(child: _buildStream()),
        _buildComposer(slot: 9, shape: RemoteComposerShape.generating),
      ],
    );
  }

  // ---------------------------------------------------------------- 长文本

  Widget _buildLongText(PartnerTokenColors tokens) {
    final String text = _debugLongResult();
    return Column(
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.all(AppSpacing.md),
          child: AppButton(
            label: '打开全文页（${text.length} 字）',
            icon: AppIcons.maximize,
            onPressed: () => unawaited(
              openRemoteLongText(context, title: '返回结果', text: text),
            ),
          ),
        ),
        Expanded(child: _buildStream()),
      ],
    );
  }

  /// 详情类场景：外部给了真网关就用它，否则退回内置假网关。
  RemoteWorkbenchGateway get _detailGateway => widget.gateway ?? _fake;

  Widget _buildDetailScene(PartnerTokenColors tokens, RemoteDetailTabKind tab) {
    return Column(
      children: <Widget>[
        _debugNotice(
          tokens,
          widget.gateway == null
              ? '未传入网关：本地取证假数据，不连网络，也不读电脑端文件'
              : '已接入当前网关：若链路断开，列表类区域会如实报错',
        ),
        Expanded(
          child: RemoteSessionDetailPage(
            sessionId: _debugSessionId,
            sessionTitle: '取证会话 · 远控工作台',
            transcript: _transcript,
            gateway: _detailGateway,
            initialTab: tab,
          ),
        ),
      ],
    );
  }

  Widget _buildJobsLogScene(PartnerTokenColors tokens) {
    return Column(
      children: <Widget>[
        _debugNotice(
          tokens,
          '本地假网关：进入即自动落到运行中任务的日志页，并补一帧被裁剪的日志',
        ),
        Expanded(
          child: RemoteJobsPage(
            sessionId: _debugSessionId,
            gateway: _fake,
            initialJob: _DebugGateway.demoJob,
          ),
        ),
      ],
    );
  }

  Widget _buildRevokedBannerScene(PartnerTokenColors tokens) {
    return Column(
      children: <Widget>[
        _debugNotice(tokens, '审批卡先出现，1.2 秒后由电脑端撤卡，顶部冒出撤回提示条'),
        Expanded(child: _buildStream()),
      ],
    );
  }

  Widget _debugNotice(PartnerTokenColors tokens, String text) {
    return Container(
      width: double.infinity,
      color: tokens.surfaceSunken,
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.pageMargin,
        vertical: AppSpacing.xs,
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: PartnerTypography.caption,
          color: tokens.textSecondary,
        ),
      ),
    );
  }

  Widget _label(PartnerTokenColors tokens, String text) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.pageMargin,
        AppSpacing.md,
        AppSpacing.pageMargin,
        AppSpacing.xs,
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: PartnerTypography.label,
          color: tokens.textTertiary,
        ),
      ),
    );
  }
}

/// W4 数据面取证：四轮带用量的对话，工具结果里带三个文件的行级 diff。
///
/// 最后一轮故意停在工具调用之后、不给 `turn/end`：轨迹页据此显示为进行中，
/// 该轮全部段都不给结束时间，正好验证「进行中段不给结束时间」。
ChatTranscript _debugDataPlaneTranscript({bool withDispatchAndPlugin = false}) {
  final ChatTranscript transcript = ChatTranscript();
  final _DebugLog log = _DebugLog(transcript);
  final DateTime base = DateTime.now().subtract(const Duration(minutes: 14));
  DateTime at(int minutes, int seconds) =>
      base.add(Duration(minutes: minutes, seconds: seconds));

  // 第 1 轮：模型 6 秒 + 工具 12 秒（短条）。
  log.turnStart(at(0, 0), 1);
  log.user(at(0, 2), 'dp-u1', '任务日志页的多行输出和裁剪提示还没做完吧？');
  log.assistant(
    at(0, 8),
    turn: 1,
    step: 1,
    id: 'dp-a1',
    reasoning: '先确认任务日志页怎么消费 job/follow 帧，再补裁剪提示。',
    text: '多行输出已经在追加了，缺的是裁剪提示，我补上。',
    usage: <String, Object?>{
      'inputTokens': 3120,
      'outputTokens': 268,
      'cacheReadTokens': 2880,
      'cacheWriteTokens': 0,
    },
  );
  log.toolCall(
    at(0, 9),
    turn: 1,
    step: 1,
    callId: 'dp-c1',
    name: 'edit',
    arguments: '{"path":"lib/features/remote_workbench/remote_jobs_page.dart"}',
  );
  log.toolResult(
    at(0, 21),
    turn: 1,
    step: 1,
    callId: 'dp-c1',
    text: '已更新 1 处（+4 -1）',
    meta: <String, Object?>{
      'path': 'lib/features/remote_workbench/remote_jobs_page.dart',
      'diff': '@@ -649,3 +649,9 @@\n'
          '           if (_lossy)\n'
          '             Padding(\n'
          '-              child: Text(部分更早日志已因长度上限被裁剪),\n'
          '+              padding: const EdgeInsets.symmetric(\n'
          '+                horizontal: AppSpacing.pageMargin,\n'
          '+              ),\n'
          '+              child: Text(部分更早日志已因长度上限被裁剪),\n'
          '             ),\n',
    },
  );
  log.turnEnd(at(0, 22), 1, 'completed');

  // 第 2 轮：模型 5 秒 + 工具 14 秒（中条）。
  log.turnStart(at(2, 0), 2);
  log.user(at(2, 3), 'dp-u2', '审批卡被电脑端撤掉了，手机上还挂着，加个提示条吧。');
  log.assistant(
    at(2, 8),
    turn: 2,
    step: 1,
    id: 'dp-a2',
    reasoning: '审批离开待办后留一小段宽限，再冒提示条，避免一闪而过。',
    text: '撤卡后先留 800 毫秒，再在顶部冒一条说明。',
    usage: <String, Object?>{
      'inputTokens': 4280,
      'outputTokens': 512,
      'cacheReadTokens': 3960,
      'cacheWriteTokens': 128,
    },
  );
  log.toolCall(
    at(2, 9),
    turn: 2,
    step: 1,
    callId: 'dp-c2',
    name: 'edit',
    arguments: '{"path":"lib/features/remote_workbench/remote_message_stream.dart"}',
  );
  log.toolResult(
    at(2, 23),
    turn: 2,
    step: 1,
    callId: 'dp-c2',
    text: '已更新 1 处（+5 -1）',
    meta: <String, Object?>{
      'path': 'lib/features/remote_workbench/remote_message_stream.dart',
      'diff': '@@ -1301,5 +1301,13 @@\n'
          '   void project(List<ApprovalRequest> liveRequests) {\n'
          '-    _banners.clear();\n'
          '+    for (final _HeldCard card in _held) {\n'
          '+      if (liveRequests.contains(card.request)) continue;\n'
          '+      if (now.difference(card.shownAt) < holdWindow) continue;\n'
          '+      _banners.add(这条审批已在电脑端处理或失效);\n'
          '+    }\n',
    },
  );
  log.turnEnd(at(2, 24), 2, 'completed');

  // 第 3 轮：模型 9 秒 + 工具 32 秒 + 工具 13 秒（长条）。
  log.turnStart(at(5, 0), 3);
  log.user(at(5, 4), 'dp-u3', '详情页的改动汇总要能翻页，一屏只看一个文件。');
  log.assistant(
    at(5, 13),
    turn: 3,
    step: 1,
    id: 'dp-a3',
    reasoning: '汇总卡只报文件数与增删行，逐文件正文交给翻页器。',
    text: '汇总卡报总数，正文一页一个文件，翻页器在底部。',
    usage: <String, Object?>{
      'inputTokens': 5640,
      'outputTokens': 908,
      'cacheReadTokens': 5120,
      'cacheWriteTokens': 256,
      'reasoningTokens': 320,
    },
  );
  log.toolCall(
    at(5, 14),
    turn: 3,
    step: 1,
    callId: 'dp-c3',
    name: 'write',
    arguments: '{"path":"lib/devtest/remote_workbench_debug_scenes.dart"}',
  );
  log.toolResult(
    at(5, 46),
    turn: 3,
    step: 1,
    callId: 'dp-c3',
    text: '已写入 1 个文件（+2 -0）',
    meta: <String, Object?>{
      'path': 'lib/devtest/remote_workbench_debug_scenes.dart',
      'diff': '@@ -1,4 +1,7 @@\n'
          ' /// 取证场景\n'
          '+///\n'
          '+/// 新增详情七标签与任务日志场景。\n'
          '+// 仅取证用，release 不可达\n',
    },
  );
  log.toolCall(
    at(5, 47),
    turn: 3,
    step: 2,
    callId: 'dp-c4',
    name: 'edit',
    arguments: '{"path":"lib/features/remote_workbench/remote_jobs_page.dart"}',
  );
  log.toolResult(
    at(6, 0),
    turn: 3,
    step: 2,
    callId: 'dp-c4',
    text: '已更新 1 处（+3 -0）',
    meta: <String, Object?>{
      'path': 'lib/features/remote_workbench/remote_jobs_page.dart',
      'diff': '@@ -120,3 +120,6 @@\n'
          '   const RemoteJobsPage({\n'
          '+    this.initialJob,\n'
          '+    // 仅取证用：进入即自动落到该任务的日志页。\n'
          '+    this.initialJobOld,\n',
    },
  );
  log.turnEnd(at(6, 1), 3, 'completed');

  // 第 4 轮：进行中。没有 turn/end，工具结果之后不再有闭合事件。
  log.turnStart(at(11, 0), 4);
  log.user(at(11, 2), 'dp-u4', '把七个标签凑齐，我要一屏拍到标签栏。');
  log.assistant(
    at(11, 9),
    turn: 4,
    step: 1,
    id: 'dp-a4',
    reasoning: '子代理与插件两个标签要证据：派发工具调用 + 插件挂钩事件。',
    text: '补一条派发与一条插件挂钩，标签栏就该齐七个了。',
    usage: <String, Object?>{
      'inputTokens': 6010,
      'outputTokens': 431,
      'cacheReadTokens': 5760,
      'cacheWriteTokens': 192,
    },
  );
  log.toolCall(
    at(11, 10),
    turn: 4,
    step: 1,
    callId: 'dp-c5',
    name: 'read',
    arguments: '{"path":"lib/features/remote_workbench/remote_session_detail_page.dart"}',
  );
  log.toolResult(
    at(11, 27),
    turn: 4,
    step: 1,
    callId: 'dp-c5',
    text: '已读 1 个文件共 1188 行',
    meta: <String, Object?>{
      'path': 'lib/features/remote_workbench/remote_session_detail_page.dart',
    },
  );
  log.toolCall(
    at(11, 29),
    turn: 4,
    step: 2,
    callId: 'dp-c6',
    name: 'grep',
    arguments: '{"pattern":"_visibleTabs"}',
  );

  if (withDispatchAndPlugin) {
    // 子代理标签（派发类工具调用）与插件标签（hook/invoked 且载荷含 plugin）。
    log.toolCall(
      at(11, 31),
      turn: 4,
      step: 3,
      callId: 'dp-c7',
      name: 'subagent',
      arguments: '{"description":"取证截图","prompt":"拍到七个标签"}',
    );
    log.next(at(11, 32), 'hook/invoked', <String, Object?>{
      'hook': 'dsh-plugin-hotloop',
      'plugin': 'dsh-hotloop-scene',
      'phase': 'before-tool',
      'callId': 'dp-c7',
    });
    log.next(at(11, 33), 'hook/result', <String, Object?>{
      'hook': 'dsh-plugin-hotloop',
      'plugin': 'dsh-hotloop-scene',
      'phase': 'before-tool',
      'ok': true,
    });
  }

  return transcript;
}

/// 取证假网关不产生真实动作：场景没用到的方法一律抛这个，绝不假装成功。
Never _debugUnsupported() =>
    throw UnimplementedError('取证假网关不产生真实动作');

/// 详情 / 任务日志场景用的本地假网关。
///
/// 只在 lib/devtest 下、只被 kDebugMode 分支呼起，release 构建不可达。
/// 未实现的能力统一抛 [_debugUnsupported]，不伪造成功。
class _DebugGateway extends RemoteWorkbenchGateway {
  final StreamController<HostLinkState> _linkCtrl =
      StreamController<HostLinkState>.broadcast();

  /// 任务日志场景的演示任务：运行中，用来点进日志页。
  static JobInfo get demoJob => JobInfo(
        id: 'debug-job-1',
        kind: 'exec',
        label: 'flutter build apk --debug --flavor x64',
        status: 'running',
        detail: '已输出 82 行，仍在追加',
        startedAt: DateTime.now().subtract(const Duration(minutes: 3)),
        outputBytes: 6144,
      );

  @override
  HostLinkState get linkState => HostLinkState.connected;

  @override
  Stream<HostLinkState> get linkStates => _linkCtrl.stream;

  @override
  String get transportPath => 'lan';

  @override
  String? get activeHostId => 'debug-host';

  @override
  String? get activeHostName => '取证电脑';

  @override
  bool get isConnected => true;

  @override
  bool get supportsWorkspaceUpload => true;

  @override
  List<RemoteLogRecord> get diagnosticRecords => const <RemoteLogRecord>[];

  @override
  bool get canChangeGoal => true;

  @override
  bool get canOpenDshWeb => true;

  @override
  bool get canTransferExport => false;

  // ── 详情页与任务日志场景真正用到的方法 ──

  @override
  Future<List<SubagentCatalogEntry>> listSubagents(String sessionId) async =>
      const <SubagentCatalogEntry>[
        SubagentCatalogEntry(
          id: 'debug-sub-1',
          mode: SubagentMode.continuable,
          label: '代码调研子智能体',
        ),
        SubagentCatalogEntry(
          id: 'debug-sub-2',
          mode: SubagentMode.oneShot,
          label: '一次性日志巡检',
        ),
        SubagentCatalogEntry(
          id: 'debug-sub-3',
          mode: SubagentMode.oneShot,
          label: '截图取证',
        ),
      ];

  @override
  Future<DshWorkspaceListing> listWorkspaceFiles(
    String sessionId, [
    String path = '.',
  ]) async =>
      DshWorkspaceListing(path: path, entries: const <DshWorkspaceEntry>[]);

  @override
  Future<SessionProjections?> loadSessionProjections(String sessionId) async =>
      null;

  @override
  Stream<List<JobInfo>> watchJobs(String sessionId) async* {
    yield <JobInfo>[demoJob];
  }

  @override
  Stream<JobFrame> followJob(
    String sessionId,
    String jobId, {
    int? from,
  }) async* {
    yield JobOpened(demoJob);
    for (final List<JobChunk> batch in _debugJobLogBatches()) {
      await Future<void>.delayed(const Duration(milliseconds: 40));
      yield JobOutput(batch);
    }
    // 最后一帧标 lossy：页面据此显示「部分更早日志已因长度上限被裁剪」。
    yield JobOutput(const <JobChunk>[
      JobChunk(text: '（以上为最近输出，更早的行已被裁剪）', gapBefore: true),
    ], lossy: true);
  }

  // ── 以下场景未用到：一律抛错，不留假成功 ──

  @override
  Future<List<RemoteHost>> listHosts() async => _debugUnsupported();

  @override
  Future<void> connectHost(RemoteHost host) async => _debugUnsupported();

  @override
  Future<void> connectConfiguredHost() async => _debugUnsupported();

  @override
  Future<RemoteNetworkStatus?> inspectNetwork() async => _debugUnsupported();

  @override
  bool reconnectLink() => _debugUnsupported();

  @override
  Future<RemoteDrawerSnapshot> loadDrawerSnapshot() async => _debugUnsupported();

  @override
  Future<List<({String sessionId, String snippet})>> searchSessions(String query) async => _debugUnsupported();

  @override
  Future<({List<RemoteSessionSummary> items, bool hasMore})>
      searchSessionsPage(String query) async => _debugUnsupported();

  @override
  Future<SessionCreated> createSession({String? cwd, String? workspaceId, String? agentPreset}) async => _debugUnsupported();

  @override
  Future<Workspace> createWorkspace(String path) async => _debugUnsupported();

  @override
  Future<void> renameWorkspace(String workspaceId, String title) async => _debugUnsupported();

  @override
  Future<void> deleteWorkspace(String workspaceId) async => _debugUnsupported();

  @override
  Future<DirectoryListing> listDirectory([String? path]) async => _debugUnsupported();

  @override
  Future<List<AgentPresetInfo>> listAgentPresets() async => _debugUnsupported();

  @override
  Future<RemotePermissionCatalog> permissionPresets() async => _debugUnsupported();

  @override
  Future<void> setPermissionPreset(String sessionId, String preset) async => _debugUnsupported();

  @override
  Future<ModelCatalog> listModels() async => _debugUnsupported();

  @override
  Future<ModelSelection> setModel(String sessionId, {required String provider, required String model, String? reasoningEffort}) async => _debugUnsupported();

  @override
  Future<void> renameSession(String sessionId, String title) async => _debugUnsupported();

  @override
  Future<String> forkSession(String sessionId, {int? atSeq}) async => _debugUnsupported();

  @override
  Future<void> archiveSession(String sessionId) async => _debugUnsupported();

  @override
  Future<void> unarchiveSession(String sessionId) async => _debugUnsupported();

  @override
  Future<void> pinSession(String sessionId) async => _debugUnsupported();

  @override
  Future<void> unpinSession(String sessionId) async => _debugUnsupported();

  @override
  Stream<DshEvent> watchSession(String sessionId) => _debugUnsupported();

  @override
  Future<HistoryPage> loadBefore(String sessionId, {required int beforeSeq, int maxMessages = 20}) async => _debugUnsupported();

  @override
  Future<String> prompt(String sessionId, String text, {List<PromptImage> images = const <PromptImage>[], PromptMode mode = PromptMode.queue}) async => _debugUnsupported();

  @override
  Future<void> cancel(String sessionId) async => _debugUnsupported();

  @override
  Future<void> updateQueuedPrompt(String sessionId, String itemId, {String? editText, bool remove = false, bool steer = false}) async => _debugUnsupported();

  @override
  Future<CommandResult> executeCommand(String sessionId, String line) async => _debugUnsupported();

  @override
  Future<List<RemoteSlashCommand>> listCommands(String sessionId) async => _debugUnsupported();

  @override
  Future<List<FileReferenceCandidate>> fileReferences(String sessionId, String query) async => _debugUnsupported();

  @override
  Future<WorkspaceUploadedFile> uploadWorkspaceFile(String sessionId, Uint8List bytes, {required String name, String? placement, String? ownerId, void Function(int sentBytes, int totalBytes)? onProgress}) async => _debugUnsupported();

  @override
  Future<void> respondApproval(ApprovalRequest request, ApprovalDecision decision) async => _debugUnsupported();

  @override
  Future<void> answerQuestion(UserQuestionRequest request, List<QuestionAnswer> answers) async => _debugUnsupported();

  @override
  Future<void> rejectQuestion(UserQuestionRequest request) async => _debugUnsupported();

  @override
  Future<List<MessageFeedback>> listMessageFeedback(String sessionId) async => _debugUnsupported();

  @override
  Future<MessageFeedback> putMessageFeedback(String sessionId, String messageId, FeedbackRating rating, {required String? ifVersion}) async => _debugUnsupported();

  @override
  Future<void> deleteMessageFeedback(String sessionId, String messageId, {required String ifVersion}) async => _debugUnsupported();

  @override
  Future<DshWorkspaceText> readWorkspaceText(String sessionId, String path, {int offset = 1, int limit = 400}) async => _debugUnsupported();

  @override
  Future<DshFileStat> statWorkspaceFile(String sessionId, String path) async => _debugUnsupported();

  @override
  Future<({Uint8List pdf, List<String> missingFonts})> renderOfficePdf(String sessionId, String path) async => _debugUnsupported();

  @override
  Future<GoalView> createGoal(String sessionId, String objective, {int? maxGoalRounds}) async => _debugUnsupported();

  @override
  Future<GoalView> editGoal(String sessionId, GoalRef ref, {String? objective, int? maxGoalRounds}) async => _debugUnsupported();

  @override
  Future<GoalView> pauseGoal(String sessionId, GoalRef ref) async => _debugUnsupported();

  @override
  Future<GoalView> resumeGoal(String sessionId, GoalRef ref) async => _debugUnsupported();

  @override
  Future<GoalView> completeGoal(String sessionId, GoalRef ref) async => _debugUnsupported();

  @override
  Future<GoalRef> clearGoal(String sessionId, GoalRef ref) async => _debugUnsupported();

  @override
  Future<String> promptSubagent(SubagentAddress route, String text) async => _debugUnsupported();

  @override
  Future<void> interruptSubagent(SubagentAddress route) async => _debugUnsupported();

  @override
  Future<List<ScheduleTask>> scheduleCatalog() async => _debugUnsupported();

  @override
  Future<ScheduleHistory> scheduleHistory(ScheduleTask task, {int limit = 20, String? before}) async => _debugUnsupported();

  @override
  Future<ScheduleUpdate> updateSchedule(ScheduleTask task, {String? title, String? prompt}) async => _debugUnsupported();

  @override
  Future<bool> deleteSchedule(ScheduleTask task) async => _debugUnsupported();

  @override
  Future<List<SkillInfo>> listSkills(String sessionId) async => _debugUnsupported();

  @override
  Future<AgentPresetDocument> readAgentPreset(String id) async => _debugUnsupported();

  @override
  Future<void> setDefaultAgentPreset(String id) async => _debugUnsupported();

  @override
  Future<List<PluginBundle>> listBundles() async => _debugUnsupported();

  @override
  Future<List<PluginEntry>> listPlugins() async => _debugUnsupported();

  @override
  Future<PluginInventory> pluginInventory() async => _debugUnsupported();

  @override
  Future<PluginOperationResult> setBundleEnabled(String name, bool enabled) async => _debugUnsupported();

  @override
  Future<PluginOperationResult> setPluginEnabled(String entryId, bool enabled) async => _debugUnsupported();

  @override
  Future<List<({String id, String name})>> listProviders() async => _debugUnsupported();

  @override
  Future<List<ConfigurableProvider>> listConfigurableProviders() async => _debugUnsupported();

  @override
  Future<Map<String, CredentialStatus>> describeCredentials(List<String> refs) async => _debugUnsupported();

  @override
  Future<void> setProviderKey(
    String apiKey, {
    String ref = 'DEEPSEEK_API_KEY',
  }) async =>
      _debugUnsupported();

  @override
  Future<void> clearProviderKey({String ref = 'DEEPSEEK_API_KEY'}) async =>
      _debugUnsupported();

  @override
  Future<SettingsDescription> describeSettings() async => _debugUnsupported();

  @override
  Future<SettingsSection> mutateSettings(String ns, List<SettingsOp> ops, {int? expectedRevision}) async => _debugUnsupported();

  @override
  Future<Uri> openDshWebUrl() async => _debugUnsupported();

  @override
  Future<SessionTransferData?> exportSessionSnapshot(String sessionId) async => _debugUnsupported();

  @override
  Future<String> transferTranscriptToHost({
    required RemoteHost targetHost,
    required String title,
    required String summaryPrompt,
    String? workspacePath,
  }) async =>
      _debugUnsupported();

}

/// 任务日志场景的演示输出：七批、每批十行，累计 70 行，超过日志页的行数上限，
/// 足以让「更早日志已丢弃」的裁剪提示与自动滚底都能被拍到。
List<List<JobChunk>> _debugJobLogBatches() {
  const List<String> heads = <String>[
    'Resolving dependencies...',
    'Got dependencies in 2.1s',
    'Compiling lib/main.dart for the x64 target...',
    'Building build/app/outputs/flutter-apk/app-x64-debug.apk',
    'Running Gradle task assembleX64Debug...',
    'Gradle task assembleX64Debug succeeded in 41.2s',
    'Installing build/app/outputs/flutter-apk/app-x64-debug.apk...',
  ];
  final List<List<JobChunk>> batches = <List<JobChunk>>[];
  int line = 0;
  for (int batch = 0; batch < 7; batch++) {
    final List<JobChunk> chunks = <JobChunk>[];
    for (int k = 0; k < 10; k++) {
      line++;
      final String clock = (line % 60).toString().padLeft(2, '0');
      chunks.add(
        JobChunk(
          text: '[12:04:$clock] ${heads[line % heads.length]}（第 $line 行）',
          channel: line % 4 == 0 ? 'stderr' : 'stdout',
        ),
      );
    }
    batches.add(chunks);
  }
  return batches;
}

/// 页面侧入口一：一排取证按钮，每项对应一个场景，点击进入该场景。
Widget buildRemoteWorkbenchDebugBar(
  BuildContext context, {
  required RemoteWorkbenchGateway? gateway,
  required String? sessionId,
}) {
  return SizedBox(
    height: 56,
    child: ListView.separated(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.pageMargin,
        vertical: AppSpacing.xs,
      ),
      itemCount: RemoteWorkbenchDebugScene.values.length,
      separatorBuilder: (BuildContext context, int index) =>
          const SizedBox(width: AppSpacing.xs),
      itemBuilder: (BuildContext context, int index) {
        final RemoteWorkbenchDebugScene scene =
            RemoteWorkbenchDebugScene.values[index];
        return AppButton(
          label: scene.title,
          onPressed: () => openRemoteWorkbenchDebugScene(
            context,
            scene,
            gateway: gateway,
            sessionId: sessionId,
          ),
        );
      },
    ),
  );
}

/// 页面侧入口二：直接打开单个取证场景。
void openRemoteWorkbenchDebugScene(
  BuildContext context,
  RemoteWorkbenchDebugScene scene, {
  RemoteWorkbenchGateway? gateway,
  String? sessionId,
}) {
  unawaited(
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => RemoteWorkbenchDebugPage(
          scene: scene,
          gateway: gateway,
          sessionId: sessionId,
        ),
      ),
    ),
  );
}

