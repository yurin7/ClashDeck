package dev.clashdeck

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class NetworkRecoveryTrackerTest {
    @Test
    fun matchesRawAndWrappedDialTimeoutLogs() {
        val rawTelegram =
            """level=warning msg="[TCP] dial DEFAULT (match RuleSet/acl-telegram) 198.18.0.1:44404 --> 91.108.56.184:443 error: context deadline exceeded""""
        val wrappedRelay =
            """level=warning msg="[TCP] dial 日本 (match RuleSet/acl-twitter) 198.18.0.1:58328 --> pbs.twimg.com:443 error: 45.192.242.44:57821 connect error: context deadline exceeded""""
        val quicIdle =
            """level=warning msg="[UDP] dial DEFAULT 198.18.0.1:51234 --> 1.1.1.1:443 error: timeout: no recent network activity""""
        val handshake =
            """level=warning msg="[TCP] dial hy2 error: handshake timeout""""
        val rejected =
            """level=warning msg="[TCP] dial REJECT error: context deadline exceeded""""
        val unrelated =
            """level=info msg="[TCP] 198.18.0.1:12345 --> example.com:443 match RuleSet using DEFAULT""""

        assertTrue(NetworkRecoveryTracker.isDialTimeoutLog(rawTelegram))
        assertTrue(NetworkRecoveryTracker.isDialTimeoutLog(wrappedRelay))
        assertTrue(NetworkRecoveryTracker.isDialTimeoutLog(quicIdle))
        assertTrue(NetworkRecoveryTracker.isDialTimeoutLog(handshake))
        assertFalse(NetworkRecoveryTracker.isDialTimeoutLog(rejected))
        assertFalse(NetworkRecoveryTracker.isDialTimeoutLog(unrelated))
    }

    @Test
    fun triggersRecoveryOnlyAfterThresholdWithinWindow() {
        val tracker = NetworkRecoveryTracker()
        val line =
            """level=warning msg="[TCP] dial DEFAULT (match RuleSet/acl-telegram) 198.18.0.1:44404 --> 91.108.56.184:443 error: context deadline exceeded""""

        assertFalse(tracker.recordDialTimeout(line, nowMs = 1_000L))
        assertFalse(tracker.recordDialTimeout(line, nowMs = 10_000L))
        // 第 1 条距今 30s > 25s 窗口，已被淘汰，因此不会提前触发。
        assertFalse(tracker.recordDialTimeout(line, nowMs = 31_000L))
        assertTrue(tracker.recordDialTimeout(line, nowMs = 32_000L))
        // 触发后队列被清空，下次需要重新累计满 3 次。
        assertFalse(tracker.recordDialTimeout(line, nowMs = 33_000L))
    }

    @Test
    fun tracksMultiNetworkFailoverWithoutStandbyThrashing() {
        val tracker = NetworkRecoveryTracker()
        val wifi = 100L
        val cellular = 200L

        // 首次拿到 Wi-Fi：不触发额外重置。
        assertNull(tracker.onAvailable(wifi, NetworkRecoveryTracker.PRIORITY_WIFI))
        assertNull(tracker.onLinkPropertiesChanged(wifi, "192.168.1.10"))

        // 系统同时维持备用蜂窝网络与地址变更：只要主网络还是 Wi-Fi，不能误重置。
        assertNull(tracker.onAvailable(cellular, NetworkRecoveryTracker.PRIORITY_CELLULAR))
        assertNull(tracker.onLinkPropertiesChanged(cellular, "10.10.0.1"))
        assertNull(tracker.onLinkPropertiesChanged(cellular, "10.10.0.2"))

        // 主网络（Wi-Fi）自身 IP 变化：触发重置。
        assertEquals("网络地址变化", tracker.onLinkPropertiesChanged(wifi, "192.168.1.20"))

        // 走出 Wi-Fi 覆盖（Wi-Fi 丢失，切到已就绪的蜂窝网络）：必须触发重置！
        assertEquals("底层网络断开切换", tracker.onLost(wifi))

        // 回到 Wi-Fi：优先级高于蜂窝网络，触发切换重置。
        assertEquals("底层网络切换", tracker.onAvailable(wifi, NetworkRecoveryTracker.PRIORITY_WIFI))

        // 所有网络均断开 -> 再重新联网：触发恢复重置。
        assertNull(tracker.onLost(cellular))
        assertNull(tracker.onLost(wifi))
        assertEquals("底层网络恢复", tracker.onAvailable(cellular, NetworkRecoveryTracker.PRIORITY_CELLULAR))
    }
}
