package dev.clashdeck

import java.util.ArrayDeque

/**
 * 跟踪多物理网络切换与内核拨号超时日志，决定何时触发内核出站连接与 DNS 池重建。
 *
 * 保持纯 Kotlin/JVM 实现（不依赖 Android Framework），便于单元测试直接验证多网切换与日志匹配边界。
 */
internal class NetworkRecoveryTracker {
    companion object {
        const val PRIORITY_OTHER = 1
        const val PRIORITY_CELLULAR = 2
        const val PRIORITY_WIFI = 3
        const val PRIORITY_ETHERNET = 4

        const val DEFAULT_TIMEOUT_WINDOW_MS = 25_000L
        const val DEFAULT_TIMEOUT_THRESHOLD = 3

        private val TIMEOUT_MARKERS = listOf(
            "context deadline exceeded",
            "i/o timeout",
            "use of closed network connection",
            "no recent network activity",
            "handshake timeout",
            "software caused connection abort",
            "network is unreachable",
        )

        fun isDialTimeoutLog(line: String): Boolean {
            if (!line.contains("dial ") || line.contains("dial REJECT")) return false
            return TIMEOUT_MARKERS.any { line.contains(it) }
        }
    }

    private data class TrackedNetwork(
        val order: Long,
        var priority: Int,
        var addresses: String? = null,
    )

    private var sequence = 0L
    private val networks = LinkedHashMap<Long, TrackedNetwork>()
    private var primaryHandle: Long? = null
    private var hadLostPrimary = false
    private val recentDialTimeouts = ArrayDeque<Long>()

    fun onAvailable(handle: Long, priority: Int): String? {
        val existing = networks[handle]
        if (existing == null) {
            networks[handle] = TrackedNetwork(order = ++sequence, priority = priority)
        } else {
            existing.priority = priority
        }
        val prevPrimary = primaryHandle
        val nextPrimary = selectPrimary()
        primaryHandle = nextPrimary

        if (prevPrimary == null) {
            val lost = hadLostPrimary
            hadLostPrimary = false
            return if (lost && nextPrimary != null) "底层网络恢复" else null
        }
        hadLostPrimary = false
        return if (nextPrimary != null && nextPrimary != prevPrimary) "底层网络切换" else null
    }

    fun onCapabilitiesChanged(handle: Long, priority: Int): String? {
        val existing = networks[handle]
        if (existing == null) {
            networks[handle] = TrackedNetwork(order = ++sequence, priority = priority)
        } else {
            if (existing.priority == priority) return null
            existing.priority = priority
        }
        val prevPrimary = primaryHandle
        val nextPrimary = selectPrimary()
        primaryHandle = nextPrimary
        if (prevPrimary != null && nextPrimary != null && nextPrimary != prevPrimary) {
            return "底层网络切换"
        }
        return null
    }

    fun onLinkPropertiesChanged(handle: Long, addresses: String): String? {
        val existing = networks[handle] ?: return null
        val prevAddresses = existing.addresses
        existing.addresses = addresses
        if (handle != primaryHandle) return null
        if (prevAddresses != null && prevAddresses != addresses) {
            return "网络地址变化"
        }
        return null
    }

    fun onLost(handle: Long): String? {
        networks.remove(handle) ?: return null
        if (handle != primaryHandle) return null
        val nextPrimary = selectPrimary()
        primaryHandle = nextPrimary
        return if (nextPrimary != null) {
            hadLostPrimary = false
            "底层网络断开切换"
        } else {
            hadLostPrimary = true
            null
        }
    }

    fun recordDialTimeout(
        line: String,
        nowMs: Long,
        windowMs: Long = DEFAULT_TIMEOUT_WINDOW_MS,
        threshold: Int = DEFAULT_TIMEOUT_THRESHOLD,
    ): Boolean {
        if (!isDialTimeoutLog(line)) return false
        recentDialTimeouts.addLast(nowMs)
        while (recentDialTimeouts.isNotEmpty() && nowMs - recentDialTimeouts.first() > windowMs) {
            recentDialTimeouts.removeFirst()
        }
        if (recentDialTimeouts.size >= threshold) {
            recentDialTimeouts.clear()
            return true
        }
        return false
    }

    fun clear() {
        sequence = 0L
        networks.clear()
        primaryHandle = null
        hadLostPrimary = false
        recentDialTimeouts.clear()
    }

    private fun selectPrimary(): Long? {
        if (networks.isEmpty()) return null
        val current = primaryHandle
        var bestHandle: Long? = null
        var bestEntry: TrackedNetwork? = null
        for ((handle, entry) in networks) {
            if (bestEntry == null) {
                bestHandle = handle
                bestEntry = entry
                continue
            }
            if (entry.priority > bestEntry.priority) {
                bestHandle = handle
                bestEntry = entry
            } else if (entry.priority == bestEntry.priority) {
                if (handle == current && bestHandle != current) {
                    bestHandle = handle
                    bestEntry = entry
                } else if (bestHandle != current && entry.order > bestEntry.order) {
                    bestHandle = handle
                    bestEntry = entry
                }
            }
        }
        return bestHandle
    }
}
