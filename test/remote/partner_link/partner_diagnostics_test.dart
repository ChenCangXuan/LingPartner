import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'package:dshpartner/desktop/companion/desktop_diagnostics_store.dart';
import 'package:dshpartner/remote/partner_link/partner_diagnostics.dart';
import 'package:dshpartner/remote/partner_link/partner_link_base.dart';
import 'package:flutter_test/flutter_test.dart';

const _id = '0123456789abcdef0123456789abcdef';

String _payload({
  int events = 1,
  String area = 'app',
  String state = 'ok',
  int ms = 10,
  String ref = 'abcdef',
}) => jsonEncode(<String, Object?>{
  'v': 1,
  'events': [
    for (var index = 0; index < events; index++)
      <String, Object?>{
        't': 1700000000000 + index,
        'area': area,
        'state': state,
        'ms': ms,
        'ref': ref,
      },
  ],
});

void main() {
  final refused = throwsA(isA<PartnerLinkRefusal>());

  test('结构化诊断拒绝未知键、任意文本、越界值、重复键和重复事件编号', () {
    final valid = PartnerDiagnosticsPayload.parse(
      _payload(events: 200, ref: ''),
      id: _id,
    );
    expect(
      utf8.encode(valid.canonical).length,
      lessThanOrEqualTo(PartnerDiagnosticsPayload.maxBytes),
    );
    expect(
      PartnerDiagnosticsPayload.parse(_payload(), id: _id).canonical,
      _payload(),
    );

    for (final id in ['', 'ABC', '${_id}0', _id.toUpperCase()]) {
      expect(
        () => PartnerDiagnosticsPayload.parse(_payload(), id: id),
        refused,
      );
    }
    final bad = <String>[
      '任意文本',
      '{"v":1,"events":[]}',
      '{"v":1,"events":[{"t":1,"area":"app","state":"ok","ms":1,"ref":"","extra":1}]}',
      '{"v":2,"events":[{"t":1,"area":"app","state":"ok","ms":1,"ref":""}]}',
      '{"v":1,"events":[{"t":1.0,"area":"app","state":"ok","ms":1,"ref":""}]}',
      '{"v":1,"events":[{"t":1,"area":"chat","state":"ok","ms":1,"ref":""}]}',
      '{"v":1,"events":[{"t":1,"area":"app","state":"send","ms":1,"ref":""}]}',
      '{"v":1,"events":[{"t":1,"area":"app","state":"ok","ms":3600001,"ref":""}]}',
      '{"v":1,"events":[{"t":1,"area":"app","state":"ok","ms":1,"ref":"../x"}]}',
      '{"v":1,"events":[{"t":1,"area":"app","state":"ok","ms":1,"ref":"" ,"t":2}]}',
      _payload(events: 201),
    ];
    for (final raw in bad) {
      expect(
        () => PartnerDiagnosticsPayload.parse(raw, id: _id),
        refused,
        reason: raw.length > 120 ? raw.substring(0, 120) : raw,
      );
    }
    final oversized =
        '{"v":1,"events":[${List<String>.filled(200, '{"t":1700000000000,"area":"app","state":"ok","ms":0,"ref":"${'a' * 32}"}').join(',')}],"pad":"${'z' * 47000}"}';
    expect(
      utf8.encode(oversized).length,
      greaterThan(PartnerDiagnosticsPayload.maxBytes),
    );
    expect(() => PartnerDiagnosticsPayload.parse(oversized, id: _id), refused);
    final whitelistOnly = oversized.replaceFirst(',"pad":"${'z' * 47000}"', '');
    expect(
      PartnerDiagnosticsPayload.parse(whitelistOnly, id: _id).canonical,
      isNot(contains('pad')),
    );
  });

  test('电脑端目录按版本和匿名设备隔离，保存回执幂等且冲突不覆盖', () async {
    final base = await Directory.systemTemp.createTemp('dsh-diagnostics-');
    addTearDown(() async {
      if (base.existsSync()) await base.delete(recursive: true);
    });
    final personal = DesktopDiagnosticsStore(
      channel: 'personal',
      localAppData: base.path,
    );
    final community = DesktopDiagnosticsStore(
      channel: 'community',
      localAppData: base.path,
    );
    const session = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
    const peer = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
    final payload = _payload();
    final digest = await personal.save(
      session: session,
      peerDeviceId: peer,
      id: _id,
      payload: payload,
    );
    final tag = DesktopDiagnosticsStore.deviceTag(
      session: session,
      peerDeviceId: peer,
    );
    final file = File(
      p.join(
        base.path,
        'LingPartner',
        'diagnostics',
        'phones',
        tag,
        '$_id.json',
      ),
    );
    expect(file.existsSync(), isTrue);
    expect(await file.readAsString(), payload);
    expect(
      await personal.save(
        session: session,
        peerDeviceId: peer,
        id: _id,
        payload: payload,
      ),
      digest,
    );
    await expectLater(
      personal.save(
        session: session,
        peerDeviceId: peer,
        id: _id,
        payload: _payload(ms: 11),
      ),
      throwsA(isA<FileSystemException>()),
    );
    await expectLater(
      personal.save(
        session: session,
        peerDeviceId: peer,
        id: '../escape',
        payload: payload,
      ),
      throwsA(isA<FormatException>()),
    );
    final other = File(
      p.join(
        base.path,
        'LingPartnerCommunity',
        'diagnostics',
        'phones',
        tag,
        '$_id.json',
      ),
    );
    expect(other.existsSync(), isFalse);
    await community.save(
      session: session,
      peerDeviceId: peer,
      id: _id,
      payload: _payload(ms: 11),
    );
    expect(await other.readAsString(), _payload(ms: 11));
    expect(await file.readAsString(), payload);
    expect(
      DesktopDiagnosticsStore.deviceTag(session: session, peerDeviceId: peer),
      isNot(
        DesktopDiagnosticsStore.deviceTag(
          session: session,
          peerDeviceId: 'c' * 36,
        ),
      ),
    );
  });
}
