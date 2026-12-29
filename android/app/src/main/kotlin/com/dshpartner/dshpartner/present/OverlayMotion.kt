package com.dshpartner.dshpartner.present

import kotlin.math.ceil
import kotlin.math.exp
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.min

/**
 * 浮窗拖拽 / 吸附 / 抛掷的**纯数学层**（SPEC §6.1.1、§6.1.4、§6.3.1、§6.3.3）。
 *
 * ## 为什么必须与 Android 无关
 *
 * 这一层是「宠物在哪」的全部算术：定边、夹取、手势速度、单步积分。
 * 它没有 `View`、没有 `Choreographer`、没有 `Context`——因此 JVM 单测能逐条断言
 * （`OverlayMotionTest`），而 `Choreographer` 驱动、窗口写入留在
 * [PartnerOverlayWindow]。SPEC §4.3.3 末尾那条纪律（「单测能验的只验纯逻辑，
 * 不假装能验设备」）在这里同样适用。
 *
 * ## 单位
 *
 * 全部物理量用 **dp / dp·s⁻¹ / dp·s²**（SPEC §6.3.1 首句）。调用方负责把像素
 * 换算成 dp 再进来；`PartnerOverlayWindow` 是唯一调用方。
 *
 * 基准值（`DSH Pet` 桌面 1920×1080 调出来的那组）在 [ThrowReference]，
 * 本文件只写公式。判据 B16 因此成立：本文件里没有任何「当速度/加速度直接使用」
 * 的裸常数，只有 `基准 × (可用区 / 基准区)`。
 */
object OverlayMotion {

    // -----------------------------------------------------------------------
    // 时间类常量（SPEC §6.3.1 表：时间类量原样保留，不按可用区换算）
    // -----------------------------------------------------------------------

    /** 采样窗口：只用手势最后 150ms 的轨迹定速。 */
    const val SAMPLE_WINDOW_MS = 150L

    /** 采样保留：轨迹只留最近 200ms（比窗口多 50ms，留出「停顿判柔放」的判据余地）。 */
    const val SAMPLE_KEEP_MS = 200L

    /** 停顿判柔放：最后采样距今超过 150ms 就不抛。 */
    const val REST_PAUSE_MS = 150L

    /** 最小跨度：窗口内首末采样相距不足 20ms 无法定方向。 */
    const val MIN_SPAN_MS = 20L

    /** 分段 dt 下限：比它更密的采样向前合并（高回报率屏幕的抖动会被放大成假速度）。 */
    const val MIN_DT_MS = 8L

    /** 最大单步：防后台恢复后的巨帧跳变（SPEC §6.3.3）。 */
    const val DT_MAX_S = 0.05f

    /**
     * 细分位移：一步走超过它就要拆（**8dp**，SPEC §6.3.1 表「细分位移 8 px → 改用 dp」）。
     *
     * 常量名沿用 SPEC 的 `SUBDIV_PX_DP`（px 是历史命名，单位已改 dp），
     * 这样跨文档检索对得上。
     */
    const val SUBDIV_PX_DP = 8f

    /** 细分步数上限：防止极端速度下一帧算上万步。 */
    const val SUBDIV_MAX = 64

    /** 峰值权重：`(1-w)·端点均值 + w·峰值`。 */
    const val PEAK_WEIGHT = 0.5f

    /** 加速度增益上限：仍在加速的甩动最多放大 60%。 */
    const val ACCEL_GAIN_MAX = 0.6f

    /**
     * 恢复系数 `e`：**强制 0**（SPEC §6.3.1 末两行、§6.3.3「不弹跳」）。
     *
     * 保留字段而不删，是为了让「接触即终止」有可读的语义：`e = 0` 读作「落座」，
     * 不是「忘了写反弹」。硬编码 0 也让「误开反弹」这件事在代码里没有开关可拨。
     */
    const val RESTITUTION = 0f

    /** 地面摩擦：SPEC 规定不用（接触即终止），恒 0。 */
    const val FRICTION = 0f

    /** 飞行超时：4s 到点强制转吸附（SPEC §6.3.4 第 3 条，防浮点病态）。 */
    const val FLIGHT_DEADLINE_MS = 4000L

    /** 吸附时长（SPEC §6.1.4：260ms，与距离无关）。 */
    const val SNAP_DURATION_MS = 260L

    /** 吸附曲线控制点 `Cubic(0.2, 0, 0, 1)`（SPEC §6.1.4）。 */
    const val SNAP_CURVE_X1 = 0.2f
    const val SNAP_CURVE_Y1 = 0f
    const val SNAP_CURVE_X2 = 0f
    const val SNAP_CURVE_Y2 = 1f

    /**
     * 「几乎零位移」容差（dp）。
     *
     * 2dp/150ms ≈ 13dp/s，远低于 `vDead`（411dp 屏上 107dp/s），所以它只用来
     * 短路「手指完全没动的抖动」，**不参与抛掷阈值**——阈值只有一个来源（vDead）。
     */
    const val MIN_TRAVEL_DP = 2f

    /** 吸附时长（毫秒）。SPEC §6.1.4 的令牌值。 */
    fun snapDurationMs(): Long = SNAP_DURATION_MS

    /**
     * 吸附曲线控制点。
     *
     * **不在这里造 `PathInterpolator`**：那是 `android.view.animation` 的类，
     * 一旦在本文件出现，本文件就不再是「JVM 可测的纯数学层」。
     * 构造插值器的责任在 [PartnerOverlayWindow.newSnapInterpolator]。
     */
    fun snapCurveControlPoints(): FloatArray = floatArrayOf(
        SNAP_CURVE_X1,
        SNAP_CURVE_Y1,
        SNAP_CURVE_X2,
        SNAP_CURVE_Y2,
    )

    // -----------------------------------------------------------------------
    // 物理常量：全部是「可用区的函数」（SPEC §6.3.1 换算规则）
    // -----------------------------------------------------------------------

    /** 重力 `g`：× (可用区高 / 1080)。411×800dp 上约 1037 dp/s²。 */
    fun gravity(usableHeight: Float): Float =
        ThrowReference.GRAVITY * (usableHeight / ThrowReference.BASIS_HEIGHT)

    /** 速度上限 `vCap`：× (可用区宽 / 1920)。411dp 上约 771 dp/s。 */
    fun vCap(usableWidth: Float): Float =
        ThrowReference.V_CAP * (usableWidth / ThrowReference.BASIS_WIDTH)

    /** 死区 `vDead`：× (可用区宽 / 1920)。411dp 上约 107 dp/s。 */
    fun vDead(usableWidth: Float): Float =
        ThrowReference.V_DEAD * (usableWidth / ThrowReference.BASIS_WIDTH)

    /** 静止判定 `vRest`：× (可用区宽 / 1920)。411dp 上约 9 dp/s。 */
    fun vRest(usableWidth: Float): Float =
        ThrowReference.V_REST * (usableWidth / ThrowReference.BASIS_WIDTH)

    /** 甩动定边阈值：× (可用区宽 / 1920)。411dp 上约 257 dp/s。 */
    fun flingThreshold(usableWidth: Float): Float =
        ThrowReference.FLING * (usableWidth / ThrowReference.BASIS_WIDTH)

    /** 加速度增益参考：× (可用区高 / 1080)。411×800dp 上约 5926 dp/s²。 */
    fun accelRef(usableHeight: Float): Float =
        ThrowReference.ACCEL_REF * (usableHeight / ThrowReference.BASIS_HEIGHT)

    // -----------------------------------------------------------------------
    // 手势采样与初速（SPEC §6.3.2）
    // -----------------------------------------------------------------------

    /** 一帧采样：时刻（毫秒）+ 手指位置（dp）。 */
    data class Sample(val tMs: Long, val x: Float, val y: Float)

    /** 抛掷初速向量（dp/s）。 */
    data class ThrowVector(val vx: Float, val vy: Float) {
        val speed: Float get() = hypot(vx, vy)
    }

    /**
     * 软钳速 `vCap·(1 - e^(-s/vCap))`（SPEC §6.3.2「限速」行）。
     *
     * 为什么不是硬截断：硬截断让「很用力」和「极其用力」变成同一个速度，
     * 用户甩两次发现没区别。软钳速**严格单调**且渐近不超过 `vCap`，
     * 既保住了可区分性，也保住了上限。
     */
    fun clampSpeed(rawSpeed: Float, cap: Float): Float {
        if (cap <= 0f) return 0f
        if (rawSpeed <= 0f) return 0f
        return cap * (1f - exp(-rawSpeed / cap))
    }

    /**
     * 松手初速：**不做「抛不抛」的决定，只给向量**；`null` 表示「温柔放下」。
     *
     * 五条温柔放下判据（SPEC §6.3.2 第 2 行，逐条对应）：
     * 1. 轨迹空；
     * 2. 最后采样距今 > [REST_PAUSE_MS]（停住再松手 = 放下，不是抛）；
     * 3. 窗口内（最近 [SAMPLE_WINDOW_MS]）不足 2 个点；
     * 4. 窗口内首末跨度 < [MIN_SPAN_MS]；
     * 5. 窗口内位移 < [MIN_TRAVEL_DP]（几乎零位移）。
     *
     * 大小 = `((1-0.5)·端点均值 + 0.5·峰值) × (1 + min(max(accel,0)/accelRef, 1)·0.6)`：
     * - **端点均值抗抖**：单帧抖动在首末两点之间被平均掉；
     * - **峰值补偿**：快甩时位移集中在末段一小截，纯端点法会低估初速；
     * - **加速增益**：仍在加速的甩动按末段/首段斜率差放大，最多 60%。
     *
     * @param W 可用区宽（dp，已扣系统栏与挖孔）
     * @param H 可用区高（dp）；只用于 [accelRef] 的分母，不参与方向
     */
    fun throwVelocity(
        trail: List<Sample>,
        nowMs: Long,
        W: Float,
        H: Float,
    ): ThrowVector? {
        if (trail.isEmpty()) return null

        val lastSample = trail.last()
        // 2. 停顿判柔放：手停住了就不再是抛。
        if (nowMs - lastSample.tMs > REST_PAUSE_MS) return null

        val windowStart = nowMs - SAMPLE_WINDOW_MS
        val window = trail.filter { it.tMs in windowStart..nowMs }
        // 3. 窗口内点太少：定不出方向。
        if (window.size < 2) return null

        val first = window.first()
        val last = window.last()
        val spanMs = last.tMs - first.tMs
        // 4. 跨度太短：两个点几乎同一时刻，方向全是噪声。
        if (spanMs < MIN_SPAN_MS) return null

        val dx = last.x - first.x
        val dy = last.y - first.y
        val travel = hypot(dx, dy)
        // 5. 几乎零位移。
        if (travel < MIN_TRAVEL_DP) return null

        val spanSec = spanMs / 1000f
        val endpointSpeed = travel / spanSec

        // 分段（dt < MIN_DT_MS 的段向前合并，避免高回报率屏幕把抖动放大成速度）。
        val segments = ArrayList<SegmentSpeed>(4)
        var anchorIndex = 0
        for (i in 1 until window.size) {
            val dt = window[i].tMs - window[anchorIndex].tMs
            if (dt < MIN_DT_MS && i != window.size - 1) continue
            if (dt <= 0L) continue
            val dist = hypot(window[i].x - window[anchorIndex].x, window[i].y - window[anchorIndex].y)
            segments.add(SegmentSpeed(dist / (dt / 1000f)))
            anchorIndex = i
        }
        val peakSpeed = segments.maxOfOrNull { it.speed } ?: endpointSpeed

        // 加速度：末段相对首段的斜率差 / 耗时。只有一段时视作 0（无证据表明还在加速）。
        val accel = if (segments.size >= 2) {
            (segments.last().speed - segments.first().speed) / spanSec
        } else {
            0f
        }
        val gain = min(max(accel, 0f) / accelRef(H).coerceAtLeast(1e-3f), 1f) * ACCEL_GAIN_MAX

        val rawSpeed = ((1f - PEAK_WEIGHT) * endpointSpeed + PEAK_WEIGHT * peakSpeed) * (1f + gain)
        val capped = clampSpeed(rawSpeed, vCap(W))

        // 死区：**过钳速之后**再判，否则「软钳速压到死区以下」这种情形会被漏掉。
        if (capped < vDead(W)) return null

        return ThrowVector(
            vx = (dx / travel) * capped,
            vy = (dy / travel) * capped,
        )
    }

    private data class SegmentSpeed(val speed: Float)

    // -----------------------------------------------------------------------
    // 单步积分（SPEC §6.3.3）
    // -----------------------------------------------------------------------

    /**
     * 一步积分的输出。
     *
     * [contacts] 为真表示**本步内接触了边界**，此时速度已清 0、位置已钳到边界，
     * 调用方必须立刻结束飞行并转吸附（`e = 0`，不弹跳）。
     * [substeps] 是本步实际执行的细分数，只供测试断言「细分真的发生了」——
     * 它是可观测的中间量，不是状态。
     */
    data class Step(
        val x: Float,
        val y: Float,
        val vx: Float,
        val vy: Float,
        val contacts: Boolean,
        val substeps: Int,
    )

    /**
     * 单步积分：`dt = clamp(dt, 0, dtMax)` → `vy += g·dt` → `x += vx·dt` → `y += vy·dt`。
     *
     * **细分**：`travel = |v|·dt`，`n = ceil(travel / 8dp)`，上限 64。
     * 不细分时一帧可能跨过整条边，宠物会穿墙或跳过吸附判定——
     * 而 `dtMax` 只防大步，防不了「一步 3000dp」。
     *
     * **接触即停**（`e = 0`）：位置钳到边界、`vx = vy = 0`、当步结束。
     * 没有「反弹后继续飞」的分支——那段代码不存在，也就不会有人误开。
     *
     * @param H 显示区高（含系统栏）；可用高度由 `H - top - bottom` 得出，
     *   重力按它换算（SPEC §6.3.1 的 `× (H/1080)` 就是按可用高）。
     */
    fun integrate(
        pos: PixelPosition,
        vel: ThrowVector,
        dtRaw: Float,
        W: Float,
        H: Float,
        w: Float,
        h: Float,
        top: Float,
        bottom: Float,
    ): Step {
        val dt = dtRaw.coerceIn(0f, DT_MAX_S)
        if (dt <= 0f) return Step(pos.x, pos.y, vel.vx, vel.vy, contacts = false, substeps = 0)

        val g = gravity(H - top - bottom)
        val travel = hypot(vel.vx, vel.vy) * dt
        val steps = ceil(travel / SUBDIV_PX_DP).toInt().coerceIn(1, SUBDIV_MAX)
        val subDt = dt / steps

        val minX = 0f
        val maxX = max(minX, W - w)
        val minY = top
        val maxY = max(minY, H - bottom - h)

        var x = pos.x
        var y = pos.y
        var vx = vel.vx
        var vy = vel.vy
        var executed = 0

        for (i in 1..steps) {
            vy += g * subDt
            x += vx * subDt
            y += vy * subDt
            executed++

            var hit = false
            if (x < minX) {
                x = minX
                hit = true
            } else if (x > maxX) {
                x = maxX
                hit = true
            }
            if (y < minY) {
                y = minY
                hit = true
            } else if (y > maxY) {
                y = maxY
                hit = true
            }
            if (hit) {
                // e = 0：接触即终止，速度清 0，当步结束。
                vx = 0f
                vy = 0f
                return Step(x, y, vx, vy, contacts = true, substeps = executed)
            }
        }

        return Step(x, y, vx, vy, contacts = false, substeps = executed)
    }
}
