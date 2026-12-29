import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../ui/partner/automation/night_sleep.dart';

part 'night_sleep_control.dart';

const _channel = MethodChannel('dshpartner/night_sleep');

Future<Map<String, bool?>> _inspect() async {
  final fields = await _channel.invokeMapMethod<String, bool?>('inspect');
  if (fields == null) throw StateError('未收到手机检查结果');
  return fields;
}

Future<void> openNightSleep(BuildContext context) async {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) {
    return;
  }
  await Navigator.of(context).push<void>(
    MaterialPageRoute(
      builder: (page) => NightPreflightPage(
        inspect: _inspect,
        onConfigure: () => Navigator.of(
          page,
        ).push<void>(MaterialPageRoute(builder: (_) => const _NightControl())),
      ),
    ),
  );
}
