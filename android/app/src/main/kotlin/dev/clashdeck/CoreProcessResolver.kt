package dev.clashdeck

import android.content.Context
import android.net.ConnectivityManager
import android.net.LocalServerSocket
import android.net.LocalSocket
import android.os.Build
import android.os.Process
import android.system.OsConstants
import java.io.BufferedReader
import java.io.Closeable
import java.io.IOException
import java.io.InputStreamReader
import java.net.InetAddress
import java.net.InetSocketAddress
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

internal data class ProcessQuery(
    val proto: Int,
    val srcIp: String,
    val srcPort: Int,
    val dstIp: String,
    val dstPort: Int,
)

/** Resolves connection socket 4-tuples from the core subprocess to Android UID and package name. */
internal class CoreProcessResolver(private val context: Context) : Closeable {
    companion object {
        const val PROTO_TCP = 6
        const val PROTO_UDP = 17

        internal fun parseRequest(line: String): ProcessQuery? {
            val parts = line.trim().split(' ').filter { it.isNotEmpty() }
            if (parts.size != 5) return null
            val proto = parts[0].toIntOrNull() ?: return null
            if (proto != PROTO_TCP && proto != PROTO_UDP) return null
            val srcPort = parts[2].toIntOrNull() ?: return null
            val dstPort = parts[4].toIntOrNull() ?: return null
            if (srcPort !in 1..65535 || dstPort !in 1..65535) return null
            val srcIp = parts[1]
            val dstIp = parts[3]
            if (srcIp.isEmpty() || dstIp.isEmpty()) return null
            return ProcessQuery(proto, srcIp, srcPort, dstIp, dstPort)
        }

        internal fun selectPackageName(
            uid: Int,
            packages: Array<String>?,
            nameForUid: String?,
        ): String {
            if (uid == 0) return "root"
            if (!packages.isNullOrEmpty()) {
                if ("android" in packages) return "android"
                return packages[0]
            }
            val cleaned = nameForUid?.substringBefore(':')?.trim().orEmpty()
            if (cleaned.isNotEmpty()) return cleaned
            return "uid:$uid"
        }

        internal fun formatResponse(uid: Int, packageName: String): String =
            if (uid < 0 || packageName.isEmpty()) "-1 \n" else "$uid $packageName\n"
    }

    val name = "clashdeck-proc-${UUID.randomUUID()}"
    private val server = LocalServerSocket(name)
    private val closed = AtomicBoolean(false)
    private val uidCache = ConcurrentHashMap<Int, String>()
    private val connectivity = context.getSystemService(ConnectivityManager::class.java)
    private val packageManager = context.packageManager
    private val workers = Executors.newFixedThreadPool(4) { runnable ->
        Thread(runnable, "clashdeck-proc-worker").apply { isDaemon = true }
    }

    init {
        Thread(::serve, "clashdeck-proc").apply {
            isDaemon = true
            start()
        }
    }

    private fun serve() {
        while (!closed.get()) {
            val client = try {
                server.accept()
            } catch (e: IOException) {
                if (closed.get()) return
                MihomoCore.log("接收内核进程解析请求失败（重试）：${e.message}")
                runCatching { Thread.sleep(50) }
                continue
            }
            if (closed.get()) {
                runCatching { client.close() }
                return
            }
            runCatching {
                workers.execute {
                    runCatching { client.use(::handle) }
                }
            }.onFailure {
                runCatching { client.close() }
            }
        }
    }

    private fun handle(client: LocalSocket) {
        if (client.peerCredentials.uid != Process.myUid()) return
        client.soTimeout = 1000
        val line = BufferedReader(InputStreamReader(client.inputStream, Charsets.UTF_8)).readLine()
            ?: return
        val query = parseRequest(line)
        val response = if (query == null || closed.get()) {
            formatResponse(Process.INVALID_UID, "")
        } else {
            val uid = resolveUid(query)
            if (uid == Process.INVALID_UID || uid < 0) {
                formatResponse(Process.INVALID_UID, "")
            } else {
                val pkg = resolvePackage(uid)
                formatResponse(uid, pkg)
            }
        }
        client.outputStream.write(response.toByteArray(Charsets.UTF_8))
        client.outputStream.flush()
    }

    private fun resolveUid(query: ProcessQuery): Int {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.Q) return Process.INVALID_UID
        val cm = connectivity ?: return Process.INVALID_UID
        val osProto = if (query.proto == PROTO_TCP) OsConstants.IPPROTO_TCP else OsConstants.IPPROTO_UDP
        val local = runCatching {
            InetSocketAddress(InetAddress.getByName(query.srcIp), query.srcPort)
        }.getOrNull() ?: return Process.INVALID_UID
        val remote = runCatching {
            InetSocketAddress(InetAddress.getByName(query.dstIp), query.dstPort)
        }.getOrNull() ?: return Process.INVALID_UID

        var uid = runCatching {
            cm.getConnectionOwnerUid(osProto, local, remote)
        }.getOrDefault(Process.INVALID_UID)

        if (uid == Process.INVALID_UID && osProto == OsConstants.IPPROTO_UDP) {
            val anyRemote = runCatching {
                val wildcard = if (query.dstIp.contains(':')) "::" else "0.0.0.0"
                InetSocketAddress(InetAddress.getByName(wildcard), 0)
            }.getOrNull()
            if (anyRemote != null) {
                uid = runCatching {
                    cm.getConnectionOwnerUid(osProto, local, anyRemote)
                }.getOrDefault(Process.INVALID_UID)
            }
        }
        return uid
    }

    private fun resolvePackage(uid: Int): String = uidCache.computeIfAbsent(uid) { target ->
        val packages = runCatching { packageManager.getPackagesForUid(target) }.getOrNull()
        val nameForUid = if (packages.isNullOrEmpty()) {
            runCatching { packageManager.getNameForUid(target) }.getOrNull()
        } else {
            null
        }
        selectPackageName(target, packages, nameForUid)
    }

    override fun close() {
        if (closed.compareAndSet(false, true)) {
            runCatching { server.close() }
            uidCache.clear()
            workers.shutdownNow()
        }
    }
}
