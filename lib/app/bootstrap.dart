/// 启动期装配的少量进程级槽与工具脚本落地（W5-1 第 3 笔 3a 从 lib/main.dart 下沉）。
///
/// 这里只放 3a 用得上的七条。runBootstrap 与主函数切分属于 3e，本文件不碰。
/// 四个实例槽用公开 getter/setter 暴露，main.dart 留同名转发，原调用点不动。
library;

import 'dart:io' show Directory, File;
import 'dart:typed_data' show ByteData, Uint8List;

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart' show getApplicationSupportDirectory;
import 'package:flutter/services.dart' show rootBundle;

import '../core/logging/app_logger.dart';
import '../data/partner_data_layer.dart';
import '../observe/automation/automation_rule_engine.dart'
    show AutomationRuleEngine;
import '../present/activity_tap.dart';
import '../present/bridge_impl.dart' show MethodChannelPresentBridge;
import '../worker/phone/phone_worker_assembly.dart' show PhoneWorkerRuntime;

PhoneWorkerRuntime? _phoneWorkerRuntime;

/// 手机 Worker 运行时（M2，契约 01 §1.1.4、02 §2.3）。
PhoneWorkerRuntime? get phoneWorkerRuntime => _phoneWorkerRuntime;

set phoneWorkerRuntime(PhoneWorkerRuntime? value) =>
    _phoneWorkerRuntime = value;

AutomationRuleEngine? _automationRuleEngine;

/// 事件驱动自动化规则引擎（监听 `com.dshpartner.dshpartner/automation_events`）。
AutomationRuleEngine? get automationRuleEngine => _automationRuleEngine;

set automationRuleEngine(AutomationRuleEngine? value) =>
    _automationRuleEngine = value;

Object? _devTestServer;

/// 本机调试服务（仅 debug/profile）。
Object? get devTestServer => _devTestServer;

set devTestServer(Object? value) => _devTestServer = value;

ActivityTap? _activityTap;

/// 原生活动事件接入点。
ActivityTap? get activityTap => _activityTap;

set activityTap(ActivityTap? value) => _activityTap = value;

MethodChannelPresentBridge? _presentBridge;

/// 呈现桥接（Dart 侧）。必须持有实例，不能只内联一次构造。
///
/// 两条上行链路挂在它的流上：composerSubmits（轻量层输入提交）与
/// expandFullRequests（展开完整对话）。它是 MethodChannel 的
/// setMethodCallHandler 注册者——实例被丢弃不会让通道失效，
/// 但没人 listen 它的流，事件就永远没有消费者。
MethodChannelPresentBridge? get presentBridge => _presentBridge;

set presentBridge(MethodChannelPresentBridge? value) => _presentBridge = value;

/// 解析 App 私有 filesDir。
///
/// 用 getApplicationSupportDirectory().path 就是 filesDir 本身；
/// 不做任何字符串加工（契约 §5.1.2 的 filesDir 就是它）。
Future<String> resolveAppFilesDir() async =>
    (await getApplicationSupportDirectory()).path;

/// 选 Python 解释器（方案 P2-c 的执行器用）。
///
/// 路径是实测出来的，不是猜的：设备 rootfs 里是 /opt/python/bin/python3.12；
/// 桌面宿主腿用宿主自己的 python3（由 PATH 解析）。
String ledgerPythonExecutable() {
  const String inRootfs = '/opt/python/bin/python3.12';
  const String onHost = 'python3';
  return defaultTargetPlatform == TargetPlatform.android ? inRootfs : onHost;
}

/// 把 assets/tools/ledger_day.py 落到 filesDir/tools/（幂等）。
///
/// 执行器要用 Python 跑它，而 Flutter 的 assets 在 APK 内，Python 打不开那个路径；
/// 首次运行时复制一份到私有目录，之后直接复用。已存在且大小一致就跳过。
Future<void> ensureLedgerScript(PartnerDataLayer layer) async {
  try {
    final Directory dir = Directory(p.join(layer.filesDir, 'tools'));
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final File target = File(p.join(dir.path, 'ledger_day.py'));
    final ByteData data = await rootBundle.load('assets/tools/ledger_day.py');
    final Uint8List bytes = data.buffer.asUint8List(
      data.offsetInBytes,
      data.lengthInBytes,
    );
    if (target.existsSync() && target.lengthSync() == bytes.length) return;
    await target.writeAsBytes(bytes, flush: true);
    AppLogger.instance.i(
      '[ledger] 脚本已落地 bytes=${bytes.length}',
      tag: LogTag.router,
    );
  } catch (error) {
    // 不阻断启动：脚本缺失时执行器返回 unknown，伙伴说查不到，
    // 而不会把没接说成今天没干活。
    AppLogger.instance.w(
      '[ledger] 脚本落地失败 type=${error.runtimeType}',
      tag: LogTag.router,
    );
  }
}
