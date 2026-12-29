package com.dshpartner.dshpartner.phone

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Path
import android.graphics.Rect
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Base64
import android.util.Log
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import com.dshpartner.dshpartner.automation.AutomationEventBridge
import java.io.ByteArrayOutputStream
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

private const val TAG = "A11yDriver"

/** 只取首帧：崩溃日志须单行，绝不打全量堆栈。 */
private fun firstFrame(error: Throwable): String {
    val frame = error.stackTrace.firstOrNull() ?: return "unknown"
    return "${frame.className}.${frame.methodName}(${frame.fileName}:${frame.lineNumber})"
}

/**
 * 屏幕操作载体（契约 06 §6.3.7 的载体表：A11yDriver / AccessibilityService 子类）。
 *
 * ## 为什么是**另一个**无障碍服务
 *
 * `observe/PartnerAccessibilityService` 是 08 观察链路，只读是它的硬约束：
 * 给它加 dispatchGesture 与 ACTION_SET_TEXT，等于让「看」和「动」共享一个失控面——
 * 任何一处判断失误都会变成对用户屏幕的实际操作。两个服务各自在系统设置里
 * 单独开关，用户也能只给观察、不给操作。
 *
 * ## 先读约束的原生侧兜底
 *
 * 工具层（`lib/worker/phone/screen_tools.dart::ScreenSessionTracker`）已经校验
 * 「这一屏还是最近那次读的」，但原生侧仍要自己确认一遍（契约 §6.6 的四层 gate：
 * execute 首行断言）。理由不是不信任 Dart，而是这条约束一旦失效，代价是
 * **点到屏幕上一个完全不同的位置**。
 *
 * ## 元素缓存为什么只活一屏
 *
 * AccessibilityNodeInfo 在界面变化后会失效（拿它做动作抛异常或静默无效）。
 * 所以每次 screen_read 都重新分配 elementId 并只保留最近一屏的 bounds：
 * 旧 elementId 会明确报 screen_stale，而不是「碰巧点到了同位置的别的东西」。
 */
class A11yDriver : AccessibilityService() {

    /**
     * 截图回调的落点。
     *
     * **必须是主线程 Handler，不能是本服务自己的执行线程**：`takeScreenshot`
     * 把回调投递到给定的 Handler 上，而调用方会在后台线程里阻塞等这个回调——
     * 如果回调也投到那个被阻塞的线程，就是自锁（等的东西排在自己后面）。
     */
    private val callbackHandler = Handler(Looper.getMainLooper())

    @Volatile
    private var currentScreen: ScreenSnapshot? = null

    @Volatile
    private var controlOverlay: ControlOverlay? = null

    override fun onServiceConnected() {
        try {
            super.onServiceConnected()
            instance = this
            controlOverlay = ControlOverlay(this) {
                PhoneControlChannel.notifyEmergencyStop("control_overlay")
            }
            connected = true
        } catch (error: Throwable) {
            Log.e(TAG, "service connect failed type=${error.javaClass.name} at=${firstFrame(error)}")
            if (instance === this) instance = null
            controlOverlay = null
            connected = false
        }
    }

    override fun onDestroy() {
        controlOverlay?.destroy()
        controlOverlay = null
        if (instance === this) instance = null
        connected = false
        super.onDestroy()
    }

    override fun onInterrupt() = Unit

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        try {
            if (event == null) return
            if (event.eventType == AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED) {
                val pkg = event.packageName?.toString()
                if (!pkg.isNullOrBlank()) {
                    AutomationEventBridge.emitAppForeground(pkg)
                }
            }
        } catch (error: Throwable) {
            Log.w(TAG, "accessibility event failed type=${error.javaClass.simpleName}")
        }
    }

    // ---- 读 --------------------------------------------------------------

    fun readScreen(
        detail: String,
        includeImage: Boolean,
        maxPages: Int,
    ): Map<String, Any?> {
        val root = rootInActiveWindow
            ?: throw PhoneFailure(PhoneFailure.SCREEN_STALE, "读不到当前窗口，请先回到要操作的界面")

        val screenId = "scr_${System.currentTimeMillis()}"
        val elements = mutableListOf<Map<String, Any?>>()
        val cache = LinkedHashMap<String, ElementBox>()
        // truncated 是「本次读被截断」的诚实信号：命中条数上限或深度上限都算，
        // 缺了它调用方会以为自己看到了整屏。
        val truncated = collect(root, elements, cache, 0)

        val image = if (includeImage) capture() else null
        val snapshot = ScreenSnapshot(
            screenId = screenId,
            elementIds = cache.keys.toSet(),
            imageAvailable = image != null,
            boxes = cache,
        )
        currentScreen = snapshot

        return buildMap {
            put("screenId", screenId)
            put("detail", detail)
            put("maxPages", maxPages)
            put("elements", elements)
            put("elementCount", elements.size)
            put("elementLimit", MAX_ELEMENTS)
            put("truncated", truncated)
            put("imageAvailable", image != null)
            if (image != null) {
                put("imageBase64", image.first)
                put("imageWidth", image.second.first)
                put("imageHeight", image.second.second)
            }
            put("packageName", root.packageName?.toString() ?: "")
        }
    }

    /**
     * 收集一屏可操作节点，返回「本次是否被截断」。
     *
     * 密码框是硬红线：它的正文一个字符都不外流，连长度都不给——只给固定占位
     * [PASSWORD_PLACEHOLDER]。靠「模型自觉别看」是软约束，靠这里换值才是硬约束。
     */
    private fun collect(
        node: AccessibilityNodeInfo,
        out: MutableList<Map<String, Any?>>,
        cache: MutableMap<String, ElementBox>,
        depth: Int,
    ): Boolean {
        if (depth > MAX_DEPTH || out.size >= MAX_ELEMENTS) return true
        val bounds = Rect()
        node.getBoundsInScreen(bounds)
        val password = node.isPassword
        val text = redactedElementText(password, node.text?.toString())
        val description = node.contentDescription?.toString() ?: ""
        val label = if (text.isNotEmpty()) text else description
        val hintText = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            node.hintText?.toString() ?: ""
        } else {
            ""
        }
        val clickable = node.isClickable
        val editable = node.isEditable
        var truncated = false
        // 只收「有字」或「可点」或「可输入」的节点：把整棵树塞给模型等于让它读布局。
        if (label.isNotEmpty() || clickable || editable) {
            val elementId = "el_${out.size + 1}"
            cache[elementId] = ElementBox(
                bounds = Rect(bounds),
                clickable = clickable,
                editable = editable,
                label = label,
                isPassword = password,
            )
            out.add(
                mapOf(
                    "elementId" to elementId,
                    "text" to label,
                    "className" to (node.className?.toString() ?: ""),
                    "viewId" to (node.viewIdResourceName ?: ""),
                    "bounds" to mapOf(
                        "left" to bounds.left,
                        "top" to bounds.top,
                        "right" to bounds.right,
                        "bottom" to bounds.bottom,
                    ),
                    "clickable" to clickable,
                    "editable" to editable,
                    "enabled" to node.isEnabled,
                    "scrollable" to node.isScrollable,
                    "isPassword" to password,
                    "inputType" to node.inputType,
                    "hintText" to hintText,
                ),
            )
        }
        for (index in 0 until node.childCount) {
            val child = node.getChild(index) ?: continue
            if (collect(child, out, cache, depth + 1)) truncated = true
        }
        return truncated
    }

    private fun capture(): Pair<String, Pair<Int, Int>>? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return null
        val runner = { captureRaw() }
        return controlOverlay?.withHiddenForCapture(runner) ?: runner()
    }

    private fun captureRaw(): Pair<String, Pair<Int, Int>>? {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return null
        val latch = CountDownLatch(1)
        val holder = AtomicReference<Bitmap?>(null)
        // takeScreenshot 要的是 Executor，不是 Handler（Handler 不是 Executor 的实现）。
        // 把回调重新投到主线程 Handler 上，语义与直接传 Handler 一致：回调必须在
        // 主线程跑，而调用方在后台线程阻塞等它。
        val executor = Executor { command -> callbackHandler.post(command) }
        takeScreenshot(
            android.view.Display.DEFAULT_DISPLAY,
            executor,
            object : TakeScreenshotCallback {
                override fun onSuccess(screenshot: ScreenshotResult) {
                    val hardware = Bitmap.wrapHardwareBuffer(
                        screenshot.hardwareBuffer,
                        screenshot.colorSpace,
                    )
                    holder.set(hardware?.copy(Bitmap.Config.ARGB_8888, false))
                    screenshot.hardwareBuffer.close()
                    latch.countDown()
                }

                override fun onFailure(errorCode: Int) {
                    latch.countDown()
                }
            },
        )
        if (!latch.await(3, TimeUnit.SECONDS)) return null
        val bitmap = holder.get() ?: return null
        val stream = ByteArrayOutputStream()
        bitmap.compress(Bitmap.CompressFormat.PNG, 90, stream)
        return Base64.encodeToString(stream.toByteArray(), Base64.NO_WRAP) to
            (bitmap.width to bitmap.height)
    }

    // ---- 动 --------------------------------------------------------------

    fun tap(
        screenId: String,
        elementId: String?,
        x: Int?,
        y: Int?,
        text: String?,
        long: Boolean,
        action: String,
        x2: Int?,
        y2: Int?,
    ): Map<String, Any?> {
        val snapshot = currentScreen
        if (snapshot == null || snapshot.screenId != screenId) {
            throw PhoneFailure(PhoneFailure.SCREEN_STALE, "屏幕已变化，请重新 screen_read")
        }
        val activePkg = rootInActiveWindow?.packageName?.toString().orEmpty()
        if (SafetyGate.isFinancePackage(activePkg)) {
            throw PhoneFailure(
                "safety_blocked:finance",
                "金融与支付类应用受安全黑名单强制硬拦截，任何信任模式下均禁止自动化点击或输入",
            )
        }

        // 坐标模式：只允许「这一屏带过截图」的情况（契约 §6.3.7 的先读约束）。
        if (elementId.isNullOrEmpty()) {
            if (x == null || y == null) {
                throw PhoneFailure.badArgument("elementId 与坐标必须给一个")
            }
            if (!snapshot.imageAvailable) {
                throw PhoneFailure(PhoneFailure.SCREEN_STALE, "坐标手势需要先带截图读一次屏幕")
            }
            if (action == "swipe") {
                if (x2 == null || y2 == null) throw PhoneFailure.badArgument("swipe 需要 x2 与 y2")
                return swipe(x, y, x2, y2, 300)
            }
            return gestureAt(x.toFloat(), y.toFloat(), if (long) 600L else 60L)
        }

        val box = snapshot.boxes[elementId]
            ?: throw PhoneFailure(PhoneFailure.SCREEN_STALE, "这个 elementId 不属于当前屏幕")

        // 输入文字：优先走 ACTION_SET_TEXT（不依赖键盘，也不会把字打进别的框）。
        if (text != null && box.editable) {
            return setText(snapshot, elementId, text)
        }

        val centerX = box.bounds.centerX().toFloat()
        val centerY = box.bounds.centerY().toFloat()
        if (action == "swipe") {
            if (x2 == null || y2 == null) throw PhoneFailure.badArgument("swipe 需要 x2 与 y2")
            return swipe(centerX.toInt(), centerY.toInt(), x2, y2, 300)
        }
        // 可点节点优先用 performAction：它比坐标更准（不受悬浮层遮挡影响）。
        if (box.clickable && !long) {
            val node = findClickableNode(rootInActiveWindow, box.bounds)
            if (node != null && node.performAction(AccessibilityNodeInfo.ACTION_CLICK)) {
                return mapOf("acted" to "click", "elementId" to elementId)
            }
        }
        return gestureAt(centerX, centerY, if (long) 600L else 60L)
    }

    private fun setText(snapshot: ScreenSnapshot, elementId: String, text: String): Map<String, Any?> {
        val box = snapshot.boxes[elementId]
            ?: throw PhoneFailure(PhoneFailure.SCREEN_STALE, "这个 elementId 不属于当前屏幕")
        // 密码框不代填：填进去的密码会经无障碍事件、输入法联想等多条路外泄，
        // 也会让「谁掌握了密码」这件事失去边界。交还用户自己输。
        if (passwordNeedsHandoff(box.isPassword)) {
            throw PhoneFailure(PhoneFailure.HANDOFF_REQUIRED, PASSWORD_HANDOFF_REASON)
        }
        val node = findEditableNode(rootInActiveWindow, box.bounds)
            ?: throw PhoneFailure(PhoneFailure.SCREEN_STALE, "找不到可输入的控件")
        val arguments = android.os.Bundle()
        arguments.putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, text)
        val focused = node.performAction(AccessibilityNodeInfo.ACTION_FOCUS)
        val set = node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, arguments)
        return mapOf(
            "acted" to "setText",
            "elementId" to elementId,
            "focused" to focused,
            "accepted" to set,
            "length" to text.length,
        )
    }

    fun scroll(
        screenId: String,
        direction: String,
        distance: Int,
        elementId: String?,
    ): Map<String, Any?> {
        val snapshot = currentScreen
        if (snapshot == null || snapshot.screenId != screenId) {
            throw PhoneFailure(PhoneFailure.SCREEN_STALE, "屏幕已变化，请重新 screen_read")
        }
        val activePkg = rootInActiveWindow?.packageName?.toString().orEmpty()
        if (SafetyGate.isFinancePackage(activePkg)) {
            throw PhoneFailure(
                "safety_blocked:finance",
                "金融与支付类应用受安全黑名单强制硬拦截，任何信任模式下均禁止自动化点击或输入",
            )
        }
        val display = resources.displayMetrics
        val width = display.widthPixels
        val height = display.heightPixels

        val box = elementId?.takeIf { it.isNotEmpty() }?.let {
            snapshot.boxes[it] ?: throw PhoneFailure(PhoneFailure.SCREEN_STALE, "这个 elementId 不属于当前屏幕")
        }
        val centerX = box?.bounds?.centerX() ?: (width / 2)
        val centerY = box?.bounds?.centerY() ?: (height / 2)
        val half = distance / 2
        val (fromX, fromY, toX, toY) = when (direction) {
            "up" -> listOf(centerX, centerY + half, centerX, centerY - half)
            "down" -> listOf(centerX, centerY - half, centerX, centerY + half)
            "left" -> listOf(centerX + half, centerY, centerX - half, centerY)
            "right" -> listOf(centerX - half, centerY, centerX + half, centerY)
            else -> throw PhoneFailure.badArgument("direction 只能是 up/down/left/right")
        }
        return swipe(fromX, fromY, toX, toY, 300)
    }

    fun pressKey(screenId: String, key: String, modifiers: List<String>?): Map<String, Any?> {
        val snapshot = currentScreen
        if (snapshot == null || snapshot.screenId != screenId) {
            throw PhoneFailure(PhoneFailure.SCREEN_STALE, "屏幕已变化，请重新 screen_read")
        }
        val activePkg = rootInActiveWindow?.packageName?.toString().orEmpty()
        if (SafetyGate.isFinancePackage(activePkg)) {
            throw PhoneFailure(
                "safety_blocked:finance",
                "金融与支付类应用受安全黑名单强制硬拦截，任何信任模式下均禁止自动化点击或输入",
            )
        }
        if (!modifiers.isNullOrEmpty()) {
            // 系统键不支持组合键：GLOBAL_ACTION_* 没有修饰键语义。
            // 如实拒绝而不是忽略——忽略会让调用方以为组合键生效了。
            throw PhoneFailure.badArgument("系统键不支持修饰键")
        }
        val globalAction = when (key) {
            "back" -> GLOBAL_ACTION_BACK
            "home" -> GLOBAL_ACTION_HOME
            "recents" -> GLOBAL_ACTION_RECENTS
            "notifications" -> GLOBAL_ACTION_NOTIFICATIONS
            else -> throw PhoneFailure.badArgument("key 只能是 back/home/recents/notifications")
        }
        val accepted = performGlobalAction(globalAction)
        return mapOf("acted" to key, "accepted" to accepted)
    }

    private fun gestureAt(x: Float, y: Float, durationMs: Long): Map<String, Any?> {
        val path = Path().apply { moveTo(x, y) }
        return dispatch(path, 0L, durationMs, x.toInt(), y.toInt(), x.toInt(), y.toInt())
    }

    private fun swipe(
        fromX: Int,
        fromY: Int,
        toX: Int,
        toY: Int,
        durationMs: Long,
    ): Map<String, Any?> {
        val path = Path().apply {
            moveTo(fromX.toFloat(), fromY.toFloat())
            lineTo(toX.toFloat(), toY.toFloat())
        }
        return dispatch(path, 0L, durationMs, fromX, fromY, toX, toY)
    }

    private fun dispatch(
        path: Path,
        startTime: Long,
        durationMs: Long,
        fromX: Int,
        fromY: Int,
        toX: Int,
        toY: Int,
    ): Map<String, Any?> {
        val stroke = GestureDescription.StrokeDescription(path, startTime, durationMs)
        val gesture = GestureDescription.Builder().addStroke(stroke).build()
        val latch = CountDownLatch(1)
        val ok = AtomicReference(false)
        val accepted = dispatchGesture(
            gesture,
            object : GestureResultCallback() {
                override fun onCompleted(gestureDescription: GestureDescription?) {
                    ok.set(true)
                    latch.countDown()
                }

                override fun onCancelled(gestureDescription: GestureDescription?) {
                    latch.countDown()
                }
            },
            null,
        )
        latch.await(3, TimeUnit.SECONDS)
        if (!accepted) {
            throw PhoneFailure(PhoneFailure.SCREEN_STALE, "手势被系统拒绝（可能界面正在变化）")
        }
        return mapOf(
            "acted" to "gesture",
            "completed" to ok.get(),
            "from" to mapOf("x" to fromX, "y" to fromY),
            "to" to mapOf("x" to toX, "y" to toY),
        )
    }

    private fun findClickableNode(node: AccessibilityNodeInfo?, bounds: Rect): AccessibilityNodeInfo? {
        if (node == null) return null
        val nodeBounds = Rect()
        node.getBoundsInScreen(nodeBounds)
        if (node.isClickable && nodeBounds == bounds) return node
        for (index in 0 until node.childCount) {
            val found = findClickableNode(node.getChild(index), bounds)
            if (found != null) return found
        }
        return null
    }

    private fun findEditableNode(node: AccessibilityNodeInfo?, bounds: Rect): AccessibilityNodeInfo? {
        if (node == null) return null
        val nodeBounds = Rect()
        node.getBoundsInScreen(nodeBounds)
        if (node.isEditable && nodeBounds == bounds) return node
        for (index in 0 until node.childCount) {
            val found = findEditableNode(node.getChild(index), bounds)
            if (found != null) return found
        }
        return null
    }

    private class ElementBox(
        val bounds: Rect,
        val clickable: Boolean,
        val editable: Boolean,
        val label: String,
        val isPassword: Boolean = false,
    )

    private class ScreenSnapshot(
        val screenId: String,
        val elementIds: Set<String>,
        val imageAvailable: Boolean,
        val boxes: Map<String, ElementBox>,
    )

    companion object {
        /**
         * 一屏最多收多少个节点。
         *
         * 60 而不是 200：模型真正会点的是前几十个，200 条元素的 JSON 既挤占上下文
         * 又让它挑错。截断有 [MAX_DEPTH] 与 truncated 字段兜底，不会假装读全。
         */
        private const val MAX_ELEMENTS = 60
        private const val MAX_DEPTH = 40

        /** 密码框在元素列表里的固定占位（不给长度、不给字符）。 */
        const val PASSWORD_PLACEHOLDER = "••••••"

        /** 命中密码框时 setText 抛的 handoff 原因码。 */
        const val PASSWORD_HANDOFF_REASON = "password_field"

        /**
         * 元素正文的红线：密码框一律换成固定占位，非密码框原样返回。
         *
         * 抽成纯函数是为了能被直接断言（`PermissionParseTest`）：这条红线是「一个
         * 字符都不许外流」，靠读代码保证不了，靠跑出来的断言才行。
         */
        fun redactedElementText(isPassword: Boolean, text: String?): String =
            if (isPassword) PASSWORD_PLACEHOLDER else (text ?: "")

        /** 密码框不允许代填，命中即 handoff（判定抽出来单测，见 [redactedElementText]）。 */
        fun passwordNeedsHandoff(isPassword: Boolean): Boolean = isPassword

        @Volatile
        private var instance: A11yDriver? = null

        @Volatile
        var connected: Boolean = false
            private set

        fun driver(): A11yDriver =
            instance ?: throw PhoneFailure.permissionRevoked(
                PhoneCapability.ACCESSIBILITY,
                PhoneCapability.hint(PhoneCapability.ACCESSIBILITY),
            )

        fun activeOverlay(): ControlOverlay? = instance?.controlOverlay

        /** handoff：把手机交还用户，等「继续 / 停止」。 */
        fun handoff(context: android.content.Context, reason: String, action: String, timeoutMinutes: Int): Map<String, Any?> {
            val intent = Intent(context, HandoffActivity::class.java).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
                putExtra(HandoffActivity.EXTRA_REASON, reason)
                putExtra(HandoffActivity.EXTRA_ACTION, action)
                putExtra(HandoffActivity.EXTRA_TIMEOUT_MINUTES, timeoutMinutes)
            }
            val startedAt = System.currentTimeMillis()
            val latch = HandoffActivity.arm()
            context.startActivity(intent)
            val state = if (latch.await(timeoutMinutes.toLong(), TimeUnit.MINUTES)) {
                HandoffActivity.lastState ?: "timeout"
            } else {
                "timeout"
            }
            return mapOf(
                "state" to state,
                "elapsedMs" to (System.currentTimeMillis() - startedAt),
            )
        }
    }
}
