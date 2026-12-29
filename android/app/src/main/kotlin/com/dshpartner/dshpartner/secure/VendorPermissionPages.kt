package com.dshpartner.dshpartner.secure

import android.app.Activity
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.util.Log

/**
 * 手机厂商权限管理页与跳转兜底策略（参照 `C:\Projects\dsh-go` 的 `VendorSettings` /
 * `RuntimePlugin.openVendorSettings` 与 `PhoneControl`）。
 *
 * ## 为什么不能只发一条 `ACTION_APPLICATION_DETAILS_SETTINGS`
 *
 * 1. `ACTION_APPLICATION_DETAILS_SETTINGS` 只落在「应用信息」一级首页，用户还得自己找
 *    「权限 → 短信 / 照片和视频」点两三层。
 * 2. 小米（MIUI / 澎湃 OS）、vivo / iQOO（OriginOS / FuntouchOS）、魅族、三星等 ROM
 *    都提供了直达本应用权限列表的专用入口；ColorOS 11+ 还支持通过 `permissionList` +
 *    `isGetPermission` 把受阻权限直接高亮提示出来。
 * 3. 厂商内部页面可能随系统版本改名或收紧导出权限，所以必须先校验
 *    `resolveActivityInfo(...).exported == true`，再用多级兜底链确保永不崩溃或无反应。
 */
object VendorPermissionPages {

    private const val TAG = "VendorPermPages"

    const val VIVO = "vivo"
    const val XIAOMI = "xiaomi"
    const val HUAWEI = "huawei"
    const val HONOR = "honor"
    const val OPPO = "oppo"
    const val SAMSUNG = "samsung"
    const val MEIZU = "meizu"

    private const val VIVO_PERMISSIONS = "com.vivo.permissionmanager"
    private const val MIUI_SECURITY = "com.miui.securitycenter"
    private const val MEIZU_SAFE = "com.meizu.safe"
    private const val COLOROS_PERMISSION_LIST_EXTRA = "permissionList"
    private const val COLOROS_IS_GET_PERMISSION_EXTRA = "isGetPermission"

    /** 应用商店包名清单（用于判断是否为侧载安装；同 `dsh-go::PhoneControl.STORES`）。 */
    private val STORE_INSTALLERS = setOf(
        "com.android.vending",
        "com.xiaomi.market",
        "com.heytap.market",
        "com.oppo.market",
        "com.bbk.appstore",
        "com.huawei.appmarket",
        "com.hihonor.appmarket",
        "com.tencent.android.qqdownloader",
        "com.baidu.appsearch",
        "com.wandoujia.phoenix2",
        "com.qihoo.appstore",
        "com.sec.android.app.samsungapps",
        "com.meizu.mstore",
        "com.smartisanos.appstore",
        "zte.com.market",
        "com.lenovo.leos.appstore",
        "com.coolapk.market",
    )

    data class Page(
        val pkg: String? = null,
        val cls: String? = null,
        val action: String? = null,
        val packageExtra: String? = null,
    )

    /** 识别设备所属厂商族；原生安卓或未登记厂商回 `null`。 */
    fun vendorOf(manufacturer: String?, brand: String?): String? =
        matchVendor(manufacturer) ?: matchVendor(brand)

    private fun matchVendor(name: String?): String? {
        val normalized = name?.trim()?.lowercase() ?: return null
        if (normalized.isEmpty()) return null
        fun any(vararg keys: String): Boolean = keys.any { normalized.startsWith(it) }
        return when {
            any("vivo", "iqoo") -> VIVO
            any("xiaomi", "redmi", "poco") -> XIAOMI
            // 早期荣耀机型报 MANUFACTURER=HUAWEI 且跑华为管家，先判华为。
            any("huawei") -> HUAWEI
            any("honor", "hihonor") -> HONOR
            any("oppo", "oneplus", "realme") -> OPPO
            any("samsung") -> SAMSUNG
            any("meizu") -> MEIZU
            else -> null
        }
    }

    /** 各厂商直达本应用权限开关列表的候选页（最佳优先）。 */
    fun permissionPages(vendor: String?): List<Page> = when (vendor) {
        XIAOMI -> listOf(
            Page(
                pkg = MIUI_SECURITY,
                action = "miui.intent.action.APP_PERM_EDITOR",
                packageExtra = "extra_pkgname",
            ),
            Page(
                pkg = MIUI_SECURITY,
                cls = "com.miui.permcenter.permissions.PermissionsEditorActivity",
                packageExtra = "extra_pkgname",
            ),
            Page(
                pkg = MIUI_SECURITY,
                cls = "com.miui.permcenter.permissions.AppPermissionsEditorActivity",
                packageExtra = "extra_pkgname",
            ),
            Page(
                pkg = null,
                action = "miui.intent.action.APP_PERM_EDITOR",
                packageExtra = "extra_pkgname",
            ),
        )
        VIVO -> listOf(
            Page(
                pkg = VIVO_PERMISSIONS,
                cls = "com.vivo.permissionmanager.activity.SoftPermissionDetailActivity",
                packageExtra = "packagename",
            ),
            Page(
                pkg = VIVO_PERMISSIONS,
                action = "permission.intent.action.softPermissionDetail",
                packageExtra = "packagename",
            ),
            Page(
                pkg = VIVO_PERMISSIONS,
                cls = "com.vivo.permissionmanager.activity.PurviewTabActivity",
            ),
        )
        MEIZU -> listOf(
            Page(
                pkg = MEIZU_SAFE,
                action = "com.meizu.safe.security.SHOW_APPSEC",
                packageExtra = "packageName",
            ),
            Page(
                pkg = null,
                action = "com.meizu.safe.security.SHOW_APPSEC",
                packageExtra = "packageName",
            ),
        )
        else -> emptyList()
    }

    /**
     * 构造带定位高亮参数的系统设置意图（AOSP 与部分 ROM 会直接滚动并高亮本应用条目）。
     *
     * 见 `C:\Projects\dsh-go` `PhoneControl::accessibilitySettingsIntent`。
     */
    fun highlightIntent(action: String, component: ComponentName): Intent {
        val flat = component.flattenToString()
        val args = Bundle().apply { putString(":settings:fragment_args_key", flat) }
        return Intent(action)
            .putExtra(":settings:fragment_args_key", flat)
            .putExtra(":settings:show_fragment_args", args)
    }

    /**
     * 启动设置页：有存活前台 Activity 时留在当前任务栈内启动，否则走 `applicationContext` +
     * `FLAG_ACTIVITY_NEW_TASK`，避免持有失效 Activity 或把页面压进错任务栈。
     */
    fun launchIntent(context: Context, activity: Activity?, intent: Intent): Boolean =
        try {
            val host = activity?.takeIf { !it.isFinishing && !it.isDestroyed }
            if (host != null) {
                host.startActivity(intent)
            } else {
                context.applicationContext.startActivity(
                    intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK),
                )
            }
            true
        } catch (error: Throwable) {
            Log.w(TAG, "launchIntent failed type=${error.javaClass.simpleName}")
            false
        }

    /**
     * 尝试打开本应用的系统权限配置页（先厂商专用权限页 → 再 ColorOS 权限高亮 →
     * 再标准「应用信息」详情页 → 最后系统应用列表/设置兜底）。
     */
    fun openPermissionSettings(
        context: Context,
        activity: Activity?,
        permissions: List<String> = emptyList(),
    ): Boolean {
        val pm = context.packageManager
        val packageName = context.packageName
        val vendor = vendorOf(Build.MANUFACTURER, Build.BRAND)

        for (page in permissionPages(vendor)) {
            val intent = buildVendorIntent(page, packageName) ?: continue
            if (launchExported(context, activity, pm, intent)) return true
        }

        if (vendor == SAMSUNG) {
            val samsungIntent = buildSamsungPermissionIntent(packageName)
            if (launchExported(context, activity, pm, samsungIntent)) return true
        }

        val packageUri = Uri.parse("package:$packageName")
        if (vendor == OPPO && permissions.isNotEmpty()) {
            val colorOsIntent = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, packageUri).apply {
                putExtras(
                    Bundle().apply {
                        putStringArrayList(COLOROS_PERMISSION_LIST_EXTRA, ArrayList(permissions))
                    },
                )
                putExtra(COLOROS_IS_GET_PERMISSION_EXTRA, true)
            }
            if (launchIntent(context, activity, colorOsIntent)) return true
        }

        return openAppDetails(context, activity)
    }

    /** 打开本应用的系统「应用信息」页，并带通用设置兜底链。 */
    fun openAppDetails(context: Context, activity: Activity?): Boolean {
        val packageUri = Uri.parse("package:${context.packageName}")
        val fallbacks = listOf(
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, packageUri),
            Intent(Settings.ACTION_MANAGE_APPLICATIONS_SETTINGS),
            Intent(Settings.ACTION_APPLICATION_SETTINGS),
            Intent(Settings.ACTION_SETTINGS),
        )
        for (intent in fallbacks) {
            if (launchIntent(context, activity, intent)) return true
        }
        return false
    }

    /** 判断本应用是否非应用商店侧载安装；查不到时回 `null`。 */
    fun isSideloaded(context: Context): Boolean? = try {
        val installer = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            context.packageManager.getInstallSourceInfo(context.packageName).installingPackageName
        } else {
            @Suppress("DEPRECATION")
            context.packageManager.getInstallerPackageName(context.packageName)
        }
        installer == null || installer !in STORE_INSTALLERS
    } catch (_: Throwable) {
        null
    }

    private fun buildVendorIntent(page: Page, packageName: String): Intent? {
        val cls = page.cls
        val pkg = page.pkg
        val intent = when {
            cls != null && pkg != null -> Intent().setComponent(ComponentName(pkg, cls))
            page.action != null -> Intent(page.action).apply { if (pkg != null) setPackage(pkg) }
            else -> return null
        }
        page.packageExtra?.let { intent.putExtra(it, packageName) }
        return intent
    }

    private fun buildSamsungPermissionIntent(packageName: String): Intent {
        val args = Bundle().apply { putString("package", packageName) }
        return Intent()
            .setClassName(
                "com.android.settings",
                "com.android.settings.Settings\$AppOpsDetailsActivity",
            )
            .putExtra(":settings:show_fragment_args", args)
            .setData(Uri.parse("package:$packageName"))
    }

    private fun launchExported(
        context: Context,
        activity: Activity?,
        pm: PackageManager,
        intent: Intent,
    ): Boolean {
        val info = runCatching { intent.resolveActivityInfo(pm, 0) }.getOrNull() ?: return false
        if (!info.exported) return false
        if (intent.component == null) {
            intent.setClassName(info.packageName, info.name)
        }
        return launchIntent(context, activity, intent)
    }
}
