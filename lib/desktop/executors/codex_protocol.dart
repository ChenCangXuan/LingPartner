/// 纯协议读取。此库不会拉起进程、获取权限、发送命令或把回显当成任务完成。
library;

import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

part 'codex_rpc.dart';
part 'codex_frames.dart';
part 'codex_receipts.dart';

typedef CodexObject = Map<String, Object?>;

String? _nonEmpty(Object? value) =>
    value is String && value.isNotEmpty ? value : null;

enum CodexBatchPosition {
  invalid,
  differentEpoch,
  older,
  duplicate,
  next,
  gap;

  /// 仅用于比较同代和单调性。只有 next 能在没有补查时推进已处理位置。
  bool get nonRegressing => this == duplicate || this == next || this == gap;
  bool get canAdvance => this == next;
}

enum CodexThreadPhase { unknown, notLoaded, idle, active, systemError }

final class CodexThreadStatus {
  const CodexThreadStatus._(this.threadId, this.phase, this.waiting);

  factory CodexThreadStatus.read(Object? value) {
    final row = CodexProtocol.object(value);
    final thread = CodexProtocol.object(row?['thread']);
    final status = CodexProtocol.object(row?['status']);
    final phase = switch (status?['type']) {
      'notLoaded' => CodexThreadPhase.notLoaded,
      'idle' => CodexThreadPhase.idle,
      'active' => CodexThreadPhase.active,
      'systemError' => CodexThreadPhase.systemError,
      _ => CodexThreadPhase.unknown,
    };
    final flags = status?['activeFlags'];
    return CodexThreadStatus._(
      _nonEmpty(thread?['id']) ?? _nonEmpty(row?['threadId']),
      phase,
      phase == CodexThreadPhase.active &&
          flags is List &&
          (flags.contains('waitingOnApproval') ||
              flags.contains('waitingOnUserInput')),
    );
  }

  final String? threadId;
  final CodexThreadPhase phase;
  final bool waiting;
  bool get active => phase == CodexThreadPhase.active;
  bool get stopped =>
      phase == CodexThreadPhase.idle || phase == CodexThreadPhase.systemError;
}

final class CodexTurnFacts {
  const CodexTurnFacts._(this.turnId, this.status, this.error, this.durationMs);

  factory CodexTurnFacts.read(Object? value) {
    final row = CodexProtocol.object(value);
    final turn = CodexProtocol.object(row?['turn']);
    final duration = turn?['durationMs'] ?? row?['durationMs'];
    return CodexTurnFacts._(
      _nonEmpty(turn?['id']) ?? _nonEmpty(row?['turnId']),
      _nonEmpty(turn?['status']) ?? _nonEmpty(row?['status']),
      _nonEmpty(CodexProtocol.object(turn?['error'])?['message']),
      duration is num && duration.isFinite && duration >= 0 ? duration : null,
    );
  }

  final String? turnId;
  final String? status;
  final String? error;
  final num? durationMs;
  bool get terminal =>
      turnId != null &&
      const {'completed', 'interrupted', 'failed'}.contains(status);
}

abstract final class CodexProtocol {
  static CodexObject? object(Object? value) =>
      value is CodexObject ? value : null;

  /// 与上游批次准入一致：只比较会话代次和已处理位置，不把跳号当成越界。
  static bool admitsBatch({
    required String? epoch,
    int? appliedSequence,
    required String incomingEpoch,
    required int sequence,
  }) =>
      epoch == incomingEpoch &&
      !(appliedSequence != null && sequence < appliedSequence);

  static CodexBatchPosition position({
    required String epoch,
    required int applied,
    required String incomingEpoch,
    required int sequence,
  }) {
    if (epoch.trim().isEmpty ||
        incomingEpoch.trim().isEmpty ||
        applied < 0 ||
        sequence < 0) {
      return CodexBatchPosition.invalid;
    }
    if (epoch != incomingEpoch) return CodexBatchPosition.differentEpoch;
    if (sequence < applied) return CodexBatchPosition.older;
    if (sequence == applied) return CodexBatchPosition.duplicate;
    return sequence == applied + 1
        ? CodexBatchPosition.next
        : CodexBatchPosition.gap;
  }

  static String? textContent(Object? item, {String key = 'content'}) {
    final content = object(item)?[key];
    if (content is String) return content.isEmpty ? null : content;
    if (content is! List) return null;
    final parts = <String>[];
    for (final part in content) {
      final text = part is String ? part : object(part)?['text'];
      if (text is String && text.isNotEmpty) parts.add(text);
    }
    return parts.isEmpty ? null : parts.join('\n');
  }

  /// 仅返回无表单调用的候选选项。执行前仍需核对身份、待办修订与用户选择。
  static List<String>? mcpApprovalOptions(Object? params) {
    final row = object(params);
    final meta = object(row?['_meta']);
    if (row == null ||
        meta == null ||
        meta['codex_approval_kind'] != 'mcp_tool_call') {
      return null;
    }
    if (row.containsKey('mode') && row['mode'] != 'form') return null;
    if (row['requestedSchema'] != null) {
      final schema = object(row['requestedSchema']);
      if (schema == null ||
          schema['type'] != 'object' ||
          object(schema['properties'])?.isEmpty != true ||
          schema.keys.any(
            (key) => !const {
              'type',
              'properties',
              'required',
              'additionalProperties',
            }.contains(key),
          )) {
        return null;
      }
      final required = schema['required'];
      if (schema.containsKey('required') &&
          (required is! List || required.isNotEmpty)) {
        return null;
      }
      if (schema.containsKey('additionalProperties') &&
          schema['additionalProperties'] != false) {
        return null;
      }
    }
    final persist = meta['persist'];
    return persist == 'session' ||
            (persist is List && persist.contains('session'))
        ? const ['accept', 'acceptForSession', 'cancel']
        : const ['accept', 'cancel'];
  }

  /// Codex CLI 0.167 通知名称。名称只用来分类，不能据此信任载荷。
  static const notifications = <String>{
    'error',
    'thread/started',
    'thread/status/changed',
    'thread/readState/changed',
    'thread/archived',
    'thread/deleted',
    'thread/unarchived',
    'thread/closed',
    'thread/reverted',
    'skills/changed',
    'thread/name/updated',
    'thread/section/changed',
    'thread/attachment/updated',
    'thread/goal/updated',
    'thread/prediction/updated',
    'thread/goal/cleared',
    'thread/queue/changed',
    'project/changed',
    'thread/project/updated',
    'thread/environment/connected',
    'thread/environment/disconnected',
    'thread/settings/updated',
    'thread/tokenUsage/updated',
    'turn/started',
    'hook/started',
    'turn/completed',
    'hook/completed',
    'turn/diff/updated',
    'turn/plan/updated',
    'item/started',
    'item/autoApprovalReview/started',
    'item/autoApprovalReview/completed',
    'autoApprovalReview/strictReviewRequired',
    'item/completed',
    'rawResponseItem/completed',
    'rawResponse/completed',
    'item/agentMessage/delta',
    'item/plan/delta',
    'command/exec/outputDelta',
    'process/outputDelta',
    'process/exited',
    'item/commandExecution/outputDelta',
    'item/commandExecution/terminalInteraction',
    'item/fileChange/outputDelta',
    'item/fileChange/patchUpdated',
    'serverRequest/resolved',
    'item/mcpToolCall/progress',
    'mcpServer/oauthLogin/completed',
    'mcpServer/startupStatus/updated',
    'mcpServer/event/stream/notification',
    'account/updated',
    'account/gatewayOAuth/changed',
    'account/rateLimits/updated',
    'app/list/updated',
    'remoteControl/status/changed',
    'externalAgentConfig/import/progress',
    'externalAgentConfig/import/completed',
    'fs/changed',
    'item/reasoning/summaryTextDelta',
    'item/reasoning/summaryPartAdded',
    'item/reasoning/textDelta',
    'thread/compacted',
    'model/rerouted',
    'model/verification',
    'modelProvider/authRecoveryStarted',
    'modelProvider/authRecoveryCompleted',
    'turn/moderationMetadata',
    'model/safetyBuffering/updated',
    'warning',
    'guardianWarning',
    'deprecationNotice',
    'configWarning',
    'fuzzyFileSearch/sessionUpdated',
    'fuzzyFileSearch/sessionCompleted',
    'thread/realtime/started',
    'thread/realtime/itemAdded',
    'thread/realtime/item/started',
    'thread/realtime/item/transcript/delta',
    'thread/realtime/item/completed',
    'thread/realtime/transcript/delta',
    'thread/realtime/transcript/done',
    'thread/realtime/outputAudio/delta',
    'thread/realtime/sdp',
    'thread/realtime/error',
    'thread/realtime/closed',
    'windows/worldWritableWarning',
    'windowsSandbox/setupCompleted',
    'account/login/completed',
  };
}

/// 对 UTF-8 长度限制作整码点截取，保留边界处的完整字符。
abstract final class CodexText {
  static int _size(int codePoint) => codePoint <= 0x7f
      ? 1
      : codePoint <= 0x7ff
      ? 2
      : codePoint <= 0xffff
      ? 3
      : 4;

  /// 显式配对代理项，避免把不成对的高位代理项算成两个码点。
  static int _codePointAt(String text, int index) {
    final lead = text.codeUnitAt(index);
    if (lead < 0xd800 || lead > 0xdbff || index + 1 >= text.length) return lead;
    final trail = text.codeUnitAt(index + 1);
    if (trail < 0xdc00 || trail > 0xdfff) return lead;
    return (lead - 0xd800) * 0x400 + (trail - 0xdc00) + 0x10000;
  }

  static int byteLength(String text) {
    var bytes = 0;
    for (var index = 0; index < text.length; index++) {
      final codePoint = _codePointAt(text, index);
      bytes += _size(codePoint);
      if (codePoint > 0xffff) index++;
    }
    return bytes;
  }

  static bool withinLimit(String text, int maxBytes) {
    if (text.isEmpty) return true;
    if (text.length > maxBytes) return false;
    if (text.length * 3 <= maxBytes) return true;
    return byteLength(text) <= maxBytes;
  }

  static String prefix(String text, int byteLimit) {
    if (text.isEmpty || byteLimit <= 0) return '';
    var bytes = 0;
    var end = 0;
    while (end < text.length) {
      final codePoint = _codePointAt(text, end);
      final size = _size(codePoint);
      if (bytes + size > byteLimit) break;
      bytes += size;
      end += codePoint > 0xffff ? 2 : 1;
    }
    return end == text.length ? text : text.substring(0, end);
  }

  static ({String text, int bytes}) tail(String text, int byteLimit) {
    if (text.isEmpty || byteLimit <= 0) return (text: '', bytes: 0);
    var start = text.length;
    var bytes = 0;
    while (start > 0) {
      var previousStart = start - 1;
      final unit = text.codeUnitAt(previousStart);
      if (unit >= 0xdc00 && unit <= 0xdfff && previousStart > 0) {
        final previous = text.codeUnitAt(previousStart - 1);
        if (previous >= 0xd800 && previous <= 0xdbff) previousStart--;
      }
      final size = _size(_codePointAt(text, previousStart));
      if (size > byteLimit || bytes + size > byteLimit) break;
      bytes += size;
      start = previousStart;
      if (bytes >= byteLimit) break;
    }
    return (text: text.substring(start), bytes: bytes);
  }

  static String ownedSuffix(String text, int units) {
    final suffixLength = units < 0
        ? 0
        : (units > text.length ? text.length : units);
    return text.substring(text.length - suffixLength);
  }
}
