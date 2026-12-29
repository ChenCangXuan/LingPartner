package com.dshpartner.dshpartner.phone

import android.app.usage.UsageEvents
import android.app.usage.UsageStatsManager
import android.content.Context

/**
 * App 行为载体（契约 06 §6.3.8 的载体表：UsageStatsReader / UsageStatsManager / PACKAGE_USAGE_STATS）。
 *
 * ## 为什么先查 AppOps 再查数据
 *
 * PACKAGE_USAGE_STATS 是 signature 权限，checkSelfPermission 在多数 ROM 上恒为
 * GRANTED。若不先查 AppOps 就直接 queryUsageStats，未授权时它**静默返回空集**，
 * 表现为「工具成功了但什么都没读到」——模型会据此得出「用户今天没用手机」。
 * 契约 §6.3.1 因此明确要求先查 AppOpsManager，未授权返回
 * `permission_revoked:usage_stats`。
 *
 * ## 两种统计不是一回事
 *
 * - `app_usage_stats`：按 App 聚合的前台时长（queryUsageStats 的
 *   totalTimeInForeground），可按 hour / day 分桶。
 * - `app_foreground_stats`：从事件流还原「一次前台会话」（queryEvents 的
 *   ACTIVITY_RESUMED → ACTIVITY_PAUSED），能看到起止时刻。
 *
 * 前者便宜、后者准。把它们合成一个工具会逼模型在两种精度之间猜。
 *
 * ## 不启动 App、不发 Intent
 *
 * 这一族只有读。启动 App 是 handoff 的动作。
 */
class UsageStatsReader(private val context: Context) {

    fun usage(
        from: String,
        to: String,
        app: String?,
        granularity: String,
        limit: Int,
    ): Map<String, Any?> {
        requireAccess()
        val fromMs = Times.requireIso(from, "from").toEpochMilli()
        val toMs = Times.requireIso(to, "to").toEpochMilli()
        if (toMs < fromMs) throw PhoneFailure.badArgument("to 必须不早于 from")

        val manager = manager()
        // 实际生效的粒度：Android 没有小时级桶常量，hour 与 day 都落到 DAILY。
        // 返回值里如实交代，调用方（模型）才不会把「按天聚合的数字」当成小时曲线。
        val effective = UsageGranularity.effective(granularity)
        val stats = manager.queryUsageStats(UsageGranularity.interval(effective), fromMs, toMs)
            ?: emptyList()

        // 按包名聚合：queryUsageStats 会为同一包名返回多个桶（换天/换时段），
        // 工具面要的是「这个 App 在这段时间里一共在前台多久」。
        val byPackage = LinkedHashMap<String, MutableAggregate>()
        for (stat in stats) {
            if (app != null && app.isNotEmpty() && stat.packageName != app) continue
            if (stat.totalTimeInForeground <= 0L) continue
            val aggregate = byPackage.getOrPut(stat.packageName) { MutableAggregate() }
            aggregate.foregroundMs += stat.totalTimeInForeground
            aggregate.lastUsedAt = maxOf(aggregate.lastUsedAt, stat.lastTimeUsed)
        }

        val rows = byPackage.entries
            .sortedByDescending { it.value.foregroundMs }
            .take(limit)
            .map { entry ->
                mapOf(
                    "app" to entry.key,
                    "foregroundMs" to entry.value.foregroundMs,
                    "launchCount" to launchCount(manager, entry.key, fromMs, toMs),
                    "lastUsedAt" to if (entry.value.lastUsedAt > 0) {
                        Times.isoFromMillis(entry.value.lastUsedAt)
                    } else {
                        null
                    },
                )
            }
        return mapOf(
            "from" to Times.isoFromMillis(fromMs),
            "to" to Times.isoFromMillis(toMs),
            // granularity 是**请求**的粒度（回显原值），effectiveGranularity 是
            // **实际**分桶的粒度。两者不等时以 effectiveGranularity 为准读数字。
            "granularity" to granularity,
            "effectiveGranularity" to effective,
            "apps" to rows,
        )
    }

    fun foreground(
        from: String,
        to: String,
        includeSessions: Boolean,
        limit: Int,
    ): Map<String, Any?> {
        requireAccess()
        val fromMs = Times.requireIso(from, "from").toEpochMilli()
        val toMs = Times.requireIso(to, "to").toEpochMilli()
        if (toMs < fromMs) throw PhoneFailure.badArgument("to 必须不早于 from")

        val manager = manager()
        val events = manager.queryEvents(fromMs, toMs)
        val event = UsageEvents.Event()
        val openSince = HashMap<String, Long>()
        val aggregates = LinkedHashMap<String, MutableAggregate>()
        val sessions = HashMap<String, MutableList<Map<String, Any?>>>()

        while (events.hasNextEvent()) {
            events.getNextEvent(event)
            val pkg = event.packageName ?: continue
            when (event.eventType) {
                UsageEvents.Event.ACTIVITY_RESUMED -> {
                    openSince[pkg] = event.timeStamp
                    val aggregate = aggregates.getOrPut(pkg) { MutableAggregate() }
                    aggregate.launchCount += 1
                    aggregate.lastUsedAt = maxOf(aggregate.lastUsedAt, event.timeStamp)
                }
                UsageEvents.Event.ACTIVITY_PAUSED, UsageEvents.Event.ACTIVITY_STOPPED -> {
                    val startedAt = openSince.remove(pkg) ?: continue
                    val duration = (event.timeStamp - startedAt).coerceAtLeast(0L)
                    val aggregate = aggregates.getOrPut(pkg) { MutableAggregate() }
                    aggregate.foregroundMs += duration
                    if (includeSessions) {
                        sessions.getOrPut(pkg) { mutableListOf() }.add(
                            mapOf(
                                "sessionId" to "ses_${startedAt}_${pkg.hashCode()}",
                                "startedAt" to Times.isoFromMillis(startedAt),
                                "endedAt" to Times.isoFromMillis(event.timeStamp),
                                "durationMs" to duration,
                            ),
                        )
                    }
                }
            }
        }

        val rows = aggregates.entries
            .sortedByDescending { it.value.foregroundMs }
            .take(limit)
            .map { entry ->
                mapOf(
                    "app" to entry.key,
                    "foregroundMs" to entry.value.foregroundMs,
                    "launchCount" to entry.value.launchCount,
                    "lastUsedAt" to if (entry.value.lastUsedAt > 0) {
                        Times.isoFromMillis(entry.value.lastUsedAt)
                    } else {
                        null
                    },
                    if (includeSessions) {
                        "sessions" to (sessions[entry.key] ?: emptyList<Map<String, Any?>>())
                    } else {
                        "sessions" to emptyList<Map<String, Any?>>()
                    },
                )
            }
        return mapOf(
            "from" to Times.isoFromMillis(fromMs),
            "to" to Times.isoFromMillis(toMs),
            "apps" to rows,
        )
    }

    private fun launchCount(
        manager: UsageStatsManager,
        pkg: String,
        fromMs: Long,
        toMs: Long,
    ): Int {
        val events = manager.queryEvents(fromMs, toMs)
        val event = UsageEvents.Event()
        var count = 0
        while (events.hasNextEvent()) {
            events.getNextEvent(event)
            if (event.packageName != pkg) continue
            if (event.eventType == UsageEvents.Event.ACTIVITY_RESUMED) count++
        }
        return count
    }

    /**
     * 粒度到桶常量的映射（纯函数，抽出来是为了能单测）。
     *
     * UsageStatsManager 只有 DAILY / WEEKLY / MONTHLY / YEARLY / BEST，**没有小时级常量**
     * （INTERVAL_HOURLY 不存在）。而本工具的行本来就是「按 App 聚合的总量」，
     * 分桶只影响取数精度、不影响返回形态，所以 hour 与 day 都取最细的 DAILY：
     * 报一个不存在的常量只会变成编译期错误，报 WEEKLY 才是真的把数字算错。
     *
     * 正因为它把 hour 悄悄折成了 day，返回值里必须带 effectiveGranularity 如实
     * 交代——否则调用方会把按天聚合的数字当成小时曲线。
     */
    private fun intervalOf(granularity: String): Int = UsageGranularity.interval(granularity)

    private fun manager(): UsageStatsManager =
        context.getSystemService(Context.USAGE_STATS_SERVICE) as? UsageStatsManager
            ?: throw PhoneFailure.capabilityLost(PhoneCapability.USAGE_STATS)

    private fun requireAccess() {
        if (!PhoneCapability.hasUsageStats(context)) {
            throw PhoneFailure.permissionRevoked(
                PhoneCapability.USAGE_STATS,
                PhoneCapability.hint(PhoneCapability.USAGE_STATS),
            )
        }
    }

    private class MutableAggregate {
        var foregroundMs: Long = 0L
        var launchCount: Int = 0
        var lastUsedAt: Long = 0L
    }
}
/**
 * 使用统计的粒度归一（纯函数，不碰 Context，可纯 JVM 单测）。
 *
 * ## 为什么单独抽一个 object
 *
 * 粒度折叠是这条工具唯一会**悄悄改变数字含义**的地方：调用方传 hour，拿到的
 * 却是按天聚合的总量。留在私有方法里就只能靠读代码发现；抽出来才能被单测钉住，
 * 也才能让返回值里的 effectiveGranularity 与真正的分桶常量由同一处决定
 * （两处各写一遍必然漂移）。
 */
object UsageGranularity {
    const val HOUR = "hour"
    const val DAY = "day"

    /**
     * 实际生效的粒度。
     *
     * hour 折成 day 是**平台限制**（没有小时级桶），不是我们的选择。未知取值抛
     * bad_argument，与改动前 intervalOf 的 else 分支同语义。
     */
    fun effective(granularity: String): String = when (granularity) {
        HOUR, DAY -> DAY
        else -> throw PhoneFailure.badArgument("granularity 只能是 hour 或 day")
    }

    /** 粒度对应的 queryUsageStats 桶常量（目前只有 DAILY 一个出口）。 */
    fun interval(granularity: String): Int {
        effective(granularity)
        return UsageStatsManager.INTERVAL_DAILY
    }
}
