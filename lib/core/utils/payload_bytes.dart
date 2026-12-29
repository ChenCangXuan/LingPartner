/// 载荷体积估算（流量预算与诊断用）。
///
/// ## 为什么要估算而不是精确统计
///
/// 一次历史页可以带上万条事件、单页十几 MB（实测最大单页 12.3 MB）。在 UI
/// isolate 上逐条 `jsonEncode` 会把帧率打穿——这与
/// `RemoteDiagnostics._estimateRecordsBytes` 的选择一致：抽样放大。
///
/// 估算值**只用于预算判断与诊断计数**，不参与任何正确性判定：算多了只会
/// 提前停止翻页（下一拍接着翻），算少了只会多下一两页，两种偏差都不会丢数据。
library;

import 'dart:convert';

/// 精确字节数（JSON 编码后的 UTF-8 长度）。编码失败按 0 记，不抛。
int payloadBytesOf(Object? payload) {
  try {
    return utf8.encode(jsonEncode(payload)).length;
  } on Object {
    return 0;
  }
}

/// 列表载荷的估算字节数：超过 [sampleCount] 条时取首尾各一半抽样放大。
///
/// 空列表记 0；[sampleCount] 必须 >= 2（否则抽样只取一端，偏差更大）。
int estimatePayloadBytes(List<Object?> items, {int sampleCount = 10}) {
  if (items.isEmpty) return 0;
  final int count = sampleCount < 2 ? 2 : sampleCount;
  if (items.length <= count) return payloadBytesOf(items);
  final int half = count ~/ 2;
  final List<Object?> sample = <Object?>[
    ...items.take(half),
    ...items.skip(items.length - half),
  ];
  return (payloadBytesOf(sample) * items.length) ~/ count;
}
