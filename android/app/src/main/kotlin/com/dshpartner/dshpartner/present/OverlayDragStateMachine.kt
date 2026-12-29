package com.dshpartner.dshpartner.present

/**
 * 浮窗的四状态闭集（SPEC §6.4）。
 *
 * ## 为什么是枚举，不是多个 bool
 *
 * 旧实现只有一个 `dragging: Boolean`。「吸附进行中」「飞行中」「静止」三种情况
 * 它在类型上无法区分，于是每个新需求都要加一个 `isSnapping` / `isFlying`，
 * 而两个 bool 一共四种组合、只有三种合法——**非法组合在类型上存在**，
 * 只能靠「记得别同时置真」的约定来避免。约定不是判据，早晚会破。
 *
 * 枚举把「任一时刻只有一个状态」变成**类型事实**（SPEC §6.4 不变量 1）：
 * 没有第二个字段可以与之矛盾，也就不存在「两个驱动源同时改位置」
 * （不变量 3）——位置写入者是「当前状态」这个单值决定的。
 */
enum class OverlayState {
    /** 静止：唯一可以写持久化的状态。 */
    REST,

    /** 拖拽：手指按住并已超过 touchSlop，位置跟手。 */
    DRAG,

    /** 吸附：260ms 插值到 `(side, yFraction)` 反解出的位置。 */
    SNAP,

    /** 抛掷：每帧 `Choreographer` 一步积分。 */
    THROW,
}

/**
 * 状态机输入事件。
 *
 * 事件粒度刻意与 SPEC §6.4 表格的「事件」列一一对应，**不做合并**：
 * - `UP` 携带松手速度，因为表格第 5、6 行的分叉判据是 `abs(v) < vDead`；
 *   把速度判据留在外部会让「什么时候算抛」变成第二个决策点。
 * - `DRAG_BEGAN` 而不是 `MOVE`，因为「超过 slop」是进入拖拽的唯一判据
 *   （SPEC §6.1.2：位移阈值是唯一判据，不是按住时长）。
 */
sealed class OverlayEvent {

    /** 手指按下（`ACTION_DOWN`）。 */
    object DOWN : OverlayEvent()

    /** 位移首次超过 `touchSlop`。 */
    object DRAG_BEGAN : OverlayEvent()

    /** 拖拽中的移动（`ACTION_MOVE`）。 */
    object MOVE : OverlayEvent()

    /** 拖拽中松手，携带松手时的速度（单位/秒，已由 [OverlayMotion.throwVelocity] 算出）。 */
    data class UP(val speed: Float) : OverlayEvent()

    /** 系统取消（`ACTION_CANCEL`）。 */
    object CANCEL : OverlayEvent()

    /** 长按超时。 */
    object LONG_PRESS : OverlayEvent()

    /** 吸附动画自然结束。 */
    object SNAP_FINISHED : OverlayEvent()

    /** 抛掷的每一帧。 */
    object THROW_FRAME : OverlayEvent()

    /** 抛掷终止（接触边界 / 静止 / 4s 超时）。 */
    object THROW_ENDED : OverlayEvent()
}

/**
 * 迁移结果。
 *
 * [writesPersistence] 是 SPEC §6.4 不变量 2 的可判定形式：
 * **只有进入 `REST` 的那一条边**（`SNAP → REST`）为真。窗口据此决定是否
 * `saveDock(...)`，而不是在别的分支里「顺手也存一下」——那种写法会让
 * 「只有 rest 写盘」从一条纪律退化成一句注释。
 */
data class OverlayTransition(
    val from: OverlayState,
    val to: OverlayState,
    val writesPersistence: Boolean,
)

/**
 * 四状态闭集 + 迁移表（SPEC §6.4）。
 *
 * ## 迁移表逐行（12 行，代码与 SPEC 表格一一对应）
 *
 * | # | 当前 | 事件 | 下一 | 副作用（由窗口执行） |
 * |---|---|---|---|---|
 * | 1 | REST | DRAG_BEGAN | DRAG | 记 `startPos`；取消长按计时 |
 * | 2 | REST | UP（未超 slop 的松手，即点击） | REST | 打开轻量对话 |
 * | 3 | REST | LONG_PRESS | REST | 弹运行状态菜单 |
 * | 4 | DRAG | MOVE | DRAG | `pos = startPos + Δ`，夹在屏内 |
 * | 5 | DRAG | UP，`abs(v) < vDead` | SNAP | `dockFor(...)` → 260ms |
 * | 6 | DRAG | UP，`abs(v) >= vDead` | THROW | 按 §6.3.2 起速 |
 * | 7 | DRAG | CANCEL | SNAP | 按当前位置吸附 |
 * | 8 | SNAP | SNAP_FINISHED | REST | **写 `(side, yFraction)`** |
 * | 9 | SNAP | DOWN | DRAG | `cancel()` 动画，从当前像素起算 |
 * | 10 | THROW | THROW_FRAME | THROW | 积分一步 |
 * | 11 | THROW | THROW_ENDED | SNAP | `e = 0`，钳位，清速度 |
 * | 12 | THROW | DOWN | DRAG | `v = 0`，取消帧回调 |
 *
 * > **与 SPEC 措辞的一处偏差（已记账）**：SPEC §6.4 正文说不变量 4 是
 * > 「单测逐行覆盖上表 **11 行**」，但上表实际是 **12 行**。本实现按**表格**做
 * > 12 行全覆盖（12 ⊃ 11），并在 `OverlayDragStateMachineTest` 里逐行断言。
 *
 * ## 表格外的一条自环
 *
 * `REST + DOWN → REST`：`ACTION_DOWN` 与 `ACTION_UP` 之间状态不变，只是记下
 * 候选起点。它不是迁移但必须被接受，否则「按一下不拖动」会走非法迁移分支。
 * 单独标注（[SELF_LOOP_DOWN_AT_REST]），不与表行混在一起计数。
 */
object OverlayDragStateMachine {

    /** 表格外的唯一自环：REST 收到 DOWN 仍留在 REST。 */
    const val SELF_LOOP_DOWN_AT_REST = true

    /**
     * 纯函数迁移：[from] + [event] → 下一状态。
     *
     * @param vDead 死区（单位/秒）。只在 `DRAG + UP` 时使用，与
     *   [OverlayMotion.vDead] 同源——**不在本文件再定义一份阈值**。
     * @throws IllegalArgumentException 迁移表里没有的 `(状态, 事件)` 组合。
     *   抛而不是静默忽略：静默忽略会让「状态卡死」表现为「宠物不跟手」，
     *   而日志里一条异常都没有，排查成本极高。
     */
    fun next(from: OverlayState, event: OverlayEvent, vDead: Float): OverlayTransition {
        val to: OverlayState = when (from) {
            OverlayState.REST -> when (event) {
                // 行 1：DOWN 后位移超 slop。
                OverlayEvent.DRAG_BEGAN -> OverlayState.DRAG
                // 行 2：未超 slop 就松手 = 点击。
                is OverlayEvent.UP -> OverlayState.REST
                // 行 3：长按超时。
                OverlayEvent.LONG_PRESS -> OverlayState.REST
                // 表格外的自环：按下但还没决定是点还是拖。
                OverlayEvent.DOWN -> OverlayState.REST
                else -> illegal(from, event)
            }

            OverlayState.DRAG -> when (event) {
                // 行 4：跟手移动。
                OverlayEvent.MOVE -> OverlayState.DRAG
                // 行 5 / 6：松手按死区分叉。
                is OverlayEvent.UP ->
                    if (event.speed < vDead) OverlayState.SNAP else OverlayState.THROW
                // 行 7：系统取消，按当前位置吸附。
                OverlayEvent.CANCEL -> OverlayState.SNAP
                else -> illegal(from, event)
            }

            OverlayState.SNAP -> when (event) {
                // 行 8：动画结束 → 唯一的写盘点。
                OverlayEvent.SNAP_FINISHED -> OverlayState.REST
                // 行 9：吸附途中按下，立即接管。
                OverlayEvent.DOWN -> OverlayState.DRAG
                else -> illegal(from, event)
            }

            OverlayState.THROW -> when (event) {
                // 行 10：每帧积分。
                OverlayEvent.THROW_FRAME -> OverlayState.THROW
                // 行 11：接触边界 / 静止 / 超时 → 吸附。
                OverlayEvent.THROW_ENDED -> OverlayState.SNAP
                // 行 12：飞行中按下，双击即接住。
                OverlayEvent.DOWN -> OverlayState.DRAG
                else -> illegal(from, event)
            }
        }
        val writesPersistence = to == OverlayState.REST && from != OverlayState.REST
        return OverlayTransition(from, to, writesPersistence)
    }

    private fun illegal(from: OverlayState, event: OverlayEvent): Nothing =
        throw IllegalArgumentException(
            "illegal overlay transition: $from + ${event.javaClass.simpleName} " +
                "(SPEC §6.4 迁移表里没有这一格)",
        )

    /**
     * 有状态的门面：窗口只与它交互，不直接持有 `OverlayState` 变量。
     *
     * 这样「当前状态」只有一个可写入口，而且每次迁移都会带上
     * [OverlayTransition.writesPersistence]，窗口不需要自己判断该不该写盘。
     */
    class Machine(initial: OverlayState = OverlayState.REST) {

        var state: OverlayState = initial
            private set

        /** 最近一次迁移结果（初始为 `REST → REST`，不写盘）。 */
        var last: OverlayTransition = OverlayTransition(initial, initial, writesPersistence = false)
            private set

        /** Rotation, changed companion, visibility or power replaced the whole gesture context. */
        fun interrupt() {
            last = OverlayTransition(state, OverlayState.REST, writesPersistence = false)
            state = OverlayState.REST
        }

        fun handle(event: OverlayEvent, vDead: Float): OverlayTransition {
            val result = next(state, event, vDead)
            state = result.to
            last = result
            return result
        }

        /** 当前状态是否由动画/物理驱动（SNAP / THROW 需要取消回调）。 */
        val animated: Boolean
            get() = state == OverlayState.SNAP || state == OverlayState.THROW
    }
}
