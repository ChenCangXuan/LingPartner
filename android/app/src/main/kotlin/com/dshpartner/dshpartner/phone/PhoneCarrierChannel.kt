package com.dshpartner.dshpartner.phone

import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors

/**
 * 手机载体的唯一通道（契约 06 §6.3.1 载体表的落点）。
 *
 * ## 方法名与参数名与 Dart 侧逐字相同
 *
 * `lib/worker/phone/phone_carrier_channel.dart::ChannelPhoneCarrier` 里每个
 * `_call('smsList', {...})` 的方法名与键名就是这里 `when` 的分支名与
 * `args` 的键名。**不做驼峰转换、不做同义词映射**：两侧一旦各有一套命名，
 * 「参数传了但没生效」这种错误在两边都看不出来（Dart 认为发了，原生认为没收到，
 * 而缺省值让调用照样成功）。
 *
 * ## 返回值协议
 *
 * `{ok: true, payload: {...}}` 或 `{ok: false, code: "...", hint: "..."}`。
 * Dart 侧把 `ok != true` 一律翻成 `ToolResult.fail`，**绝不把失败当空结果**：
 * 空集合是「查了，没有」，而失败是「没查成」——混在一起模型会得出相反结论。
 *
 * ## 为什么所有方法都在后台线程跑
 *
 * 平台通道的回调在**主线程**。这里的载体动辄做一次 ContentResolver 查询、
 * 一次 SAF 目录遍历、一次手势派发（等最多 3 秒），甚至 handoff（等最多十分钟）。
 * 在主线程里做这些就是 ANR。所以统一丢进单线程执行器，算完再回主线程 reply。
 *
 * **单线程而不是线程池**：屏幕族与 SAF 族的操作有先后语义（先读屏再点、
 * 先选目录再读文件），并发执行会让「我刚读的那一屏」在点击时已经过期。
 */
object PhoneCarrierChannel : MethodChannel.MethodCallHandler {

    const val CHANNEL = "dshpartner/phone"

    /**
     * 上行通道（通知拦截判定与通知事件）要靠它主动推给 Dart。
     *
     * `NotificationAccessService` 是系统拉起的独立组件，它拿不到引擎；这里
     * 在注册时留下 messenger 供它取用。**不缓存 MethodChannel 对象**：
     * 通道对象绑定 messenger，引擎重建后旧对象会静默失效。
     */
    @Volatile
    var messenger: BinaryMessenger? = null
        private set

    private var channel: MethodChannel? = null
    private var appContext: Context? = null
    private var pendingPick: MethodChannel.Result? = null

    private val executor = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "dsh-phone-carrier").apply { isDaemon = true }
    }
    private val main = Handler(Looper.getMainLooper())

    fun register(binaryMessenger: BinaryMessenger, context: Context) {
        appContext = context.applicationContext
        messenger = binaryMessenger
        val created = MethodChannel(binaryMessenger, CHANNEL)
        created.setMethodCallHandler(this)
        channel = created
    }

    fun unregister() {
        channel?.setMethodCallHandler(null)
        channel = null
        messenger = null
        appContext = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        // 选目录必须由 Activity 发起并接收 onActivityResult，不能进后台线程。
        if (call.method == "pickSafTree") {
            pickSafTree(result)
            return
        }
        val args = argsOf(call)
        val context = appContext ?: run {
            result.success(failure(PhoneFailure.carrierMissing(call.method)))
            return
        }
        executor.execute {
            // 权限被撤销时载体自己会翻成 permission_revoked:<能力>（SmsReader /
            // MediaReader / SafStore 各自 catch SecurityException）。这里不再统一兜一层：
            // 从这一层看，抛出来的 SecurityException 已经分不清是哪项能力，
            // 猜一个能力名报出去比报 carrier_error 更误导。
            val outcome = runCatching { handle(context, call.method, args) }
            main.post {
                outcome.fold(
                    onSuccess = { payload -> result.success(mapOf("ok" to true, "payload" to payload)) },
                    onFailure = { error -> result.success(failure(error)) },
                )
            }
        }
    }

    private fun handle(context: Context, method: String, args: Map<*, *>): Map<String, Any?> = when (method) {
        "capability" -> {
            val capability = reqString(args, "capability")
            val granted = PhoneCapability.granted(context, capability, A11yDriver.connected)
            mapOf(
                "capability" to capability,
                "granted" to granted,
                // 传 context 只为一件事：通知使用权要能区分「没开」与「被系统回收」。
                "hint" to if (granted) null else PhoneCapability.hint(capability, context),
            )
        }

        "smsList" -> SmsReader(context).list(
            limit = intArg(args, "limit", 20),
            cursor = strArg(args, "cursor"),
            since = strArg(args, "since"),
        )

        "smsSearch" -> SmsReader(context).search(
            query = reqString(args, "query"),
            sender = strArg(args, "sender"),
            since = strArg(args, "since"),
            until = strArg(args, "until"),
            limit = intArg(args, "limit", 20),
        )

        "smsReadThread" -> SmsReader(context).readThread(
            threadId = reqString(args, "threadId"),
            maxMessages = intArg(args, "maxMessages", 50),
        )

        "notificationCancel" -> {
            NotificationAccessService.cancel(reqString(args, "notificationKey"))
            mapOf("cancelled" to true)
        }

        "galleryList" -> MediaReader(context).list(
            limit = intArg(args, "limit", 20),
            cursor = strArg(args, "cursor"),
            from = strArg(args, "from"),
            to = strArg(args, "to"),
        )

        "galleryRead" -> MediaReader(context).read(
            mediaId = reqString(args, "mediaId"),
            includeOcr = boolArg(args, "includeOcr", true),
            maxTextChars = intArg(args, "maxTextChars", 2000),
        )

        "gallerySearch" -> MediaReader(context).search(
            query = reqString(args, "query"),
            album = strArg(args, "album"),
            from = strArg(args, "from"),
            to = strArg(args, "to"),
            limit = intArg(args, "limit", 20),
        )

        "galleryBytes" -> MediaReader(context).bytes(
            mediaId = reqString(args, "mediaId"),
            maxBytes = intArg(args, "maxBytes", 20 * 1024 * 1024),
        )

        "fileList" -> FileReader(context, SafStore(context)).list(
            root = strArg(args, "root") ?: "downloads",
            cursor = strArg(args, "cursor"),
            limit = intArg(args, "limit", 20),
            extensions = stringList(args, "extensions"),
        )

        "fileRead" -> FileReader(context, SafStore(context)).read(
            fileId = reqString(args, "fileId"),
            maxChars = intArg(args, "maxChars", 4000),
            encoding = strArg(args, "encoding") ?: "utf-8",
        )

        "fileBytes" -> FileReader(context, SafStore(context)).bytes(
            fileId = reqString(args, "fileId"),
            maxBytes = intArg(args, "maxBytes", 20 * 1024 * 1024),
        )

        "fileSearch" -> FileReader(context, SafStore(context)).search(
            query = reqString(args, "query"),
            root = strArg(args, "root"),
            contentSearch = boolArg(args, "contentSearch", false),
            limit = intArg(args, "limit", 20),
        )

        "safTrees" -> mapOf(
            "trees" to SafStore(context).trees().map { tree ->
                mapOf(
                    "treeId" to tree.treeId,
                    "displayName" to tree.displayName,
                    "addedAt" to tree.addedAt,
                )
            },
        )

        // 撤销授权（D91）：系统持久授权与本机记账两边都撤，撤销后 safTrees 少这一棵。
        // treeId 未知不算错误——目标状态已经成立，回 forgotten=false 让调用方照常重读。
        "forgetSafTree" -> {
            val treeId = reqString(args, "treeId")
            mapOf(
                "treeId" to treeId,
                "forgotten" to SafStore(context).forgetTree(treeId),
            )
        }

        "screenRead" -> {
            val detail = strArg(args, "detail") ?: "text"
            val includeImage = boolArg(args, "includeImage", false)
            val background = boolArg(args, "background", false)
            val maxPages = intArg(args, "maxPages", 1)
            if (background) {
                PrivilegedDisplayClient.readVirtualDisplayScreen(
                    context = context,
                    detail = detail,
                    maxPages = maxPages,
                )
            } else {
                A11yDriver.driver().readScreen(
                    detail = detail,
                    includeImage = includeImage,
                    maxPages = maxPages,
                )
            }
        }

        "screenTap" -> {
            val screenId = reqString(args, "screenId")
            val background = boolArg(args, "background", false) || screenId.startsWith("vscr_")
            if (background) {
                handleBackgroundScreenTap(
                    context = context,
                    explicitDisplayId = intArgOrNull(args, "displayId"),
                    x = intArgOrNull(args, "x"),
                    y = intArgOrNull(args, "y"),
                    text = strArg(args, "text"),
                    long = boolArg(args, "long", false),
                    action = strArg(args, "action") ?: "tap",
                    x2 = intArgOrNull(args, "x2"),
                    y2 = intArgOrNull(args, "y2"),
                )
            } else {
                A11yDriver.driver().tap(
                    screenId = screenId,
                    elementId = strArg(args, "elementId"),
                    x = intArgOrNull(args, "x"),
                    y = intArgOrNull(args, "y"),
                    text = strArg(args, "text"),
                    long = boolArg(args, "long", false),
                    action = strArg(args, "action") ?: "tap",
                    x2 = intArgOrNull(args, "x2"),
                    y2 = intArgOrNull(args, "y2"),
                )
            }
        }

        "screenScroll" -> {
            val screenId = reqString(args, "screenId")
            val direction = reqString(args, "direction")
            val distance = intArg(args, "distance", 400)
            val background = boolArg(args, "background", false) || screenId.startsWith("vscr_")
            if (background) {
                handleBackgroundScreenScroll(
                    context = context,
                    explicitDisplayId = intArgOrNull(args, "displayId"),
                    direction = direction,
                    distance = distance,
                )
            } else {
                A11yDriver.driver().scroll(
                    screenId = screenId,
                    direction = direction,
                    distance = distance,
                    elementId = strArg(args, "elementId"),
                )
            }
        }

        "screenKey" -> {
            val screenId = reqString(args, "screenId")
            val key = reqString(args, "key")
            val modifiers = stringList(args, "modifiers")
            val background = boolArg(args, "background", false) || screenId.startsWith("vscr_")
            if (background) {
                if (!modifiers.isNullOrEmpty()) {
                    throw PhoneFailure.badArgument("后台虚拟屏系统键不支持修饰键")
                }
                handleBackgroundScreenKey(
                    context = context,
                    explicitDisplayId = intArgOrNull(args, "displayId"),
                    key = key,
                )
            } else {
                A11yDriver.driver().pressKey(
                    screenId = screenId,
                    key = key,
                    modifiers = modifiers,
                )
            }
        }

        "handoff" -> A11yDriver.handoff(
            context = context,
            reason = reqString(args, "reason"),
            action = strArg(args, "action") ?: "uncertain",
            timeoutMinutes = intArg(args, "timeoutMinutes", 10),
        )

        "appUsageStats" -> UsageStatsReader(context).usage(
            from = reqString(args, "from"),
            to = reqString(args, "to"),
            app = strArg(args, "app"),
            granularity = strArg(args, "granularity") ?: "day",
            limit = intArg(args, "limit", 20),
        )

        "appForegroundStats" -> UsageStatsReader(context).foreground(
            from = reqString(args, "from"),
            to = reqString(args, "to"),
            includeSessions = boolArg(args, "includeSessions", false),
            limit = intArg(args, "limit", 20),
        )

        "appOpen" -> handleAppOpen(
            context = context,
            packageName = reqString(args, "packageName"),
            activity = strArg(args, "activity"),
            background = boolArg(args, "background", false),
        )

        "androidShell" -> ShellShizukuBackend.execute(
            context = context,
            command = strArg(args, "command"),
            timeoutMs = (args["timeoutMs"] as? Number)?.toLong(),
        )

        "fastTrackShell" -> ShellShizukuBackend.executeFastTrack(
            context = context,
            command = strArg(args, "command"),
            timeoutMs = (args["timeoutMs"] as? Number)?.toLong(),
        )

        "destroyVirtualDisplay" -> {
            val destroyed = PrivilegedDisplayClient.destroyVirtualDisplay(context)
            runCatching { A11yDriver.activeOverlay()?.hide() }
            mapOf("destroyed" to destroyed)
        }

        else -> throw PhoneFailure.carrierMissing(method)
    }

    private fun handleBackgroundScreenTap(
        context: Context,
        explicitDisplayId: Int?,
        x: Int?,
        y: Int?,
        text: String?,
        long: Boolean,
        action: String,
        x2: Int?,
        y2: Int?,
    ): Map<String, Any?> {
        val displayId = resolveVirtualDisplayId(explicitDisplayId)
        enforceBackgroundSafety(context, isSensitiveSocialWrite = !text.isNullOrEmpty())
        if (action == "swipe") {
            if (x == null || y == null || x2 == null || y2 == null) {
                throw PhoneFailure.badArgument("后台虚拟屏 swipe 需要 x, y, x2, y2")
            }
            return ShellShizukuBackend.injectDisplaySwipe(context, displayId, x, y, x2, y2, 300)
        }
        if (!text.isNullOrEmpty()) {
            if (x != null && y != null) {
                ShellShizukuBackend.injectDisplayTap(context, displayId, x, y, false)
            }
            return ShellShizukuBackend.injectDisplayText(context, displayId, text)
        }
        if (x == null || y == null) {
            throw PhoneFailure.badArgument("后台虚拟屏点击需要坐标 x 与 y")
        }
        return ShellShizukuBackend.injectDisplayTap(context, displayId, x, y, long)
    }

    private fun handleBackgroundScreenScroll(
        context: Context,
        explicitDisplayId: Int?,
        direction: String,
        distance: Int,
    ): Map<String, Any?> {
        val displayId = resolveVirtualDisplayId(explicitDisplayId)
        enforceBackgroundSafety(context, isSensitiveSocialWrite = false)
        val coords = DisplayInputCommandBuilder.buildScrollCoordinates(direction, distance)
        return ShellShizukuBackend.injectDisplaySwipe(
            context = context,
            displayId = displayId,
            x1 = coords[0],
            y1 = coords[1],
            x2 = coords[2],
            y2 = coords[3],
            durationMs = 300,
        )
    }

    private fun handleBackgroundScreenKey(
        context: Context,
        explicitDisplayId: Int?,
        key: String,
    ): Map<String, Any?> {
        val displayId = resolveVirtualDisplayId(explicitDisplayId)
        enforceBackgroundSafety(context, isSensitiveSocialWrite = false)
        return ShellShizukuBackend.injectDisplayKey(context, displayId, key)
    }

    private fun resolveVirtualDisplayId(explicitDisplayId: Int?): Int {
        val displayId = explicitDisplayId?.takeIf { it > 0 }
            ?: PrivilegedDisplayClient.activeDisplayId
        if (displayId == null || displayId <= 0) {
            throw PhoneFailure.capabilityLost(
                "virtual_display",
                "当前没有运行中的后台虚拟屏幕，请先调用 app_open(background: true)，已拒绝回退主屏。",
            )
        }
        return displayId
    }

    private fun enforceBackgroundSafety(context: Context, isSensitiveSocialWrite: Boolean) {
        val pkg = PrivilegedDisplayClient.activePackageName.orEmpty()
        val snapshot = SafetyPolicyStore.snapshot(context)
        when (
            val verdict = SafetyGate.evaluateAction(
                packageName = pkg,
                isPasswordField = false,
                isSensitiveSocialWrite = isSensitiveSocialWrite,
                snapshot = snapshot,
                trustedPackagesInTask = SafetyPolicyStore.trustedPackages(),
            )
        ) {
            is SafetyVerdict.Refuse -> throw PhoneFailure(verdict.code, verdict.reason)
            is SafetyVerdict.RequireConfirm -> {
                val approved = ConfirmationDialogHost.confirmAction(
                    context = context,
                    title = "确认后台操控动作",
                    message = verdict.reason,
                )
                if (!approved) {
                    throw PhoneFailure.permissionRevoked("user_denied", "你已拒绝本次后台操控动作。")
                }
                if (snapshot.policy == ConfirmPolicy.TASK && pkg.isNotEmpty()) {
                    SafetyPolicyStore.trustPackageForCurrentTask(pkg)
                }
            }
            SafetyVerdict.Allow -> Unit
        }
    }

    private fun handleAppOpen(
        context: Context,
        packageName: String,
        activity: String?,
        background: Boolean,
    ): Map<String, Any?> {
        val pkg = packageName.trim()
        if (pkg.length > 120) {
            throw PhoneFailure.badArgument("packageName 最长 120 字符")
        }
        val snapshot = SafetyPolicyStore.snapshot(context)
        when (val verdict = SafetyGate.evaluateOpen(pkg, snapshot, SafetyPolicyStore.trustedPackages())) {
            is SafetyVerdict.Refuse -> throw PhoneFailure(verdict.code, verdict.reason)
            is SafetyVerdict.RequireConfirm -> {
                val approved = ConfirmationDialogHost.confirmAction(
                    context = context,
                    title = "确认打开应用",
                    message = verdict.reason,
                )
                if (!approved) {
                    throw PhoneFailure.permissionRevoked("user_denied", "你已拒绝打开应用 $pkg。")
                }
                if (snapshot.policy == ConfirmPolicy.TASK) {
                    SafetyPolicyStore.trustPackageForCurrentTask(pkg)
                }
            }
            SafetyVerdict.Allow -> Unit
        }
        if (background) {
            return PrivilegedDisplayClient.launchOnVirtualDisplay(context, pkg, activity)
        }
        val intent = if (!activity.isNullOrBlank()) {
            Intent().apply {
                setClassName(pkg, activity)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
        } else {
            context.packageManager.getLaunchIntentForPackage(pkg)?.apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
        } ?: throw PhoneFailure.notFound("找不到可启动的应用：$pkg")
        runCatching { context.startActivity(intent) }.onFailure { error ->
            throw PhoneFailure("carrier_error:${error.javaClass.simpleName}", "未能拉起目标应用：$pkg")
        }
        return mapOf(
            "opened" to true,
            "packageName" to pkg,
            "background" to false,
            "displayId" to android.view.Display.DEFAULT_DISPLAY,
        )
    }

    // ---- 选目录（要 Activity 才能发起）----------------------------------

    private fun pickSafTree(result: MethodChannel.Result) {
        val host = com.dshpartner.dshpartner.MainActivity.current
        if (host == null) {
            // 没有前台 Activity 就没法弹系统选择器：如实说是缺界面，不说「已取消」。
            result.success(
                failure(
                    PhoneFailure(
                        PhoneFailure.CAPABILITY_LOST,
                        "当前没有前台界面，请先回到 App 再选择目录",
                    ),
                ),
            )
            return
        }
        if (pendingPick != null) {
            result.success(failure(PhoneFailure.badArgument("上一次选择还没结束")))
            return
        }
        pendingPick = result
        runCatching { host.startActivityForResult(SafPicker.intent(), SafPicker.REQUEST_CODE) }
            .onFailure { error ->
                pendingPick = null
                result.success(failure(error))
            }
    }

    /** `MainActivity.onActivityResult` 转进来；返回 true 表示这次结果被消费了。 */
    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != SafPicker.REQUEST_CODE) return false
        val reply = pendingPick ?: return true
        pendingPick = null
        val context = appContext
        val uri: Uri? = data?.data
        if (context == null || resultCode != android.app.Activity.RESULT_OK || uri == null) {
            // 用户取消不是错误：回一个明确的状态，让工具层能说「你没选」。
            reply.success(
                mapOf(
                    "ok" to false,
                    "code" to PhoneFailure.CAPABILITY_LOST,
                    "hint" to "没有选择目录",
                ),
            )
            return true
        }
        val outcome = runCatching {
            val tree = SafPicker.accept(context.contentResolver, SafStore(context), uri)
            mapOf("treeId" to tree.treeId, "displayName" to tree.displayName)
        }
        outcome.fold(
            onSuccess = { payload -> reply.success(mapOf("ok" to true, "payload" to payload)) },
            onFailure = { error -> reply.success(failure(error)) },
        )
        return true
    }

    // ---- 参数与错误 ------------------------------------------------------

    private fun argsOf(call: MethodCall): Map<*, *> = call.arguments as? Map<*, *> ?: emptyMap<String, Any?>()

    private fun strArg(args: Map<*, *>, name: String): String? =
        (args[name] as? String)?.takeIf { it.isNotEmpty() }

    private fun reqString(args: Map<*, *>, name: String): String =
        strArg(args, name) ?: throw PhoneFailure.badArgument("$name 不能为空")

    /**
     * 数字一律按 `Number` 取再转 Int。
     *
     * 平台通道把整数按大小编成 Int 或 Long：直接 `as? Int` 会在超 32 位时
     * 静默拿到缺省值，于是「limit=20」变成「limit 没传」。
     */
    private fun intArg(args: Map<*, *>, name: String, fallback: Int): Int =
        (args[name] as? Number)?.toInt() ?: fallback

    private fun intArgOrNull(args: Map<*, *>, name: String): Int? =
        (args[name] as? Number)?.toInt()

    private fun boolArg(args: Map<*, *>, name: String, fallback: Boolean): Boolean =
        args[name] as? Boolean ?: fallback

    private fun stringList(args: Map<*, *>, name: String): List<String>? =
        (args[name] as? List<*>)?.mapNotNull { it as? String }

    private fun failure(error: Throwable): Map<String, Any?> = when (error) {
        is PhoneFailure -> buildMap {
            put("ok", false)
            put("code", error.code)
            if (error.hint != null) put("hint", error.hint)
        }
        // 未预期异常压成类型名：异常消息里可能带用户内容（短信正文、文件路径），
        // 而这条消息会进工具结果、进而进报告。
        else -> mapOf(
            "ok" to false,
            "code" to "carrier_error:${error.javaClass.simpleName}",
        )
    }
}
