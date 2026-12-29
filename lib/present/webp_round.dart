/// 动画 WebP 的一圈时长（毫秒）。
///
/// ## 为什么它是一个独立文件（而不是某个类里的私有方法）
///
/// 契约 `03` §3.10.3a 纪律 3 修订后：**时长不是 manifest 字段**。一条动作的一圈
/// 时长只能由该 WebP 的 `ANMF` 块逐帧相加得出。这意味着「时长」从一个
/// **静态声明**变成了一个**解析动作**，而它有三个消费方：
///
/// | 消费方 | 用一圈时长做什么 |
/// |---|---|
/// | `ActionScheduler` | 判断 `boundary()` 何时到（常规切换只在这里发生） |
/// | 席位叠加层 | 排「播完回槽」的定时器 |
/// | 待机轮播 | 排下一条的间隔 |
///
/// 三个消费方各写一份解析 = 三份真源。所以这里做成**唯一实现 + 进程内缓存**，
/// 谁要时长都问它。
///
/// ## 为什么必须从 ANMF 读，不能信 manifest 的声明值（2026-11-07 实测）
///
/// 删字段之前 manifest 里写着：8 条循环类全是 `minDisplayMs: 3000`，
/// 而它们的真实一圈是 7 条 3984ms + 1 条 9960ms（`sleepy`）——**幅度差 32.8%~232%**。
/// 任何「按 3000 切走」的实现都会腰斩动作，而 SPEC §5 要求切换只发生在
/// 「当前动作播完一圈」那一刻。这组数字是「必须删字段」的第一手理由。
///
/// ## 为什么按需解析 + 缓存，而不是启动时全解
///
/// 31 条动画 WebP 合计约 65 MiB。启动期全读进内存不可接受；而每条动作在
/// 一个会话里通常只播几次。所以：**第一次要播某条时才解析，结果缓存**。
/// 解析失败也缓存（`null`），避免同一份坏文件被反复重试拖慢每一帧。
///
/// ## 失败语义：返回 `null`，不猜
///
/// `null` 的含义是「这条素材不是可播的动画」——调用方**必须不播**它，
/// 而不是用某个兜底毫秒数顶上去（那正是 SPEC H3 与判据 V8 禁止的
/// 那些固定毫秒兜底常量）。
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

/// 一圈时长解析器。**全工程唯一的 ANMF 读取实现。**
abstract final class WebpRound {
  /// 进程内缓存：`assetPath → 一圈时长（null = 解析过但不可播）`。
  ///
  /// **键是完整 asset 路径**（含 `assets/pets/...` 前缀）。用相对路径会让
  /// 两个 pack 的同名动作撞在同一个键上——那会让 A 角色的 `happy` 拿到
  /// B 角色的时长，而两个角色可能帧数不同。
  static final Map<String, int?> _cache = <String, int?>{};

  /// 已解析过的条目数（诊断/测试用）。
  static int get cacheSize => _cache.length;

  /// 清空缓存（测试用，以及 pack 热替换时）。
  static void clearCache() => _cache.clear();

  /// 解析某条资源的**一圈时长**。带进程内缓存。
  ///
  /// [bundle] 不给时用 [rootBundle]。注入点存在是为了让单测能喂磁盘/内存字节，
  /// 不必把文件打进 asset bundle。
  static Future<int?> resolve(String assetPath, {AssetBundle? bundle}) async {
    if (assetPath.isEmpty) return null;
    if (_cache.containsKey(assetPath)) return _cache[assetPath];

    int? result;
    try {
      // **外置包走文件系统**（契约 `01` §1.7.5）：下载后的 pack 在 App 私有
      // 目录，路径是绝对路径，`rootBundle.load` 对它必然抛异常，于是每条动作
      // 都被判成「不可播」——表现就是待机轮播一条都不启动、动作调度器候选恒空。
      // 判定与 `pack_paths.dart` 的 `isExternalPackPath` 同一条：以 `/` 开头。
      final Uint8List bytes;
      if (assetPath.startsWith('/')) {
        bytes = await File(assetPath).readAsBytes();
      } else {
        final ByteData data = await (bundle ?? rootBundle).load(assetPath);
        bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      }
      result = parse(bytes);
    } catch (_) {
      // 资源不存在 / bundle 读不出来 / 解码异常——统一按「不可播」处理。
      // **只吞异常类型，不记路径与正文**（`09` 证据纪律）；调用方读日志时
      // 需要知道是哪条动作，所以由调用方自己记 action id。
      result = null;
    }
    _cache[assetPath] = result;
    return result;
  }

  /// 纯函数：从 WebP 字节里算出所有帧时长之和（毫秒）。
  ///
  /// 返回 `null` 表示「这不是一条可播的动画」，三种情形：
  /// 1. 不是 RIFF/WEBP 容器（静态 PNG、损坏文件、空字节）；
  /// 2. 没有 `ANMF` 块（单帧 WebP、或静态图）；
  /// 3. `ANMF` 块结构坏了（头不足 16 字节）。
  ///
  /// ## 容器结构（为什么这么读）
  ///
  /// ```
  /// RIFF <size> WEBP
  ///   VP8X  (扩展头，动图必有，含 ANIM/ANMF 标志位)
  ///   ANIM  (全局参数：背景色 + loop_count)
  ///   ANMF  (每帧一个)  ← 时长在它的头里
  ///     ...
  /// ```
  ///
  /// `ANMF` 载荷的头 16 字节布局（三个 24 位小端字段 + 两个 8 位）：
  ///
  /// | 偏移 | 宽度 | 含义 |
  /// |---|---|---|
  /// | 0 | 3 | 帧的 x 坐标 / 2 |
  /// | 3 | 3 | 帧的 y 坐标 / 2 |
  /// | 6 | 3 | 帧宽 − 1 |
  /// | 9 | 3 | 帧高 − 1 |
  /// | 12 | 3 | **本帧时长（毫秒）** ← 只要这个 |
  /// | 15 | 1 | 处置方式与混合标志 |
  ///
  /// **为什么不用 `frame.duration` 之类的库**：Dart 没有标准库读这个；
  /// 引第三方包只为读 3 个字节不划算，而且会把「资产可信度」交给一个
  /// 我们不控制的解析器（契约 `03` §3.10.4 末段：生成/下载文件按不可信输入处理）。
  static int? parse(Uint8List bytes) {
    // 最小容器：12 字节头 + 至少一个 8 字节块头 = 20 字节。
    if (bytes.length < 20) return null;
    // RIFF....WEBP
    if (bytes[0] != 0x52 || // R
        bytes[1] != 0x49 || // I
        bytes[2] != 0x46 || // F
        bytes[3] != 0x46 || // F
        bytes[8] != 0x57 || // W
        bytes[9] != 0x45 || // E
        bytes[10] != 0x42 || // B
        bytes[11] != 0x50) {
      // P
      return null;
    }

    int total = 0;
    int frames = 0;
    int i = 12;
    while (i + 8 <= bytes.length) {
      // 块头：4 字节 FourCC + 4 字节小端长度。
      final bool isAnmf =
          bytes[i] == 0x41 && // A
              bytes[i + 1] == 0x4E && // N
              bytes[i + 2] == 0x4D && // M
              bytes[i + 3] == 0x46; // F
      final int size = bytes[i + 4] |
          (bytes[i + 5] << 8) |
          (bytes[i + 6] << 16) |
          (bytes[i + 7] << 24);
      if (size < 0) return null; // 长度字段溢出成负数 = 结构坏了
      final int payloadStart = i + 8;
      if (isAnmf) {
        // **载荷必须够 16 字节**：不够说明这个 ANMF 被截断，
        // 整条素材不可信 —— 宁可判不可播，也不要用半个时长去排定时器。
        if (payloadStart + 16 > bytes.length) return null;
        final int ms = bytes[payloadStart + 12] |
            (bytes[payloadStart + 13] << 8) |
            (bytes[payloadStart + 14] << 16);
        total += ms;
        frames += 1;
      }
      // RIFF 块按偶数字节对齐（奇数长度后面补 1 字节 padding）。
      final int advance = 8 + size + (size.isOdd ? 1 : 0);
      // advance 必须为正，否则死循环（size=0 且 padding=0 时 advance=8，
      // 仍然前进；这里只是兜住 size 被读成负数的情形）。
      if (advance <= 0) return null;
      i += advance;
    }

    if (frames == 0) return null; // 没有 ANMF = 不是动画
    return total;
  }
}
