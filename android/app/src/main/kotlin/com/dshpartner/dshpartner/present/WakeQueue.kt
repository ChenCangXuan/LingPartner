package com.dshpartner.dshpartner.present

/** 一次触发仅保留最新快照，重复投递不改变顺序。与未解锁的待揭示队列分离。 */
internal class WakeQueue<T : Any> {
    private val pending = linkedMapOf<String, T>()
    private val consumed = linkedSetOf<String>()
    private var acceptAfter = 0L

    fun consumedKeys() = ArrayList(consumed)
    fun wasConsumed(key: String) = key in consumed
    fun accepts(bound: String, current: String, now: Long): Boolean =
        bound == current && !wasConsumed(bound) && now >= acceptAfter

    fun consume(identity: String, now: Long, guardMs: Int): Boolean {
        if (!consumed.add(identity)) return false
        pending.remove(identity)
        acceptAfter = now + guardMs
        return true
    }

    operator fun get(identity: String): T? = pending[identity]

    fun offer(identity: String, item: T) {
        if (!wasConsumed(identity)) pending[identity] = item
    }

    fun next(isCurrent: (T) -> Boolean): T? {
        val iterator = pending.entries.iterator()
        while (iterator.hasNext()) {
            val value = iterator.next().value
            iterator.remove()
            if (isCurrent(value)) return value
        }
        return null
    }

    fun items(): List<T> = pending.values.toList()
}
