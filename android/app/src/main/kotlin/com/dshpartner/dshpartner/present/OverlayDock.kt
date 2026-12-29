package com.dshpartner.dshpartner.present

import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

/**
 * 贴边位置：**(哪一边, 纵向比例)**。SPEC §6.1.3、§6.1.7、§6.2。
 *
 * ## 为什么存比例不存像素
 *
 * 像素坐标在旋转、换屏、分屏、密度变化后可能落到屏外；比例永远合法。
 * `DSH Go` 的 `Dock(side, yFraction)`（`EdgeSnap.kt`）就是为这件事设计的，
 * 本实现照抄该形态（只借形态，不建依赖）。
 *
 * [yFraction] 的 0 对应可用区**上沿**（`y = top`），1 对应**下沿**
 * （`y = H - bottom - h`）。取值域被夹在 `[0, 1]`。
 */
data class Dock(
    val side: Side,
    val yFraction: Float,
    val tucked: Boolean = false,
) {

    /** 贴哪一边。`wire` 是持久化用的稳定字符串（`left` / `right`）。 */
    enum class Side(val wire: String) {
        LEFT("left"),
        RIGHT("right"),
        ;

        companion object {
            fun fromWire(raw: String?): Side? = entries.firstOrNull { it.wire == raw }
        }
    }

    /** 夹到合法域：**读取路径也要夹**，因为持久化里可能有旧版本写入的越界值。 */
    fun normalized(): Dock = Dock(side, yFraction.coerceIn(0f, 1f), tucked)
}

/** 像素坐标（浮点版，避免为了一个点引入 `android.graphics.PointF`）。 */
data class PixelPosition(val x: Float, val y: Float)

/**
 * 贴边计算（SPEC §6.1.3、§6.1.5、§6.2）。
 *
 * **单位无关**：调用方传什么单位，返回什么单位。`PartnerOverlayWindow` 用**像素**调用
 * （`WindowManager.LayoutParams.x/y` 是像素）；单测用 dp 或任意单位都成立。
 *
 * 符号沿用 SPEC §6.1.3：
 * - `W/H` = 显示区宽高；`w/h` = 宠物窗口宽高；
 * - `minX = 0`、`maxX = W - w`、`minY = top`、`maxY = H - bottom - h`；
 * - `top/bottom` = 状态栏 / 导航栏高度。
 *
 * > **与 SPEC 措辞的一处偏差（已记账）**：SPEC 写「`W/H` = 可用区宽高（已扣系统栏）」，
 * > 但同一条公式又写 `maxY = H - bottom - h`。两者不能同时成立——若 `H` 已经扣过系统栏，
 * > 再减 `bottom` 就多扣一次。本实现按**公式**来：`W/H` 取显示区全尺寸，
 * > `top/bottom` 单独扣。这样 `y ∈ [top, H-bottom-h]` 才是字面意思的安全区。
 */
object OverlayDock {

    /** 首次启动的纵向比例：上部四分之一处（等价于旧实现的 `y = 200px` 量级）。 */
    const val DEFAULT_Y_FRACTION = 0.25f

    /**
     * 松手定边：**速度优先、中心兜底**（SPEC §6.1.3）。
     *
     * 1. `|vx| >= flingThreshold` → 按 `vx` 符号定边（甩动优先，哪怕人在另一半边）；
     * 2. 否则按**宠物中心** `centerX = x + w/2` 与 `W/2` 比。
     *
     * **中心判据必须用中心，不能用左上角**：贴边时窗口一半在屏内、一半贴边，
     * 用左上角会把「右边贴边的宠物」判成偏左，于是它永远回不到右边。
     *
     * @param x 窗口左上角 x（与 `vx` 同一单位）
     * @param vx 松手时的水平速度（单位/秒），正值向右
     * @param flingThreshold 甩动定边阈值（单位/秒），由 [OverlayMotion.flingThreshold] 给出
     */
    fun dockFor(
        x: Float,
        y: Float,
        vx: Float,
        W: Float,
        H: Float,
        h: Float,
        w: Float,
        top: Float,
        bottom: Float,
        flingThreshold: Float,
        left: Float = 0f,
        right: Float = 0f,
    ): Dock {
        val side = if (abs(vx) >= flingThreshold) {
            if (vx < 0f) Dock.Side.LEFT else Dock.Side.RIGHT
        } else {
            val centerX = x + w / 2f
            if (centerX < (left + W - right) / 2f) Dock.Side.LEFT else Dock.Side.RIGHT
        }
        return Dock(side, fractionOf(y, H, h, top, bottom))
    }

    /**
     * 反解成像素/单位坐标：吸附与「旋转后重贴」都用这一条（SPEC §6.2）。
     *
     * **唯一来源**：吸附的目标位置只从 `(side, yFraction)` 算，不在动画中改 dock。
     * 两个写入源必然分叉。
     */
    fun position(
        dock: Dock,
        W: Float,
        H: Float,
        h: Float,
        w: Float,
        top: Float,
        bottom: Float,
        left: Float = 0f,
        right: Float = 0f,
    ): PixelPosition {
        val d = dock.normalized()
        val minX = left.coerceIn(0f, W.coerceAtLeast(0f))
        val maxX = max(minX, W - right.coerceAtLeast(0f) - w)
        val x = if (d.side == Dock.Side.LEFT) minX else maxX
        val minY = top
        val maxY = max(minY, H - bottom - h)
        val y = minY + d.yFraction * (maxY - minY)
        return PixelPosition(x, y.coerceIn(minY, maxY))
    }

    /**
     * 拖拽中的夹取（SPEC §6.1.5）：`x ∈ [0, W-w]`，`y ∈ [top, H-bottom-h]`。
     *
     * **左边界是 0，不是 `top`**：水平方向不留边距（允许拖到贴边），
     * 垂直方向留系统栏安全区。这两个方向的口径不同，抄错一行就会让宠物
     * 永远差一个状态栏宽度贴不到边。
     */
    fun clampDrag(
        x: Float,
        y: Float,
        W: Float,
        H: Float,
        h: Float,
        w: Float,
        top: Float,
        bottom: Float,
        left: Float = 0f,
        right: Float = 0f,
    ): PixelPosition {
        val minX = left.coerceIn(0f, W.coerceAtLeast(0f))
        val maxX = max(minX, W - right.coerceAtLeast(0f) - w)
        val minY = top
        val maxY = max(minY, H - bottom - h)
        return PixelPosition(
            x.coerceIn(minX, maxX),
            y.coerceIn(minY, maxY),
        )
    }

    /** `(y, 几何) → yFraction`；`maxY <= minY`（可用区比窗口还矮）时退 0.5，不除零。 */
    fun fractionOf(y: Float, H: Float, h: Float, top: Float, bottom: Float): Float {
        val minY = top
        val maxY = H - bottom - h
        if (maxY <= minY) return 0.5f
        return ((y - minY) / (maxY - minY)).coerceIn(0f, 1f)
    }

    /**
     * 横屏 / 竖屏统一后的安全 insets（计划 §5.2）。
     *
     * 横屏时物理导航栏贴屏幕左右，不能再从上下方向重复扣一次导航高度；
     * 竖屏且 App 在前台时才补应用自己的底栏高度（MainActivity::isForeground）。
     */
    data class InsetsPx(val top: Int, val bottom: Int)

    /** 宽大于高即横屏；相等按竖屏处理，避免奇异比例下抖动。 */
    fun isLandscape(widthPx: Int, heightPx: Int): Boolean = widthPx > heightPx

    /**
     * 与 [position] 完全同一口径的水平贴边：左贴 0、右贴 `max(0, W - w)`。
     *
     * 收起态、气泡卡、长按菜单都调这里，杜绝各自写一份 `W - w` 造成横屏偏一截。
     */
    fun horizontalPosition(
        side: Dock.Side, screenWidthPx: Int, visibleWidthPx: Int,
        leftInsetPx: Int = 0, rightInsetPx: Int = 0,
    ): Int {
        val left = leftInsetPx.coerceIn(0, screenWidthPx.coerceAtLeast(0))
        val maxX = max(left, screenWidthPx - rightInsetPx.coerceAtLeast(0) - visibleWidthPx)
        return if (side == Dock.Side.LEFT) left else maxX
    }

    /** 竖屏前台补 APP_NAV_BAR_DP；横屏或后台只返回系统栏原始值。 */
    fun resolveInsets(
        isLandscape: Boolean,
        appInForeground: Boolean,
        systemBarTopPx: Int,
        systemBarBottomPx: Int,
        density: Float,
        appNavBarDp: Int = 56,
    ): InsetsPx {
        if (isLandscape || !appInForeground) {
            return InsetsPx(systemBarTopPx, systemBarBottomPx)
        }
        val extra = kotlin.math.round(density * appNavBarDp).toInt()
        return InsetsPx(systemBarTopPx, systemBarBottomPx + extra)
    }
}
