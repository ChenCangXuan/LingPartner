import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show kDebugMode;

import '../../core/config/app_version.dart';
import 'codex_protocol.dart';
import 'codex_readonly_session.dart';

export 'codex_readonly_session.dart';

/// The only desktop-side Codex execution boundary.
///
/// A real App Server launch is intentionally absent until the product can
/// establish a trusted executable location without PATH, cwd or command input.
/// This port exposes a local protocol diagnostic and can open a stream already
/// bound by the trusted backend. It never starts Codex, resolves accounts or
/// claims a remote connection.
final class CodexExecutionPort {
  const CodexExecutionPort();

  static const developmentDiagnosticEnabled = kDebugMode;
  static const selfCheckFixture = bool.fromEnvironment(
    'LING_SELF_CHECK_FIXTURE',
  );
  static const controlMethod = 'codexSelfCheck';
  static const resultMode = 'local-protocol-self-check';
  static const resultStatus = 'passed';
  static const checks = <String>[
    'request-encoding',
    'initialized-notification',
    'synthetic-stream-frames',
    'response-correlation',
    'invalid-frame-rejection',
  ];
  static const selfCheckWire = <String, Object?>{
    'mode': resultMode,
    'status': resultStatus,
    'connected': false,
    'checks': checks,
  };

  /// Opens only a stream already launched and bound by the trusted desktop
  /// backend. This boundary never resolves an executable or starts a process.
  Future<CodexReadOnlySession> openReadOnly(
    CodexInjectedTransport transport, {
    void Function(CodexReadOnlyFact)? onFact,
  }) => CodexReadOnlySession.open(transport, onFact: onFact);

  /// Exercises the production codec with a synthetic App Server stream.
  ///
  /// The initialize request carries Partner identity, but no request is sent to
  /// Codex. The returned result states that only local protocol behavior passed.
  Future<CodexSelfCheckResult> localProtocolSelfCheck() async {
    final request = <String, Object?>{
      'id': 1,
      'method': 'initialize',
      'params': <String, Object?>{
        'clientInfo': <String, Object?>{
          'name': 'lingpartner_desktop',
          'title': 'LingPartner',
          'version': AppVersion.versionName,
        },
        'capabilities': <String, Object?>{'experimentalApi': false},
      },
    };
    final decodedRequest = _decodeOne(_line(request));
    if (jsonEncode(decodedRequest) != jsonEncode(request)) {
      throw const CodexSelfCheckFailure('request-encoding');
    }

    final initialized = <String, Object?>{
      'method': 'initialized',
      'params': <String, Object?>{},
    };
    final decodedInitialized = _decodeOne(_line(initialized));
    if (jsonEncode(decodedInitialized) != jsonEncode(initialized)) {
      throw const CodexSelfCheckFailure('initialized-notification');
    }

    final response = <String, Object?>{
      'id': 1,
      'result': <String, Object?>{
        'userAgent': 'lingpartner-local-self-check/1',
        'capabilities': <String, Object?>{'localProtocolSelfCheck': true},
      },
    };
    final decodedResponse = _decodeOne(_line(response));
    final envelope = CodexRpcEnvelope.read(decodedResponse);
    final result = CodexProtocol.object(decodedResponse['result']);
    final capabilities = CodexProtocol.object(result?['capabilities']);
    if (envelope.kind != CodexRpcKind.response ||
        !envelope.complete ||
        envelope.id != request['id'] ||
        capabilities?['localProtocolSelfCheck'] != true) {
      throw const CodexSelfCheckFailure('response-correlation');
    }

    final wrongResponse = CodexRpcEnvelope.read(
      _decodeOne(
        _line(<String, Object?>{'id': 2, 'result': <String, Object?>{}}),
      ),
    );
    if (wrongResponse.kind == CodexRpcKind.response &&
        wrongResponse.id == request['id']) {
      throw const CodexSelfCheckFailure('response-correlation');
    }

    final syntheticRecords = <CodexObject>[];
    final syntheticRejected = <String>[];
    final synthetic = CodexFrameReader(
      onRecord: (frame) => syntheticRecords.add(frame.record),
      onRejected: syntheticRejected.add,
      mergeDeltas: false,
    );
    final first = _line(initialized);
    final second = _line(response);
    final wire = Uint8List.fromList([...first, ...second]);
    final split = _insideMultiByte(first);
    synthetic.add(wire.sublist(0, split));
    synthetic.add(wire.sublist(split, first.length + 1));
    synthetic.add(wire.sublist(first.length + 1));
    final syntheticTail = synthetic.finish();
    if (syntheticRecords.length != 2 ||
        syntheticRecords.first['method'] != 'initialized' ||
        CodexRpcEnvelope.read(syntheticRecords.last).id != request['id'] ||
        syntheticRejected.isNotEmpty ||
        syntheticTail.isNotEmpty ||
        synthetic.requiresRecovery) {
      throw const CodexSelfCheckFailure('synthetic-stream-frames');
    }

    final rejected = <String>[];
    final invalidRecords = <CodexObject>[];
    final malformed = CodexFrameReader(
      onRecord: (frame) => invalidRecords.add(frame.record),
      onRejected: rejected.add,
      mergeDeltas: false,
    );
    malformed.add(utf8.encode('{"id":1,"result":'));
    malformed.add(utf8.encode('\n'));
    final tail = malformed.finish();
    if (invalidRecords.isNotEmpty ||
        rejected.length != 1 ||
        rejected.single != 'invalid-json' ||
        tail.isNotEmpty ||
        !malformed.requiresRecovery) {
      throw const CodexSelfCheckFailure('invalid-frame-rejection');
    }

    return const CodexSelfCheckResult();
  }

  /// Accepts only the fixed result emitted by [localProtocolSelfCheck].
  static CodexSelfCheckResult? readSelfCheck(Object? value) {
    final row = CodexProtocol.object(value);
    if (row == null || row.length != selfCheckWire.length) return null;
    final advertised = row['checks'];
    if (row['mode'] != resultMode ||
        row['status'] != resultStatus ||
        row['connected'] != false ||
        advertised is! List ||
        advertised.length != checks.length ||
        Iterable<int>.generate(
          checks.length,
        ).any((index) => advertised[index] != checks[index])) {
      return null;
    }
    return const CodexSelfCheckResult();
  }

  CodexObject _decodeOne(Uint8List bytes) {
    CodexObject? record;
    final rejected = <String>[];
    final reader = CodexFrameReader(
      onRecord: (frame) => record = frame.record,
      onRejected: rejected.add,
      mergeDeltas: false,
    );
    final split = _insideMultiByte(bytes);
    reader.add(bytes.sublist(0, split));
    reader.add(bytes.sublist(split));
    final tail = reader.finish();
    if (record == null ||
        rejected.isNotEmpty ||
        tail.isNotEmpty ||
        reader.requiresRecovery) {
      throw const CodexSelfCheckFailure('frame-decode');
    }
    return record!;
  }

  Uint8List _line(CodexObject value) =>
      Uint8List.fromList(utf8.encode('${jsonEncode(value)}\n'));

  int _insideMultiByte(Uint8List bytes) {
    for (var index = 0; index + 1 < bytes.length; index++) {
      if (bytes[index] >= 0xc0 && bytes[index] <= 0xf7) return index + 1;
    }
    return bytes.length;
  }
}

final class CodexSelfCheckResult {
  const CodexSelfCheckResult();

  Map<String, Object?> toWire() => CodexExecutionPort.selfCheckWire;
}

final class CodexSelfCheckFailure implements Exception {
  const CodexSelfCheckFailure(this.code);

  final String code;
}
