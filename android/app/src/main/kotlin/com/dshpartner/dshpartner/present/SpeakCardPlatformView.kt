package com.dshpartner.dshpartner.present

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.Gravity
import android.view.View
import android.widget.FrameLayout
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import kotlin.math.ceil
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * 应用内态平台视图工厂（契约 08 §8.9.6 三宿主之一）。
 *
 * ## 只做三件事
 *
 * 1. 把 Flutter 传下来的说话内容翻成 [SpeakCardSpec]，交给三宿主共用的 [PartnerSpeakCardView]；
 * 2. 把卡片算出来的总宽 / 总高 / 命中区三矩形回报给 Dart 宿主（尺寸与命中测试的真源在原生）；
 * 3. 把卡片上的四种动作（找她 / 收起 / 按钮 / 展开）原样上抛。
 *
 * ## 为什么不在这里开窗口、不读 WindowManager
 *
 * 应用内态的载体是 Flutter 顶层根 Overlay 里的平台视图：位置在 Flutter 一侧，
 * 尺寸由本视图按内容算出后交回 Flutter 换成 SizedBox。一旦这里自己开窗口，
 * 后插入的弹层、底部弹层与输入法就再也不会自然地压在卡片之上。
 */
internal class SpeakCardPlatformViewFactory(
    private val messenger: BinaryMessenger,
) : PlatformViewFactory(StandardMessageCodec.INSTANCE) {

    override fun create(context: Context, viewId: Int, args: Any?): PlatformView =
        SpeakCardPlatformView(
            context = context,
            messenger = messenger,
            viewId = viewId,
            creationParams = args as? Map<*, *> ?: emptyMap<Any?, Any?>(),
        )
}

/**
 * 单块说话卡的应用内平台视图。
 *
 * 通道分两条：
 * - dshpartner/speak_card（引擎级，[SpeakCardPlatformView.register] 注册）：measure，
 *   在平台视图还没建出来时按纯几何先算出第一帧的总宽总高，避免先出现一帧错高再跳；
 * - dshpartner/speak_card_<viewId>（每块一张）：bind / relayout / applyTheme /
 *   startAutoHide / cancelAutoHide / release。
 */
internal class SpeakCardPlatformView(
    context: Context,
    messenger: BinaryMessenger,
    private val viewId: Int,
    private val creationParams: Map<*, *>,
) : PlatformView {

    private val mainHandler = Handler(Looper.getMainLooper())
    private var bound = false
    private val layoutKeys = setOf("screenWidthDp", "screenHeightDp", "availableHeightDp", "fontScale")

    private val root = FrameLayout(context).apply {
        clipChildren = false
        clipToPadding = false
    }

    private val card = PartnerSpeakCardView(
        context = context,
        onOpenPartner = { emit("onOpenPartner", null) },
        onDismiss = { reason -> emit("onDismiss", mapOf("reason" to reason)) },
        onAction = { action ->
            emit(
                "onAction",
                mapOf(
                    "id" to action.id,
                    "label" to action.label,
                    "kind" to action.kind,
                    "payload" to action.payloadJson,
                ),
            )
        },
    )

    private val channel = MethodChannel(messenger, CHANNEL_PREFIX + viewId).apply {
        setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "bind" -> result.success(bind(call.arguments as? Map<*, *> ?: emptyMap<Any?, Any?>()))
                    "relayout" -> {
                        relayout(call.arguments as? Map<*, *> ?: emptyMap<Any?, Any?>())
                        result.success(reportMap())
                    }
                    "applyTheme" -> {
                        card.applyTheme(stringMap(call.arguments))
                        result.success(null)
                    }
                    "startAutoHide" -> {
                        card.startAutoHide()
                        result.success(null)
                    }
                    "cancelAutoHide" -> {
                        card.cancelAutoHide()
                        result.success(null)
                    }
                    "release" -> {
                        releaseView()
                        result.success(null)
                    }
                    // 只读取证读数：卡片是否展开、是否已被触碰、正文滚动到哪。
                    // 走每块卡自己的既有通道，不新造第二条通道（契约 08 §8.9.6）。
                    "probe" -> result.success(probe())
                    else -> result.notImplemented()
                }
            } catch (error: Throwable) {
                Log.w(TAG, "channel " + call.method + " failed: " + error.javaClass.simpleName)
                result.error("speak_card_failed", call.method, null)
            }
        }
    }

    private val edgePetOwner = Any()
    private var edgePetReleased = false

    init {
        root.addView(
            card,
            FrameLayout.LayoutParams(
                FrameLayout.LayoutParams.WRAP_CONTENT,
                FrameLayout.LayoutParams.WRAP_CONTENT,
            ).apply { gravity = Gravity.TOP or Gravity.START },
        )
        SpeakCardPlatformViews.register(this)
        // 同屏只有一个伙伴：先收起贴边小宠，错开 120ms 再让卡片入场（契约 08 §8.9.6）。
        PartnerHostService.setEdgePetForSpeakCard(edgePetOwner, visible = false)
        mainHandler.postDelayed({
            try {
                if (!bound && !edgePetReleased) bind(creationParams)
            } catch (error: Throwable) {
                Log.w(TAG, "initial bind failed: " + error.javaClass.simpleName)
            }
        }, PET_YIELD_MS)
    }

    override fun getView(): View = root

    override fun dispose() {
        SpeakCardPlatformViews.unregister(this)
        channel.setMethodCallHandler(null)
        releaseView()
        mainHandler.removeCallbacksAndMessages(null)
        // 卡片退场后把小宠淡入恢复；窗口没起时这里是空转。
    }

    private fun releaseView() {
        if (edgePetReleased) return
        edgePetReleased = true
        PartnerHostService.setEdgePetForSpeakCard(edgePetOwner, visible = true)
        try {
            card.release()
        } catch (error: Throwable) {
            Log.w(TAG, "release failed: " + error.javaClass.simpleName)
        }
    }

    // ------------------------------------------------------------------
    // 绑定与回报
    // ------------------------------------------------------------------

    private fun bind(args: Map<*, *>): Map<String, Any?> {
        // Android 首帧回调和 Dart 承认的是同一份载荷；仅首次朗读、倒计时。
        if (bound && args["body"] == creationParams["body"] &&
            args.filterKeys { it !in layoutKeys } == creationParams.filterKeys { it !in layoutKeys }) {
            relayout(args)
            return reportMap()
        }
        val spec = specOf(args)
        val contentRows = (args["contentRows"] as? Number)?.toInt() ?: 0
        relayout(args)
        card.bind(spec, contentRows)
        bound = true
        card.startAutoHide()
        card.announceForAccessibilityIfNeeded()
        settle()
        return reportMap()
    }

    private fun relayout(args: Map<*, *>) {
        val widthDp = (args["screenWidthDp"] as? Number)?.toFloat() ?: return
        val heightDp = (args["screenHeightDp"] as? Number)?.toFloat() ?: return
        card.relayout(
            screenWidthDp = widthDp,
            screenHeightDp = heightDp,
            availableHeightDp = (args["availableHeightDp"] as? Number)?.toFloat() ?: heightDp,
        )
        settle()
    }

    /** 排完这一帧再把真实尺寸与命中区报上去（正文行数与名牌宽度都要等测量）。 */
    private fun settle() {
        card.requestLayout()
        mainHandler.post {
            try {
                val widthPx = card.windowWidthPx()
                val heightPx = card.windowHeightPx()
                root.layoutParams = (root.layoutParams as? FrameLayout.LayoutParams)
                    ?: FrameLayout.LayoutParams(widthPx, heightPx)
                card.layoutParams = (card.layoutParams ?: FrameLayout.LayoutParams(widthPx, heightPx)).apply {
                    width = widthPx
                    height = heightPx
                }
                card.requestLayout()
                emit("onMetrics", reportMap())
            } catch (error: Throwable) {
                Log.w(TAG, "settle failed: " + error.javaClass.simpleName)
            }
        }
    }

    /** 一次回报：窗口总宽高、卡片上沿偏移、命中区三矩形（像素，窗口坐标）。 */
    private fun reportMap(): Map<String, Any?> {
        val rects = card.hitRectsPx().map { rect ->
            mapOf(
                "left" to rect.left,
                "top" to rect.top,
                "right" to rect.right,
                "bottom" to rect.bottom,
            )
        }
        return mapOf(
            "widthPx" to card.windowWidthPx(),
            "heightPx" to card.windowHeightPx(),
            "cardTopOffsetPx" to card.cardTopOffsetPx(),
            "density" to root.resources.displayMetrics.density,
            "rects" to rects,
        )
    }

    /** 只读取证读数：展开态、触碰态、正文滚动状态（不改任何状态）。 */
    internal fun probe(): Map<String, Any?> = mapOf(
        "touched" to card.isTouched(),
        "dismissing" to card.isDismissing(),
        "scroll" to card.scrollProbe(),
        "metrics" to reportMap(),
    )

    private fun emit(method: String, args: Any?) {
        // 一律回主线程派发：触摸、计时、布局回调都可能不在主线程，
        // 而 MethodChannel 只允许在主线程上行（否则静默丢帧）。
        mainHandler.post {
            try {
                channel.invokeMethod(method, args)
            } catch (error: Throwable) {
                // 通道随引擎重建会静默失效，这里只记类型，不把异常文本写进日志。
                Log.w(TAG, "emit " + method + " failed: " + error.javaClass.simpleName)
            }
        }
    }

    // ------------------------------------------------------------------
    // 入参解析（Dart 传什么就照单全收，缺省项走视图自己的默认值）
    // ------------------------------------------------------------------

    private fun specOf(args: Map<*, *>): SpeakCardSpec {
        val actions = (args["actions"] as? List<*>).orEmpty().mapNotNull { raw ->
            val map = raw as? Map<*, *> ?: return@mapNotNull null
            val id = map["id"] as? String ?: return@mapNotNull null
            BubbleActionSpec(
                id = id,
                label = map["label"] as? String ?: "",
                kind = map["kind"] as? String ?: "",
                payloadJson = map["payload"] as? String ?: "",
            )
        }.filter { it.id.isNotBlank() && it.label.isNotBlank() && it.kind in SpeakCardActionRowBuilder.supported }
            .distinctBy { it.id }.take(SpeakCardTokens.MAX_ACTIONS)
        return SpeakCardSpec(
            host = SpeakCardHost.IN_APP,
            displayName = args["displayName"] as? String ?: "伙伴",
            eyebrow = (args["eyebrow"] as? String)?.takeIf { it.isNotBlank() }
                ?: "伙伴消息 · " + SpeakCardSchedule.clock(),
            body = args["body"] as? String ?: "",
            emotions = (args["emotions"] as? List<*>).orEmpty().mapNotNull { it as? String },
            actions = actions,
            themeColors = stringMap(args["themeColors"]),
            figureAnimPath = args["figureAnimPath"] as? String,
            figureStillPath = args["figureStillPath"] as? String,
            baselineY = (args["baselineY"] as? Number)?.toFloat(),
            hintText = args["hintText"] as? String,
            chipText = args["chipText"] as? String,
            fontScale = (args["fontScale"] as? Number)?.toFloat() ?: 1f,
        )
    }

    private fun stringMap(raw: Any?): Map<String, String> {
        val map = raw as? Map<*, *> ?: return emptyMap()
        val out = LinkedHashMap<String, String>(map.size)
        for ((key, value) in map) {
            val k = key as? String ?: continue
            val v = value as? String ?: continue
            out[k] = v
        }
        return out
    }

    companion object {
        private const val TAG = "SpeakCardPlatform"
        private const val CHANNEL_PREFIX = "dshpartner/speak_card_"

        /** 小宠先淡出、卡片再入场的错开时长（契约 08 §8.9.6 的 120ms）。 */
        private const val PET_YIELD_MS = 120L

        /** 引擎级通道（无 viewId）：只解答「按这套参数，卡片会有多大」。 */
        private const val HOST_CHANNEL = "dshpartner/speak_card"

        /** Dart 侧要用的通道名（与 CHANNEL_PREFIX / HOST_CHANNEL 同源，避免两边各写一份）。 */
        const val VIEW_TYPE = "dshpartner/speak_card_view"
        const val HOST_CHANNEL_NAME = HOST_CHANNEL
        const val VIEW_CHANNEL_PREFIX = CHANNEL_PREFIX

        /**
         * 注册平台视图工厂与引擎级 measure 通道。
         *
         * 唯一调用点是 PartnerEngineHolder.registerShellChannels——进程内创建并配置
         * FlutterEngine 只在那里发生，注册放到 Activity 里在 cached engine 模式下会整段消失。
         */
        fun register(messenger: BinaryMessenger) {
            SpeakCardPlatformViews.messenger = messenger
            MethodChannel(messenger, HOST_CHANNEL).setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "measure" -> result.success(measure(call.arguments as? Map<*, *> ?: emptyMap<Any?, Any?>()))
                        // 只读取证读数：在屏卡片的展开 / 触碰 / 滚动 + 贴边小宠是否已收起。
                        // 挂在同一条引擎级通道上，不新造通道（契约 08 §8.9.6）。
                        "state" -> result.success(state())
                        else -> result.notImplemented()
                    }
                } catch (error: Throwable) {
                    Log.w(TAG, "measure failed: " + error.javaClass.simpleName)
                    result.error("speak_card_measure_failed", null, null)
                }
            }
        }

        /**
         * 只读取证读数：在屏卡片的展开 / 触碰 / 滚动，加上贴边小宠是否已收起。
         *
         * 卡片不在屏时 onScreen 为 false，其余读数缺省——取证脚本据此区分
         * 「卡片没上屏」与「卡片上屏但没展开」，不许把两者混成一个 false。
         */
        private fun state(): Map<String, Any?> {
            val view = SpeakCardPlatformViews.current
            return mapOf(
                "onScreen" to (view != null),
                "card" to view?.probe(),
                "edgePet" to PartnerHostService.speakCardEdgePetState(),
            )
        }

        /**
         * 纯几何预算：平台视图还没建出来时，Dart 先用它给第一帧定死宽高。
         *
         * 与视图内用的是同一个 [SpeakCardGeometry.metrics]，所以不会出现先按估高画一帧再跳。
         */
        private fun measure(args: Map<*, *>): Map<String, Any?> {
            val density = (args["density"] as? Number)?.toFloat()?.takeIf { it > 0f } ?: 1f
            val screenWidthDp = (args["screenWidthDp"] as? Number)?.toFloat() ?: 360f
            val screenHeightDp = (args["screenHeightDp"] as? Number)?.toFloat() ?: 800f
            val body = args["body"] as? String ?: ""
            val chipText = args["chipText"] as? String
            val hintText = args["hintText"] as? String
            val metrics = SpeakCardGeometry.metrics(
                host = SpeakCardHost.IN_APP,
                screenWidthDp = screenWidthDp,
                screenHeightDp = screenHeightDp,
                hasChip = !chipText.isNullOrBlank(),
                hasHintRow = !hintText.isNullOrBlank(),
                actionCount = (args["actionCount"] as? Number)?.toInt() ?: 0,
                fontScale = 1f,
            )
            // 行数按字符数估：汉字算一个字宽，其余算 0.55 个字宽。只是近似——
            // 平台视图建好后由 bind 回报的真实尺寸替换，差值在第一帧内收敛。
            val charsPerLine = max(1f, metrics.bodyWidthDp / metrics.bodyTextSizeSp)
            val blocks = parseSpeakCardBlocks(body)
            var contentDp = 0f
            blocks.forEachIndexed { index, block ->
                if (index > 0) {
                    val aroundQuote = block.kind == SpeakCardBlockKind.QUOTE ||
                        blocks[index - 1].kind == SpeakCardBlockKind.QUOTE
                    contentDp += if (aroundQuote) {
                        SpeakCardTokens.QUOTE_GAP_DP
                    } else {
                        SpeakCardTokens.PARAGRAPH_GAP_DP
                    }
                }
                val width = block.text.sumOf { if (it.code > 0x2E7F) 1.0 else 0.55 }.toFloat()
                val lines = max(1, ceil(width / charsPerLine).toInt())
                contentDp += lines * metrics.bodyLineHeightDp
                if (block.kind == SpeakCardBlockKind.QUOTE) {
                    contentDp += SpeakCardTokens.QUOTE_PAD_Y_DP * 2
                }
            }
            if (blocks.isEmpty()) contentDp = metrics.bodyLineHeightDp
            val viewportDp = min(contentDp, metrics.maxRows * metrics.bodyLineHeightDp)
            val zoneDp = SpeakCardGeometry.figurePlacement(
                ink = SpeakCardFigureInk(1000, 3000, 0, 999, 0, 2999),
                box = metrics.figureBox,
                figureLeftDp = metrics.figureLeftDp,
                notchDepthDp = metrics.notchDepthDp,
                density = density,
            ).zoneDp
            val cardHeight = SpeakCardGeometry.cardHeightDp(metrics, metrics.notchDepthDp, viewportDp)
            return mapOf(
                "widthPx" to (metrics.cardWidthDp * density).roundToInt(),
                "heightPx" to (
                    (zoneDp + cardHeight + SpeakCardTokens.WINDOW_SHADOW_BOTTOM_DP) * density
                    ).roundToInt(),
                "cardTopOffsetPx" to (zoneDp * density).roundToInt(),
                "density" to density,
            )
        }
    }
}

/**
 * 引擎级 messenger 暂存（工厂实例由 Flutter 侧反射构造，拿不到外部注入的 messenger）。
 *
 * 同时登记「当前在屏的那块应用内说话卡」：应用内卡片挂在 Flutter 的 Overlay 里，
 * Dart 侧只握 OverlayEntry，展开态与滚动量全在原生视图里。取证需要读数入口，
 * 但**不新造通道**——读数仍走每块卡自己的 probe 方法。
 */
internal object SpeakCardPlatformViews {
    var messenger: BinaryMessenger? = null

    /** 当前在屏的应用内说话卡；null 表示没有卡片。 */
    var current: SpeakCardPlatformView? = null
        private set

    internal fun register(view: SpeakCardPlatformView) {
        current = view
    }

    internal fun unregister(view: SpeakCardPlatformView) {
        if (current === view) current = null
    }
}
