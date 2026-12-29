/// 远端宿主统一能力清单（`partnerCapabilities`）探测与逐项降级（契约 07 §7.6.9、§7.11.1）。
///
/// 唯一真源为 `harness.transport.describe` 返回的 `partnerCapabilities` 与传输层
/// `capabilities`；手机端逐项探测、逐项降级，缺哪项只关闭或降级对应特性，
/// 遇到旧版宿主 0.6.9 或未知字段一律安全回退默认基线，绝不拒连。
library;

import 'dart:async';

import 'package:dsh_client/dsh_client.dart' show DshClient;
import 'package:dsh_remote/dsh_remote.dart'
    show RemoteHostSession, RemoteTunnelCarrier;

import 'stream_lease_ledger.dart';

/// 协商下发的流与槽位上限（受契约 07 §7.11.1 硬上限约束）。
class PartnerLimits {
  const PartnerLimits({
    this.maxStreams = defaultMaxStreams,
    this.reassemblySlots = defaultReassemblySlots,
    this.transfersPerDirection = defaultTransfersPerDirection,
  });

  /// 默认单连接活动流上限（16 = 1 + 4 + 11，过渡态 1 + 3 + 12）。
  static const int defaultMaxStreams = StreamLeaseLedger.kHostStreamCeiling;

  /// 契约硬上限：协商上调不得超过 32 路。
  static const int contractMaxStreamsCeiling = 32;

  /// 默认分片重组槽数与契约上限。
  static const int defaultReassemblySlots = 8;
  static const int contractMaxReassemblySlots = 32;

  /// 默认每方向并发传输槽数与契约上限。
  static const int defaultTransfersPerDirection = 2;
  static const int contractMaxTransfersPerDirection = 16;

  static const PartnerLimits defaults = PartnerLimits();

  final int maxStreams;
  final int reassemblySlots;
  final int transfersPerDirection;

  /// 从任意 JSON 结构解析并钳制到契约合法区间，畸形字段自动回落默认值。
  static PartnerLimits fromJson(Object? raw) {
    if (raw is! Map) return defaults;
    return PartnerLimits(
      maxStreams: _clampInt(
        raw['maxStreams'] ?? raw['streams'] ?? raw['maxAlphaStreams'],
        fallback: defaultMaxStreams,
        min: 1,
        max: contractMaxStreamsCeiling,
      ),
      reassemblySlots: _clampInt(
        raw['reassemblySlots'] ?? raw['maxInFlightMessages'],
        fallback: defaultReassemblySlots,
        min: 1,
        max: contractMaxReassemblySlots,
      ),
      transfersPerDirection: _clampInt(
        raw['maxTransfersPerDirection'] ??
            raw['transfersPerDirection'] ??
            raw['maxActiveTransfersPerDirection'],
        fallback: defaultTransfersPerDirection,
        min: 1,
        max: contractMaxTransfersPerDirection,
      ),
    );
  }

  static int _clampInt(
    Object? value, {
    required int fallback,
    required int min,
    required int max,
  }) {
    final int? parsed = switch (value) {
      final int n => n,
      final num n when n.isFinite => n.toInt(),
      final String s => int.tryParse(s.trim()),
      _ => null,
    };
    if (parsed == null || parsed < min) return fallback;
    return parsed > max ? max : parsed;
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'maxStreams': maxStreams,
    'reassemblySlots': reassemblySlots,
    'transfersPerDirection': transfersPerDirection,
  };

  @override
  bool operator ==(Object other) =>
      other is PartnerLimits &&
      other.maxStreams == maxStreams &&
      other.reassemblySlots == reassemblySlots &&
      other.transfersPerDirection == transfersPerDirection;

  @override
  int get hashCode =>
      Object.hash(maxStreams, reassemblySlots, transfersPerDirection);
}

/// 手机端与电脑端 3.0+ 协商得到的逐项能力清单。
///
/// 旧版宿主 0.6.9 不返回 `partnerCapabilities` 时归一化为 [PartnerCapabilities.legacy]：
/// 全部扩展能力关闭，流与槽位上限保持契约默认值（16 / 8 / 2）。
class PartnerCapabilities {
  const PartnerCapabilities({
    this.sync = false,
    this.sessionsDelta = false,
    this.readRawEvent = false,
    this.archiveReadEntry = false,
    this.fileStreamChunk = false,
    this.compactV2 = false,
    this.lease = false,
    this.limits = PartnerLimits.defaults,
    this.tenacityAutoContinueGraceMs = defaultTenacityAutoContinueGraceMs,
    this.declared = false,
    this.schemaVersion,
  });

  /// 默认 `dsh-tenacity` 自动续跑宽限时长（15 秒）；由宿主 `partnerCapabilities` 显式下发覆盖。
  static const int defaultTenacityAutoContinueGraceMs = 15000;

  /// `dsh-tenacity` 自动续跑宽限时长合法下限/上限（1 秒 – 5 分钟）。
  static const int minTenacityAutoContinueGraceMs = 1000;
  static const int maxTenacityAutoContinueGraceMs = 300000;

  /// 旧版宿主（如 `ds-harness-remote 0.6.9`）的等价降级基线。
  static const PartnerCapabilities legacy = PartnerCapabilities();

  /// `partner.sync`（subscribe / delta / pull）持久化增量同步与三方水位线。
  final bool sync;

  /// `partner.sessions.delta({ sinceUpdatedAt })` 增量会话目录。
  final bool sessionsDelta;

  /// `partner.session.readRawEvent({ sessionId, seq })` 单帧原文直取。
  final bool readRawEvent;

  /// `partner.archive.readEntry` ZIP 包内单子文件按需流式读取。
  final bool archiveReadEntry;

  /// `partner.file.streamChunk` 纯二进制分块流读取。
  final bool fileStreamChunk;

  /// `smart_compact.v2` 全链路结构无损省流。
  final bool compactV2;

  /// 同进程连接续命租约（需三方支持）。
  final bool lease;

  /// 协商流/重组槽/传输槽上限。
  final PartnerLimits limits;

  /// `dsh-tenacity` 自动续跑宽限时长（毫秒），用于判定「已停下，未汇报」终态，避免硬编码猜窗。
  final int tenacityAutoContinueGraceMs;

  /// 宿主是否显式声明了 `partnerCapabilities` 块。
  final bool declared;

  /// 可选能力清单版本号（仅作诊断，不作门槛）。
  final int? schemaVersion;

  /// 是否有任一 3.0 协同扩展能力处于开启状态。
  bool get hasAnyPartnerFeature =>
      sync ||
      sessionsDelta ||
      readRawEvent ||
      archiveReadEntry ||
      fileStreamChunk ||
      compactV2 ||
      lease;

  /// 从 `harness.transport.describe` 的原始返回体解析能力清单。
  ///
  /// 容忍顶层直出或嵌套在 `partnerCapabilities` 键下，同时兼容扁平点分键
  /// （`sessions.delta`）与嵌套对象键（`sessions: { delta: true }`）；
  /// 未知字段或异常类型一律忽略，绝不抛错。
  static PartnerCapabilities fromDescribeResponse(Object? response) {
    if (response is! Map) return legacy;
    final Object? rawPartner = response['partnerCapabilities'];
    final Set<String> transportCaps = _parseStringSet(response['capabilities']);
    final bool transportHasResume =
        transportCaps.contains('transport.webrtc.resume.v1') ||
        transportCaps.contains('transport.relay.resume.v1');

    if (rawPartner is! Map) {
      // 旧版宿主 0.6.9 未声明 partnerCapabilities，全部协同能力安全降级关闭。
      return legacy;
    }

    final bool? explicitLease = _readOptionalFlag(rawPartner, 'lease');
    final Object? rawLimits =
        rawPartner['limits'] is Map ? rawPartner['limits'] : rawPartner;
    final int? schemaVersion = switch (rawPartner['schemaVersion'] ??
        rawPartner['version']) {
      final int v when v > 0 => v,
      final num v when v.isFinite && v > 0 => v.toInt(),
      _ => null,
    };

    final Object? rawTenacity = rawPartner['tenacity'];
    final Object? rawGraceMs =
        rawPartner['tenacityAutoContinueGraceMs'] ??
        (rawTenacity is Map ? rawTenacity['autoContinueGraceMs'] : null) ??
        rawPartner['tenacityGraceMs'];
    final int graceMs = PartnerLimits._clampInt(
      rawGraceMs,
      fallback: defaultTenacityAutoContinueGraceMs,
      min: minTenacityAutoContinueGraceMs,
      max: maxTenacityAutoContinueGraceMs,
    );

    return PartnerCapabilities(
      sync: _readFlag(rawPartner, 'sync'),
      sessionsDelta: _readDottedFlag(rawPartner, 'sessions.delta', 'sessions', 'delta'),
      readRawEvent:
          _readFlag(rawPartner, 'readRawEvent') ||
          _readDottedFlag(rawPartner, 'session.readRawEvent', 'session', 'readRawEvent'),
      archiveReadEntry: _readDottedFlag(
        rawPartner,
        'archive.readEntry',
        'archive',
        'readEntry',
      ),
      fileStreamChunk: _readDottedFlag(
        rawPartner,
        'file.streamChunk',
        'file',
        'streamChunk',
      ),
      compactV2: _readDottedFlag(rawPartner, 'compact.v2', 'compact', 'v2'),
      lease: explicitLease ?? transportHasResume,
      limits: PartnerLimits.fromJson(rawLimits),
      tenacityAutoContinueGraceMs: graceMs,
      declared: true,
      schemaVersion: schemaVersion,
    );
  }

  static bool _readFlag(Map<Object?, Object?> map, String key) =>
      _readOptionalFlag(map, key) ?? false;

  static bool? _readOptionalFlag(Map<Object?, Object?> map, String key) {
    final Object? raw = map[key];
    if (raw is bool) return raw;
    if (raw is Map && raw['enabled'] is bool) return raw['enabled'] as bool;
    return null;
  }

  static bool _readDottedFlag(
    Map<Object?, Object?> map,
    String dotted,
    String parent,
    String child,
  ) {
    final bool? direct = _readOptionalFlag(map, dotted);
    if (direct != null) return direct;
    final Object? nested = map[parent];
    if (nested is Map) {
      final bool? nestedFlag = _readOptionalFlag(nested, child);
      if (nestedFlag != null) return nestedFlag;
    }
    return false;
  }

  static Set<String> _parseStringSet(Object? raw) {
    if (raw is! Iterable) return const <String>{};
    return <String>{
      for (final Object? item in raw)
        if (item is String && item.isNotEmpty) item,
    };
  }

  /// 供诊断页与日志输出的脱敏快照。
  Map<String, Object?> toDiagnosticsJson() => <String, Object?>{
    'declared': declared,
    if (schemaVersion != null) 'schemaVersion': schemaVersion,
    'sync': sync,
    'sessions.delta': sessionsDelta,
    'readRawEvent': readRawEvent,
    'archive.readEntry': archiveReadEntry,
    'file.streamChunk': fileStreamChunk,
    'compact.v2': compactV2,
    'lease': lease,
    'limits': limits.toJson(),
    'tenacityAutoContinueGraceMs': tenacityAutoContinueGraceMs,
  };

  @override
  bool operator ==(Object other) =>
      other is PartnerCapabilities &&
      other.sync == sync &&
      other.sessionsDelta == sessionsDelta &&
      other.readRawEvent == readRawEvent &&
      other.archiveReadEntry == archiveReadEntry &&
      other.fileStreamChunk == fileStreamChunk &&
      other.compactV2 == compactV2 &&
      other.lease == lease &&
      other.limits == limits &&
      other.tenacityAutoContinueGraceMs == tenacityAutoContinueGraceMs &&
      other.declared == declared &&
      other.schemaVersion == schemaVersion;

  @override
  int get hashCode => Object.hash(
    sync,
    sessionsDelta,
    readRawEvent,
    archiveReadEntry,
    fileStreamChunk,
    compactV2,
    lease,
    limits,
    tenacityAutoContinueGraceMs,
    declared,
    schemaVersion,
  );
}

/// 通过隧道顶层 `harness.transport.describe` 探测宿主能力清单。
abstract final class PartnerCapabilityProbe {
  static const String describeMethod = 'harness.transport.describe';

  /// 探测当前连接的能力清单；任何 RPC 异常、超时或非隧道载体均安全返回 [PartnerCapabilities.legacy]。
  static Future<PartnerCapabilities> probeClient(
    DshClient client, {
    Future<Object?> Function()? describeOverride,
    Duration timeout = const Duration(seconds: 5),
  }) async {
    try {
      if (describeOverride != null) {
        final Object? response = await describeOverride().timeout(timeout);
        return PartnerCapabilities.fromDescribeResponse(response);
      }
      final Object carrier = client.carrier;
      if (carrier is! RemoteTunnelCarrier) {
        return PartnerCapabilities.legacy;
      }
      final RemoteHostSession? session = carrier.session;
      if (session == null || session.isClosed) {
        return PartnerCapabilities.legacy;
      }
      final Object? response = await session.rpc
          .call(describeMethod, const <String, Object?>{}, timeout: timeout)
          .timeout(timeout);
      return PartnerCapabilities.fromDescribeResponse(response);
    } on Object {
      return PartnerCapabilities.legacy;
    }
  }
}
