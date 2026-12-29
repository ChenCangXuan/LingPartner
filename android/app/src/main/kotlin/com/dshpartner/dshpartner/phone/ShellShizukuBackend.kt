package com.dshpartner.dshpartner.phone

import android.content.Context

/**
 * 纯 JVM 可测的 `android_shell` 参数校验与弹窗文案格式化。
 */
object ShellCommandValidator {

    const val MAX_COMMAND_LENGTH: Int = 2_000
    const val MIN_TIMEOUT_MS: Long = 1_000L
    const val MAX_TIMEOUT_MS: Long = 30_000L
    const val DEFAULT_TIMEOUT_MS: Long = 10_000L

    fun validate(command: String?, timeoutMs: Long?): Pair<String, Long> {
        val trimmed = command?.trim() ?: ""
        if (trimmed.isEmpty()) {
            throw PhoneFailure.badArgument("command 不能为空")
        }
        if (trimmed.length > MAX_COMMAND_LENGTH) {
            throw PhoneFailure.badArgument("command 最长 $MAX_COMMAND_LENGTH 字符")
        }
        val effectiveTimeout = timeoutMs ?: DEFAULT_TIMEOUT_MS
        if (effectiveTimeout < MIN_TIMEOUT_MS || effectiveTimeout > MAX_TIMEOUT_MS) {
            throw PhoneFailure.badArgument("timeoutMs 必须在 $MIN_TIMEOUT_MS-$MAX_TIMEOUT_MS 毫秒之间")
        }
        return trimmed to effectiveTimeout
    }
}

object ShellConfirmationFormatter {

    fun format(command: String, uid: Int, timeoutMs: Long): String {
        val seconds = (timeoutMs / 1000.0)
        val timeoutLabel = if (timeoutMs % 1000L == 0L) "${timeoutMs / 1000L} 秒" else "$seconds 秒"
        val role = if (uid == 2000) "shell" else "uid-$uid"
        return buildString {
            appendLine("即将在手机上通过 Shizuku 执行以下命令，请逐字核对：")
            appendLine()
            appendLine(command)
            appendLine()
            appendLine("运行身份：UID $uid ($role)")
            append("超时上限：$timeoutLabel")
        }
    }
}

/**
 * 纯 JVM 可测的虚拟屏幕定向输入命令构造器（`input -d <displayId> tap/swipe/keyevent/text`）。
 *
 * 所有参数均严格校验与转义，消除命令注入风险并保证与 Android 14/15 `input -d` 语法逐字一致。
 */
object DisplayInputCommandBuilder {

    const val MAX_TEXT_LENGTH: Int = 2_000
    const val KEYCODE_HOME: Int = 3
    const val KEYCODE_BACK: Int = 4
    const val KEYCODE_VOLUME_UP: Int = 24
    const val KEYCODE_VOLUME_DOWN: Int = 25
    const val KEYCODE_POWER: Int = 26
    const val KEYCODE_ENTER: Int = 66
    const val KEYCODE_DEL: Int = 67
    const val KEYCODE_NOTIFICATION: Int = 83
    const val KEYCODE_APP_SWITCH: Int = 187

    fun buildTapCommand(
        displayId: Int,
        x: Int,
        y: Int,
        longPress: Boolean = false,
        longPressMs: Int = 600,
    ): String {
        requireValidDisplayId(displayId)
        val sx = x.coerceAtLeast(0)
        val sy = y.coerceAtLeast(0)
        return if (longPress) {
            val dur = longPressMs.coerceIn(300, 3_000)
            "input -d $displayId swipe $sx $sy $sx $sy $dur"
        } else {
            "input -d $displayId tap $sx $sy"
        }
    }

    fun buildSwipeCommand(
        displayId: Int,
        x1: Int,
        y1: Int,
        x2: Int,
        y2: Int,
        durationMs: Int = 300,
    ): String {
        requireValidDisplayId(displayId)
        val sx1 = x1.coerceAtLeast(0)
        val sy1 = y1.coerceAtLeast(0)
        val sx2 = x2.coerceAtLeast(0)
        val sy2 = y2.coerceAtLeast(0)
        val dur = durationMs.coerceIn(50, 3_000)
        return "input -d $displayId swipe $sx1 $sy1 $sx2 $sy2 $dur"
    }

    fun buildKeyEventCommand(displayId: Int, keyCode: Int): String {
        requireValidDisplayId(displayId)
        if (keyCode <= 0) {
            throw PhoneFailure.badArgument("keyCode 必须为正整数")
        }
        return "input -d $displayId keyevent $keyCode"
    }

    fun keyCodeForName(keyName: String): Int = when (keyName.trim().lowercase()) {
        "back" -> KEYCODE_BACK
        "home" -> KEYCODE_HOME
        "recents", "app_switch" -> KEYCODE_APP_SWITCH
        "notifications" -> KEYCODE_NOTIFICATION
        "enter" -> KEYCODE_ENTER
        "del", "backspace" -> KEYCODE_DEL
        "volume_up" -> KEYCODE_VOLUME_UP
        "volume_down" -> KEYCODE_VOLUME_DOWN
        "power" -> KEYCODE_POWER
        else -> throw PhoneFailure.badArgument("不支持的按键名：$keyName")
    }

    fun buildKeyNameCommand(displayId: Int, keyName: String): String =
        buildKeyEventCommand(displayId, keyCodeForName(keyName))

    /**
     * 构造 `input -d <displayId> text '...'` 命令：
     * - 剔除控制换行符与 NUL 字符；
     * - 空格转为 `%s`（Android `input text` 空格占位）；
     * - 使用 POSIX 单引号转义避免任意 Shell 元字符注入。
     */
    fun buildTextCommand(displayId: Int, text: String): String {
        requireValidDisplayId(displayId)
        val cleaned = text.replace("\r", "").replace("\n", " ").replace("\u0000", "")
        if (cleaned.isEmpty()) {
            throw PhoneFailure.badArgument("输入文本不能为空")
        }
        if (cleaned.length > MAX_TEXT_LENGTH) {
            throw PhoneFailure.badArgument("输入文本最长 $MAX_TEXT_LENGTH 字符")
        }
        val withSpaceToken = cleaned.replace(" ", "%s")
        val quoted = "'" + withSpaceToken.replace("'", "'\\''") + "'"
        return "input -d $displayId text $quoted"
    }

    /**
     * 计算虚拟屏幕滚动方向对应的起止坐标 `[fromX, fromY, toX, toY]`。
     */
    fun buildScrollCoordinates(
        direction: String,
        distance: Int,
        width: Int = VirtualDisplayPolicy.DEFAULT_WIDTH,
        height: Int = VirtualDisplayPolicy.DEFAULT_HEIGHT,
    ): IntArray {
        val safeDist = distance.coerceIn(1, 2_000)
        val cx = width / 2
        val cy = height / 2
        val half = safeDist / 2
        return when (direction.trim().lowercase()) {
            "up" -> intArrayOf(cx, (cy + half).coerceIn(0, height), cx, (cy - half).coerceIn(0, height))
            "down" -> intArrayOf(cx, (cy - half).coerceIn(0, height), cx, (cy + half).coerceIn(0, height))
            "left" -> intArrayOf((cx + half).coerceIn(0, width), cy, (cx - half).coerceIn(0, width), cy)
            "right" -> intArrayOf((cx - half).coerceIn(0, width), cy, (cx + half).coerceIn(0, width), cy)
            else -> throw PhoneFailure.badArgument("direction 只能是 up/down/left/right")
        }
    }

    private fun requireValidDisplayId(displayId: Int) {
        if (displayId < 0) {
            throw PhoneFailure.badArgument("displayId 不能为负数")
        }
    }
}

/**
 * 可控本机 Shell 后端、虚拟屏幕定向输入注入器与确定性快轨自动化执行器。
 *
 * 硬约束：
 * 1. 极端毁机指令与金融支付包黑名单无论何种信任档位与路径均强制硬拦截；
 * 2. `execute`（AI 工具 `android_shell`）遵循三档信任模式与总开关治理；
 * 3. `executeFastTrack` 供方案 A `automation_rule(trackKind = "fast")` 确定性快轨执行（零模型延迟、零 Token）；
 * 4. `injectDisplay*` 统一经 `input -d <displayId>` 定向注入虚拟屏，不抢占用户主屏。
 */
object ShellShizukuBackend {

    const val SHELL_UID = 2000

    fun execute(
        context: Context,
        command: String?,
        timeoutMs: Long?,
    ): Map<String, Any?> {
        val (validCommand, validTimeout) = ShellCommandValidator.validate(command, timeoutMs)
        val policy = SafetyPolicyStore.snapshot(context)
        val verdict = SafetyGate.evaluateShell(validCommand, policy)
        if (verdict is SafetyVerdict.Refuse) {
            throw PhoneFailure(verdict.code, verdict.reason)
        }
        if (!policy.androidShellEnabled) {
            throw PhoneFailure.permissionRevoked(
                "android_shell",
                "本机命令执行开关尚未开启，请先在「系统权限总览」中开启本机命令或切换至「全权托管」模式。",
            )
        }
        if (!ShizukuBridge.hasPermission()) {
            throw PhoneFailure.permissionRevoked(
                "shizuku",
                "需要先完成 Shizuku/Sui 授权后才能执行本机命令。",
            )
        }
        if (verdict is SafetyVerdict.RequireConfirm) {
            val approved = ConfirmationDialogHost.confirmShell(
                context = context,
                command = validCommand,
                uid = SHELL_UID,
                timeoutMs = validTimeout,
            )
            if (!approved) {
                throw PhoneFailure.permissionRevoked(
                    "user_denied",
                    "你已拒绝执行这条本机命令。",
                )
            }
        }
        return PrivilegedDisplayClient.execShell(context, validCommand, validTimeout)
    }

    /**
     * 供方案 A 自动化快轨（`trackKind = fast`）使用的确定性 Shell 执行接口。
     * 仍强制执行极端毁机指令与金融支付包黑名单硬拦截，且必须持有有效 Shizuku 授权。
     */
    fun executeFastTrack(
        context: Context,
        command: String?,
        timeoutMs: Long? = ShellCommandValidator.DEFAULT_TIMEOUT_MS,
    ): Map<String, Any?> {
        val (validCommand, validTimeout) = ShellCommandValidator.validate(command, timeoutMs)
        if (ShellSafetyFilter.isDestructive(validCommand)) {
            throw PhoneFailure(
                "safety_blocked:destructive_shell",
                "快轨命令命中毁机或卸载本应用护栏，已强制拦截",
            )
        }
        if (ShellSafetyFilter.referencesFinancePackage(validCommand)) {
            throw PhoneFailure(
                "safety_blocked:finance",
                "快轨命令涉及金融与支付包黑名单，已强制拦截",
            )
        }
        if (!ShizukuBridge.hasPermission()) {
            throw PhoneFailure.permissionRevoked(
                "shizuku",
                "自动化快轨需要 Shizuku/Sui 授权后方可执行本机命令。",
            )
        }
        return PrivilegedDisplayClient.execShell(context, validCommand, validTimeout) + mapOf(
            "fastTrack" to true,
        )
    }

    fun injectDisplayTap(
        context: Context,
        displayId: Int,
        x: Int,
        y: Int,
        longPress: Boolean = false,
    ): Map<String, Any?> {
        ensureShizukuForDisplayInput()
        val cmd = DisplayInputCommandBuilder.buildTapCommand(displayId, x, y, longPress)
        val res = PrivilegedDisplayClient.execShell(context, cmd, 5_000L)
        return mapOf(
            "acted" to if (longPress) "long_tap" else "tap",
            "background" to true,
            "displayId" to displayId,
            "x" to x,
            "y" to y,
            "completed" to (res["exitCode"] == 0),
            "command" to cmd,
        )
    }

    fun injectDisplaySwipe(
        context: Context,
        displayId: Int,
        x1: Int,
        y1: Int,
        x2: Int,
        y2: Int,
        durationMs: Int = 300,
    ): Map<String, Any?> {
        ensureShizukuForDisplayInput()
        val cmd = DisplayInputCommandBuilder.buildSwipeCommand(displayId, x1, y1, x2, y2, durationMs)
        val res = PrivilegedDisplayClient.execShell(context, cmd, 5_000L)
        return mapOf(
            "acted" to "swipe",
            "background" to true,
            "displayId" to displayId,
            "from" to mapOf("x" to x1, "y" to y1),
            "to" to mapOf("x" to x2, "y" to y2),
            "completed" to (res["exitCode"] == 0),
            "command" to cmd,
        )
    }

    fun injectDisplayKey(
        context: Context,
        displayId: Int,
        keyName: String,
    ): Map<String, Any?> {
        ensureShizukuForDisplayInput()
        val cmd = DisplayInputCommandBuilder.buildKeyNameCommand(displayId, keyName)
        val res = PrivilegedDisplayClient.execShell(context, cmd, 5_000L)
        return mapOf(
            "acted" to keyName,
            "background" to true,
            "displayId" to displayId,
            "accepted" to (res["exitCode"] == 0),
            "command" to cmd,
        )
    }

    fun injectDisplayText(
        context: Context,
        displayId: Int,
        text: String,
    ): Map<String, Any?> {
        ensureShizukuForDisplayInput()
        val cmd = DisplayInputCommandBuilder.buildTextCommand(displayId, text)
        val res = PrivilegedDisplayClient.execShell(context, cmd, 5_000L)
        return mapOf(
            "acted" to "text",
            "background" to true,
            "displayId" to displayId,
            "length" to text.length,
            "accepted" to (res["exitCode"] == 0),
            "command" to cmd,
        )
    }

    private fun ensureShizukuForDisplayInput() {
        if (!ShizukuBridge.hasPermission()) {
            throw PhoneFailure.permissionRevoked(
                "shizuku",
                "后台虚拟屏幕定向输入需要 Shizuku/Sui 授权。",
            )
        }
    }
}
