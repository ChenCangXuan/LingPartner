/// devtest 专用造数开关（进程级、只在 debug 生效）。
///
/// 四个开关，同一套范式：
///
/// - `debugFingerprintReadFailure`：指纹页「读取失败」态（D68 / 批 A2）。
/// - `debugSafRevokeFailure`：盾牌页撤销「文件」行授权必失败（批 F / D103）。
///   设备上造不出这个现场——原生侧 `SafStore.forgetTree` 把 `SecurityException`
///   吞成成功了（这次吞异常本身是对的），于是失败文案只有代码级读数。
///   开关打开时页面侧不发载体调用、直接拿失败回执，好让模拟器拍到失败文案。
/// - `debugForceNoModelChannel`：巩固「跑完一轮，但没接上模型，画像没写成」
///   即使手机已配置模型也能验证这个分支。打开开关时为
///   `PortraitGenerator` 的 `client:` 传 null（只断画像阶段，L1 候选生成用的
///   `modelClient:` 不动），于是画像阶段直接返回 `no-model-channel`。
/// - `debugForceNoBackupScheduler`：备份页「备份还没跑起来」（D122 / 批 G13）。
///   生产调用点写死 `BackupScheduler.shared`，要造 `scheduler == null` 就得改
///   生产代码或破坏单例。开关打开时设置页备份入口把 `scheduler:` 传 null。
///
/// 共同约束：
///
/// - 只在 debug 下有效：release 里 assert 被剥离，getter 恒假、setter 连内部
///   状态都不改（与 `registerDshPartnerExtensions` 的 assert 门同款做法）。
/// - 进程级、不持久化：热重启即回默认假，不落任何存储。
/// - 取证用法：进页面前调 `set...Failure(true)` 造态，验完调 `reset...Failure()`；
///   不传则保持原状。
library;

bool _fingerprintReadFailure = false;

/// 指纹页「读取失败」造数开关的当前值；release 恒为 false。
bool get debugFingerprintReadFailure {
  var enabled = false;
  assert(() {
    enabled = true;
    return true;
  }());
  return enabled && _fingerprintReadFailure;
}

/// 置真 / 复位指纹页「读取失败」造数开关；release 下连内部状态都不改。
void setFingerprintReadFailure(bool value) {
  var enabled = false;
  assert(() {
    enabled = true;
    return true;
  }());
  if (!enabled) return;
  _fingerprintReadFailure = value;
}

/// 复位指纹页「读取失败」造数开关。
void resetFingerprintReadFailure() => setFingerprintReadFailure(false);

bool _safRevokeFailure = false;

/// 盾牌页「撤销文件夹授权必失败」造数开关的当前值；release 恒为 false。
bool get debugSafRevokeFailure {
  var enabled = false;
  assert(() {
    enabled = true;
    return true;
  }());
  return enabled && _safRevokeFailure;
}

/// 置真 / 复位盾牌页「撤销失败」造数开关；release 下连内部状态都不改。
void setSafRevokeFailure(bool value) {
  var enabled = false;
  assert(() {
    enabled = true;
    return true;
  }());
  if (!enabled) return;
  _safRevokeFailure = value;
}

/// 复位盾牌页「撤销失败」造数开关。
void resetSafRevokeFailure() => setSafRevokeFailure(false);

bool _forceNoModelChannel = false;

/// 巩固画像阶段「没接上模型」造数开关的当前值；release 恒为 false。
bool get debugForceNoModelChannel {
  var enabled = false;
  assert(() {
    enabled = true;
    return true;
  }());
  return enabled && _forceNoModelChannel;
}

/// 置真 / 复位画像阶段「没接上模型」造数开关；release 下连内部状态都不改。
void setForceNoModelChannel(bool value) {
  var enabled = false;
  assert(() {
    enabled = true;
    return true;
  }());
  if (!enabled) return;
  _forceNoModelChannel = value;
}

/// 复位画像阶段「没接上模型」造数开关。
void resetForceNoModelChannel() => setForceNoModelChannel(false);

bool _forceNoBackupScheduler = false;

/// 备份页「备份还没跑起来」造数开关的当前值；release 恒为 false。
bool get debugForceNoBackupScheduler {
  var enabled = false;
  assert(() {
    enabled = true;
    return true;
  }());
  return enabled && _forceNoBackupScheduler;
}

/// 置真 / 复位备份页「没挂上调度器」造数开关；release 下连内部状态都不改。
void setForceNoBackupScheduler(bool value) {
  var enabled = false;
  assert(() {
    enabled = true;
    return true;
  }());
  if (!enabled) return;
  _forceNoBackupScheduler = value;
}

/// 复位备份页「没挂上调度器」造数开关。
void resetForceNoBackupScheduler() => setForceNoBackupScheduler(false);
