import 'dart:async' show TimeoutException;
import 'dart:convert';
import 'dart:math' show min;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../../core/diagnostics/diagnostic_event.dart';
import '../../core/diagnostics/diagnostic_store.dart';
import '../../core/logging/app_logger.dart';

import 'partner_attachment_transfer.dart';
import 'partner_desktop_chat_protocol.dart';
import 'partner_link_base.dart';
import 'partner_link_channel.dart';
import 'partner_link_transport.dart';
import 'partner_work_preview.dart';

/// 只在当前请求的派发期间使用。权限来自双方最终同意的配对，不能取自手机参数。
typedef PartnerDraftAccess = ({
  String sessionId,
  Set<PartnerLinkScope> scopes,
  Future<void> Function() recheck,
});

typedef PartnerNoteOriginalAccess = PartnerDraftAccess;

typedef PartnerAttachmentAccess = ({
  String sessionId,
  Set<PartnerLinkScope> scopes,
  Future<void> Function() recheck,
  Future<void> Function() authorizeReply,
});

typedef _Header = ({
  String method,
  int size,
  String? inline,
  String? known,
  bool same,
});

/// 复用的工作连接逐次收发请求与答复。两端都按方法核对
/// 当前凭据，消息、草稿和日程操作不通过通用写权限。
final class PartnerDeviceExchange {
  const PartnerDeviceExchange(this._preview);

  final PartnerWorkPreview _preview;

  static const todoMethod = 'desktop.todo';
  static const enrollMethod = 'desktop.pair.handset';
  static const officeMethod = 'desktop.office';
  static const diagnosticsMethod = 'desktop.diagnostics';

  static const _permissions = <String, Set<PartnerLinkScope>>{
    todoMethod: PartnerLinkScopes.todoScopes,
    enrollMethod: PartnerLinkScopes.all,
    officeMethod: PartnerLinkScopes.all,
    diagnosticsMethod: PartnerLinkScopes.all,
    'desktop.check': PartnerLinkScopes.checkScopes,
    'desktop.models': PartnerLinkScopes.modelScopes,
    'desktop.chat.read': {PartnerLinkScope.dialogue},
    PartnerDesktopChatProtocol.noteMethod: {
      PartnerLinkScope.dialogue,
      PartnerLinkScope.note,
    },
    PartnerDesktopChatProtocol.noteOriginalsMethod:
        PartnerLinkScopes.noteOriginalScopes,
    PartnerDesktopChatProtocol.collectionOriginalMethod:
        PartnerLinkScopes.collectionOriginalScopes,
    PartnerDesktopChatProtocol.taskMethod: {
      PartnerLinkScope.dialogue,
      ...PartnerLinkScopes.schedule,
    },
    PartnerDesktopChatProtocol.sendMethod: PartnerLinkScopes.sendScopes,
    PartnerDesktopChatProtocol.uploadMethod: PartnerLinkScopes.sendScopes,
    PartnerDesktopChatProtocol.decideMethod: PartnerLinkScopes.decisionScopes,
    'desktop.tasks.read': PartnerLinkScopes.schedule,
    'desktop.tasks.change': {
      ...PartnerLinkScopes.schedule,
      PartnerLinkScope.personalChange,
    },
  };

  // 只保留这条已认证连接上最后一次读取的原始页。解析和授权仍逐次执行。
  static final _latest = Expando<({String key, String hash, Uint8List data})>();
  static const _prefix = 'lingpartner.device.v1 ';
  static const _wait = Duration(seconds: 6);
  static const _lifetime = Duration(seconds: 24);
  // 冷启动模型或首次核对整份原件需要留出处理时间，其余授权检查保持短超时。
  static Duration _replyWait(String method) =>
      method == enrollMethod ||
          method == officeMethod ||
          method == 'desktop.check' ||
          method == 'desktop.models' ||
          method == PartnerDesktopChatProtocol.uploadMethod ||
          method == PartnerDesktopChatProtocol.noteOriginalsMethod ||
          method == PartnerDesktopChatProtocol.collectionOriginalMethod
      ? const Duration(seconds: 18)
      : _wait;
  // 64 KiB 正文即使逐字转义为六字节 JSON 也能传输，另留元数据空间。
  static const _maxBytes = 512 * 1024;
  static const _chunkBytes = partnerLinkMaxFrameBytes ~/ 4 * 3;

  Future<void> _authorize(String method, [PartnerLinkChannel? channel]) async {
    final scopes = _permissions[method];
    final credential = _preview.credential;
    if (scopes == null ||
        credential.channel != _preview.service.appChannel ||
        !credential.scopes.contains(PartnerLinkScope.work) ||
        !credential.scopes.containsAll(scopes)) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.scopeNotGranted,
        '本次配对未授权这项操作。',
      );
    }
    final current = await _preview.service.current(
      account: credential.account,
      origin: credential.origin,
      accountProvider: _preview.accountProvider,
    );
    if (current == null ||
        !current.scopes.contains(PartnerLinkScope.work) ||
        !current.scopes.containsAll(scopes) ||
        !current.isSameCredential(credential)) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.staleSession,
        '配对已撤销或发生变化。',
      );
    }
    if (channel != null && (!channel.isReady || channel.isClosed)) {
      throw const PartnerLinkRefusal(PartnerLinkCode.unavailable, '工作连接已断开。');
    }
  }

  // 已确认的检查允许手机离线后继续。每次发给工具前仍要核对当前配对。
  /// Continue an already accepted job only while the original owner is still paired.
  Future<void> verifyOfficeGrant() => _authorize(officeMethod).timeout(_wait);

  /// 排队后的调用重新核对本次请求的方法和设备，不借用别的方法的授权。
  Future<void> verifyRequest(PartnerLinkChannel channel, String method) =>
      _authorize(method, channel).timeout(_wait);

  Future<void> ownerAccess(PartnerLinkChannel channel, String method) =>
      _authorize(method, channel).timeout(_wait);

  Future<void> modelAccess(PartnerLinkChannel channel) =>
      _authorize('desktop.models', channel).timeout(_wait);

  Future<void> todoAccess([PartnerLinkChannel? channel]) =>
      _authorize(todoMethod, channel).timeout(_wait);

  Future<void> checkAccess() => _authorize('desktop.check').timeout(_wait);

  PartnerDraftAccess draftAccess(PartnerLinkChannel channel) => (
    sessionId: _preview.credential.sessionId,
    scopes: Set.unmodifiable(_preview.credential.scopes),
    recheck: () => _authorize(
      PartnerDesktopChatProtocol.decideMethod,
      channel,
    ).timeout(_wait),
  );

  PartnerNoteOriginalAccess noteOriginalAccess(PartnerLinkChannel channel) => (
    sessionId: _preview.credential.sessionId,
    scopes: Set.unmodifiable(_preview.credential.scopes),
    recheck: () => _authorize(
      PartnerDesktopChatProtocol.noteOriginalsMethod,
      channel,
    ).timeout(_wait),
  );

  PartnerNoteOriginalAccess collectionOriginalAccess(
    PartnerLinkChannel channel,
  ) => (
    sessionId: _preview.credential.sessionId,
    scopes: Set.unmodifiable(_preview.credential.scopes),
    recheck: () => _authorize(
      PartnerDesktopChatProtocol.collectionOriginalMethod,
      channel,
    ).timeout(_wait),
  );

  // 接收原件时要求当前连接仍有效。已受理的消息排队后，原连接已正常关闭，
  // 仍须核对原配对和当前接收者，避免撤权后才把原件交给对话。
  PartnerAttachmentAccess attachmentAccess(
    PartnerLinkChannel channel,
    bool Function() active,
  ) {
    Future<void> check([PartnerLinkChannel? live]) async {
      await _authorize(
        PartnerDesktopChatProtocol.sendMethod,
        live,
      ).timeout(_wait);
      if (!active()) {
        throw const PartnerLinkRefusal(PartnerLinkCode.staleSession, '配对已更换。');
      }
    }

    return (
      sessionId: _preview.credential.sessionId,
      scopes: Set.unmodifiable(_preview.credential.scopes),
      recheck: () => check(channel),
      authorizeReply: () => check(),
    );
  }

  void _checkKind(String method, Map<String, Object?> params) {
    if (method == PartnerDesktopChatProtocol.decideMethod &&
        !PartnerLinkScopes.canDecide(
          _preview.credential.scopes,
          params['kind'],
        )) {
      throw const PartnerLinkRefusal(
        PartnerLinkCode.scopeNotGranted,
        '本次配对未授权这类草稿。',
      );
    }
  }

  PartnerAttachmentTransfer _transfer(PartnerLinkChannel channel) =>
      PartnerAttachmentTransfer(
        channel,
        _preview.credential.sessionId,
        () => _authorize(
          PartnerDesktopChatProtocol.uploadMethod,
          channel,
        ).timeout(_wait),
      );

  Future<Map<String, Object?>> call(
    PartnerLinkTransportConnector connector,
    String method,
    Map<String, Object?> params,
  ) async {
    final elapsed = Stopwatch()..start();
    final trace = params['operationId'];
    final ref = trace is String ? trace : null;
    final area = _diagnosticArea(method);
    if (ref != null) {
      DiagnosticJournal.record(area, DiagnosticState.start, operation: ref);
    }
    int authorized = -1,
        opened = -1,
        sent = -1,
        first = -1,
        received = -1,
        size = 0;
    bool ok = false;
    var path = 'unmeasured';
    final action = params['action'];
    final operation =
        method == officeMethod &&
            const {
              'list',
              'create',
              'inspect',
              'browse',
              'read',
              'models',
              'start',
              'syncData',
              'look',
              'board',
              'threads',
              'files',
              'send',
            }.contains(action)
        ? action
        : 'other';
    try {
      await _authorize(method).timeout(_wait);
      authorized = elapsed.elapsedMilliseconds;
      _checkKind(method, params);
      final upload = method == PartnerDesktopChatProtocol.uploadMethod;
      final bytes = _encode(
        upload ? PartnerAttachmentTransfer.describe(params) : params,
      );
      final result = await _preview.withChannel(connector, (channel) async {
        opened = elapsed.elapsedMilliseconds;
        Future<Map<String, Object?>> exchange() async {
          final key =
              PartnerWorkPreview.compactFrames(channel) &&
                  method == PartnerDesktopChatProtocol.readMethod &&
                  !params.containsKey('cursor')
              ? sha256.convert(bytes).toString()
              : null;
          final saved = _latest[channel];
          final prior = key != null && saved?.key == key ? saved : null;
          await _send(channel, method, bytes, known: prior?.hash);
          if (upload) await _transfer(channel).send(params);
          sent = elapsed.elapsedMilliseconds;
          final header = _header(
            channel,
            await channel.receive(_replyWait(method)),
            response: true,
          );
          first = elapsed.elapsedMilliseconds;
          size = header.same ? 0 : header.size;
          if (header.method != method) partnerLinkInvalid();
          if (header.same &&
              (prior == null || prior.data.length != header.size)) {
            partnerLinkInvalid();
          }
          final (data, reply) = header.same
              ? (prior!.data, _decode(prior.data))
              : await _receive(channel, header);
          received = elapsed.elapsedMilliseconds;
          await _authorize(method, channel);
          if (!header.same && key != null) {
            _latest[channel] = (
              key: key,
              hash: sha256.convert(data).toString(),
              data: data,
            );
          }
          return reply;
        }

        try {
          return await exchange().timeout(
            upload ? PartnerAttachmentTransfer.lifetime : _lifetime,
          );
        } on PartnerLinkRefusal catch (error) {
          // receive 的等帧超时不代表配对失效，不能因此撤下已保存的附件草稿。
          if (error.code == PartnerLinkCode.expired &&
              (upload ||
                  method == PartnerDesktopChatProtocol.sendMethod &&
                      params.containsKey('attachments'))) {
            throw TimeoutException('附件未确认送达');
          }
          rethrow;
        }
      }, onPath: (value) => path = value.name);
      ok = true;
      return result;
    } finally {
      if (!ok || ref != null || elapsed.elapsedMilliseconds >= 250) {
        DiagnosticJournal.record(
          area,
          ok ? DiagnosticState.ok : DiagnosticState.fail,
          operation: ref,
          elapsed: elapsed.elapsedMilliseconds,
        );
      }
      // 只记本地耗时和已知操作类别，不包含账号、正文、地址、凭据或异常原文。
      if (!ok || elapsed.elapsedMilliseconds >= 250) {
        final kind = _permissions.containsKey(method) ? method : 'unknown';
        AppLogger.instance.i(
          'partner.link op=$kind ok=$ok action=$operation path=$path authMs=$authorized readyMs=$opened sentMs=$sent firstMs=$first readMs=$received totalMs=${elapsed.elapsedMilliseconds} bytes=$size',
          tag: LogTag.perf,
        );
      }
    }
  }

  /// 未识别的协议留给工作预览等既有处理器。已识别的错误一律中止。
  Future<bool> handleFrame(
    PartnerLinkChannel channel,
    String raw,
    Future<Map<String, Object?>> Function(String, Map<String, Object?>)
    dispatch,
  ) async {
    if (!raw.startsWith(_prefix)) return false;
    _preview.claimDeviceRequest(channel, raw);
    final header = _header(channel, raw, response: false);
    final upload = header.method == PartnerDesktopChatProtocol.uploadMethod;
    Future<void> respond() async {
      await _authorize(header.method, channel);
      final (_, envelope) = await _receive(channel, header);
      await _authorize(header.method, channel);
      final params = upload
          ? await _transfer(channel).receive(envelope)
          : envelope;
      // 只有完整校验且收到手机最终确认的原件才能进入既有受理、幂等和回执流程。
      if (upload) await _authorize(header.method, channel);
      final method = upload
          ? PartnerDesktopChatProtocol.sendMethod
          : header.method;
      _checkKind(method, params);
      final trace = params['operationId'];
      final ref = trace is String ? trace : null;
      final timer = Stopwatch()..start();
      final area = _diagnosticArea(header.method);
      if (ref != null) {
        DiagnosticJournal.record(area, DiagnosticState.start, operation: ref);
      }
      final Map<String, Object?> result;
      try {
        result = await dispatch(
          method,
          params,
        ).timeout(_replyWait(header.method));
        if (ref != null || timer.elapsedMilliseconds >= 250) {
          DiagnosticJournal.record(
            area,
            DiagnosticState.ok,
            elapsed: timer.elapsedMilliseconds,
            operation: ref,
          );
        }
      } on Object catch (error) {
        DiagnosticJournal.record(
          area,
          error is TimeoutException
              ? DiagnosticState.timeout
              : DiagnosticState.fail,
          elapsed: timer.elapsedMilliseconds,
          operation: ref,
        );
        rethrow;
      }
      final data = _encode(result);
      // 必须比较整份已授权结果。即使对话版本未变，确认卡或撤销倒计时仍可能已更新。
      final same =
          header.known != null &&
          header.known == sha256.convert(data).toString();
      await _send(channel, header.method, data, same: same);
    }

    await respond().timeout(
      upload ? PartnerAttachmentTransfer.lifetime : _lifetime,
    );
    return true;
  }

  static DiagnosticArea _diagnosticArea(String method) => switch (method) {
    PartnerDesktopChatProtocol.uploadMethod => DiagnosticArea.file,
    PartnerDesktopChatProtocol.sendMethod => DiagnosticArea.task,
    _ => DiagnosticArea.network,
  };

  static Uint8List _encode(Map<String, Object?> data) {
    final bytes = utf8.encode(jsonEncode(data));
    if (bytes.length > _maxBytes) partnerLinkInvalid();
    return bytes;
  }

  static _Header _header(
    PartnerLinkChannel channel,
    String raw, {
    required bool response,
  }) {
    if (!raw.startsWith(_prefix)) partnerLinkInvalid();
    final fields = partnerLinkObject(
      decodePartnerLinkJson(raw.substring(_prefix.length)),
      {
        'method',
        'size',
        if (PartnerWorkPreview.compactFrames(channel)) ...{
          'inline',
          if (response) 'same' else 'known',
        },
      },
    );
    final method = fields['method'];
    final size = fields['size'];
    if (method is! String || size is! int || size < 2 || size > _maxBytes) {
      partnerLinkInvalid();
    }
    final inline = fields['inline'];
    final known = fields['known'];
    final same = fields['same'] == true;
    if ((fields.containsKey('same') && !same) ||
        (same &&
            (inline != null ||
                method != PartnerDesktopChatProtocol.readMethod)) ||
        (fields.containsKey('inline') &&
            (inline is! String || size > _chunkBytes)) ||
        (fields.containsKey('known') &&
            (known is! String ||
                method != PartnerDesktopChatProtocol.readMethod ||
                !RegExp(r'^[0-9a-f]{64}$').hasMatch(known)))) {
      partnerLinkInvalid();
    }
    return (
      method: method,
      size: size,
      inline: inline as String?,
      known: known as String?,
      same: same,
    );
  }

  // 接收方用已收字节数申请下一片，控制在途帧数。正文按 UTF-8 字节切片，
  // 只在完整收齐后解码，避免切断多字节字符。每片都由原通道加密和验序。
  Future<void> _send(
    PartnerLinkChannel channel,
    String method,
    Uint8List bytes, {
    String? known,
    bool same = false,
  }) async {
    await _authorize(method, channel);
    final compact = PartnerWorkPreview.compactFrames(channel);
    final inline = compact && !same && bytes.length <= _chunkBytes - 256;
    final header = jsonEncode({
      'method': method,
      'size': bytes.length,
      if (inline) 'inline': base64Encode(bytes),
      'known': ?known,
      if (same) 'same': true,
    });
    await channel.send('$_prefix$header').timeout(_wait);
    if (inline || same) return;
    for (int start = 0; start < bytes.length; start += _chunkBytes) {
      if (await channel.receive(_wait) != 'next $start') partnerLinkInvalid();
      await _authorize(method, channel);
      final end = min(start + _chunkBytes, bytes.length);
      await channel
          .send(base64Encode(Uint8List.sublistView(bytes, start, end)))
          .timeout(_wait);
    }
    // 最后一片也等接收方读完再结束连接。此回执只表示报文完整，
    // 业务结果仍须由 dispatch 返回并由调用方核对。
    if (await channel.receive(_wait) != 'received ${bytes.length}') {
      partnerLinkInvalid();
    }
  }

  static Map<String, Object?> _decode(Uint8List bytes) {
    try {
      final result = decodePartnerLinkJson(
        utf8.decode(bytes, allowMalformed: false),
        maxBytes: _maxBytes,
      );
      if (result is! Map<String, Object?>) partnerLinkInvalid();
      return result;
    } on FormatException {
      partnerLinkInvalid();
    }
  }

  static Future<(Uint8List, Map<String, Object?>)> _receive(
    PartnerLinkChannel channel,
    _Header header,
  ) async {
    final size = header.size;
    try {
      if (header.inline case final frame?) {
        final data = base64Decode(frame);
        if (data.length != size || base64Encode(data) != frame) {
          partnerLinkInvalid();
        }
        return (data, _decode(data));
      }
      final bytes = Uint8List(size);
      // 沿用逐片许可和末片确认。提前发出接下来几片许可，避免每 6 KiB 等一次广域网往返。
      // 窗口低于两端旧版通道的待处理帧容量，新旧发送端均按连续偏移逐一验证。
      const window = 4;
      int requested = 0;
      for (int start = 0; start < size; start += _chunkBytes) {
        while (requested < size && requested < start + window * _chunkBytes) {
          await channel.send('next $requested').timeout(_wait);
          requested += _chunkBytes;
        }
        final frame = await channel.receive(_wait);
        final chunk = base64Decode(frame);
        if (chunk.length != min(size - start, _chunkBytes) ||
            base64Encode(chunk) != frame) {
          partnerLinkInvalid();
        }
        bytes.setAll(start, chunk);
      }
      final decoded = _decode(bytes);
      await channel.send('received $size').timeout(_wait);
      return (bytes, decoded);
    } on FormatException {
      partnerLinkInvalid();
    }
  }
}
