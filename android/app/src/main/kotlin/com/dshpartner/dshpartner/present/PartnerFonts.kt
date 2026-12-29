package com.dshpartner.dshpartner.present

import android.content.Context
import android.graphics.Typeface
import java.util.concurrent.ConcurrentHashMap

/**
 * 原生浮层与锁屏界面共用的字体加载缓存（与 APK 内打包字体同源）。
 *
 * 从 `flutter_assets/assets/fonts/...` 直接读取 `NotoSansSC-Variable.subset.ttf`
 * （通过 `wght` 轴分别实例化 400/600）与 `JetBrainsMono-Regular.ttf`，保持原生弹窗、
 * 铭牌与 Flutter 现代全黑体排版一致；加载失败或处于无 Context 测试环境时安全回落系统字体。
 */
internal object PartnerFonts {

    private const val SANS_VARIABLE_ASSET = "flutter_assets/assets/fonts/NotoSansSC-Variable.subset.ttf"
    private const val MONO_ASSET = "flutter_assets/assets/fonts/JetBrainsMono-Regular.ttf"

    private val cache = ConcurrentHashMap<String, Typeface>()

    fun sansTitle(context: Context): Typeface =
        loadVariableSans(context, 600, Typeface.DEFAULT_BOLD)

    /** 正文用：字重 500，比常规略重，长段读起来不发虚。 */
    fun sansMedium(context: Context): Typeface =
        loadVariableSans(context, 500, Typeface.DEFAULT)

    /** 名字与按钮用：字重 700。 */
    fun sansBold(context: Context): Typeface =
        loadVariableSans(context, 700, Typeface.DEFAULT_BOLD)

    fun sansRegular(context: Context): Typeface =
        loadVariableSans(context, 400, Typeface.DEFAULT)

    fun mono(context: Context): Typeface =
        loadAssetFont(context, MONO_ASSET, Typeface.MONOSPACE)

    fun sans(): Typeface = Typeface.DEFAULT

    private fun loadVariableSans(context: Context, weight: Int, fallback: Typeface): Typeface {
        val key = "$SANS_VARIABLE_ASSET#$weight"
        cache[key]?.let { return it }
        val loaded = try {
            if (android.os.Build.VERSION.SDK_INT >= android.os.Build.VERSION_CODES.O) {
                Typeface.Builder(context.assets, SANS_VARIABLE_ASSET)
                    .setFontVariationSettings("'wght' $weight")
                    .build()
            } else {
                Typeface.createFromAsset(context.assets, SANS_VARIABLE_ASSET)
            }
        } catch (_: Throwable) {
            fallback
        }
        cache[key] = loaded
        return loaded
    }

    private fun loadAssetFont(context: Context, assetPath: String, fallback: Typeface): Typeface {
        cache[assetPath]?.let { return it }
        val loaded = try {
            Typeface.createFromAsset(context.assets, assetPath)
        } catch (_: Throwable) {
            fallback
        }
        cache[assetPath] = loaded
        return loaded
    }
}
