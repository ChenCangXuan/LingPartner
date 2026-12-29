package com.dshpartner.dshpartner.present

import android.content.Context
import android.view.View
import android.view.ViewGroup
import android.widget.TextView

/**
 * 正文块的竖向堆叠容器。
 *
 * 正文按段落与引用块切成若干 `TextView` 竖向排开，块与块之间留固定间距。
 * 量完即可给出「行网格」——每一行在内容坐标系里的上下沿——滚动停靠与渐隐都按它算，
 * 不假设行高均匀（段落间距与引用块内距会让行高不等）。
 */
internal class SpeakCardBodyBlocks(context: Context) : ViewGroup(context) {

    private val blocks = mutableListOf<View>()
    private val gapsBefore = mutableListOf<Int>()

    var lineTops: IntArray = IntArray(0)
        private set
    var lineBottoms: IntArray = IntArray(0)
        private set

    fun addBlock(view: View, gapBeforePx: Int) {
        blocks += view
        gapsBefore += gapBeforePx
        addView(view)
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val width = MeasureSpec.getSize(widthMeasureSpec)
        val widthSpec = MeasureSpec.makeMeasureSpec(width, MeasureSpec.EXACTLY)
        val heightSpec = MeasureSpec.makeMeasureSpec(0, MeasureSpec.UNSPECIFIED)
        val tops = mutableListOf<Int>()
        val bottoms = mutableListOf<Int>()
        var y = 0
        for (i in blocks.indices) {
            y += gapsBefore[i]
            val child = blocks[i]
            child.measure(widthSpec, heightSpec)
            val childHeight = child.measuredHeight
            val layout = (child as? TextView)?.layout
            if (layout != null) {
                // 行的位置从文字区算起，引用块这类带内边距的块要把上内边距补回去，
                // 否则滚动停靠位与渐隐都会错位半行。
                val textTop = y + child.paddingTop
                for (line in 0 until layout.lineCount) {
                    tops += textTop + layout.getLineTop(line)
                    bottoms += textTop + layout.getLineBottom(line)
                }
            } else {
                tops += y
                bottoms += y + childHeight
            }
            y += childHeight
        }
        lineTops = tops.toIntArray()
        lineBottoms = bottoms.toIntArray()
        setMeasuredDimension(width, y)
    }

    override fun onLayout(changed: Boolean, l: Int, t: Int, r: Int, b: Int) {
        var y = 0
        for (i in blocks.indices) {
            y += gapsBefore[i]
            val child = blocks[i]
            child.layout(0, y, child.measuredWidth, y + child.measuredHeight)
            y += child.measuredHeight
        }
    }
}
