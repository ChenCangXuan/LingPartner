package com.dshpartner.dshpartner

import android.content.ComponentName
import android.content.Context
import android.content.pm.PackageManager
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * 抬眸应用图标的系统启动器切换。
 *
 * 偏好仍由 Dart 的 AppearanceSettings 写入 FlutterSharedPreferences。这里只读同一份
 * 文件做冷启动与升级后的幂等校正，仅切换启动器入口，主活动保持启用。
 */
object AppIconChannel {
    private const val TAG = "AppIcon"
    private const val CHANNEL = "dshpartner/app_icon"
    private const val METHOD_SET = "setAppIcon"
    private const val PREFS_NAME = "FlutterSharedPreferences"
    private const val PREF_KEY = "flutter.appearance.appIcon"
    private const val DEFAULT_KEY = "mono"
    private const val NAMESPACE = "com.dshpartner.dshpartner"

    private data class LauncherEntry(
        val classNameSuffix: String,
        val defaultEnabled: Boolean,
    )

    private val entries = linkedMapOf(
        "mono" to LauncherEntry(".AppIconMono", true),
        "paper" to LauncherEntry(".AppIconPaper", false),
        "clay" to LauncherEntry(".AppIconClay", false),
        "ink" to LauncherEntry(".AppIconInk", false),
        "night" to LauncherEntry(".AppIconNight", false),
    )

    fun register(messenger: BinaryMessenger, context: Context) {
        val appContext = context.applicationContext
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            handle(call, result, appContext)
        }
    }

    fun reconcileFromPrefs(context: Context) {
        val appContext = context.applicationContext
        val stored = try {
            appContext.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
                .getString(PREF_KEY, null)
        } catch (_: ClassCastException) {
            null
        }
        val key = if (stored != null && stored in entries) stored else DEFAULT_KEY
        if (!applyVariant(appContext, key)) {
            Log.w(TAG, "reconcile failed variant=$key")
        }
    }

    private fun handle(
        call: MethodCall,
        result: MethodChannel.Result,
        context: Context,
    ) {
        if (call.method != METHOD_SET) {
            result.notImplemented()
            return
        }
        val key = call.argument<String>("variant")
        if (key == null || key !in entries) {
            result.error("invalid_variant", "未知的应用图标", null)
            return
        }
        if (!applyVariant(context, key)) {
            result.error("apply_failed", "应用图标暂时无法切换", null)
            return
        }
        result.success(null)
    }

    private fun componentFor(context: Context, key: String): ComponentName {
        val alias = entries.getValue(key)
        return ComponentName(context.packageName, NAMESPACE + alias.classNameSuffix)
    }

    private fun isEnabled(state: Int, defaultEnabled: Boolean): Boolean =
        state == PackageManager.COMPONENT_ENABLED_STATE_ENABLED ||
            (state == PackageManager.COMPONENT_ENABLED_STATE_DEFAULT && defaultEnabled)

    private fun applyVariant(context: Context, key: String): Boolean {
        val packageManager = context.packageManager
        val components = entries.mapValues { (variant, _) ->
            componentFor(context, variant)
        }
        val originalStates = try {
            components.mapValues { (_, component) ->
                packageManager.getComponentEnabledSetting(component)
            }
        } catch (_: RuntimeException) {
            return false
        }
        val currentlyEnabled = entries.mapValues { (variant, alias) ->
            isEnabled(originalStates.getValue(variant), alias.defaultEnabled)
        }
        val onlyDesiredIsEnabled = currentlyEnabled[key] == true &&
            currentlyEnabled.any { it.key != key && it.value } == false
        if (onlyDesiredIsEnabled) return true

        try {
            val desired = components.getValue(key)
            if (originalStates.getValue(key) !=
                PackageManager.COMPONENT_ENABLED_STATE_ENABLED
            ) {
                packageManager.setComponentEnabledSetting(
                    desired,
                    PackageManager.COMPONENT_ENABLED_STATE_ENABLED,
                    PackageManager.DONT_KILL_APP,
                )
            }
            for ((variant, component) in components) {
                if (variant == key || currentlyEnabled[variant] != true) continue
                packageManager.setComponentEnabledSetting(
                    component,
                    PackageManager.COMPONENT_ENABLED_STATE_DISABLED,
                    PackageManager.DONT_KILL_APP,
                )
            }
            val applied = entries.all { (variant, alias) ->
                val enabled = isEnabled(
                    packageManager.getComponentEnabledSetting(components.getValue(variant)),
                    alias.defaultEnabled,
                )
                enabled == (variant == key)
            }
            if (!applied) restoreStates(packageManager, components, originalStates)
            return applied
        } catch (error: RuntimeException) {
            restoreStates(packageManager, components, originalStates)
            Log.w(TAG, "apply failed type=${error.javaClass.simpleName}")
            return false
        }
    }

    private fun restoreStates(
        packageManager: PackageManager,
        components: Map<String, ComponentName>,
        states: Map<String, Int>,
    ) {
        for ((variant, component) in components) {
            try {
                packageManager.setComponentEnabledSetting(
                    component,
                    states.getValue(variant),
                    PackageManager.DONT_KILL_APP,
                )
            } catch (_: RuntimeException) {
                break
            }
        }
    }
}
