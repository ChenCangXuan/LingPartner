package com.dshpartner.dshpartner.phone

import android.app.Activity
import android.app.AlertDialog
import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.provider.Settings
import android.util.Log
import android.view.ContextThemeWrapper
import android.view.WindowManager
import com.dshpartner.dshpartner.MainActivity
import com.dshpartner.dshpartner.PartnerQuickChatActivity
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

/**
 * 原生安全闸门与三档操控信任模式。
 *
 * 三档操控信任模式（[TrustMode]）：
 * 1. `FULL_TRUST`（`full_trust`，全权托管）：除金融支付黑名单、密码框、本应用自身、系统安全设置页
 *    与极端毁机指令强制硬拦截外，手机端工具、本机命令与后台虚拟屏幕操作全程零弹窗静默直通；
 * 2. `SMART_AUTO`（`smart_auto`，智能自动）：只读查询、常规跳转与常规点击直通，外发通信、
 *    高危支付/批量删除按钮或批量删除类命令弹确认；
 * 3. `STRICT_CONFIRM`（`strict_confirm`，严格确认）：应用启动、屏幕写入与本机命令逐笔确认。
 *
 * 铁律：金融支付包黑名单无论何种信任档位均强制硬拦截（`safety_blocked:finance`），绝不放行。
 */
enum class ConfirmPolicy(val wire: String) {
    ASK("ask"),
    TASK("task"),
    ALWAYS("always");

    companion object {
        fun parse(raw: String?): ConfirmPolicy = when (raw?.trim()?.lowercase()) {
            "task", "smart_auto" -> TASK
            "always", "full_trust" -> ALWAYS
            else -> ASK
        }
    }
}

enum class TrustMode(val wire: String) {
    FULL_TRUST("full_trust"),
    SMART_AUTO("smart_auto"),
    STRICT_CONFIRM("strict_confirm");

    fun toConfirmPolicy(): ConfirmPolicy = when (this) {
        FULL_TRUST -> ConfirmPolicy.ALWAYS
        SMART_AUTO -> ConfirmPolicy.TASK
        STRICT_CONFIRM -> ConfirmPolicy.ASK
    }

    companion object {
        fun parse(raw: String?): TrustMode = when (raw?.trim()?.lowercase()) {
            "full_trust", "always" -> FULL_TRUST
            "smart_auto", "task" -> SMART_AUTO
            "strict_confirm", "ask" -> STRICT_CONFIRM
            else -> STRICT_CONFIRM
        }

        fun fromConfirmPolicy(policy: ConfirmPolicy): TrustMode = when (policy) {
            ConfirmPolicy.ALWAYS -> FULL_TRUST
            ConfirmPolicy.TASK -> SMART_AUTO
            ConfirmPolicy.ASK -> STRICT_CONFIRM
        }
    }
}

data class SafetyPolicySnapshot(
    val policy: ConfirmPolicy = ConfirmPolicy.ASK,
    val trustMode: TrustMode? = null,
    val financeGuardLocked: Boolean = true,
    val socialPerActionConfirm: Boolean = true,
    val androidShellEnabled: Boolean = false,
) {
    val effectiveTrustMode: TrustMode
        get() = trustMode ?: TrustMode.fromConfirmPolicy(policy)
}

sealed class SafetyVerdict {
    object Allow : SafetyVerdict()

    data class Refuse(
        val code: String,
        val reason: String,
    ) : SafetyVerdict()

    data class RequireConfirm(
        val category: String,
        val reason: String,
    ) : SafetyVerdict()
}

/**
 * 纯 JVM 可测的本机命令安全过滤器。
 */
object ShellSafetyFilter {

    private val DESTRUCTIVE_PATTERNS: List<Regex> = listOf(
        // 卸载或清空本应用自身
        Regex("""\b(?:pm|cmd\s+package)\s+(?:uninstall|clear)\b[^\n;]*\bcom\.dshpartner\.dshpartner\b""", RegexOption.IGNORE_CASE),
        // 递归删除根目录或核心系统/用户数据根目录
        Regex("""\brm\s+(-[a-zA-Z]*[rR][a-zA-Z]*\s+|--recursive\s+)+(/|/data\b|/system\b|/vendor\b|/boot\b|/efs\b|/persist\b|\*)(?:\s|$|/)"""),
        Regex("""\brm\s+-[a-zA-Z]*f[a-zA-Z]*\s+-[a-zA-Z]*[rR][a-zA-Z]*\s+(/|/data\b|/system\b|/vendor\b|/boot\b|\*)(?:\s|$|/)"""),
        // 格式化分区或裸写块设备
        Regex("""\bmkfs(?:\.[a-zA-Z0-9_]+)?\b""", RegexOption.IGNORE_CASE),
        Regex("""\bdd\b[^\n;]*\bof=/dev/""", RegexOption.IGNORE_CASE),
        // 关机、重启、刷机模式
        Regex("""(?:^|[;&|]\s*)\s*(?:reboot|shutdown|fastboot)\b""", RegexOption.IGNORE_CASE),
        Regex("""\bsvc\s+power\s+(?:reboot|shutdown)\b""", RegexOption.IGNORE_CASE),
    )

    private val SENSITIVE_BATCH_OR_PAYMENT_PATTERNS: List<Regex> = listOf(
        Regex("""\brm\s+(-[a-zA-Z]*[rR][a-zA-Z]*|--recursive)\b"""),
        Regex("""\bfind\b[^\n;]*\s-delete\b"""),
        Regex("""\b(?:pm|cmd\s+package)\s+(?:uninstall|clear)\b""", RegexOption.IGNORE_CASE),
    )

    fun isDestructive(command: String): Boolean {
        val normalized = command.trim()
        if (normalized.isEmpty()) return false
        return DESTRUCTIVE_PATTERNS.any { it.containsMatchIn(normalized) }
    }

    fun isBatchDeleteOrSensitive(command: String): Boolean {
        val normalized = command.trim()
        if (normalized.isEmpty()) return false
        return SENSITIVE_BATCH_OR_PAYMENT_PATTERNS.any { it.containsMatchIn(normalized) }
    }

    /**
     * 检查命令文本是否引用了任何金融/支付包黑名单（防止绕过 `app_open` 经 `am start` 调起金融包）。
     */
    fun referencesFinancePackage(command: String): Boolean {
        val lowered = command.trim().lowercase()
        if (lowered.isEmpty()) return false
        return SafetyGate.DEFAULT_FINANCE_PACKAGES_LOWER.any { pkg ->
            val idx = lowered.indexOf(pkg)
            if (idx < 0) {
                false
            } else {
                val beforeOk = idx == 0 || !isPkgChar(lowered[idx - 1])
                val end = idx + pkg.length
                val afterOk = end >= lowered.length || !isPkgChar(lowered[end])
                beforeOk && afterOk
            }
        }
    }

    private fun isPkgChar(ch: Char): Boolean =
        ch.isLetterOrDigit() || ch == '.' || ch == '_'
}

object SafetyGate {

    const val OWN_PACKAGE = com.dshpartner.dshpartner.BuildConfig.APPLICATION_ID

    val DEFAULT_FINANCE_PACKAGES: Set<String> = setOf(
        "com.eg.android.AlipayGphone",
        "com.unionpay",
        "com.icbc",
        "com.chinamworld.main",
        "com.android.bankabc",
        "com.chinamworld.bocmbci",
        "cmb.pb",
        "com.cmbchina.pb",
        "com.cmbchina.ccd.pluto.cmbActivity",
        "com.bankcomm.Bankcomm",
        "com.yitong.mbank.psbc",
        "com.psbc.mbank",
        "com.cib.cibmb",
        "com.cebbank.mobile.cemb",
        "cn.com.spdb.mobilebank.per",
        "com.spdbccc.app",
        "com.ecitic.bank.mobile",
        "com.pingan.paces.ccms",
        "com.paic.zhifu.wallet.activity",
        "com.eastmoney.android.berlin",
        "com.hexin.plat.android",
        "com.futunn.futunn",
        "com.tencent.tenpay",
        "com.jd.jrapp",
        "com.baidu.wallet",
        "com.google.android.apps.walletnfcrel",
        "com.paypal.android.p2pmobile",
    )

    internal val DEFAULT_FINANCE_PACKAGES_LOWER: Set<String> =
        DEFAULT_FINANCE_PACKAGES.map { it.lowercase() }.toSet()

    val DEFAULT_SOCIAL_PACKAGES: Set<String> = setOf(
        "com.tencent.mm",
        "com.tencent.mobileqq",
        "com.tencent.tim",
        "com.alibaba.android.rimet",
        "com.ss.android.lark",
        "com.tencent.wework",
        "com.xingin.xhs",
        "com.sina.weibo",
        "org.telegram.messenger",
        "com.whatsapp",
    )

    val SYSTEM_SECURITY_PACKAGES: Set<String> = setOf(
        "com.android.settings",
        "com.android.packageinstaller",
        "com.google.android.packageinstaller",
        "com.android.permissioncontroller",
        "com.google.android.permissioncontroller",
        "com.android.systemui",
        "com.miui.securitycenter",
        "com.huawei.systemmanager",
        "com.coloros.safecenter",
        "com.vivo.permissionmanager",
        "com.samsung.android.lool",
    )

    private val HIGH_RISK_UI_LABEL_KEYWORDS: List<String> = listOf(
        "确认支付",
        "立即支付",
        "立即付款",
        "确认转账",
        "免密支付",
        "批量删除",
        "全部删除",
        "清空全部",
        "永久删除",
        "注销账号",
    )

    fun isFinancePackage(packageName: String): Boolean =
        DEFAULT_FINANCE_PACKAGES_LOWER.contains(packageName.trim().lowercase())

    fun isSocialPackage(packageName: String): Boolean =
        DEFAULT_SOCIAL_PACKAGES.contains(packageName.trim())

    fun isSystemSecurityPackage(packageName: String): Boolean =
        SYSTEM_SECURITY_PACKAGES.contains(packageName.trim())

    fun isOwnPackage(packageName: String): Boolean =
        packageName.trim() == OWN_PACKAGE

    fun isHighRiskUiLabel(label: String?): Boolean {
        val text = label?.trim().orEmpty()
        if (text.isEmpty()) return false
        return HIGH_RISK_UI_LABEL_KEYWORDS.any { text.contains(it, ignoreCase = true) }
    }

    /**
     * 评估 `android_shell` 命令在三档信任模式下的准入结论。
     * 极端毁机指令与金融支付包黑名单无论何种信任档位均强制硬拦截。
     */
    fun evaluateShell(
        command: String,
        snapshot: SafetyPolicySnapshot,
    ): SafetyVerdict {
        val trimmed = command.trim()
        if (trimmed.isEmpty()) {
            return SafetyVerdict.Refuse(PhoneFailure.BAD_ARGUMENT, "command 不能为空")
        }
        if (ShellSafetyFilter.isDestructive(trimmed)) {
            return SafetyVerdict.Refuse(
                "safety_blocked:destructive_shell",
                "已硬拦截卸载本应用或可能损毁系统分区的极端命令",
            )
        }
        if (ShellSafetyFilter.referencesFinancePackage(trimmed)) {
            return SafetyVerdict.Refuse(
                "safety_blocked:finance",
                "金融与支付类应用受安全黑名单强制硬拦截，任何信任模式下均禁止通过命令调用",
            )
        }
        return when (snapshot.effectiveTrustMode) {
            TrustMode.FULL_TRUST -> SafetyVerdict.Allow
            TrustMode.SMART_AUTO -> {
                if (ShellSafetyFilter.isBatchDeleteOrSensitive(trimmed)) {
                    SafetyVerdict.RequireConfirm(
                        category = "smart_shell_confirm",
                        reason = "该命令涉及批量删除或软件变更，请确认是否执行",
                    )
                } else {
                    SafetyVerdict.Allow
                }
            }
            TrustMode.STRICT_CONFIRM -> SafetyVerdict.RequireConfirm(
                category = "strict_shell_confirm",
                reason = "严格确认模式下每次执行本机命令均需你确认",
            )
        }
    }

    /**
     * 评估 `app_open` 目标包名是否允许启动。
     * 金融支付包黑名单在任何信任模式（含 `full_trust`）下均强制硬拦截，绝不放行。
     */
    fun evaluateOpen(
        packageName: String,
        snapshot: SafetyPolicySnapshot,
        trustedPackagesInTask: Set<String> = emptySet(),
    ): SafetyVerdict {
        val pkg = packageName.trim()
        if (pkg.isEmpty()) {
            return SafetyVerdict.Refuse(PhoneFailure.BAD_ARGUMENT, "包名不能为空")
        }
        if (isOwnPackage(pkg)) {
            return SafetyVerdict.Refuse(
                "safety_blocked:own_app",
                "已锁定本应用自身，禁止自动化操作本应用界面",
            )
        }
        if (isSystemSecurityPackage(pkg)) {
            return SafetyVerdict.Refuse(
                "safety_blocked:system_security",
                "已锁定系统核心安全设置页，禁止自动化打开或点击",
            )
        }
        if (isFinancePackage(pkg)) {
            return SafetyVerdict.Refuse(
                "safety_blocked:finance",
                "金融与支付类应用受安全黑名单强制硬拦截，任何信任模式下均请由你亲自操作",
            )
        }
        if (snapshot.trustMode != null) {
            return when (snapshot.trustMode) {
                TrustMode.FULL_TRUST -> SafetyVerdict.Allow
                TrustMode.SMART_AUTO -> SafetyVerdict.Allow
                TrustMode.STRICT_CONFIRM -> SafetyVerdict.RequireConfirm(
                    category = "ask_policy",
                    reason = "即将打开应用 $pkg，请确认是否继续",
                )
            }
        }
        return when (snapshot.policy) {
            ConfirmPolicy.ALWAYS -> SafetyVerdict.Allow
            ConfirmPolicy.TASK ->
                if (pkg in trustedPackagesInTask) {
                    SafetyVerdict.Allow
                } else {
                    SafetyVerdict.RequireConfirm(
                        category = "task_trust",
                        reason = "本次任务首次打开 $pkg，确认后本任务内不再重复询问",
                    )
                }
            ConfirmPolicy.ASK -> SafetyVerdict.RequireConfirm(
                category = "ask_policy",
                reason = "即将打开应用 $pkg，请确认是否继续",
            )
        }
    }

    /**
     * 评估屏幕点击/输入等写动作。
     * 密码框、本应用、系统安全设置页与金融支付包黑名单在任何信任模式下均强制硬拦截。
     */
    fun evaluateAction(
        packageName: String,
        isPasswordField: Boolean,
        isSensitiveSocialWrite: Boolean,
        snapshot: SafetyPolicySnapshot,
        trustedPackagesInTask: Set<String> = emptySet(),
        targetLabel: String? = null,
    ): SafetyVerdict {
        if (isPasswordField) {
            return SafetyVerdict.Refuse(
                PhoneFailure.HANDOFF_REQUIRED,
                A11yDriver.PASSWORD_HANDOFF_REASON,
            )
        }
        val pkg = packageName.trim()
        if (isOwnPackage(pkg)) {
            return SafetyVerdict.Refuse(
                "safety_blocked:own_app",
                "已锁定本应用自身，禁止自动化点击或输入",
            )
        }
        if (isSystemSecurityPackage(pkg)) {
            return SafetyVerdict.Refuse(
                "safety_blocked:system_security",
                "已锁定系统安全与权限页，禁止自动化点击或输入",
            )
        }
        if (isFinancePackage(pkg)) {
            return SafetyVerdict.Refuse(
                "safety_blocked:finance",
                "金融与支付类应用受安全黑名单强制硬拦截，任何信任模式下均禁止自动化点击与输入",
            )
        }
        if (snapshot.trustMode != null) {
            return when (snapshot.trustMode) {
                TrustMode.FULL_TRUST -> SafetyVerdict.Allow
                TrustMode.SMART_AUTO -> {
                    if (isHighRiskUiLabel(targetLabel)) {
                        SafetyVerdict.RequireConfirm(
                            category = "high_risk_ui",
                            reason = "检测到支付确认或批量删除操作（${targetLabel.orEmpty()}），请确认是否继续",
                        )
                    } else if (isSocialPackage(pkg) && isSensitiveSocialWrite && snapshot.socialPerActionConfirm) {
                        SafetyVerdict.RequireConfirm(
                            category = "social",
                            reason = "社交应用发送或写入动作需要你逐次确认",
                        )
                    } else {
                        SafetyVerdict.Allow
                    }
                }
                TrustMode.STRICT_CONFIRM -> {
                    if (isSocialPackage(pkg) && isSensitiveSocialWrite && snapshot.socialPerActionConfirm) {
                        SafetyVerdict.RequireConfirm(
                            category = "social",
                            reason = "社交应用发送或写入动作需要你逐次确认",
                        )
                    } else {
                        SafetyVerdict.RequireConfirm(
                            category = "ask_policy",
                            reason = "即将执行屏幕操作，请确认是否继续",
                        )
                    }
                }
            }
        }
        if (isSocialPackage(pkg) && isSensitiveSocialWrite && snapshot.socialPerActionConfirm) {
            return SafetyVerdict.RequireConfirm(
                category = "social",
                reason = "社交应用发送或写入动作需要你逐次确认",
            )
        }
        return when (snapshot.policy) {
            ConfirmPolicy.ALWAYS -> SafetyVerdict.Allow
            ConfirmPolicy.TASK ->
                if (pkg.isEmpty() || pkg in trustedPackagesInTask) {
                    SafetyVerdict.Allow
                } else {
                    SafetyVerdict.RequireConfirm(
                        category = "task_trust",
                        reason = "本次任务首次操作 $pkg，确认后本任务内自动放行",
                    )
                }
            ConfirmPolicy.ASK -> SafetyVerdict.RequireConfirm(
                category = "ask_policy",
                reason = "即将执行屏幕操作，请确认是否继续",
            )
        }
    }
}

/**
 * 本机安全护栏配置存储 + 单次任务授信缓存（换任务即清空）。
 */
object SafetyPolicyStore {

    private const val PREFS_NAME = "dshpartner_safety_gate"
    private const val KEY_POLICY = "confirm_policy"
    private const val KEY_TRUST_MODE = "trust_mode"
    private const val KEY_FINANCE_LOCKED = "finance_guard_locked"
    private const val KEY_SOCIAL_CONFIRM = "social_per_action_confirm"
    private const val KEY_ANDROID_SHELL = "android_shell_enabled"

    @Volatile
    private var activeTaskId: String? = null
    private val trustedInTask = LinkedHashSet<String>()

    fun snapshot(context: Context): SafetyPolicySnapshot {
        val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val rawTrust = prefs.getString(KEY_TRUST_MODE, null)
        val rawPolicy = prefs.getString(KEY_POLICY, null)
        val resolvedTrust = when {
            !rawTrust.isNullOrBlank() -> TrustMode.parse(rawTrust)
            !rawPolicy.isNullOrBlank() -> TrustMode.fromConfirmPolicy(ConfirmPolicy.parse(rawPolicy))
            else -> TrustMode.SMART_AUTO
        }
        val resolvedPolicy = if (!rawPolicy.isNullOrBlank()) {
            ConfirmPolicy.parse(rawPolicy)
        } else {
            resolvedTrust.toConfirmPolicy()
        }
        return SafetyPolicySnapshot(
            policy = resolvedPolicy,
            trustMode = resolvedTrust,
            // 金融支付包黑名单硬拦截始终保持锁定开启
            financeGuardLocked = true,
            socialPerActionConfirm = prefs.getBoolean(KEY_SOCIAL_CONFIRM, true),
            // v2.0 三档信任模式统一收敛本机命令准入：除非显式写为 false，否则由三档信任与 Shizuku 授权治理
            androidShellEnabled = prefs.getBoolean(KEY_ANDROID_SHELL, true),
        )
    }

    fun update(
        context: Context,
        policy: ConfirmPolicy? = null,
        trustMode: TrustMode? = null,
        financeGuardLocked: Boolean? = null,
        socialPerActionConfirm: Boolean? = null,
        androidShellEnabled: Boolean? = null,
    ): SafetyPolicySnapshot {
        val prefs = context.applicationContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val effectiveTrust = trustMode ?: policy?.let { TrustMode.fromConfirmPolicy(it) }
        val effectivePolicy = policy ?: trustMode?.toConfirmPolicy()
        val effectiveShell = androidShellEnabled
            ?: if (effectiveTrust != null && !prefs.contains(KEY_ANDROID_SHELL)) true else null
        prefs.edit().apply {
            if (effectivePolicy != null) putString(KEY_POLICY, effectivePolicy.wire)
            if (effectiveTrust != null) putString(KEY_TRUST_MODE, effectiveTrust.wire)
            // 金融黑名单硬锁定，不允许被写入为 false
            if (financeGuardLocked != null) putBoolean(KEY_FINANCE_LOCKED, true)
            if (socialPerActionConfirm != null) putBoolean(KEY_SOCIAL_CONFIRM, socialPerActionConfirm)
            if (effectiveShell != null) putBoolean(KEY_ANDROID_SHELL, effectiveShell)
        }.apply()
        return snapshot(context)
    }

    @Synchronized
    fun beginTask(taskId: String) {
        if (activeTaskId != taskId) {
            activeTaskId = taskId
            trustedInTask.clear()
        }
    }

    @Synchronized
    fun clearTaskTrust() {
        activeTaskId = null
        trustedInTask.clear()
    }

    @Synchronized
    fun trustPackageForCurrentTask(packageName: String) {
        val pkg = packageName.trim()
        if (pkg.isNotEmpty()) trustedInTask.add(pkg)
    }

    @Synchronized
    fun trustedPackages(): Set<String> = trustedInTask.toSet()
}

/** 每个窗口单独计时。即使主线程晚处理点击，超时结果也不能被改成允许。 */
internal class PhoneConfirmation(
    timeoutMs: Long = 60_000L,
    private val now: () -> Long = SystemClock::elapsedRealtime,
) {
    private val deadline = now() + timeoutMs
    private val answer = AtomicReference<Boolean?>(null)
    private val replied = CountDownLatch(1)

    val pending: Boolean get() = answer.get() == null && now() < deadline

    fun reply(approved: Boolean) {
        if (answer.compareAndSet(null, approved && now() < deadline)) replied.countDown()
    }

    fun awaitResult(): Boolean {
        try {
            val remaining = deadline - now()
            return remaining > 0 && replied.await(remaining, TimeUnit.MILLISECONDS) &&
                answer.get() == true && now() < deadline
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
            return false
        } finally {
            reply(false)
        }
    }
}

enum class ConfirmHostTarget {
    QUICK_CHAT_ACTIVITY,
    MAIN_ACTIVITY,
    APPLICATION_OVERLAY,
    NONE,
}

/**
 * 原生跨窗安全确认弹窗宿主。
 *
 * 按优先级选择弹窗宿主：
 * 1. 桌面透明快聊窗 `PartnerQuickChatActivity.activeActivity()`；
 * 2. 主界面 `MainActivity.current`；
 * 3. 若已授予悬浮窗权限（`Settings.canDrawOverlays(context)`），使用 `TYPE_APPLICATION_OVERLAY`
 *    在任意第三方应用顶层直接弹出确认框。
 */
object ConfirmationDialogHost {

    private const val TAG = "ConfirmDialogHost"
    private val mainHandler: Handler by lazy { Handler(Looper.getMainLooper()) }

    fun selectHostTarget(
        hasQuickChat: Boolean,
        hasMainActivity: Boolean,
        canDrawOverlays: Boolean,
    ): ConfirmHostTarget = when {
        hasQuickChat -> ConfirmHostTarget.QUICK_CHAT_ACTIVITY
        hasMainActivity -> ConfirmHostTarget.MAIN_ACTIVITY
        canDrawOverlays -> ConfirmHostTarget.APPLICATION_OVERLAY
        else -> ConfirmHostTarget.NONE
    }

    fun confirmShell(
        context: Context,
        command: String,
        uid: Int,
        timeoutMs: Long,
    ): Boolean {
        val body = ShellConfirmationFormatter.format(command, uid, timeoutMs)
        return showBlockingConfirm(
            context = context,
            title = "确认执行本机命令",
            message = body,
            confirmText = "确认执行",
            cancelText = "拒绝",
        )
    }

    fun confirmAction(
        context: Context,
        title: String,
        message: String,
    ): Boolean = showBlockingConfirm(
        context = context,
        title = title,
        message = message,
        confirmText = "允许",
        cancelText = "拒绝",
    )

    fun confirmAction(
        title: String,
        message: String,
    ): Boolean {
        val fallbackCtx: Context = PartnerQuickChatActivity.activeActivity()
            ?: MainActivity.current
            ?: return false
        return confirmAction(fallbackCtx, title, message)
    }

    private fun showBlockingConfirm(
        context: Context,
        title: String,
        message: String,
        confirmText: String,
        cancelText: String,
    ): Boolean {
        val quickChat: Activity? = PartnerQuickChatActivity.activeActivity()
            ?.takeIf { !it.isFinishing && !it.isDestroyed }
        val mainAct: Activity? = MainActivity.current
            ?.takeIf { !it.isFinishing && !it.isDestroyed }
        val appCtx = context.applicationContext
        val overlayAllowed = runCatching { Settings.canDrawOverlays(appCtx) }.getOrDefault(false)
        val target = selectHostTarget(
            hasQuickChat = quickChat != null,
            hasMainActivity = mainAct != null,
            canDrawOverlays = overlayAllowed,
        )
        if (target == ConfirmHostTarget.NONE) {
            Log.w(TAG, "no valid dialog host available")
            return false
        }

        if (Looper.myLooper() == Looper.getMainLooper()) return false
        val confirmation = PhoneConfirmation()
        // 引用只由主线程读写，超时清理不查询当前 Activity 的顶层窗口。
        var ownedDialog: AlertDialog? = null
        val posted = mainHandler.post {
            if (!confirmation.pending) return@post
            try {
                val dialogContext: Context = when (target) {
                    ConfirmHostTarget.QUICK_CHAT_ACTIVITY -> quickChat ?: ContextThemeWrapper(
                        appCtx,
                        android.R.style.Theme_DeviceDefault_Light_Dialog_Alert,
                    )
                    ConfirmHostTarget.MAIN_ACTIVITY -> mainAct ?: ContextThemeWrapper(
                        appCtx,
                        android.R.style.Theme_DeviceDefault_Light_Dialog_Alert,
                    )
                    ConfirmHostTarget.APPLICATION_OVERLAY -> ContextThemeWrapper(
                        appCtx,
                        android.R.style.Theme_DeviceDefault_Light_Dialog_Alert,
                    )
                    ConfirmHostTarget.NONE -> {
                        confirmation.reply(false)
                        return@post
                    }
                }
                val dialog = AlertDialog.Builder(dialogContext)
                    .setTitle(title)
                    .setMessage(message)
                    .setCancelable(false)
                    .setPositiveButton(confirmText) { _, _ -> confirmation.reply(true) }
                    .setNegativeButton(cancelText) { _, _ -> confirmation.reply(false) }
                    .setOnDismissListener { confirmation.reply(false) }
                    .create()

                if (dialogContext !is Activity) {
                    val windowType = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
                    } else {
                        @Suppress("DEPRECATION")
                        WindowManager.LayoutParams.TYPE_PHONE
                    }
                    dialog.window?.setType(windowType)
                }
                if (!confirmation.pending) return@post
                ownedDialog = dialog
                dialog.show()
                dialog.window?.decorView?.filterTouchesWhenObscured = true
            } catch (error: Throwable) {
                Log.w(TAG, "showBlockingConfirm failed type=${error.javaClass.simpleName}")
                confirmation.reply(false)
            }
        }
        if (!posted) return false
        return try {
            confirmation.awaitResult()
        } finally {
            mainHandler.post {
                val dialog = ownedDialog
                ownedDialog = null
                if (dialog?.isShowing == true) {
                    runCatching { dialog.dismiss() }.onFailure {
                        Log.w(TAG, "dismiss confirmation failed type=" + it.javaClass.simpleName)
                    }
                }
            }
        }
    }
}
