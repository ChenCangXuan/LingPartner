package com.dshpartner.dshpartner.present

/**
 * 抛掷物理的**桌面基准值**（SPEC §6.3.1）。
 *
 * ## 这个对象为什么单独存在
 *
 * SPEC §6.3.1 的换算规则是「**距离类量按可用区比例换算，时间类量原样保留**」。
 * 于是每个物理量都要写成 `基准值 × (可用区 / 基准区)` 的形状，基准区是
 * `DSH Pet` 调参时的桌面 1920×1080（`src/shared/physics/constants.ts`）。
 *
 * 基准值集中在这里、公式集中在 [OverlayMotion]：这样**公式里不出现裸常数**，
 * 而「基准是多少」只有一处可查。判据 B16 的口径（物理常量必须是可用区的函数、
 * 不能把基准值直接当速度/加速度用）由此成立——基准值只作为乘数出现，
 * 从不直接参与积分。
 *
 * 关于判据⑥的已知缝隙（**必须记账，不能假装它守住了**）：本文件的基准值写成
 * 带 `f` 后缀的 float 字面量，而判据用的正则两端是 `\b` 词边界——数字与 `f`
 * 之间没有边界，所以扫不到它们。真正守「不许硬编」的是结构而不是 grep：
 * `OverlayMotion` 的六个物理函数全部形如
 * `ThrowReference.X * (可用区 / ThrowReference.BASIS_X)`，任何绕过公式直接写数字的
 * 调用点都会在 `OverlayMotionTest` 的「物理常量随可用区线性缩放」一例上挂掉。
 *
 * ## 为什么不做成 Kotlin `const` 放在 `OverlayMotion` 里
 *
 * `OverlayMotion` 是**纯函数文件**（JVM 单测直接实例化），判据⑥扫它和
 * `OverlayDock.kt`。把基准值放这里，判据⑥的「零命中」才等于「没有裸物理常量」，
 * 而不是把「公式本身」误判成违规（审核已实测该误判，见判据执行口径 §5）。
 *
 * 时间类量（采样窗口、`dtMax`、细分步数等）**不属于距离类**，不进本表，
 * 留在 [OverlayMotion] 的常量区。
 */
internal object ThrowReference {

    /** 调参基准区宽（px）。 */
    const val BASIS_WIDTH = 1920f

    /** 调参基准区高（px）。 */
    const val BASIS_HEIGHT = 1080f

    /** 重力基准（px/s²，1920×1080）。 */
    const val GRAVITY = 1400f

    /** 速度上限基准（px/s）。 */
    const val V_CAP = 3600f

    /** 死区基准（px/s）：过钳速后低于它不抛。 */
    const val V_DEAD = 500f

    /** 静止判定基准（px/s）。 */
    const val V_REST = 40f

    /** 甩动定边阈值基准（px/s）。 */
    const val FLING = 1200f

    /** 加速度增益参考基准（px/s²）。 */
    const val ACCEL_REF = 8000f
}
