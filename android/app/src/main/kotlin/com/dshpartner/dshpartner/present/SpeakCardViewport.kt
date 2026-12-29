package com.dshpartner.dshpartner.present

import android.content.Context
import android.widget.FrameLayout

/**
 * 正文视口：固定高、裁切，但**按不受限高度量正文**。
 *
 * 这是滚动能不能成立的关键。普通 FrameLayout 量 WRAP_CONTENT 子视图时给的是
 * `AT_MOST 视口高`，正文再长也只会量到视口那么高，`contentHeight == viewport`，
 * 于是 `maxScroll` 恒为 0——看起来一切正常，实际一个字都滚不动。
 *
 * 这里对正文子视图改用 `MeasureSpec.UNSPECIFIED`，让它按自然排版高度量出来；
 * 视口自己的高度仍由布局参数固定，超出部分由 `clipChildren` 裁掉。
 */
internal class SpeakCardViewport(context: Context) : FrameLayout(context) {

    init {
        clipChildren = true
        clipToPadding = true
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val width = MeasureSpec.getSize(widthMeasureSpec)
        val height = MeasureSpec.getSize(heightMeasureSpec)
        for (i in 0 until childCount) {
            val child = getChildAt(i)
            if (child.visibility == GONE) continue
            if (i == 0) {
                // 第 0 个子视图是正文：按不受限高度量，量出真实排版高。
                child.measure(
                    MeasureSpec.makeMeasureSpec(width, MeasureSpec.EXACTLY),
                    MeasureSpec.makeMeasureSpec(0, MeasureSpec.UNSPECIFIED),
                )
            } else {
                // 其余是覆盖层：正好铺满视口，不参与撑高。
                child.measure(
                    MeasureSpec.makeMeasureSpec(width, MeasureSpec.EXACTLY),
                    MeasureSpec.makeMeasureSpec(height, MeasureSpec.EXACTLY),
                )
            }
        }
        setMeasuredDimension(width, height)
    }

    override fun dispatchDraw(canvas: android.graphics.Canvas) {
        // 显式裁到视口自己的范围：不依赖 clipChildren / clipToPadding 的默认行为，
        // 正文比视口高时多出来的部分一律不画。
        canvas.save()
        canvas.clipRect(0f, 0f, width.toFloat(), height.toFloat())
        super.dispatchDraw(canvas)
        canvas.restore()
    }
}
