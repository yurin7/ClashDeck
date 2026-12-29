package dev.clashdeck

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class CoreProcessResolverTest {
    @Test
    fun parseRequestAcceptsValidTcpAndUdpLines() {
        assertEquals(
            ProcessQuery(6, "198.18.0.1", 51234, "198.18.0.9", 443),
            CoreProcessResolver.parseRequest("6 198.18.0.1 51234 198.18.0.9 443"),
        )
        assertEquals(
            ProcessQuery(17, "fdfe:dcba:9876::1", 40000, "2606:4700::1111", 53),
            CoreProcessResolver.parseRequest("17 fdfe:dcba:9876::1 40000 2606:4700::1111 53\r\n"),
        )
    }

    @Test
    fun parseRequestRejectsInvalidProtocolOrPorts() {
        assertNull(CoreProcessResolver.parseRequest("1 198.18.0.1 51234 198.18.0.9 443"))
        assertNull(CoreProcessResolver.parseRequest("6 198.18.0.1 0 198.18.0.9 443"))
        assertNull(CoreProcessResolver.parseRequest("6 198.18.0.1 51234 198.18.0.9 70000"))
        assertNull(CoreProcessResolver.parseRequest("6 198.18.0.1 51234"))
    }

    @Test
    fun selectPackageNameHandlesRootSharedAndFallbackCases() {
        assertEquals("root", CoreProcessResolver.selectPackageName(0, null, null))
        assertEquals(
            "com.tencent.mm",
            CoreProcessResolver.selectPackageName(10234, arrayOf("com.tencent.mm"), null),
        )
        assertEquals(
            "android",
            CoreProcessResolver.selectPackageName(1000, arrayOf("com.android.settings", "android"), null),
        )
        assertEquals(
            "android.uid.system",
            CoreProcessResolver.selectPackageName(1000, emptyArray(), "android.uid.system:1000"),
        )
        assertEquals(
            "uid:10999",
            CoreProcessResolver.selectPackageName(10999, null, null),
        )
    }

    @Test
    fun formatResponseEncodesValidAndMissingEntries() {
        assertEquals("10234 com.tencent.mm\n", CoreProcessResolver.formatResponse(10234, "com.tencent.mm"))
        assertEquals("-1 \n", CoreProcessResolver.formatResponse(-1, ""))
        assertEquals("-1 \n", CoreProcessResolver.formatResponse(10234, ""))
    }
}
