package com.dshpartner.dshpartner.observe

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.AccessibilityServiceInfo
import android.app.KeyguardManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.graphics.Bitmap
import android.os.Build
import android.os.PowerManager
import android.util.Log
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import com.dshpartner.dshpartner.logging.NativeFileLogger

/**
 * 观察用的无障碍服务（契约 `08` §8.1、§8.6、§8.7、§8.8；V1、V2、V4、V9、V25–V30）。
 *
 * **零起点新建**（§8.11.5）：旧工程的无障碍服务只做音量键触发智能录入，
 * 与屏幕观察毫无关系，不能作为起点。
 *
 * ## 这个类只做四件事
 *
 * 1. **采集**：`takeScreenshot`（API 30+）与节点树读取；
 * 2. **判定**：脱敏表达式（§8.7.2）与 secure/锁屏状态（§8.6）；
 * 3. **上报**：把结果交给 Dart 侧（**本类不推导语义**，C7）；
 * 4. **状态**：把「服务连接 / 已授权 / 采样器在跑」三个事实**分别**上报。
 *
 * ## 五条硬约束
 *
 * 1. **区域不可指定**（§8.1.2 末段、V4）：只用 `displayId` 与
 *    `accessibilityWindowId` 两种粒度，**没有** `CaptureArgs` 裁剪参数。
 *    截图始终全屏，裁剪只能在截完之后自己做。
 * 2. **每帧必须 `close()`**（§8.1.3 第 3 条）：`wrapHardwareBuffer` →
 *    缩放 → 编码 → `close()`，异常路径也走 `finally`。
 * 3. **编码不得跑在主线程**（§8.1.3 第 2 条）：自带单线程 Executor。
 * 4. **锁屏/灭屏不采**（§8.2.4）：不是「截不到」，是「截到什么无文档承诺」。
 * 5. **不判语义**：本类不知道「这个画面重不重要」「该不该打扰」。
 *    它只回答「取到了什么」与「能不能取」。
 *
 * ## 333 ms 不写死（§8.1.3 第 1 条）
 *
 * `takeScreenshot` 的调用间隔下限是 `@hide` 常量，随时可能变。
 * 本类**不含那个数字**，只在失败时按错误码退避（Dart 侧 `CaptureThrottle` 负责）。
 */
class PartnerAccessibilityService : AccessibilityService() {

    /**
     * 单线程 Executor：**编码不得跑在主线程**（§8.1.3 第 2 条）。
     *
     * 传主线程 Executor 会卡 UI——一次 1080×2400 的 JPEG 编码在低端机上
     * 可以吃掉几十毫秒，而主线程卡顿会直接表现为「伙伴悬浮层不跟手」。
     */
    private val captureExecutor = java.util.concurrent.Executors.newSingleThreadExecutor { r ->
        Thread(r, "partner-observe-capture").apply { isDaemon = true }
    }

    /** 专供 `probeSecureByWindow` 的独立回调线程，避免在 captureExecutor 内阻塞等待自身导致死锁。 */
    private val probeExecutor = java.util.concurrent.Executors.newSingleThreadExecutor { r ->
        Thread(r, "partner-observe-probe").apply { isDaemon = true }
    }

    /** 是否已连接（服务生命周期事实，与「用户授权」「采样器在跑」是两件事）。 */
    var isConnected: Boolean = false
        private set

    /** 最近一次采集的能力快照。 */
    var capability: CaptureCapabilitySnapshot = CaptureCapabilitySnapshot.unknown()
        private set

    /**
     * 屏幕是否亮（`SCREEN_ON`/`SCREEN_OFF` 广播维护）。
     *
     * **这不是「猜」**：`PowerManager.isInteractive` 在广播到达时同步读一次，
     * 广播只是触发器。两颗来源合起来才能覆盖「服务启动时屏幕已经是灭的」
     * 这一初始状态——只监听广播会漏掉那个初始值。
     */
    @Volatile
    private var screenInteractive: Boolean = true

    /**
     * 锁屏状态（`ACTION_USER_PRESENT` / `SCREEN_ON` 时同步读一次）。
     *
     * 与 [screenInteractive] 同一纪律：广播触发、系统 API 取值。
     */
    @Volatile
    private var keyguardLocked: Boolean = false

    /**
     * 亮灭/解锁广播接收器（§8.2.4「灭屏立即停采」的执行体）。
     *
     * ## 为什么必须有它（2026-11-04 补）
     *
     * 首版**完全没有**监听亮灭：Dart 侧的 `ObservationSampler` 把 `_screenOn`
     * 默认置 true，而生产装配从来没调用 `onScreenStateChanged`。
     * 于是「灭屏与锁屏期间零截图」这条判据**从来没有被执行过**——
     * 谓词永远为真（因为屏幕状态永远被当成 interactive），
     * 设备上灭屏那一刻没有任何停采信号，截图照发。
     *
     * 这不是「代码级通过」，这是**假通过**。
     */
    private val screenReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            when (intent?.action) {
                Intent.ACTION_SCREEN_ON -> refreshScreenFacts(notifyDart = true)
                Intent.ACTION_SCREEN_OFF -> refreshScreenFacts(notifyDart = true)
                Intent.ACTION_USER_PRESENT -> refreshScreenFacts(notifyDart = true)
                else -> Unit
            }
        }
    }

    /** 广播是否已注册（`onDestroy` 要对称注销，否则服务被反复开关会漏收/重收）。 */
    private var receiverRegistered = false

    override fun onServiceConnected() {
        try {
            super.onServiceConnected()
            isConnected = true

            // 三项配置按需打开（§8.1.2）：两项必开、第三项按需。
            val info = serviceInfo ?: AccessibilityServiceInfo()
            info.flags = info.flags or AccessibilityServiceInfo.FLAG_RETRIEVE_INTERACTIVE_WINDOWS
            // **刻意不开** FLAG_REQUEST_TOUCH_EXPLORATION_MODE / FLAG_REQUEST_FILTER_KEY_EVENTS：
            // 本服务不拦截任何输入，只读。
            serviceInfo = info

            capability = CaptureCapabilitySnapshot.resolve(
                sdkInt = Build.VERSION.SDK_INT,
                canTakeScreenshot = canTakeScreenshotFlag(),
                canRetrieveWindowContent = canRetrieveWindowContentFlag(),
            )

            registerScreenReceiver()
            // 先同步读一次真实状态：广播只能覆盖「之后」的变化，
            // 服务刚起来这一刻屏幕可能已经是灭的。
            refreshScreenFacts(notifyDart = true)

            Log.i(
                TAG,
                "service connected sdk=${Build.VERSION.SDK_INT} " +
                    "pixel=${capability.pixelChannel} " +
                    "nodeText=${capability.canReadNodeText} " +
                    "secureJudgement=${capability.secureJudgement}",
            )
            ObserveBridge.shared?.onServiceState(connected = true, capability = capability)
            NativeFileLogger.logNative(
                this,
                TAG,
                "INFO",
                "service_connected sdk=${Build.VERSION.SDK_INT} pixel=${capability.pixelChannel} nodeText=${capability.canReadNodeText} secure=${capability.secureJudgement}",
            )
        } catch (error: Throwable) {
            Log.e(TAG, "service connect failed type=${error.javaClass.name} at=${firstFrame(error)}")
            NativeFileLogger.logNative(
                this,
                TAG,
                "ERROR",
                "service_connect_failed type=${error.javaClass.simpleName} at=${NativeFileLogger.formatStackFrames(error.stackTrace, 6)}",
            )
            isConnected = false
            capability = CaptureCapabilitySnapshot.unknown()
            try {
                unregisterScreenReceiver()
            } catch (_: Throwable) {
            }
            try {
                ObserveBridge.shared?.onServiceState(
                    connected = false,
                    capability = CaptureCapabilitySnapshot.unknown(),
                )
            } catch (_: Throwable) {
            }
        }
    }

    override fun onInterrupt() {
        // 系统要求实现。它表示服务被中断（例如被用户关掉），不是错误。
        Log.i(TAG, "service interrupted")
        NativeFileLogger.logNative(this, TAG, "WARN", "service_interrupted")
        isConnected = false
        unregisterScreenReceiver()
        ObserveBridge.shared?.onServiceState(
            connected = false,
            capability = CaptureCapabilitySnapshot.unknown(),
        )
    }

    override fun onDestroy() {
        isConnected = false
        NativeFileLogger.logNative(this, TAG, "INFO", "service_destroyed")
        unregisterScreenReceiver()
        captureExecutor.shutdown()
        probeExecutor.shutdown()
        ObserveBridge.shared?.onServiceState(
            connected = false,
            capability = CaptureCapabilitySnapshot.unknown(),
        )
        super.onDestroy()
    }

    // -------------------------------------------------------------------------
    // 亮灭与锁屏（§8.2.4、§8.6.4；V9）
    // -------------------------------------------------------------------------

    private fun registerScreenReceiver() {
        if (receiverRegistered) return
        val filter = IntentFilter().apply {
            addAction(Intent.ACTION_SCREEN_ON)
            addAction(Intent.ACTION_SCREEN_OFF)
            addAction(Intent.ACTION_USER_PRESENT)
        }
        try {
            // API 33+ 对非导出广播要求显式标志。这三个是系统广播，
            // `RECEIVER_NOT_EXPORTED` 就够（我们只收、不发）。
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(screenReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                @Suppress("UnspecifiedRegisterReceiverFlag")
                registerReceiver(screenReceiver, filter)
            }
            receiverRegistered = true
        } catch (error: Throwable) {
            // 注册失败不阻断采集：宁可少一层停采保险，也不能让服务连不上。
            // 但**必须留痕**——「为什么灭屏还在截」要能从日志查出来。
            Log.w(TAG, "screen receiver register failed ex=${error.javaClass.simpleName}")
        }
    }

    private fun unregisterScreenReceiver() {
        if (!receiverRegistered) return
        try {
            unregisterReceiver(screenReceiver)
        } catch (error: Throwable) {
            Log.w(TAG, "screen receiver unregister failed ex=${error.javaClass.simpleName}")
        }
        receiverRegistered = false
    }

    /** 只取首帧：崩溃日志须单行，绝不打全量堆栈。 */
    private fun firstFrame(error: Throwable): String {
        val frame = error.stackTrace.firstOrNull() ?: return "unknown"
        return "${frame.className}.${frame.methodName}(${frame.fileName}:${frame.lineNumber})"
    }

    /**
     * 从系统 API 读真实亮灭/锁屏状态，并上报给 Dart。
     *
     * 三个事实分别读、分别报：
     * - 亮灭：`PowerManager.isInteractive`；
     * - 锁屏：`KeyguardManager.isKeyguardLocked`；
     * - secure：需要逐窗才能确定（§8.6.2），这里**不猜**。
     *
     * ## 广播只是触发器，系统 API 才是事实（2026-11-04 设备实测的教训）
     *
     * 首版只在 `ACTION_SCREEN_ON/OFF/USER_PRESENT` 三处读。实测发现
     * **解锁后 `keyguard` 会粘在 true**：`USER_PRESENT` 广播在部分 ROM
     * （含本机 API 35 模拟器，用 adb 上滑解锁时）根本不来，于是
     * `isKeyguardLocked=false` 这个事实永远读不到，采样永久停采。
     *
     * 那不是「广播少发一条」的小事——它让「亮屏恢复采样」这条判据
     * 在设备上不成立，而单测里它是绿的（单测直接调 `onScreenFacts`）。
     *
     * 所以采集前必须**再读一次**（见 [captureDisplay]）：广播负责及时，
     * 实时读负责正确。两者缺一，判据都是假的。
     */
    private fun refreshScreenFacts(notifyDart: Boolean) {
        val power = getSystemService(Context.POWER_SERVICE) as? PowerManager
        val keyguard = getSystemService(Context.KEYGUARD_SERVICE) as? KeyguardManager
        screenInteractive = power?.isInteractive ?: true
        keyguardLocked = keyguard?.isKeyguardLocked ?: false
        Log.i(
            TAG,
            "screen facts interactive=$screenInteractive keyguard=$keyguardLocked",
        )
        if (notifyDart) {
            ObserveBridge.shared?.onScreenState(
                interactive = screenInteractive,
                keyguardLocked = keyguardLocked,
            )
        }
    }

    /** 供 `captureDisplay` 判断要不要拦下这次截图（§8.2.4）。 */
    fun isCaptureAllowedByScreenState(): Boolean = screenInteractive && !keyguardLocked

    /**
     * 主动读一次屏幕事实并返回（Dart 侧轮询入口，V9 的恢复触发器）。
     *
     * **每次都实时读系统 API**，不返回缓存字段——缓存的用途是让
     * `captureDisplay` 少读一次，不是让调用方拿到一个可能过期的答案。
     */
    fun readScreenFacts(): Map<String, Any?> {
        refreshScreenFacts(notifyDart = true)
        return mapOf(
            "ok" to true,
            "interactive" to screenInteractive,
            "keyguardLocked" to keyguardLocked,
        )
    }


    /**
     * 无障碍事件入口（§8.8.1）。
     *
     * **只上报，不判断**：本方法把「前台变成什么」交给 Dart，
     * Dart 侧的采样器决定要不要补采（S1）。
     *
     * 刻意**不处理 `TYPE_WINDOWS_CHANGED`**：它只在开了
     * `FLAG_RETRIEVE_INTERACTIVE_WINDOWS` 时才发，属「多窗口枚举」能力，
     * 权限面更大（§8.8.3 明确不用）。
     */
    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        // 系统回调入口必须自带兜底（批 AUDIT P1-2）：事件由 OS 投递，这里抛出去
        // 没有调用方接得住，进程会被默认未捕获处理器直接带走——通知桥就是这样
        // 「用户一授权就崩」的。兜底不改变业务语义，只保证异常不出本方法。
        try {
            if (event == null) return
            when (event.eventType) {
                AccessibilityEvent.TYPE_WINDOW_STATE_CHANGED -> {
                    // 前台包名与 Activity 名（**不需要 canRetrieveWindowContent**，
                    // §8.8.1：事件里带的字符串不经过 PackageManager 查询）。
                    val pkg = event.packageName?.toString()
                    val cls = event.className?.toString()
                    ObserveBridge.shared?.onForegroundChanged(pkg, cls)
                }
                else -> {
                    // 其余事件不处理。
                }
            }
        } catch (error: Throwable) {
            // 只记阶段与异常类名：message 与 cause 链可能夹带事件里的包名/类名
            // 原文，一律不落日志（数据不出域红线，与 NotificationAccessService 同形）。
            Log.w(TAG, "accessibility event failed type=${error.javaClass.simpleName}")
        }
    }

    // -------------------------------------------------------------------------
    // 采集
    // -------------------------------------------------------------------------

    /**
     * 取一帧整屏像素（§8.1.2：**区域不可指定**，始终全屏）。
     *
     * [requestId] 由 Dart 侧生成，用于把「请求」与「结果」对上——
     * 回调是异步的，没有这个 id 就无法判断哪个结果属于哪次请求。
     */
    fun captureDisplay(requestId: String) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            // **API 24–29 物理上没有这个能力**（§8.1.2 表）。
            // 如实上报 UNSUPPORTED，不伪装成「正在观察」（V2）。
            ObserveBridge.shared?.onCaptureUnsupported(
                requestId,
                reason = "api-below-30",
                sdkInt = Build.VERSION.SDK_INT,
            )
            return
        }
        // **灭屏/锁屏一律不截**（§8.2.4、V9）。
        //
        // 这是设备侧的最后一道闸：Dart 侧的采样器也会判，但两侧各判一次
        // 才能保证「任何调用路径都截不到锁屏画面」——Dart 侧漏一处，
        // 这里仍然拦得住。
        //
        // **判前先实时读一次系统状态**，不用广播缓存的值：实测发现
        // `USER_PRESENT` 广播在某些解锁路径下不来，缓存值会粘在
        // `keyguard=true`，于是解锁后永久停采。广播负责及时、实时读负责正确。
        refreshScreenFacts(notifyDart = true)
        if (!isCaptureAllowedByScreenState()) {
            ObserveBridge.shared?.onCaptureSkipped(
                requestId,
                reason = if (!screenInteractive) "screen-off" else "keyguard",
            )
            return
        }
        if (!canTakeScreenshotFlag()) {
            ObserveBridge.shared?.onCaptureFailed(
                requestId,
                errorCode = ERROR_TAKE_SCREENSHOT_NO_ACCESSIBILITY_ACCESS,
                detail = "canTakeScreenshot=false",
            )
            return
        }
        try {
            takeScreenshot(
                DISPLAY_ID_DEFAULT,
                captureExecutor,
                object : TakeScreenshotCallback {
                    override fun onSuccess(screenshot: ScreenshotResult) {
                        // **每帧必须 close()**（§8.1.3 第 3 条）。
                        // 不 close 会泄漏不可回收的原生内存。
                        try {
                            val bitmap = Bitmap.wrapHardwareBuffer(
                                screenshot.hardwareBuffer,
                                screenshot.colorSpace,
                            ) ?: run {
                                ObserveBridge.shared?.onCaptureFailed(
                                    requestId,
                                    errorCode = ERROR_NO_USABLE_PIXELS,
                                    detail = "wrapHardwareBuffer-null",
                                )
                                return
                            }
                            // 缩放到观察目标分辨率（§8.3.5 的几何约束）。
                            // `scaleForObservation` 内部已把 HARDWARE 位图
                            // 复制成 ARGB_8888，所以这里拿到的**保证是软件位图**，
                            // `compress()` 与 `getPixel()` 都成立。
                            val scaled = scaleForObservation(bitmap)
                            val jpeg = java.io.ByteArrayOutputStream()
                            scaled.compress(Bitmap.CompressFormat.JPEG, JPEG_QUALITY, jpeg)
                            // **只算一次**：这次结果同时决定 `pixelUsable`
                            // 与 secure 判定，两处各算一次会在边界上分叉。
                            val usable = hasUsablePixels(scaled)
                            ObserveBridge.shared?.onCaptureSucceeded(
                                requestId = requestId,
                                jpegBytes = jpeg.toByteArray(),
                                // **时间取 getTimestamp()，不是 System.currentTimeMillis()**
                                // （§8.3.2）：前者是系统合成那一刻打的，
                                // 后者是回调被调度到的时间，两者可能差几十到几百毫秒。
                                timestampMillis = uptimeToWallClock(screenshot.timestamp),
                                width = scaled.width,
                                height = scaled.height,
                                // 全黑帧只记「无可用像素」，**不解释内容**（§8.6.3、V26）。
                                pixelUsable = usable,
                                // **secure 判定必须按 SDK 档分流**（§8.6.2、§8.6.4）。
                                //
                                // 首版这里写的是
                                //   `if (hasUsablePixels(scaled)) "clear" else "unknown"`
                                // ——**不分 SDK 档**。于是 API 30–33 上也会记 `clear`，
                                // 直接违反 §8.6.4「API 30–33 一律 unknown」。
                                // 而那句「不分档」恰好无法被单测抓到：单测只看
                                // `FrameEvidence.fromCapture` 的输入输出，看不到这里。
                                //
                                // 现在的规则（[resolveSecureState]）：
                                // - API < 34：**恒 unknown**（display 级拿不到确定信号，
                                //   黑帧有无数成因，不猜）；
                                // - API >= 34：非黑帧 → `clear`（系统没抹黑任何东西）；
                                //   黑帧 → 逐窗探测，错误码 6 → `secure`，否则 `unknown`。
                                secureState = resolveSecureState(
                                    displayUsable = usable,
                                ),
                            )
                        } finally {
                            screenshot.hardwareBuffer.close()
                        }
                    }

                    override fun onFailure(errorCode: Int) {
                        ObserveBridge.shared?.onCaptureFailed(
                            requestId,
                            errorCode = errorCode,
                            detail = describeErrorCode(errorCode),
                        )
                    }
                },
            )
        } catch (error: Throwable) {
            Log.w(TAG, "captureDisplay failed: ${error.javaClass.simpleName}")
            ObserveBridge.shared?.onCaptureFailed(
                requestId,
                errorCode = ERROR_INTERNAL,
                detail = error.javaClass.simpleName,
            )
        }
    }

    /**
     * 读节点树并按脱敏表达式过滤（§8.7）。
     *
     * **只有通过过滤的节点才产出文本**；被丢弃的节点只贡献位掩码与计数
     * （§8.7.4：任何列都不存被丢弃节点的文本，包括摘要、hash、长度）。
     */
    fun readNodes(requestId: String) {
        if (!canRetrieveWindowContentFlag()) {
            ObserveBridge.shared?.onNodesUnavailable(requestId, "canRetrieveWindowContent=false")
            return
        }
        val root = rootInActiveWindow
        if (root == null) {
            // 空树不是错误：可能刚切前台、或前台窗口不给节点。
            ObserveBridge.shared?.onNodesUnavailable(requestId, "root-null")
            return
        }
        try {
            val kept = ArrayList<Map<String, Any?>>()
            var mask = 0
            var dropped = 0

            val stack = ArrayDeque<AccessibilityNodeInfo>()
            stack.addLast(root)
            var visited = 0
            while (stack.isNotEmpty() && visited < MAX_NODES_PER_FRAME) {
                val node = stack.removeLast()
                visited++
                val redaction = judgeNode(node)
                if (redaction != null) {
                    // **被丢弃节点不产出任何派生值**。
                    mask = mask or redaction
                    dropped++
                } else {
                    val text = node.text?.toString()
                    if (!text.isNullOrBlank()) {
                        kept.add(
                            mapOf(
                                "digest" to sha256Prefix(text),
                                "nodeRef" to nodeRefOf(node),
                                "className" to (node.className?.toString() ?: ""),
                                "editable" to node.isEditable,
                            ),
                        )
                    }
                }
                for (i in 0 until node.childCount) {
                    node.getChild(i)?.let { stack.addLast(it) }
                }
            }

            ObserveBridge.shared?.onNodesRead(
                requestId = requestId,
                redactionFlags = mask,
                redactedNodeCount = dropped,
                kept = kept,
            )
        } catch (error: Throwable) {
            Log.w(TAG, "readNodes failed: ${error.javaClass.simpleName}")
            ObserveBridge.shared?.onNodesUnavailable(requestId, error.javaClass.simpleName)
        }
        // **不调 `root.recycle()`**：它从 API 33 起已废弃（Android 自动回收
        // AccessibilityNodeInfo），且在不该回收的时刻调用会导致后续访问崩溃。
        // 这与 `HardwareBuffer` 的 `close()` 是两种不同的资源纪律：
        // 前者是「系统自己管」，后者是「必须手工关，否则泄漏不可回收的原生内存」。
    }

    /**
     * 脱敏表达式（§8.7.2 原文，三个 API 全部参与）。
     *
     * ```
     * 丢弃文本 = node.isPassword()
     *         || (node.getInputType() & TYPE_MASK_VARIATION) 命中
     *            { TEXT_VARIATION_PASSWORD, WEB_PASSWORD, NUMBER_PASSWORD }
     *         || node.isAccessibilityDataSensitive()
     * ```
     *
     * 返回命中的位掩码；不敏感时返回 null。
     *
     * **为什么不能只信 isPassword()**（§8.7.3）：它是 App 自己设的标记，
     * 平台不据此删文本。三个已知例外（VISIBLE_PASSWORD 变体、自绘密码框、
     * 标准 TextView 的圆点串只是行为不是保证）都要求读 inputType。
     */
    private fun judgeNode(node: AccessibilityNodeInfo): Int? {
        var mask = 0
        if (node.isPassword) {
            mask = mask or REDACT_IS_PASSWORD
        }
        if (isPasswordVariation(node.inputType)) {
            mask = mask or REDACT_INPUT_TYPE_PASSWORD
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE &&
            node.isAccessibilityDataSensitive
        ) {
            mask = mask or REDACT_DATA_SENSITIVE
        }
        return if (mask == 0) null else mask
    }

    /**
     * 变体位是否命中密码变体。
     *
     * **四值而不是三值**：契约 §8.7.2 的表达式只列三个，但 §8.7.3 把
     * `TYPE_TEXT_VARIATION_VISIBLE_PASSWORD` 列为「不能只信 isPassword()」
     * 的**第一个例外**——它不套 `PasswordTransformationMethod`，
     * 无障碍节点里是**明文**，而且连圆点串都没有。
     *
     * 首版只判三值，于是明文变体既不被 `isPassword()` 命中
     * （那个标记只反映有没有 `PasswordTransformationMethod`），
     * 也不被变体位命中 → **密码明文当普通文本入库**。
     *
     * 与 Dart 侧 `InputTypeVariation.passwordVariations` 必须逐值一致，
     * `scripts/check_observe_consts.py` 会比对。
     */
    private fun isPasswordVariation(inputType: Int): Boolean {
        val variation = inputType and INPUT_TYPE_MASK_VARIATION
        return variation == INPUT_TYPE_TEXT_PASSWORD ||
            variation == INPUT_TYPE_TEXT_VISIBLE_PASSWORD ||
            variation == INPUT_TYPE_TEXT_WEB_PASSWORD ||
            variation == INPUT_TYPE_NUMBER_PASSWORD
    }

    /** 稳定节点引用（**不含文本**，§8.7.4）。 */
    private fun nodeRefOf(node: AccessibilityNodeInfo): String {
        val viewId = node.viewIdResourceName ?: ""
        val cls = node.className?.toString() ?: ""
        return "$cls#$viewId"
    }

    /** 文本摘要（sha256 前 16 字节的十六进制）。 */
    private fun sha256Prefix(text: String): String {
        val digest = java.security.MessageDigest.getInstance("SHA-256")
        val bytes = digest.digest(text.toByteArray(Charsets.UTF_8))
        return bytes.take(16).joinToString("") { String.format("%02x", it) }
    }

    /**
     * 缩放到观察目标分辨率。
     *
     * **输入可能是 `Config#HARDWARE` 位图**（`wrapHardwareBuffer` 的产物）。
     * 对这种位图 `createScaledBitmap` 的行为没有文档承诺，
     * 而 `getPixel()` / `compress()` 明确不支持。
     * 所以先复制成 `ARGB_8888` 软件位图，再缩放。
     *
     * 这次复制的代价是一次 CPU 拷贝（1080×2400 约 10 MB），
     * 但换来的是「后续所有像素操作都成立」——
     * 首版跳过这一步，结果采集线程 FATAL 崩溃。
     */
    private fun scaleForObservation(source: Bitmap): Bitmap {
        val software: Bitmap =
            if (source.config == Bitmap.Config.HARDWARE) {
                source.copy(Bitmap.Config.ARGB_8888, false) ?: source
            } else {
                source
            }
        val maxWidth = OBSERVE_TARGET_WIDTH
        if (software.width <= maxWidth) return software
        val ratio = maxWidth.toFloat() / software.width
        val height = (software.height * ratio).toInt().coerceAtLeast(1)
        return Bitmap.createScaledBitmap(software, maxWidth, height, true)
    }

    /**
     * 全黑帧判定（§8.6.3、V26）。
     *
     * **只判「有没有可用像素」，不判「用户在看什么」**。
     * 黑图有无数成因：深色主题、全屏视频黑边、息屏、应用自己的黑底页面。
     * 采样抽样若干像素点即可——这里判的是「几乎全黑」，
     * 不是「内容敏感」。
     */
    private fun hasUsablePixels(bitmap: Bitmap): Boolean {
        val step = 32
        var nonBlack = 0
        var sampled = 0
        var y = 0
        while (y < bitmap.height) {
            var x = 0
            while (x < bitmap.width) {
                val px = bitmap.getPixel(x, y)
                val r = (px shr 16) and 0xFF
                val g = (px shr 8) and 0xFF
                val b = px and 0xFF
                // 阈值刻意低：只要有可见亮度就算「有像素」，
                // 免得把深色主题的正常页面判成黑帧。
                if (r > BLACK_THRESHOLD || g > BLACK_THRESHOLD || b > BLACK_THRESHOLD) {
                    nonBlack++
                }
                sampled++
                x += step
            }
            y += step
        }
        if (sampled == 0) return false
        return nonBlack * 100 / sampled >= USABLE_PIXEL_PERCENT
    }

    /**
     * secure 证据状态的**唯一判定点**（§8.6.2、§8.6.3、§8.6.4；V25）。
     *
     * ## 为什么必须按 SDK 档分流
     *
     * 契约 §8.6.4 原文：「`secureState ∈ {clear, secure, unknown}`
     * （**API 30–33 一律 `unknown`**，除非用户手动标记）」。
     *
     * 而 display 级 `takeScreenshot` 在遇到 `FLAG_SECURE` 窗口时**不报错误**，
     * 它返回一张**成功但对应区域被抹黑**的帧（§8.6.3）。
     * 唯一的确定信号是 `ERROR_TAKE_SCREENSHOT_SECURE_WINDOW = 6`，
     * 而它**只可能来自 `takeScreenshotOfWindow`**（§8.6.2 表第 3 行）。
     *
     * 所以：
     * - API < 34：**恒 `unknown`**。黑帧有无数成因（深色主题、全屏视频、
     *   真的锁屏），拿它推 `clear` 或 `secure` 都是猜。
     * - API >= 34 且 display 帧可用：`clear`——系统没抹黑任何东西，
     *   这是**正向证据**，不是推断。
     * - API >= 34 且 display 帧全黑：**逐窗探测**。
     *   逐窗拿到错误码 6 → `secure`；逐窗也拿不到确定信号 → `unknown`。
     *
     * ## 本轮修复的缺陷
     *
     * 首版这里写的是 `if (hasUsablePixels) "clear" else "unknown"`，
     * **完全不分 SDK 档**：API 30–33 上也会记 `clear`，直接违反 §8.6.4。
     * 这条单测抓不到（单测只看 Dart 侧的 `FrameEvidence.fromCapture`，
     * 看不到 Kotlin 这里的赋值），只有读代码才能发现。
     */
    private fun resolveSecureState(displayUsable: Boolean): String {
        if (Build.VERSION.SDK_INT < SECURE_PER_WINDOW_MIN_SDK) {
            // API 30–33：没有确定信号。**不猜。**
            return "unknown"
        }
        if (displayUsable) return "clear"
        // 全黑：可能真的是 secure 窗口，也可能只是深色画面。
        // 只有逐窗探测能给出确定答案。
        return probeSecureByWindow() ?: "unknown"
    }

    /**
     * 逐窗探测 secure（只可能返回 `"secure"` 或 null=无法确定）。
     *
     * 做法：对当前 `getWindows()` 里的每个窗口调一次
     * `takeScreenshotOfWindow`，**只要有一个返回错误码 6**，就说明
     * 存在 `FLAG_SECURE` 窗口。
     *
     * ## 为什么这里是同步阻塞的短探测
     *
     * `takeScreenshotOfWindow` 是异步回调，但它在同一进程内通常几十毫秒内返回。
     * 用一个 `CountDownLatch` 等**一次**、带超时，超时就返回 null（= 不猜）。
     * 这不是「主线程阻塞」问题：调用点已经在 `captureExecutor` 的单线程里。
     */
    private fun probeSecureByWindow(): String? {
        if (Build.VERSION.SDK_INT < SECURE_PER_WINDOW_MIN_SDK) return null
        val windows = try {
            windows
        } catch (error: Throwable) {
            Log.w(TAG, "probeSecureByWindow windows() failed ex=${error.javaClass.simpleName}")
            return null
        }
        if (windows.isNullOrEmpty()) return null
        for (window in windows) {
            val windowId = window.id
            val latch = java.util.concurrent.CountDownLatch(1)
            val verdict = java.util.concurrent.atomic.AtomicReference<String?>(null)
            try {
                takeScreenshotOfWindow(
                    windowId,
                    probeExecutor,
                    object : TakeScreenshotCallback {
                        override fun onSuccess(screenshot: ScreenshotResult) {
                            // 拿到帧 = 这个窗口没开 FLAG_SECURE（系统没拒绝）。
                            // 立刻 close：不 close 会泄漏原生内存（§8.1.3 第 3 条）。
                            screenshot.hardwareBuffer.close()
                            verdict.compareAndSet(null, "clear")
                            latch.countDown()
                        }

                        override fun onFailure(errorCode: Int) {
                            verdict.compareAndSet(
                                null,
                                if (errorCode == ERROR_TAKE_SCREENSHOT_SECURE_WINDOW) {
                                    "secure"
                                } else {
                                    null
                                },
                            )
                            latch.countDown()
                        }
                    },
                )
                latch.await(PROBE_TIMEOUT_MS, java.util.concurrent.TimeUnit.MILLISECONDS)
            } catch (error: Throwable) {
                // 逐窗 API 不可用（部分 ROM 会抛）→ 不猜。
                Log.w(
                    TAG,
                    "takeScreenshotOfWindow failed ex=${error.javaClass.simpleName}",
                )
                return null
            }
            val result = verdict.get()
            if (result == "secure") return "secure"
            if (result == "clear") return "clear"
        }
        return null
    }

    /**
     * `ScreenshotResult.timestamp` 是 `SystemClock.uptimeMillis()`（不含深睡），
     * 需要换算成墙钟毫秒（§8.1.3 表）。
     */
    private fun uptimeToWallClock(uptimeMillis: Long): Long {
        val elapsedRealtime = android.os.SystemClock.elapsedRealtime()
        val wallClock = System.currentTimeMillis()
        return wallClock - (elapsedRealtime - uptimeMillis)
    }

    private fun describeErrorCode(code: Int): String = when (code) {
        ERROR_TAKE_SCREENSHOT_INTERNAL_ERROR -> "internal-error"
        ERROR_TAKE_SCREENSHOT_INTERVAL_TIME_SHORT -> "interval-time-short"
        ERROR_TAKE_SCREENSHOT_INVALID_DISPLAY -> "invalid-display"
        ERROR_TAKE_SCREENSHOT_INVALID_WINDOW -> "invalid-window"
        ERROR_TAKE_SCREENSHOT_SECURE_WINDOW -> "secure-window"
        ERROR_TAKE_SCREENSHOT_NO_ACCESSIBILITY_ACCESS -> "no-accessibility-access"
        else -> "unknown-$code"
    }

    private fun canTakeScreenshotFlag(): Boolean =
        (serviceInfo?.capabilities ?: 0) and AccessibilityServiceInfo.CAPABILITY_CAN_TAKE_SCREENSHOT != 0

    private fun canRetrieveWindowContentFlag(): Boolean =
        (serviceInfo?.capabilities ?: 0) and AccessibilityServiceInfo.CAPABILITY_CAN_RETRIEVE_WINDOW_CONTENT != 0

    companion object {
        private const val TAG = "PartnerObserve"

        /** 整屏截图的 display id（主显示）。 */
        private const val DISPLAY_ID_DEFAULT = android.view.Display.DEFAULT_DISPLAY

        /** 观察目标宽度（§8.3.5 的几何约束：2048 上限下每格 682）。 */
        private const val OBSERVE_TARGET_WIDTH = 720

        private const val JPEG_QUALITY = 80

        /** 单帧最多遍历的节点数（防止超大页面把一次采集拖成秒级）。 */
        private const val MAX_NODES_PER_FRAME = 2000

        /** 黑帧判定：任一分量高于此值即算「有可见亮度」。 */
        private const val BLACK_THRESHOLD = 12

        /** 可用像素占比（百分比）。 */
        private const val USABLE_PIXEL_PERCENT = 2

        /** 逐窗 secure 判定的最低 SDK（§8.6.2：只有 API 34+ 有确定信号）。 */
        private const val SECURE_PER_WINDOW_MIN_SDK = 34

        /** 逐窗探测超时（毫秒）。超时即「无法确定」，不猜。 */
        private const val PROBE_TIMEOUT_MS = 300L

        // ---- InputType 常量（§8.7.2）----
        private const val INPUT_TYPE_MASK_VARIATION = 0x00000ff0
        private const val INPUT_TYPE_TEXT_PASSWORD = 0x00000080

        /**
         * `TYPE_TEXT_VARIATION_VISIBLE_PASSWORD`（**明文**变体）。
         *
         * 无障碍节点里是明文、且没有圆点串——只信 `isPassword()` 会漏掉它。
         * 依据契约 §8.7.3 的「读到的一律按敏感处理」纳入命中集。
         */
        private const val INPUT_TYPE_TEXT_VISIBLE_PASSWORD = 0x00000090

        private const val INPUT_TYPE_TEXT_WEB_PASSWORD = 0x000000e0
        private const val INPUT_TYPE_NUMBER_PASSWORD = 0x00000010

        // ---- redactionFlags 位掩码（§8.7.4，与 Dart 侧 RedactionFlag 同值）----
        const val REDACT_IS_PASSWORD = 1
        const val REDACT_INPUT_TYPE_PASSWORD = 2
        const val REDACT_DATA_SENSITIVE = 4
        const val REDACT_USER_EXCLUDED = 8

        // ---- 错误码（§8.6.2、§8.1.3）----
        const val ERROR_INTERNAL = -1
        const val ERROR_NO_USABLE_PIXELS = -2

        /** 当前实例（服务是系统绑定的，同一时刻至多一个）。 */
        @Volatile
        var instance: PartnerAccessibilityService? = null
            private set

        internal fun setInstance(service: PartnerAccessibilityService?) {
            instance = service
        }
    }

    init {
        setInstance(this)
    }
}

/**
 * 采集能力的快照（Kotlin 侧的只读视图）。
 *
 * 与 Dart 侧 `CaptureCapability` 同义，但**不做跨语言枚举比对**的强约束：
 * 它只用于日志与上报，真正的判定在 Dart 侧。这条分工的理由是
 * 「一处判、多处报」，避免两侧各判一次而产生分歧。
 */
data class CaptureCapabilitySnapshot(
    val pixelChannel: String,
    val canReadNodeText: Boolean,
    val canReadForegroundPackage: Boolean,
    val secureJudgement: String,
    val sdkInt: Int,
) {
    companion object {
        fun unknown(): CaptureCapabilitySnapshot = CaptureCapabilitySnapshot(
            pixelChannel = "unsupported",
            canReadNodeText = false,
            canReadForegroundPackage = false,
            secureJudgement = "unknownOnly",
            sdkInt = 0,
        )

        fun resolve(
            sdkInt: Int,
            canTakeScreenshot: Boolean,
            canRetrieveWindowContent: Boolean,
        ): CaptureCapabilitySnapshot {
            val pixel = when {
                !canTakeScreenshot -> "unsupported"
                sdkInt < 30 -> "unsupported"
                sdkInt < 34 -> "displayScreenshot"
                else -> "windowScreenshot"
            }
            return CaptureCapabilitySnapshot(
                pixelChannel = pixel,
                canReadNodeText = canRetrieveWindowContent,
                // **恒为 true**：事件里的 packageName 不经过 PackageManager（§8.8.1）。
                canReadForegroundPackage = true,
                secureJudgement = if (sdkInt >= 34) "perWindow" else "unknownOnly",
                sdkInt = sdkInt,
            )
        }
    }
}
