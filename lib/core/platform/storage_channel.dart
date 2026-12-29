/// 存储权限与公共日志目录（契约 `13` §13.2.1 主路径的前提）。
///
/// 为什么必须有这个文件：`13` §13.2.1 的主路径是
/// `/storage/emulated/0/dshpartner/logs/` + `adb pull`，而该目录在
/// targetSdk=28 下需要 `WRITE_EXTERNAL_STORAGE` 运行时授权。
/// 原生侧通道 `dshpartner/storage` 早已就绪，Dart 侧没有调用点——
/// 那正是契约 §11.4.1 第 4 类失败（「能 grep 到定义，grep 不到调用」）。
/// 本文件就是那个调用点。
///
/// 纪律（§1.8.1）：权限是前提不是降级路径。
/// 未授予时**提示并引导开启**，开启后立即生效；不静默接受私有目录了事。
library;

import 'dart:io' show Platform;

import 'package:flutter/services.dart';

class StorageChannel {
  StorageChannel({MethodChannel? channel, bool? isAndroid})
    : _channel = channel ?? defaultChannel,
      _isAndroid = isAndroid ?? Platform.isAndroid;

  static const MethodChannel defaultChannel = MethodChannel('dshpartner/storage');

  final MethodChannel _channel;

  /// 平台判定可注入：单测里不想让 `Platform.isAndroid` 决定分支。
  /// 生产默认值就是真实平台，不再维护一个「恒 true」的静态假值——
  /// 那种默认值会让桌面或测试环境误走 Android 分支。
  final bool _isAndroid;

  /// 当前是否已获得可以写公共目录的存储授权。
  Future<bool> isGranted() async {
    if (!_isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('isGranted') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      // 通道不存在说明原生没注册：这是接线错误，不是权限问题。
      return false;
    }
  }

  /// 发起授权。返回 `true` 表示**已发起**，不是「已授予」——
  /// 系统弹窗是异步的，等它返回会把调用方永久挂住（用户可能停在设置页）。
  /// 调用方必须在回到前台后重新 [isGranted]。
  Future<bool> requestAccess() async {
    if (!_isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('requestAccess') ?? false;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  /// 公共日志目录绝对路径；不可用时为 `null`（调用方据此回落私有目录）。
  Future<String?> publicLogDir() async {
    if (!_isAndroid) return null;
    try {
      return await _channel.invokeMethod<String>('publicLogDir');
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
  }

  /// 未授权则发起授权；已授权直接返回 true。
  ///
  /// 只在「确实是权限缺失」时弹窗：通道缺失（原生没注册）不弹，
  /// 否则用户会看到一个点了也没用的系统弹窗。
  Future<bool> ensureAccess() async {
    if (await isGranted()) return true;
    return requestAccess();
  }
}
