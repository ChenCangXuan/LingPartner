package com.dshpartner.dshpartner.phone

import android.Manifest
import android.app.AppOpsManager
import android.content.Context
import android.content.pm.PackageManager
import android.os.Build
import android.os.Process
import android.provider.Settings

/**
 * 能力台账（契约 06 §6.5.1：权限一次授权一直默认）。
 *
 * ## 这里为什么只是「查」而不是「管」
 *
 * 契约把授权状态与工具可用性彻底分开：**权限状态不改工具名、不改 schema**，
 * 不可用时工具仍在，返回一句可执行的说明（§6.5.1 U1）。所以这里不申请权限、
 * 不弹对话框、不记忆状态，只回答「此刻能不能用」。申请与引导在设置页
 * （lib/app/settings_page.dart 的权限引导段），两边看的是同一组判据。
 *
 * ## 每个能力各自的判据不一样
 *
 * - 短信 / 相册：运行时权限（checkSelfPermission）。
 * - 通知使用权：没有运行时权限，查系统已授权列表**并且**要求监听器真的连着。
 *   只看列表会漏掉「列表还在、服务已被系统回收」这种半通状态。
 * - 无障碍：系统启用列表命中本应用任一无障碍组件**或**服务自报已连上。
 *   只看自报会在刚开机、刚更新安装包时误报「没开」。
 * - 使用情况：没有运行时权限，AppOpsManager 的 OPSTR_GET_USAGE_STATS 是唯一判据；
 *   很多 ROM 上 checkSelfPermission 永远是 GRANTED，用它判会得到假阳性。
 * - SAF：没有权限位，看有没有持久化的目录树授权。
 */
object PhoneCapability {

    const val SMS = "sms"
    const val NOTIFICATION_ACCESS = "notification_access"
    const val MEDIA = "media"
    const val SAF = "saf"
    const val ACCESSIBILITY = "accessibility"
    const val USAGE_STATS = "usage_stats"
    const val MAIL = "mail"
    const val ALL_FILES = "all_files_access"

    val all: List<String> = listOf(
        SMS,
        NOTIFICATION_ACCESS,
        MEDIA,
        SAF,
        ACCESSIBILITY,
        USAGE_STATS,
        MAIL,
    )

    /** 本应用的无障碍组件（两个都要认，见 [accessibilityEnabledIn]）。 */
    val accessibilityClassNames: List<String> = listOf(
        "com.dshpartner.dshpartner.observe.PartnerAccessibilityService",
        "com.dshpartner.dshpartner.phone.A11yDriver",
    )

    /** 通知监听器组件。 */
    const val NOTIFICATION_LISTENER_CLASS = "com.dshpartner.dshpartner.phone.NotificationAccessService"

    /**
     * 查一个能力此刻是否可用。
     *
     * [a11yConnected] 由 A11yDriver 自己上报——无障碍服务是否连上，只有服务自己
     * 知道。但它只作为**加分项**：刚开机或刚装新版时服务还没连上，而用户明明
     * 已经开过无障碍，此时报 denied 会让模型劝用户去重开一遍。
     */
    fun granted(context: Context, capability: String, a11yConnected: Boolean = false): Boolean =
        when (capability) {
            SMS -> hasPermission(context, Manifest.permission.READ_SMS)
            MEDIA -> hasMediaPermission(context)
            // 「且」而不是「或」：列表还在但监听断连时，通知工具全都会失败，
            // 此时报 granted 等于让模型去撞墙。断连的说明在 [hint] 里给。
            //
            // 唯一的例外是「本进程还没收到过 onListenerConnected」：进程刚起来、
            // 系统还没把服务绑回来，此时 connected 必然是 false，但用户明明开着。
            // 这种冷启动窗口里只认列表，否则每次冷启都会误报「没开通知使用权」。
            // 断连（绑过又断）仍然判 false，那才是真的半通。
            NOTIFICATION_ACCESS -> NotificationAccessService.isEnabled(context) &&
                (NotificationAccessService.connected || !NotificationAccessService.everConnected)
            ACCESSIBILITY -> a11yConnected ||
                accessibilityEnabledIn(readEnabledAccessibility(context), context.packageName, accessibilityClassNames)
            USAGE_STATS -> hasUsageStats(context)
            SAF -> SafStore(context).trees().isNotEmpty()
            ALL_FILES -> com.dshpartner.dshpartner.storage.StorageAccess.isAllFilesAccessGranted(context)
            // 邮箱不走原生：账号配了就算有（真正的可用性在 Dart 侧建连时才知道）。
            MAIL -> true
            else -> false
        }

    /**
     * 不可用时给人看的一句话（§6.5.1 U2：可执行说明，不是错误码）。
     *
     * [context] 可选：只有通知使用权需要区分「没开」与「被系统回收」两种情形，
     * 传了才细分；其余能力与既有调用点一律只传能力名，行为不变。
     */
    fun hint(capability: String, context: Context? = null): String = when (capability) {
        SMS -> "需要短信读取权限：设置 → 应用 → DSHPartner → 权限 → 短信，允许后重试。"
        MEDIA -> "需要照片与视频权限：设置 → 应用 → DSHPartner → 权限 → 照片和视频，允许后重试。"
        NOTIFICATION_ACCESS ->
            if (context != null &&
                NotificationAccessService.isEnabled(context) &&
                NotificationAccessService.everConnected &&
                !NotificationAccessService.connected
            ) {
                NOTIFICATION_DISCONNECTED_HINT
            } else {
                "需要通知使用权：设置 → 通知 → 通知使用权 → DSHPartner，打开后重试。"
            }
        ACCESSIBILITY -> "需要无障碍服务：设置 → 无障碍 → 已下载的服务 → DSHPartner 屏幕操作，打开后重试。"
        USAGE_STATS -> "需要使用情况访问权限：设置 → 应用 → 特殊应用权限 → 使用情况访问 → DSHPartner，允许后重试。"
        SAF -> "需要重新选择目录：在设置页点「选择文档目录」并授权。"
        ALL_FILES -> "需要先开启「所有文件访问权限」：在设置 → 系统权限总览中点击一键开启。"
        MAIL -> "需要先在设置页配置邮箱账号与授权码。"
        else -> "该能力在当前设备上不可用。"
    }

    /** 通知监听器连着、但系统列表里仍有本应用时的说明。 */
    const val NOTIFICATION_DISCONNECTED_HINT: String =
        "通知使用权可能已被系统回收，请到系统设置重新打开。"

    fun hasPermission(context: Context, permission: String): Boolean =
        context.checkSelfPermission(permission) == PackageManager.PERMISSION_GRANTED

    private fun hasMediaPermission(context: Context): Boolean {
        if (com.dshpartner.dshpartner.storage.StorageAccess.isAllFilesAccessGranted(context)) {
            return true
        }
        return when {
            Build.VERSION.SDK_INT >= 34 ->
                hasPermission(context, Manifest.permission.READ_MEDIA_IMAGES) ||
                    hasPermission(context, Manifest.permission.READ_MEDIA_VIDEO) ||
                    hasPermission(context, Manifest.permission.READ_EXTERNAL_STORAGE) ||
                    hasPermission(context, "android.permission.READ_MEDIA_VISUAL_USER_SELECTED")
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU ->
                hasPermission(context, Manifest.permission.READ_MEDIA_IMAGES) ||
                    hasPermission(context, Manifest.permission.READ_MEDIA_VIDEO) ||
                    hasPermission(context, Manifest.permission.READ_EXTERNAL_STORAGE)
            else -> hasPermission(context, Manifest.permission.READ_EXTERNAL_STORAGE)
        }
    }

    /**
     * 使用情况访问：只认 AppOps。
     *
     * checkSelfPermission(PACKAGE_USAGE_STATS) 在多数 ROM 上恒为 GRANTED（它是
     * signature 权限），拿它判会得到假阳性——然后 queryUsageStats 静默返回空集，
     * 表现为「工具成功了但什么也没有」。契约 §6.3.1 明确要求先查 AppOps。
     */
    fun hasUsageStats(context: Context): Boolean {
        val appOps = context.getSystemService(Context.APP_OPS_SERVICE) as? AppOpsManager ?: return false
        val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            appOps.unsafeCheckOpNoThrow(
                AppOpsManager.OPSTR_GET_USAGE_STATS,
                Process.myUid(),
                context.packageName,
            )
        } else {
            @Suppress("DEPRECATION")
            appOps.checkOpNoThrow(
                AppOpsManager.OPSTR_GET_USAGE_STATS,
                Process.myUid(),
                context.packageName,
            )
        }
        return mode == AppOpsManager.MODE_ALLOWED
    }

    private fun readEnabledAccessibility(context: Context): String? =
        try {
            Settings.Secure.getString(
                context.contentResolver,
                Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
            )
        } catch (error: Exception) {
            // 读系统设置失败按「查不到」处理，既不判 denied 也不判 granted。
            null
        }
}

/**
 * 系统启用列表里是否命中本应用的任一无障碍组件。
 *
 * 系统存的是 `包名/完整类名`，不同 ROM 会写成 `包名/.短类名` 或 `包名/短类名`，
 * 三种都要认。多项用 `:` 分隔。纯函数、不碰 Context，便于纯 JVM 单测。
 */
fun accessibilityEnabledIn(
    raw: String?,
    packageName: String,
    classNames: Collection<String>,
): Boolean {
    if (raw.isNullOrEmpty() || classNames.isEmpty()) return false
    val candidates = HashSet<String>(classNames.size * 3)
    for (className in classNames) {
        val shortName = className.removePrefix("$packageName.")
        candidates.add("$packageName/" + className)
        candidates.add("$packageName/." + shortName)
        candidates.add("$packageName/" + shortName)
    }
    return raw.split(':').any { entry ->
        val trimmed = entry.trim()
        trimmed.isNotEmpty() && candidates.any { it.equals(trimmed, ignoreCase = true) }
    }
}

/**
 * 系统通知监听器列表里是否有本应用的监听器。
 *
 * 与无障碍同形：系统存的是 `包名/完整类名`，部分 ROM 写成 `包名/.短类名` 或
 * `包名/短类名`，三种都认；多个监听器用 `:` 分隔，逐个比对。
 *
 * **只写了包名、没写类名的条目不算命中**：那是一个残缺组件名，认它等于把判据
 * 放宽成「列表里有这个包名」，别的监听器或历史残留都能蒙对。宁可判没开，让用户
 * 去系统设置里看一眼。纯函数，便于纯 JVM 单测。
 */
fun notificationListenerEnabledIn(raw: String?, packageName: String, className: String): Boolean {
    if (raw.isNullOrEmpty() || packageName.isEmpty() || className.isEmpty()) return false
    val shortName = className.removePrefix("$packageName.")
    return raw.split(':').any { entry ->
        val component = entry.trim()
        if (component.isEmpty()) {
            false
        } else {
            val entryPackage = component.substringBefore('/')
            val entryClass = component.substringAfter('/', "")
            entryClass.isNotEmpty() &&
                entryPackage.equals(packageName, ignoreCase = true) &&
                (
                    entryClass.equals(className, ignoreCase = true) ||
                        entryClass.equals(shortName, ignoreCase = true) ||
                        entryClass.equals("." + shortName, ignoreCase = true)
                    )
        }
    }
}
