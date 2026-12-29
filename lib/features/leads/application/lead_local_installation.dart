import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

/// 本机负责人空间标识的本地保存键。
///
/// 只用于把本机名册与同设备上的其他安装、其他伙伴分开，不承载账号或凭据。
const String kLeadLocalInstallationIdKey = 'leads.local.installation.v1';

/// 按本次安装读取或建立本机负责人空间标识。
///
/// 写入后立即回读核对；存储不可用或无法确认时抛错，调用方应显示本机身份
/// 暂不可用，不能退回所有安装共用的范围。
final class LeadLocalInstallation {
  const LeadLocalInstallation._();

  static Future<String>? _pending;

  static Future<String> readOrCreate() {
    final Future<String>? existing = _pending;
    if (existing != null) return existing;
    late final Future<String> pending;
    pending = _readOrCreate().whenComplete(() {
      if (identical(_pending, pending)) _pending = null;
    });
    _pending = pending;
    return pending;
  }

  static Future<String> _readOrCreate() async {
    final SharedPreferences prefs = await SharedPreferences.getInstance();
    final String existing = (prefs.getString(kLeadLocalInstallationIdKey) ?? '')
        .trim();
    if (existing.isNotEmpty && existing.length <= 128) return existing;
    final String created = const Uuid().v4();
    final bool saved = await prefs.setString(
      kLeadLocalInstallationIdKey,
      created,
    );
    if (!saved) {
      throw StateError('local installation identity unavailable');
    }
    final String confirmed =
        (prefs.getString(kLeadLocalInstallationIdKey) ?? '').trim();
    if (confirmed != created) {
      throw StateError('local installation identity not persisted');
    }
    return created;
  }
}
