package com.dshpartner.dshpartner.present

import android.content.Intent
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.dshpartner.dshpartner.MainActivity
import com.dshpartner.dshpartner.PartnerQuickChatActivity
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * 呈现桥接（契约 `07` §7.2、§7.5.1；S1、S13）。
 *
 * **方向纪律**：Dart 下发快照 → Kotlin 应用 → 回报窗口事件。
 * Kotlin **不推导**任何状态（§7.5.1）。
 *
 * 通道名与 Dart 侧 `PresentBridgeProtocol.channel` 必须一致；
 * 方法名同理。协议版本不匹配时 **fail-closed**（拒绝应用）而不是尽力解读——
 * 后者会产生「部分字段生效」这种最难查的状态。
 */
class PresentBridge private constructor(private val messenger: BinaryMessenger) {

    private val mainHandler = Handler(Looper.getMainLooper())
    private var channel: MethodChannel? = null

    /** 最近一次**已应用**的快照（`pet_state` 的等价物，不是推导源）。 */
    var lastApplied: PresentSnapshot? = null
        private set

    private var lastAppliedGeneration: Int = -1

    fun attach() {
        val ch = MethodChannel(messenger, CHANNEL)
        ch.setMethodCallHandler { call, result -> handle(call, result) }
        channel = ch
    }

    private val readingOwner = Any()

    fun detach() {
        PartnerHostService.setEdgePetForSpeakCard(readingOwner, visible = true)
        channel?.setMethodCallHandler(null)
        channel = null
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        // 诊断：确认 Dart 侧的调用真的到了。首版这里没有任何日志，
        // 于是「协调器说已就绪」与「宠物不显示」之间的断层无从定位。
        Log.i(TAG, "channel call: ${call.method}")
        when (call.method) {
            APPLY_SNAPSHOT -> {
                val raw = call.argument<Map<String, Any?>>("payload")
                val parsed = parseSnapshot(raw)
                if (parsed == null) {
                    Log.w(
                        TAG,
                        "applySnapshot parse FAILED: protocolVersion=${raw?.get("protocolVersion")} " +
                            "hasSnapshot=${raw?.get("snapshot") != null} " +
                            "state=${(raw?.get("snapshot") as? Map<*, *>)?.get("state")} " +
                            "generation=${(raw?.get("snapshot") as? Map<*, *>)?.get("generation")} " +
                            "derivedAt=${(raw?.get("snapshot") as? Map<*, *>)?.get("derivedAt")}",
                    )
                    result.success(
                        mapOf(
                            "generation" to (raw?.get("snapshot")?.let {
                                (it as? Map<*, *>)?.get("generation")
                            } ?: -1),
                            "applied" to false,
                            "rejectedReason" to "invalid-payload",
                        ),
                    )
                    return
                }
                // **旧 generation 丢弃**（§7.5.2）。
                if (parsed.generation <= lastAppliedGeneration) {
                    result.success(
                        mapOf(
                            "generation" to parsed.generation,
                            "applied" to false,
                            "rejectedReason" to "stale-generation",
                        ),
                    )
                    return
                }
                val service = PartnerHostService.instance
                if (service == null) {
                    result.success(
                        mapOf(
                            "generation" to parsed.generation,
                            "applied" to false,
                            "rejectedReason" to "service-not-running",
                        ),
                    )
                    return
                }
                val applied = try {
                    service.applySnapshot(parsed)
                } catch (error: Throwable) {
                    Log.w(TAG, "applySnapshot failed: ${error.javaClass.simpleName}")
                    false
                }
                Log.i(
                    TAG,
                    "applySnapshot gen=${parsed.generation} state=${parsed.state.wire} " +
                        "slots=${parsed.slotAssetKeys.size} applied=$applied",
                )
                if (applied) {
                    lastApplied = parsed
                    lastAppliedGeneration = parsed.generation
                }
                result.success(
                    mapOf(
                        "generation" to parsed.generation,
                        "applied" to applied,
                        if (!applied) "rejectedReason" to "apply-failed" else "rejectedReason" to null,
                    ),
                )
            }

            SET_DESIRED_VISIBLE -> {
                val visible = call.argument<Boolean>("visible") ?: false
                PartnerHostService.instance?.setDesiredVisible(visible)
                result.success(null)
            }

            /**
             * 播放动作池里的一条动作（`03` §3.10.3a、`07` §7.5.7）。
             *
             * **Kotlin 只消费**：动作名到资源的映射在 Dart 侧唯一实现
             * （`lib/present/short_event_publisher.dart` 的映射表），这里不做语义解释。
             * 播完回到**当时**的槽（浮窗自己调 `applySlotImage`）。
             *
             * **浮窗实例取自 `PartnerOverlayWindow.current`**，它就是
             * `PartnerHostService` 持有的那一个（服务建窗时登记、销毁时注销）——
             * 不新开播放器、不新开窗口，也不产生第二条呈现写入路径。
             *
             * 服务没起来 / 动作名不认识时按忽略处理并回稳定码，**不抛**：
             * 短事件是表现层，缺一次演出不该升级成异常（§3.10.3a 第 2 条）。
             *
             * **`roundMs` 由 Dart 侧传**（SPEC 7.4.8 / 8.4 K4）：Kotlin 读不到
             * `ANMF`，一圈时长只能由 `WebpRound` 解析后送进来。载荷里没有这个键
             * （纯文本触达气泡等拿不到时长的调用方）就传 `null`——`playExtra`
             * 会**拒绝播放**，而不是猜一个毫秒数硬切（宁可不动）。
             */
            PLAY_EXTRA -> {
                val action = call.argument<String>("action") ?: ""
                // **区分「没给」与「给了 0」**：`call.argument` 对缺失键返回 null，
                // 对显式传的 0 返回 0。两者在 `playExtra` 里是同一处置（不播），
                // 但保留 null 让日志能说清是「Dart 没解析出时长」而不是「时长是 0」。
                val roundMs = call.argument<Int>("roundMs")
                // 批 PLAY-2：缺省 0 与批前行为一致（直接换图）。
                val fadeMs = call.argument<Int>("fadeMs") ?: 0
                val service = PartnerHostService.instance
                if (service == null) {
                    result.success(mapOf("ok" to false, "code" to "service-not-running"))
                } else {
                    val spec = service.latestSnapshot()?.extraAnimations?.get(action)
                    if (spec == null) {
                        Log.i(TAG, "playExtra unknown action=${action.ifEmpty { "<empty>" }}")
                        result.success(mapOf("ok" to false, "code" to "unknown-action"))
                    } else {
                        val window = PartnerOverlayWindow.current
                        if (window == null) {
                            // 窗口不在屏（完整对话页可见时 desired=false）：
                            // 短事件没有可演的载体，按忽略处理。
                            result.success(mapOf("ok" to false, "code" to "overlay-not-shown"))
                        } else {
                            result.success(mapOf("ok" to window.playExtra(action, spec, roundMs, fadeMs)))
                        }
                    }
                }
            }

            /**
             * 回到某槽的**循环动画**并停掉正在播的演出，**不排任何回槽定时器**
             * （批 IDLE-IMPL 第 4 步）。
             *
             * 载荷 `{"slot": <槽位 wire>, "path": <该槽动画路径?>, "stillPath": <静态帧路径?>}`。
             * `slot` 只用于日志与播放器键：槽位到资源的解析在 Dart 侧（§7.5.1），
             * Kotlin 不推导。`stillPath` 是动画播不出来时的降级挡位，可以为 null；
             * 两者都不行时窗口保持最后一帧（不算失败，仍回 ok=false）。
             *
             * 骨架照 [PLAY_EXTRA]：服务判空 → 浮窗判空 → 交给窗口；
             * 浮窗实例同样取 `PartnerOverlayWindow.current`——不新开窗口、
             * 不新开播放器，仍是同一条呈现写入路径。
             */
            SHOW_SLOT -> {
                val slot = call.argument<String>("slot") ?: ""
                // 两个路径都**可以为 null**（降级路径），所以不加 `?: ""`：
                // 空串与缺失在窗口侧同形，保留 null 能让日志说清是「没给」。
                val path = call.argument<String>("path")
                val stillPath = call.argument<String>("stillPath")
                val fadeMs = call.argument<Int>("fadeMs") ?: 0
                val service = PartnerHostService.instance
                if (service == null) {
                    result.success(mapOf("ok" to false, "code" to "service-not-running"))
                } else {
                    val window = PartnerOverlayWindow.current
                    if (window == null) {
                        // 窗口不在屏（完整对话页可见时 desired=false）：
                        // 槽动画没有载体，按忽略处理并回稳定码。
                        result.success(mapOf("ok" to false, "code" to "overlay-not-shown"))
                    } else {
                        result.success(mapOf("ok" to window.showSlot(slot, path, stillPath, fadeMs)))
                    }
                }
            }

            /**
             * Dart 请求展开轻量对话（[07] §7.3.2）。
             *
             * 形态是 overlay 窗口（2026-11-11 用户裁定，推翻 2026-11-02 的
             * Activity 方案），由 [PartnerHostService.expandComposer] 负责建窗。
             * **回执必须说真话**：窗口被系统拒绝时回 expanded=false + 原因，
             * 不能让上层以为已经展开。
             */
            CLOSE_QUICK_CHAT -> {
                PartnerHostService.instance?.resetComposerExpanded()
                PartnerQuickChatActivity.dismissActive()
                result.success(null)
            }

            EXPAND_QUICK_CHAT_TO_FULL -> {
                val draft = call.argument<String>("draft") ?: ""
                PartnerHostService.instance?.resetComposerExpanded()
                val launchContext: android.content.Context? =
                    PartnerHostService.instance ?: PartnerQuickChatActivity.activeActivity()
                PartnerQuickChatActivity.dismissActive()
                if (launchContext == null) {
                    result.success(null)
                    return
                }
                val launch = Intent(launchContext, MainActivity::class.java).apply {
                    addFlags(
                        Intent.FLAG_ACTIVITY_NEW_TASK or
                            Intent.FLAG_ACTIVITY_SINGLE_TOP or
                            Intent.FLAG_ACTIVITY_REORDER_TO_FRONT,
                    )
                    if (draft.isNotEmpty()) {
                        putExtra("draft", draft)
                    }
                }
                try {
                    launchContext.startActivity(launch)
                } catch (error: Throwable) {
                    Log.w(TAG, "expandQuickChatToFull failed: ${error.javaClass.simpleName}")
                }
                result.success(null)
            }

            REQUEST_EXPAND_LIGHTWEIGHT -> {
                val service = PartnerHostService.instance
                if (service == null) {
                    result.success(mapOf("expanded" to false, "reason" to "service-not-running"))
                } else {
                    service.expandComposer()
                    result.success(mapOf("expanded" to service.isComposerExpanded))
                }
            }

            /** 收起轻量对话。 */
            REQUEST_COLLAPSE_LIGHTWEIGHT -> {
                val service = PartnerHostService.instance
                if (service == null) {
                    result.success(mapOf("collapsed" to false, "reason" to "service-not-running"))
                } else {
                    service.collapseComposer()
                    result.success(mapOf("collapsed" to !service.isComposerExpanded))
                }
            }

            /** 往桌面小宠悬浮气泡追加一条伙伴提示（V1.6-W1 路线 B 保留桌宠＋气泡）。 */
            APPEND_PARTNER_BUBBLE -> {
                val text = call.argument<String>("text") ?: ""
                val emotions = call.argument<List<String>>("emotions") ?: emptyList()
                if (text.isEmpty()) {
                    result.success(mapOf("ok" to false, "code" to "empty-text"))
                } else {
                    val shownOnOverlay = PartnerHostService.showOverlayBubble(text, emotions)
                    result.success(
                        if (shownOnOverlay) {
                            mapOf("ok" to true, "surface" to "overlay")
                        } else {
                            mapOf("ok" to false, "code" to "no-surface")
                        },
                    )
                }
            }

            SHOW_ENHANCED_BUBBLE -> {
                val bubbleId = call.argument<String>("bubbleId") ?: ""
                val text = call.argument<String>("text") ?: ""
                val emotions = call.argument<List<String>>("emotions") ?: emptyList()
                val rawActions = call.argument<List<*>>("actions") ?: emptyList<Any?>()
                val actions = rawActions.mapNotNull { item ->
                    val map = item as? Map<*, *> ?: return@mapNotNull null
                    val id = map["id"]?.toString()?.trim().orEmpty()
                    val label = map["label"]?.toString()?.trim().orEmpty()
                    val kind = map["kind"]?.toString()?.trim().orEmpty()
                    if (label.isEmpty() || kind !in SpeakCardActionRowBuilder.supported) return@mapNotNull null
                    val payloadObj = map["payload"] as? Map<*, *>
                    val payloadJson = if (payloadObj != null && payloadObj.isNotEmpty()) {
                        org.json.JSONObject().apply {
                            for ((k, v) in payloadObj) {
                                val ks = k?.toString()?.trim().orEmpty()
                                if (ks.isNotEmpty() && v != null) put(ks, v.toString())
                            }
                        }.toString()
                    } else {
                        ""
                    }
                    BubbleActionSpec(
                        id = id.ifEmpty { kind },
                        label = label,
                        kind = kind,
                        payloadJson = payloadJson,
                    )
                }.distinctBy { it.id }.take(SpeakCardTokens.MAX_ACTIONS)
                val durationMs = (call.argument<Number>("durationMs"))?.toLong()
                val important = call.argument<Boolean>("important") == true
                val taskId = call.argument<String>("taskId")
                val occurrenceId = call.argument<String>("occurrenceId")
                if (text.isBlank()) {
                    result.success(mapOf("ok" to false, "code" to "empty-text"))
                } else {
                    val shown = try {
                        PartnerHostService.showEnhancedBubble(
                            bubbleId = bubbleId,
                            text = text,
                            emotions = emotions,
                            category = call.argument<String>("category"),
                            schedule = SpeakCardSchedule.fromMap(call.argument<Map<*, *>>("schedule")),
                            actions = actions,
                            durationMs = durationMs,
                            important = important,
                            taskId = taskId,
                            occurrenceId = occurrenceId,
                        )
                    } catch (_: SpeakCardOverlayHost.Busy) { null }
                    result.success(when (shown) {
                        true -> mapOf("ok" to true, "surface" to "overlay")
                        null -> mapOf("ok" to false, "code" to "reminder-occupied")
                        false -> mapOf("ok" to false, "code" to "no-surface")
                    })
                }
            }

            SET_READING_SURFACE -> {
                // 阅读页只临时遮让，不写陪伴模式；说话卡仍有独立的遮挡持有者。
                PartnerHostService.setEdgePetForSpeakCard(readingOwner, visible = call.arguments != true)
                result.success(null)
            }

            DISMISS_OVERLAY_BUBBLE -> {
                PartnerHostService.hideOverlayBubble()
                result.success(null)
            }

            SET_OVERLAY_DOCK_FOR_TEST -> {
                val side = Dock.Side.fromWire(call.argument<String>("side")) ?: Dock.Side.LEFT
                val yFraction =
                    (call.argument<Number>("yFraction"))?.toFloat() ?: OverlayDock.DEFAULT_Y_FRACTION
                val tucked = call.argument<Boolean>("tucked") == true
                val applied = PartnerHostService.setOverlayDockForTest(side, yFraction, tucked)
                result.success(mapOf("ok" to applied))
            }

            COMPOSER_STREAM_DELTA -> {
                result.success(mapOf("ok" to false, "code" to "no-surface"))
            }

            COMPOSER_STREAM_FINISH -> {
                result.success(mapOf("ok" to false, "code" to "no-surface"))
            }

            RESTORE_COMPOSER_MESSAGES -> {
                val raw = call.argument<List<*>>("messages")
                if (raw == null) {
                    result.success(mapOf("ok" to false, "code" to "bad-payload"))
                } else {
                    result.success(mapOf("ok" to false, "code" to "no-surface"))
                }
            }

            REPLACE_COMPOSER_USER_ECHO -> {
                val rawText = call.argument<String>("raw")
                val text = call.argument<String>("text")
                val emotions = call.argument<List<String>>("emotions")
                if (rawText == null || text == null || emotions == null) {
                    result.success(mapOf("ok" to false, "code" to "bad-payload"))
                } else {
                    result.success(mapOf("ok" to false))
                }
            }

            SET_COMPOSER_BUSY -> {
                result.success(null)
            }

            /**
             * 触达通知（`07` §7.9、§7.13；S16）。
             *
             * ## 为什么这条分支此前不存在（2026-11-08）
             *
             * 修前 Dart 侧 `OutreachPortImpl.sendNotification` **硬编码返回**
             * `no-notification-channel`，注释写「本轮无 Kotlin 方法可用」。
             * 那句话当时是真的，但它描述的是**缺口**而不是结论：
             * `PartnerNotificationCenter` 的 `outreachNotification` /
             * `postOutreach` / `ensureOutreachChannel` 全都已实现，
             * 缺的只是这一条 `when` 分支。
             *
             * 设备实测后果：触达生产端跑通（`outreach` 表出现 `pending` 行），
             * 投递端每轮 `delivered=false reason=no-notification-channel`，
             * **通知面在生产里一次都没出现过**。
             *
             * ## 双发闸门在这里不判
             *
             * 「该不该发」归 `OutreachArbiter`（Dart 侧唯一判据处）。
             * Kotlin 只做「构造 + 投递」，不自己判一次——两套抑制判定必分叉。
             * `shouldPostOutreach` 保留给需要自检的调用方（如唤醒卡路径）。
             */
            POST_OUTREACH -> {
                val itemId = call.argument<String>("itemId").orEmpty()
                val title = call.argument<String>("title").orEmpty()
                val body = call.argument<String>("body").orEmpty()
                if (itemId.isBlank()) {
                    result.success(mapOf("ok" to false, "code" to "empty-item-id"))
                    return
                }
                val ctx = PartnerHostService.appContext
                if (ctx == null) {
                    // **必须如实回报**：没有应用级 Context 时通知发不出去，
                    // 假装成功会让 `outreach_effects` 记下「已投递」而屏上空白
                    // （同一形态在 `appendPartnerBubble` 上踩过）。
                    result.success(mapOf("ok" to false, "code" to "no-context"))
                    return
                }
                try {
                    val notification = PartnerNotificationCenter.outreachNotification(
                        ctx,
                        title,
                        body,
                        itemId,
                        "outreach-notification",
                    )
                    val posted = PartnerNotificationCenter.postOutreach(ctx, itemId, notification)
                    result.success(if (posted) mapOf("ok" to true)
                        else mapOf("ok" to false, "code" to "notification-denied"))
                } catch (error: SecurityException) {
                    // 通知权限未授予 → **如实回报**，不假装成功（§7.8.9）。
                    Log.w(TAG, "postOutreach denied: ${error.javaClass.simpleName}")
                    result.success(mapOf("ok" to false, "code" to "notification-denied"))
                } catch (error: Exception) {
                    Log.w(TAG, "postOutreach failed: ${error.javaClass.simpleName}")
                    result.success(mapOf("ok" to false, "code" to "post-failed"))
                }
            }

            /** 撤回某条 item 的触达通知（用户 dismiss 后必须撤掉屏上那张）。 */
            CANCEL_OUTREACH -> {
                val itemId = call.argument<String>("itemId").orEmpty()
                val ctx = PartnerHostService.appContext
                if (itemId.isNotBlank() && ctx != null) {
                    PartnerNotificationCenter.cancelOutreach(ctx, itemId)
                }
                result.success(null)
            }

            /**
             * 第 4 个成员：简短确认摘要（`07` §7.4.1）。
             *
             * 修前 `PartnerComposer` 的类注释写着「4. 简短确认摘要（由 Dart 生成）」
             * 但**代码里一条都没有**——六成员里五个有实现、这一个纯声明。
             */
            SHOW_CONFIRM_SUMMARY -> {
                result.success(null)
            }

            /** 隐藏确认摘要。 */
            HIDE_CONFIRM_SUMMARY -> {
                result.success(null)
            }

            /**
             * 查询系统勿扰模式（`08` §8.10.2 闸门 2 第二个来源）。
             *
             * ## 为什么这条分支此前不存在
             *
             * 契约 §8.10.2 的免打扰闸门写着「用户设置的免打扰时段、系统勿扰模式」，
             * 但没写这两个事实由谁提供。实际状态是两边都没接：
             * `getCurrentInterruptionFilter` 在 Kotlin 侧**全仓零命中**
             * （只在两处 Dart 注释里被提到），于是 Dart 侧
             * `OutreachDispatcher.runOnce(isDoNotDisturb:)` 的实参恒 `false`，
             * 闸门恒假——用户开了系统勿扰照样被弹。
             *
             * ## 只读，不判
             *
             * 本分支只把系统状态翻成 wire 值上行。**抑制判据唯一落在
             * `OutreachArbiter.suppressFor`**（Dart 侧），Kotlin 不自己判一次——
             * 两套抑制判定必分叉（与 `POST_OUTREACH` 同一条纪律）。
             *
             * ## 拿不到时返回 `unknown`，**不是** `all`
             *
             * 契约纪律 2：读不到时必须如实降级为「未知」而不是「未启用」。
             * `all` 的语义是「确认未开勿扰」，返回它等于静默放行。
             * 三种失败都折成 `unknown`：没有 Context、取不到 NotificationManager、
             * 读调用抛异常（无 DND 访问权时 `SecurityException`）。
             *
             * **不做权限申请**：`ACCESS_NOTIFICATION_POLICY` 的授予路径是
             * 「设置 → 勿扰权限」的系统页，属于用户显式动作，不在投递链路上弹。
             * 未授予时如实回 `unknown`，由 Dart 侧保守处理（宁可不发）。
             */
            QUERY_DO_NOT_DISTURB -> {
                val ctx = PartnerHostService.appContext
                if (ctx == null) {
                    Log.i(TAG, "queryDoNotDisturb unknown: no-context")
                    result.success(DND_UNKNOWN)
                    return
                }
                val manager = ctx.getSystemService(
                    android.content.Context.NOTIFICATION_SERVICE,
                ) as? android.app.NotificationManager
                if (manager == null) {
                    Log.i(TAG, "queryDoNotDisturb unknown: no-notification-manager")
                    result.success(DND_UNKNOWN)
                    return
                }
                val wire = try {
                    when (manager.currentInterruptionFilter) {
                        android.app.NotificationManager.INTERRUPTION_FILTER_ALL -> DND_ALL
                        android.app.NotificationManager.INTERRUPTION_FILTER_PRIORITY -> DND_PRIORITY
                        android.app.NotificationManager.INTERRUPTION_FILTER_NONE -> DND_NONE
                        android.app.NotificationManager.INTERRUPTION_FILTER_ALARMS -> DND_ALARMS
                        // **`INTERRUPTION_FILTER_UNKNOWN`（=0）落在这一支**：
                        // AOSP 在无 policy access 时**不抛异常**，而是返回 0
                        // （四个已知常量是 1/2/3/4）。它必须变成 `unknown`，
                        // 不能变成 `all`——后者会让 Dart 侧静默放行。
                        // 未来新增档位同样落这里（不猜）。
                        else -> DND_UNKNOWN
                    }
                } catch (error: Throwable) {
                    // 无 DND 访问权时抛 SecurityException（部分 ROM 也抛别的）。
                    // **只记异常类型**（`09` 证据纪律）。
                    Log.w(TAG, "queryDoNotDisturb unknown: ${error.javaClass.simpleName}")
                    DND_UNKNOWN
                }
                // **只记 wire 值，不记任何用户数据**（本查询没有用户数据）。
                Log.i(TAG, "queryDoNotDisturb -> $wire")
                result.success(wire)
            }

            else -> result.notImplemented()
        }
    }

    // ---------------------------------------------------------------------------
    // Kotlin → Dart
    // ---------------------------------------------------------------------------

    fun onWindowEvent(kind: String, visible: Boolean) {
        mainHandler.post {
            channel?.invokeMethod(
                ON_WINDOW_EVENT,
                mapOf(
                    "kind" to kind,
                    "at" to nowIso8601(),
                    "visible" to visible,
                    "surface" to "overlay",
                ),
            )
        }
    }

    fun onOverlayTapped() {
        mainHandler.post {
            channel?.invokeMethod(ON_OVERLAY_TAPPED, mapOf("at" to nowIso8601()))
        }
    }

    fun onOverlayLongPressed() {
        mainHandler.post {
            channel?.invokeMethod(ON_OVERLAY_LONG_PRESSED, mapOf("at" to nowIso8601()))
        }
    }

    /** 轻量层展开完成（H1 就绪信号）。 */
    fun onComposerExpanded() {
        mainHandler.post {
            channel?.invokeMethod(
                ON_COMPOSER_EXPANDED,
                mapOf("at" to nowIso8601(), "surface" to "lightweight"),
            )
        }
    }

    /** 草稿变化（返回键退出时落库，§7.3.5：草稿随输入变化持久化）。 */
    fun onComposerDraftChanged(draft: String) {
        mainHandler.post {
            channel?.invokeMethod(
                ON_COMPOSER_DRAFT_CHANGED,
                mapOf("draft" to draft, "at" to nowIso8601()),
            )
        }
    }

    /**
     * 导航请求被系统拒绝（§7.3.6 分支 1）。
     *
     * **必须如实记录，不假装已展开。** 日志出现这条就意味着应该有一条
     * 可行动回落通知跟着出现——那是 Dart 侧的责任（它知道该说什么）。
     */
    fun onNavigationRejected(reason: String) {
        mainHandler.post {
            channel?.invokeMethod(
                ON_NAV_REQUEST_REJECTED,
                mapOf("reason" to reason, "at" to nowIso8601()),
            )
        }
    }

    /**
     * 锁屏卡的用户动作（§7.8.6）。
     *
     * **只发 action_request，Kotlin 不直写任务表**——完成/延后必须由 Dart 走
     * `06` 章写链或伙伴域状态写入。这条是 `grep -rn "task" android/...` 判据的
     * 语义来源：Kotlin 侧只允许出现常量与 Intent extra key，不得出现 DAO。
     *
     * [action] 取值：`reply_text` / `complete` / `snooze` / `dismiss` /
     * `expand_full` / `open_pending`。
     */
    fun onWakeActionRequest(occurrenceId: String, action: String, payload: String) {
        mainHandler.post {
            channel?.invokeMethod(
                ON_WAKE_ACTION_REQUEST,
                mapOf(
                    "occurrenceId" to occurrenceId,
                    "action" to action,
                    "payload" to payload,
                    "at" to nowIso8601(),
                ),
            )
        }
    }

    /** 只有排程器成功写入物理闹钟和账本后才收起。标题沿用同一份脱敏快照。 */
    internal fun requestSnooze(occurrenceId: String, safeTitle: String, previewTier: String?, done: (Boolean) -> Unit) {
        mainHandler.post {
            val ipc = channel ?: return@post done(false)
            try {
                ipc.invokeMethod(ON_WAKE_ACTION_REQUEST, mapOf(
                    "occurrenceId" to occurrenceId,
                    "action" to "snooze",
                    "payload" to "10",
                    "previewTitle" to safeTitle,
                    "privacyTier" to previewTier,
                    "at" to nowIso8601(),
                ), object : MethodChannel.Result {
                    override fun success(result: Any?) = done(result == true)
                    override fun error(code: String, message: String?, details: Any?) = done(false)
                    override fun notImplemented() = done(false)
                })
            } catch (_: Exception) {
                done(false)
            }
        }
    }

    /** 轻量层收起。 */
    fun onComposerClosed() {
        mainHandler.post {
            channel?.invokeMethod(
                ON_COMPOSER_CLOSED,
                mapOf("at" to nowIso8601(), "surface" to "lightweight"),
            )
        }
    }

    /** 通知 Dart 打开路线 B 统一快聊界面（external=true 跨应用透明宿主；false=应用内磨砂浮层）。 */
    fun notifyOpenQuickChat(external: Boolean) {
        mainHandler.post {
            channel?.invokeMethod(
                ON_OPEN_QUICK_CHAT,
                mapOf("external" to external, "at" to nowIso8601()),
            )
        }
    }

    /** 通知 Dart 原生外部快聊宿主已销毁/退出。 */
    fun notifyQuickChatClosed() {
        PartnerHostService.instance?.resetComposerExpanded()
        mainHandler.post {
            channel?.invokeMethod(
                ON_QUICK_CHAT_CLOSED,
                mapOf("at" to nowIso8601()),
            )
        }
    }

    /** 通知 Dart 原生悬浮增强气泡发生交互（按钮点击 / 点击正文 / 滑动或超时关闭）。 */
    fun onBubbleInteraction(
        bubbleId: String,
        event: String,
        actionId: String? = null,
        actionKind: String? = null,
        payload: Map<String, String> = emptyMap(),
        bubbleText: String = "",
        external: Boolean = false,
    ) {
        val args = LinkedHashMap<String, Any?>().apply {
            put("bubbleId", bubbleId)
            put("event", event)
            put("at", nowIso8601())
            if (!actionId.isNullOrBlank()) put("actionId", actionId)
            if (!actionKind.isNullOrBlank()) put("actionKind", actionKind)
            if (payload.isNotEmpty()) put("payload", payload)
            if (bubbleText.isNotEmpty()) put("bubbleText", bubbleText)
            put("external", external)
        }
        mainHandler.post {
            channel?.invokeMethod(ON_BUBBLE_INTERACTION, args)
        }
    }

    /** 用户提交了一条文本（§7.3.3：Kotlin 只持有输入框字符串，不保存正文）。 */
    fun onComposerSubmit(text: String) {
        mainHandler.post {
            channel?.invokeMethod(
                ON_COMPOSER_SUBMIT,
                mapOf(
                    "text" to text,
                    "at" to nowIso8601(),
                ),
            )
        }
    }

    /**
     * 用户请求展开完整对话（§7.3.4）。
     *
     * [draft] 是当前草稿——**必须携带**，否则「展开」会丢用户已输入的内容。
     * 是否真的能展开由 Dart 决定（后台启动被系统拒绝时走 §7.3.6 分支 1）。
     */
    fun onRequestExpandFull(draft: String) {
        mainHandler.post {
            channel?.invokeMethod(
                ON_REQUEST_EXPAND_FULL,
                mapOf(
                    "draft" to draft,
                    "at" to nowIso8601(),
                ),
            )
        }
    }

    fun onOverlayMoved(x: Int, y: Int) {
        mainHandler.post {
            channel?.invokeMethod(
                ON_OVERLAY_MOVED,
                mapOf("at" to nowIso8601(), "x" to x, "y" to y),
            )
        }
    }

    // ---------------------------------------------------------------------------
    // 解析
    // ---------------------------------------------------------------------------

    private fun parseSnapshot(raw: Map<String, Any?>?): PresentSnapshot? =
        decodePresentSnapshot(raw, PROTOCOL_VERSION)

    private fun nowIso8601(): String =
        java.time.Instant.now().toString()

    companion object {
        private const val TAG = "PresentBridge"

        const val CHANNEL = "dshpartner/present"
        const val PROTOCOL_VERSION = 1

        const val APPLY_SNAPSHOT = "applySnapshot"
        const val SET_DESIRED_VISIBLE = "setDesiredVisible"

        /** 播放动作池里的一条动作（`03` §3.10.3a；与 Dart 侧 `playExtra` 同名）。 */
        const val PLAY_EXTRA = "playExtra"

        /**
         * 回到某槽的循环动画且**不排回槽定时器**（批 IDLE-IMPL 第 4 步；
         * 与 Dart 侧 `showSlot` 同名）。
         */
        const val SHOW_SLOT = "showSlot"
        const val REQUEST_EXPAND_LIGHTWEIGHT = "expandLightweight"
        const val REQUEST_COLLAPSE_LIGHTWEIGHT = "collapseLightweight"
        const val APPEND_PARTNER_BUBBLE = "appendPartnerBubble"
        const val SHOW_ENHANCED_BUBBLE = "showEnhancedBubble"
        const val DISMISS_OVERLAY_BUBBLE = "dismissOverlayBubble"
        const val SET_READING_SURFACE = "setReadingSurface"
        const val SET_OVERLAY_DOCK_FOR_TEST = "setOverlayDockForTest"

        /**
         * 流式增量的一帧（与 Dart 侧 `composerStreamDelta` 同名，契约 `08` §8.13a）。
         *
         * 参数 `text` 是**到目前为止的全量前缀**（不是增量片段），`emotions` 是有序路径表。
         * 只作用于轻量对话窗口：终态仍由 [APPEND_PARTNER_BUBBLE] 整条上屏，
         * 增量只是过程中的可视化，不是最终真源。
         */
        const val COMPOSER_STREAM_DELTA = "composerStreamDelta"

        /** 流式结束（把末行定格成终态文本；与 Dart 侧 `composerStreamFinish` 同名）。 */
        const val COMPOSER_STREAM_FINISH = "composerStreamFinish"

        /**
         * 整体替换轻量层消息区（契约 `04` §4.7.9 判据①）。
         *
         * 与 [APPEND_PARTNER_BUBBLE] 的区别是**语义而非方向**：那条追加一条，
         * 这条先清空再按顺序重放整段历史，所以重复下发同一份是幂等的。
         */
        const val RESTORE_COMPOSER_MESSAGES = "restoreComposerMessages"

        /** 原位替换用户刚提交的那条气泡（Dart 吸收标记后回灌占位符正文）。 */
        const val REPLACE_COMPOSER_USER_ECHO = "replaceComposerUserEcho"

        const val SET_COMPOSER_BUSY = "setComposerBusy"

        /** 触达通知投递（`07` §7.9；与 Dart 侧 `postOutreach` 同名）。 */
        const val POST_OUTREACH = "postOutreach"

        /** 撤回某条 item 的触达通知（与 Dart 侧 `cancelOutreach` 同名）。 */
        const val CANCEL_OUTREACH = "cancelOutreach"

        /** 第 4 个成员：简短确认摘要（`07` §7.4.1）。 */
        const val SHOW_CONFIRM_SUMMARY = "showConfirmSummary"

        /** 隐藏确认摘要。 */
        const val HIDE_CONFIRM_SUMMARY = "hideConfirmSummary"

        /**
         * 查询系统勿扰模式（`08` §8.10.2；与 Dart 侧 `queryDoNotDisturb` 同名）。
         *
         * 返回值是 [DND_ALL] / [DND_PRIORITY] / [DND_NONE] / [DND_ALARMS] /
         * [DND_UNKNOWN] 五值之一。**拿不到时回 [DND_UNKNOWN]，绝不回 [DND_ALL]**：
         * 后者的语义是「确认未开勿扰」，回它等于让 Dart 侧的免打扰闸门静默放行。
         */
        const val QUERY_DO_NOT_DISTURB = "queryDoNotDisturb"

        /** `INTERRUPTION_FILTER_ALL`：未开勿扰（全部放行）。 */
        const val DND_ALL = "all"

        /** `INTERRUPTION_FILTER_PRIORITY`：仅优先联系人/闹钟放行。 */
        const val DND_PRIORITY = "priority"

        /** `INTERRUPTION_FILTER_NONE`：全部静音。 */
        const val DND_NONE = "none"

        /** `INTERRUPTION_FILTER_ALARMS`：仅闹钟放行。 */
        const val DND_ALARMS = "alarms"

        /** 读不到（无 Context / 无 NotificationManager / 无 DND 访问权 / 未知常量）。 */
        const val DND_UNKNOWN = "unknown"

        const val ON_WINDOW_EVENT = "onWindowEvent"
        const val ON_SNAPSHOT_APPLIED = "onSnapshotApplied"
        const val ON_COMPOSER_SUBMIT = "onComposerSubmit"
        const val ON_REQUEST_EXPAND_FULL = "onRequestExpandFull"
        const val ON_OVERLAY_TAPPED = "onOverlayTapped"
        const val ON_OVERLAY_LONG_PRESSED = "onOverlayLongPressed"
        const val ON_OVERLAY_MOVED = "onOverlayMoved"
        const val ON_COMPOSER_EXPANDED = "onComposerExpanded"
        const val ON_COMPOSER_CLOSED = "onComposerClosed"
        const val ON_COMPOSER_DRAFT_CHANGED = "onComposerDraftChanged"
        const val ON_NAV_REQUEST_REJECTED = "onNavRequestRejected"
        const val ON_WAKE_ACTION_REQUEST = "onWakeActionRequest"
        const val ON_OPEN_QUICK_CHAT = "onOpenQuickChat"
        const val ON_QUICK_CHAT_CLOSED = "onQuickChatClosed"
        const val ON_BUBBLE_INTERACTION = "onBubbleInteraction"
        const val CLOSE_QUICK_CHAT = "closeQuickChat"
        const val EXPAND_QUICK_CHAT_TO_FULL = "expandQuickChatToFull"

        @Volatile
        var shared: PresentBridge? = null
            private set

        fun register(messenger: BinaryMessenger) {
            val bridge = PresentBridge(messenger)
            bridge.attach()
            shared = bridge
        }

        fun unregister() {
            shared?.detach()
            shared = null
        }
    }
}
