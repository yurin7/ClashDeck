package dev.clashdeck

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.VpnService
import android.os.Build
import android.os.ParcelFileDescriptor
import android.os.PowerManager
import android.os.Process
import android.os.SystemClock
import android.system.Os
import android.system.OsConstants
import org.json.JSONException
import org.json.JSONObject
import java.io.File
import java.io.IOException
import java.net.HttpURLConnection
import java.net.Proxy
import java.net.URL
import java.util.Locale
import java.util.concurrent.Executors
import java.util.concurrent.ScheduledFuture
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicLong

/**
 * 建立 TUN 并把 fd 交给内核子进程。
 *
 * 为什么用子进程而不是 JNI：mihomo 官方没有 Android AAR，Gomobile 绑定的 ABI
 * 需要自己维护；而 mihomo 支持 `tun.file-descriptor`，把 VpnService 建好的
 * TUN 文件描述符直接交给一个纯 Go 静态二进制即可。
 */
class ClashVpnService : VpnService() {

    companion object {
        const val ACTION_START = "dev.clashdeck.action.START"
        const val ACTION_STOP = "dev.clashdeck.action.STOP"

        /** 服务实例：force-stop 不走 onDestroy，判断存活不能只信 prefs。 */
        @Volatile
        var instance: ClashVpnService? = null

        const val EXTRA_WORK_DIR = "workDir"
        const val EXTRA_PORT = "port"
        const val EXTRA_SECRET = "secret"

        /** `tun` = 建 VPN 接管流量；`port` = 不接管，只开 mixed-port。 */
        const val EXTRA_PROXY_MODE = "proxyMode"

        /** `all` / `allow` / `block`，配合 [EXTRA_ROUTE_APPS]。 */
        const val EXTRA_ROUTE_MODE = "routeMode"

        const val EXTRA_ROUTE_APPS = "routeApps"
        const val EXTRA_MTU = "mtu"

        /// 是否启用 IPv6：只有配置 `ipv6: true` 时才把 v6 地址/路由加进 tun，
        /// 否则会把 v6 流量吸进隧道再被丢掉，部分网络下表现为「连不上」。
        const val EXTRA_IPV6 = "ipv6"

        /// Dart 侧按 `dns.fake-ip-range` 算出的 tun 地址（`ip/prefix`），要和内核一致。
        const val EXTRA_TUN_ADDRESS = "tunAddress"
        const val EXTRA_TUN_STACK = "tunStack"

        /** 从磁贴 / 小组件 / 通知发起的启停：停止后直接结束进程。 */
        const val EXTRA_FROM_ACTION = "fromAction"

        /** 启动时顺便带上当前配置名与全局出口，供通知 / 磁贴展示。 */
        const val EXTRA_PROFILE_NAME = "profileName"
        const val EXTRA_GLOBAL_EXIT = "globalExit"

        private const val CHANNEL_ID = "clashdeck-core"
        private const val NOTIFICATION_ID = 0x4344

        // 网卡地址必须和内核算出来的 tun 地址一致：mihomo 的 parseTun() 忽略配置里的
        // inet4-address，而是把 dns.fake-ip-range（默认 198.18.0.1/16）截成 /30 当 tun 地址，
        // 也就是 198.18.0.1/30。gVisor 栈只读写 fd、不看地址，system / mixed 栈要在网卡上
        // bind 这个地址，对不上就会 `bind: cannot assign requested address`。
        private const val TUN_ADDRESS = "198.18.0.1"
        private const val TUN_PREFIX = 30
        private const val TUN_DNS = "198.18.0.2"
        private const val TUN_ADDRESS6 = "fdfe:dcba:9876::1"
        private const val TUN_PREFIX6 = 126
        private const val TUN_MTU = 9000

        /** VPN + 内核是否都在跑。 */
        @Volatile
        var running: Boolean = false
            private set

        /** 上一次启动失败的原因。 */
        @Volatile
        var lastError: String? = null
            private set

    }

    private val lifecycleExecutor = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "clashdeck-vpn-lifecycle").apply { isDaemon = true }
    }
    private val networkResetScheduler = Executors.newSingleThreadScheduledExecutor { runnable ->
        Thread(runnable, "clashdeck-net-reset").apply { isDaemon = true }
    }
    private val bootGeneration = AtomicLong(0L)
    @Volatile
    private var lastStartId: Int = 0
    @Volatile
    private var tunFd: Int = -1
    @Volatile
    private var activeTunStack: String? = null
    @Volatile
    private var activePort: Int = 9090
    @Volatile
    private var activeSecret: String? = null
    @Volatile
    private var socketProtector: CoreSocketProtector? = null
    @Volatile
    private var processResolver: CoreProcessResolver? = null
    @Volatile
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    @Volatile
    private var powerReceiver: BroadcastReceiver? = null
    @Volatile
    private var screenOffAtMs: Long = 0L
    @Volatile
    private var lastResetAtMs: Long = -1L
    @Volatile
    private var pendingResetTask: ScheduledFuture<*>? = null
    private val recoveryTracker = NetworkRecoveryTracker()
    private var fromAction: Boolean = false
    private var profileName: String = ""
    private var globalExit: String = ""
    private var trafficThread: Thread? = null
    @Volatile
    private var activeTrafficConnection: HttpURLConnection? = null
    private var notificationRates: String? = null
    private var lastNotificationAtMs: Long = 0L

    val currentTunFd: Int get() = tunFd
    val currentTunStack: String? get() = activeTunStack

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        lastStartId = startId
        when (intent?.action) {
            ACTION_STOP -> {
                val gen = bootGeneration.incrementAndGet()
                fromAction = intent.getBooleanExtra(EXTRA_FROM_ACTION, false)
                lifecycleExecutor.execute {
                    if (bootGeneration.get() != gen) return@execute
                    shutdown("用户断开")
                }
                return START_NOT_STICKY
            }

            ACTION_START -> {
                // 从磁贴 / 小组件 / 通知进来时 intent 里没有参数，读 App 内最后一次
                // 启动时的快照；完全没有快照说明从没在 App 里启动过。
                val stored = if (intent.getStringExtra(EXTRA_WORK_DIR) == null) {
                    RuntimePrefs.loadStart(this)
                } else {
                    null
                }
                val workDir = intent.getStringExtra(EXTRA_WORK_DIR)
                    ?: stored?.get("workDir") as? String
                    ?: filesDir.absolutePath
                val port = intent.getIntExtra(EXTRA_PORT, (stored?.get("port") as? Number)?.toInt() ?: 9090)
                val secret = intent.getStringExtra(EXTRA_SECRET) ?: stored?.get("secret") as? String
                val proxyMode = intent.getStringExtra(EXTRA_PROXY_MODE)
                    ?: stored?.get("proxyMode") as? String ?: "tun"
                val routeMode = intent.getStringExtra(EXTRA_ROUTE_MODE)
                    ?: stored?.get("routeMode") as? String ?: "all"
                val routeApps = intent.getStringArrayListExtra(EXTRA_ROUTE_APPS)
                    ?: ((stored?.get("routeApps") as? List<*>)?.mapNotNull { it as? String }
                        ?: emptyList())
                val mtu = intent.getIntExtra(EXTRA_MTU, (stored?.get("mtu") as? Number)?.toInt() ?: TUN_MTU)
                val tunAddress = intent.getStringExtra(EXTRA_TUN_ADDRESS)
                    ?: stored?.get("tunAddress") as? String
                val tunStack = intent.getStringExtra(EXTRA_TUN_STACK)
                    ?: stored?.get("tunStack") as? String
                    ?: RuntimeTemplate.tunStack(File(workDir))
                    ?: "gvisor"
                val ipv6 = intent.getBooleanExtra(EXTRA_IPV6, stored?.get("ipv6") as? Boolean ?: false)
                fromAction = intent.getBooleanExtra(EXTRA_FROM_ACTION, false)
                profileName = intent.getStringExtra(EXTRA_PROFILE_NAME)
                    ?: stored?.get("profileName") as? String ?: ""
                globalExit = intent.getStringExtra(EXTRA_GLOBAL_EXIT)
                    ?: stored?.get("globalExit") as? String ?: ""
                RuntimePrefs.saveStart(
                    this,
                    mapOf(
                        "workDir" to workDir,
                        "port" to port,
                        "secret" to secret,
                        "proxyMode" to proxyMode,
                        "routeMode" to routeMode,
                        "routeApps" to routeApps,
                        "mtu" to mtu,
                        "tunAddress" to tunAddress,
                        "tunStack" to tunStack,
                        "ipv6" to ipv6,
                        "profileName" to profileName,
                        "globalExit" to globalExit,
                    ),
                )
                RuntimePrefs.setKernel(this, RuntimePrefs.STATE_STARTING)
                stopTrafficUpdates()
                promoteToForeground()
                val gen = bootGeneration.incrementAndGet()
                lifecycleExecutor.execute {
                    if (bootGeneration.get() != gen) return@execute
                    boot(gen, File(workDir), port, secret, proxyMode, routeMode, routeApps, mtu, tunAddress, tunStack, ipv6)
                }
                return START_NOT_STICKY
            }
        }
        return START_NOT_STICKY
    }

    override fun onCreate() {
        super.onCreate()
        instance = this
    }

    override fun onRevoke() {
        val gen = bootGeneration.incrementAndGet()
        lifecycleExecutor.execute {
            if (bootGeneration.get() == gen) shutdown("系统撤销了 VPN 授权")
        }
        super.onRevoke()
    }

    override fun onDestroy() {
        bootGeneration.incrementAndGet()
        unregisterNetworkMonitor()
        MihomoCore.stop()
        stopTrafficUpdates()
        closeTun()
        running = false
        if (instance === this) instance = null
        if (!RuntimePrefs.isRunning(this) && RuntimePrefs.kernelState(this) != RuntimePrefs.STATE_ERROR) {
            RuntimePrefs.setKernel(this, RuntimePrefs.STATE_STOPPED)
        }
        lifecycleExecutor.shutdownNow()
        networkResetScheduler.shutdownNow()
        super.onDestroy()
    }

    fun onCoreExited(code: Int) {
        val gen = bootGeneration.get()
        lifecycleExecutor.execute {
            if (bootGeneration.get() != gen || MihomoCore.isRunning) return@execute
            val message = "内核意外退出（code=$code）"
            lastError = message
            running = false
            stopTrafficUpdates()
            unregisterNetworkMonitor()
            closeTun()
            RuntimePrefs.setKernel(this, RuntimePrefs.STATE_ERROR, error = message)
            runCatching {
                refreshNotification(force = true)
                ClashTileService.refresh(this)
                ClashWidgetProvider.refresh(this)
            }
            stopForegroundCompat()
            stopSelfCompat()
        }
    }

    // ----------------------------------------------------------------- 启动

    private fun boot(
        gen: Long,
        workDir: File,
        port: Int,
        secret: String?,
        proxyMode: String,
        routeMode: String,
        routeApps: List<String>,
        mtu: Int,
        tunAddress: String?,
        tunStack: String,
        ipv6: Boolean,
    ) {
        lastError = null
        activePort = port
        activeSecret = secret
        RuntimeBridge.notifyState("starting")
        try {
            workDir.mkdirs()
            unregisterNetworkMonitor()
            MihomoCore.stop()
            closeTun()
            if (bootGeneration.get() != gen) return

            // 仅代理端口模式：不建 TUN，内核只开 mixed-port / REST。
            if (proxyMode == "port") {
                activeTunStack = null
                val resolver = CoreProcessResolver(this)
                processResolver = resolver
                MihomoCore.log("仅代理端口模式：跳过 TUN")
                RuntimeBridge.requestConfig(0, port, secret, tunStack) { yaml ->
                    lifecycleExecutor.execute {
                        if (bootGeneration.get() != gen) return@execute
                        startCore(gen, workDir, yaml, 0, port, secret, resolver = resolver)
                    }
                }
                return
            }

            val systemTcp = tunStack == "system" || tunStack == "mixed"
            val descriptor = establishTun(routeMode, routeApps, mtu, tunAddress, ipv6, systemTcp)
            if (descriptor == null) {
                fail("建立 VPN 失败：没有拿到授权或系统拒绝")
                return
            }
            if (bootGeneration.get() != gen) {
                runCatching { descriptor.close() }
                return
            }
            val fd = handOver(descriptor)
            activeTunStack = tunStack
            val protector = if (systemTcp) CoreSocketProtector(this) else null
            socketProtector = protector
            val resolver = CoreProcessResolver(this)
            processResolver = resolver
            registerNetworkMonitor()
            MihomoCore.log("TUN 已建立，fd=$fd，协议栈=$tunStack")
            RuntimeBridge.requestConfig(fd, port, secret, tunStack) { yaml ->
                lifecycleExecutor.execute {
                    if (bootGeneration.get() != gen) return@execute
                    startCore(gen, workDir, yaml, fd, port, secret, protector, resolver)
                }
            }
        } catch (t: Throwable) {
            fail("启动异常：${t.message}")
        }
    }

    private fun startCore(
        gen: Long,
        workDir: File,
        yaml: String?,
        tunFd: Int,
        port: Int,
        secret: String?,
        protector: CoreSocketProtector? = null,
        resolver: CoreProcessResolver? = null,
    ) {
        try {
            if (bootGeneration.get() != gen) return
            if (processResolver !== resolver) return
            if (tunFd > 0 && (this.tunFd != tunFd || socketProtector !== protector)) return
            // Flutter engine 不在（从磁贴 / 小组件冷启动）时拿不到 Dart 现算的
            // 配置：用 App 内启动时留下的 tpl + 本次真实 fd 回填。
            val fromEngine = yaml?.takeIf { it.isNotBlank() }
            val resolved = fromEngine ?: RuntimeTemplate.materialize(workDir, tunFd)
            if (resolved == null) {
                fail("缺少运行配置模板，请先在 App 内启动一次内核")
                return
            }
            MihomoCore.log(
                if (fromEngine != null) {
                    "运行配置来自 Dart 回调（tun fd=$tunFd）"
                } else {
                    "冷启动：Dart 引擎不可用，改用 runtime.yaml.tpl（tun fd=$tunFd）"
                },
            )
            val configFile = File(workDir, "runtime.yaml")
            configFile.writeText(resolved)
            val binary = File(applicationInfo.nativeLibraryDir, "libmihomo.so")
            val error = MihomoCore.start(binary, workDir, configFile, tunFd, protector?.name, resolver?.name)
            if (error != null) {
                fail(error)
            } else {
                val pid = MihomoCore.pid
                running = true
                RuntimePrefs.setKernel(this, RuntimePrefs.STATE_RUNNING, pid = pid)
                runCatching { refreshNotification(force = true); ClashWidgetProvider.refresh(this) }
                startTrafficUpdates(port, secret, pid)
                RuntimeBridge.notifyState("running", pid = pid)
            }
        } catch (t: Throwable) {
            fail("写入配置或启动内核失败：${t.message}")
        }
    }

    private fun networkPriority(
        cm: ConnectivityManager,
        network: Network,
        caps: NetworkCapabilities? = null,
    ): Int {
        val capabilities = caps ?: runCatching { cm.getNetworkCapabilities(network) }.getOrNull()
        return when {
            capabilities == null -> NetworkRecoveryTracker.PRIORITY_OTHER
            capabilities.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) ->
                NetworkRecoveryTracker.PRIORITY_ETHERNET
            capabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ->
                NetworkRecoveryTracker.PRIORITY_WIFI
            capabilities.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) ->
                NetworkRecoveryTracker.PRIORITY_CELLULAR
            else -> NetworkRecoveryTracker.PRIORITY_OTHER
        }
    }

    private fun registerNetworkMonitor() {
        unregisterNetworkMonitor()
        val cm = getSystemService(ConnectivityManager::class.java)
        screenOffAtMs = 0L
        lastResetAtMs = -1L
        synchronized(recoveryTracker) { recoveryTracker.clear() }
        // 保持 underlying networks 为 null（让系统自动跟踪物理网络，确保 QQ 等应用拿到 VALIDATED 能力），
        // 只监听物理互联网变化以重建过期连接和出站池。
        runCatching { setUnderlyingNetworks(null) }
        if (cm != null) {
            val request = NetworkRequest.Builder()
                .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
                .build()
            val callback = object : ConnectivityManager.NetworkCallback() {
                override fun onAvailable(network: Network) {
                    val priority = networkPriority(cm, network)
                    val reason = synchronized(recoveryTracker) {
                        recoveryTracker.onAvailable(network.networkHandle, priority)
                    }
                    if (reason != null) {
                        MihomoCore.log("${reason}，准备重建内核连接与出站池")
                        scheduleCoreNetworkReset(reason)
                    }
                }

                override fun onCapabilitiesChanged(
                    network: Network,
                    networkCapabilities: NetworkCapabilities,
                ) {
                    val priority = networkPriority(cm, network, networkCapabilities)
                    val reason = synchronized(recoveryTracker) {
                        recoveryTracker.onCapabilitiesChanged(network.networkHandle, priority)
                    }
                    if (reason != null) {
                        MihomoCore.log("${reason}，准备重建内核连接与出站池")
                        scheduleCoreNetworkReset(reason)
                    }
                }

                override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
                    val addresses = linkProperties.linkAddresses
                        .mapNotNull { it.address.hostAddress }
                        .sorted()
                        .joinToString(",")
                    val reason = synchronized(recoveryTracker) {
                        recoveryTracker.onLinkPropertiesChanged(network.networkHandle, addresses)
                    }
                    if (reason != null) {
                        MihomoCore.log("物理网络地址变化，准备重建内核连接与出站池")
                        scheduleCoreNetworkReset(reason)
                    }
                }

                override fun onLost(network: Network) {
                    val reason = synchronized(recoveryTracker) {
                        recoveryTracker.onLost(network.networkHandle)
                    }
                    if (reason != null) {
                        MihomoCore.log("${reason}，准备重建内核连接与出站池")
                        scheduleCoreNetworkReset(reason)
                    }
                }
            }
            runCatching {
                cm.registerNetworkCallback(request, callback)
                networkCallback = callback
            }.onFailure {
                MihomoCore.log("注册网络状态监听失败（忽略）：${it.message}")
            }
        }
        val filter = IntentFilter().apply {
            addAction(PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED)
            addAction(Intent.ACTION_SCREEN_OFF)
            addAction(Intent.ACTION_SCREEN_ON)
        }
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                if (!running || !MihomoCore.isRunning) return
                when (intent?.action) {
                    PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED -> {
                        val pm = getSystemService(PowerManager::class.java)
                        if (pm != null && !pm.isDeviceIdleMode) {
                            MihomoCore.log("退出低电耗模式，准备恢复内核连接与出站池")
                            scheduleCoreNetworkReset("退出低电耗模式", delayMs = 300L, minCooldownMs = 10_000L)
                        }
                    }
                    Intent.ACTION_SCREEN_OFF -> {
                        screenOffAtMs = SystemClock.elapsedRealtime()
                    }
                    Intent.ACTION_SCREEN_ON -> {
                        val offAt = screenOffAtMs
                        screenOffAtMs = 0L
                        if (offAt > 0L && SystemClock.elapsedRealtime() - offAt >= 60_000L) {
                            MihomoCore.log("长时熄屏唤醒，准备刷新内核出站连接")
                            scheduleCoreNetworkReset("长时熄屏唤醒", delayMs = 300L, minCooldownMs = 15_000L)
                        }
                    }
                }
            }
        }
        runCatching {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(receiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                @Suppress("UnspecifiedRegisterReceiverFlag")
                registerReceiver(receiver, filter)
            }
            powerReceiver = receiver
        }.onFailure {
            MihomoCore.log("注册休眠状态监听失败（忽略）：${it.message}")
        }
    }

    private fun unregisterNetworkMonitor() {
        pendingResetTask?.cancel(false)
        pendingResetTask = null
        screenOffAtMs = 0L
        lastResetAtMs = -1L
        synchronized(recoveryTracker) { recoveryTracker.clear() }
        val callback = networkCallback
        networkCallback = null
        if (callback != null) {
            val cm = getSystemService(ConnectivityManager::class.java)
            runCatching { cm?.unregisterNetworkCallback(callback) }
        }
        val receiver = powerReceiver
        powerReceiver = null
        if (receiver != null) {
            runCatching { unregisterReceiver(receiver) }
        }
    }

    fun onCoreLogLine(line: String) {
        if (!running || !MihomoCore.isRunning) return
        val now = SystemClock.elapsedRealtime()
        val trigger = synchronized(recoveryTracker) {
            recoveryTracker.recordDialTimeout(line, now)
        }
        if (trigger) {
            MihomoCore.log("检测到连续拨号超时，触发内核出站池与连接自愈")
            scheduleCoreNetworkReset("连续拨号超时", delayMs = 200L, minCooldownMs = 30_000L)
        }
    }

    private fun scheduleCoreNetworkReset(
        reason: String,
        delayMs: Long = 500L,
        minCooldownMs: Long = 5_000L,
    ) {
        val now = SystemClock.elapsedRealtime()
        val lastAt = lastResetAtMs
        if (lastAt >= 0L && now - lastAt < minCooldownMs) return
        pendingResetTask?.cancel(false)
        pendingResetTask = networkResetScheduler.schedule({
            if (!running || !MihomoCore.isRunning) return@schedule
            val execNow = SystemClock.elapsedRealtime()
            val prevReset = lastResetAtMs
            if (prevReset >= 0L && execNow - prevReset < minCooldownMs) return@schedule
            lastResetAtMs = execNow
            val port = activePort
            val secret = activeSecret
            MihomoCore.log("执行网络状态恢复（$reason）")
            resetMihomoEndpoint(port, secret, "DELETE", "/connections")
            resetMihomoEndpoint(port, secret, "POST", "/cache/dns/flush")
            resetMihomoEndpoint(
                port,
                secret,
                "PUT",
                "/configs?force=false",
                body = "{\"path\":\"\",\"payload\":\"\"}",
                readTimeoutMs = 15_000,
            )
        }, delayMs, TimeUnit.MILLISECONDS)
    }

    private fun resetMihomoEndpoint(
        port: Int,
        secret: String?,
        method: String,
        path: String,
        body: String? = null,
        readTimeoutMs: Int = 3_000,
    ) {
        var conn: HttpURLConnection? = null
        try {
            conn = (URL("http://127.0.0.1:$port$path").openConnection(Proxy.NO_PROXY) as HttpURLConnection).apply {
                requestMethod = method
                connectTimeout = 2_000
                readTimeout = readTimeoutMs
                instanceFollowRedirects = false
                if (!secret.isNullOrEmpty()) setRequestProperty("Authorization", "Bearer $secret")
                if (body != null) {
                    doOutput = true
                    setRequestProperty("Content-Type", "application/json")
                }
            }
            if (body != null) {
                conn.outputStream.use { it.write(body.toByteArray(Charsets.UTF_8)) }
            }
            val code = conn.responseCode
            if (code >= 400) {
                MihomoCore.log("网络恢复接口返回异常（$method $path -> HTTP $code）")
            }
        } catch (t: Throwable) {
            MihomoCore.log("网络恢复接口调用失败（$method $path，忽略）：${t.message}")
        } finally {
            conn?.disconnect()
        }
    }

    /// 解析 Dart 传来的 `ip/prefix`，缺省 / 非法时退回常量（198.18.0.1/30）。
    private fun parseTunAddress(raw: String?): Pair<String, Int> {
        val text = raw?.trim().orEmpty()
        if (text.isEmpty()) return TUN_ADDRESS to TUN_PREFIX
        val slash = text.indexOf('/')
        if (slash <= 0) return text to TUN_PREFIX
        val ip = text.substring(0, slash)
        val prefix = text.substring(slash + 1).toIntOrNull()
        if (ip.isBlank() || prefix == null || prefix !in 1..32) {
            MihomoCore.log("tunAddress 无法解析（$text），退回 $TUN_ADDRESS/$TUN_PREFIX")
            return TUN_ADDRESS to TUN_PREFIX
        }
        return ip to prefix
    }

    private fun tunDnsFor(tunIp: String): String {
        val parts = tunIp.split('.')
        if (parts.size == 4) {
            val last = parts[3].toIntOrNull()
            if (last != null && last in 1..253) {
                return "${parts[0]}.${parts[1]}.${parts[2]}.${last + 1}"
            }
        }
        return TUN_DNS
    }

    private fun establishTun(
        routeMode: String,
        routeApps: List<String>,
        mtu: Int,
        tunAddress: String?,
        ipv6: Boolean,
        systemTcp: Boolean,
    ): ParcelFileDescriptor? {
        // 地址要和内核算出来的一致，否则 system / mixed 栈 bind 会失败。
        val (tunIp, tunPrefix) = parseTunAddress(tunAddress)
        val builder = Builder()
            .setSession("ClashDeck")
            .setMtu(if (mtu > 0) mtu else TUN_MTU)
            .addAddress(tunIp, tunPrefix)
            .addDnsServer(tunDnsFor(tunIp))
            .addRoute("0.0.0.0", 0)

        // 系统 TCP 的回包需要走本 VPN。出站套接字经 protect() 走上游网络。
        // gVisor 的 TCP 在用户态处理，继续排除本应用。
        var allowApplied = 0
        if (routeMode == "allow" && routeApps.isNotEmpty()) {
            routeApps.forEach { pkg ->
                try {
                    builder.addAllowedApplication(pkg)
                    allowApplied++
                } catch (t: Throwable) {
                    MihomoCore.log("加入代理名单失败($pkg)：${t.message}")
                }
            }
        }
        if (allowApplied > 0 && systemTcp) {
            builder.addAllowedApplication(packageName)
        } else if (allowApplied == 0) {
            if (!systemTcp) builder.addDisallowedApplication(packageName)
            if (routeMode == "block") {
                routeApps.filterNot { systemTcp && it == packageName }.forEach { pkg ->
                    try {
                        builder.addDisallowedApplication(pkg)
                    } catch (t: Throwable) {
                        MihomoCore.log("排除应用失败($pkg)：${t.message}")
                    }
                }
            }
        }
        MihomoCore.log(
            "TUN 路由：mode=$routeMode，名单=${routeApps.size}，实际允许=$allowApplied，mtu=${if (mtu > 0) mtu else TUN_MTU}",
        )
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            builder.setMetered(false)
        }
        // IPv6 可选：只有配置 ipv6: true 才加，否则 v6 流量会被吸进 tun 后丢弃。
        if (ipv6) {
            try {
                builder.addAddress(TUN_ADDRESS6, TUN_PREFIX6)
                builder.addRoute("::", 0)
            } catch (t: Throwable) {
                MihomoCore.log("IPv6 路由添加失败（忽略）：${t.message}")
            }
        } else {
            MihomoCore.log("IPv6 未启用：不添加 v6 地址与路由")
        }
        return builder.establish()
    }

    /** 清掉 CLOEXEC 再 detach，子进程才能继承这个 fd。 */
    private fun handOver(descriptor: ParcelFileDescriptor): Int {
        try {
            Os.fcntlInt(descriptor.fileDescriptor, OsConstants.F_SETFD, 0)
        } catch (t: Throwable) {
            MihomoCore.log("清除 CLOEXEC 失败：${t.message}")
        }
        val fd = descriptor.detachFd()
        tunFd = fd
        return fd
    }

    private fun fail(message: String) {
        lastError = message
        running = false
        RuntimePrefs.setKernel(this, RuntimePrefs.STATE_ERROR, error = message)
        runCatching { refreshNotification(force = true); ClashWidgetProvider.refresh(this) }
        MihomoCore.log("启动失败：$message")
        RuntimeBridge.notifyState("error", message = message)
        // 失败后的收尾不再发 "stopped"，否则会把刚报的错误状态冲掉。
        shutdown(null, notify = false)
    }

    private fun shutdown(reason: String?, notify: Boolean = true) {
        unregisterNetworkMonitor()
        MihomoCore.stop()
        stopTrafficUpdates()
        closeTun()
        running = false
        activeTunStack = null
        if (reason != null) MihomoCore.log("内核停止：$reason")
        if (notify) RuntimeBridge.notifyState("stopped", message = reason)
        if (lastError == null) {
            RuntimePrefs.setKernel(this, RuntimePrefs.STATE_STOPPED)
            runCatching {
                ClashTileService.refresh(this)
                ClashWidgetProvider.refresh(this)
            }
        }
        stopForegroundCompat()
        stopSelfCompat()
        if (fromAction) {
            // 磁贴 / 小组件 / 通知发起的停止：确认内核已退出后再结束进程。
            fromAction = false
            Process.killProcess(Process.myPid())
        }
    }

    private fun stopSelfCompat() {
        val id = lastStartId
        if (id > 0) stopSelf(id) else stopSelf()
    }

    private fun closeTun() {
        val resolver = processResolver
        processResolver = null
        resolver?.close()
        val protector = socketProtector
        socketProtector = null
        protector?.close()
        val fd = tunFd
        tunFd = -1
        if (fd >= 0) {
            try {
                // Os.close 要 FileDescriptor，这里只有 raw fd：adoptFd 接管后关闭。
                ParcelFileDescriptor.adoptFd(fd).close()
            } catch (t: Throwable) {
                MihomoCore.log("关闭 TUN fd 失败：${t.message}")
            }
        }
    }

    // ------------------------------------------------------------- 前台通知

    @Synchronized
    private fun startTrafficUpdates(port: Int, secret: String?, pid: Int) {
        if (pid <= 0 || MihomoCore.pid != pid || !RuntimePrefs.isRunning(this)) return
        stopTrafficUpdates()
        val thread = Thread({ watchTraffic(port, secret, pid) }, "clashdeck-traffic")
        thread.isDaemon = true
        trafficThread = thread
        thread.start()
    }

    @Synchronized
    private fun stopTrafficUpdates() {
        trafficThread?.interrupt()
        trafficThread = null
        activeTrafficConnection?.let { conn ->
            runCatching { conn.disconnect() }
        }
        activeTrafficConnection = null
        notificationRates = null
    }

    /** 直接订阅内核的速率流，冷启动和界面退到后台时也能更新通知。 */
    private fun watchTraffic(port: Int, secret: String?, pid: Int) {
        val thread = Thread.currentThread()
        val url = URL("http://127.0.0.1:$port/traffic")
        while (!thread.isInterrupted && MihomoCore.pid == pid) {
            val connection = (url.openConnection(Proxy.NO_PROXY) as HttpURLConnection).apply {
                connectTimeout = 2_000
                readTimeout = 5_000
                instanceFollowRedirects = false
                if (!secret.isNullOrEmpty()) setRequestProperty("Authorization", "Bearer $secret")
            }
            activeTrafficConnection = connection
            try {
                if (connection.responseCode == HttpURLConnection.HTTP_OK) {
                    connection.inputStream.bufferedReader().use { reader ->
                        while (!thread.isInterrupted && MihomoCore.pid == pid) {
                            val line = reader.readLine() ?: break
                            val sample = try {
                                JSONObject(line)
                            } catch (_: JSONException) {
                                continue
                            }
                            val down = formatRate(sample.optLong("down"))
                            val up = formatRate(sample.optLong("up"))
                            updateNotificationRates(thread, "↓ $down  ·  ↑ $up")
                        }
                    }
                }
            } catch (_: IOException) {
                // 内核 REST 可能还在启动，或在重载配置期间断流。
            } finally {
                if (activeTrafficConnection === connection) activeTrafficConnection = null
                connection.disconnect()
            }
            updateNotificationRates(thread, null)
            if (MihomoCore.pid != pid) return
            try {
                Thread.sleep(1_000)
            } catch (_: InterruptedException) {
                return
            }
        }
    }

    @Synchronized
    private fun updateNotificationRates(thread: Thread, rates: String?) {
        if (trafficThread !== thread || notificationRates == rates) return
        val now = System.currentTimeMillis()
        if (rates != null && now - lastNotificationAtMs < 2_000L) return
        notificationRates = rates
        refreshNotification(force = rates == null)
    }

    private fun formatRate(bytesPerSecond: Long): String = when {
        bytesPerSecond < 1024L -> "${bytesPerSecond.coerceAtLeast(0)} B/s"
        bytesPerSecond < 1024L * 1024 -> String.format(Locale.ROOT, "%.1f KB/s", bytesPerSecond / 1024.0)
        bytesPerSecond < 1024L * 1024 * 1024 ->
            String.format(Locale.ROOT, "%.1f MB/s", bytesPerSecond / (1024.0 * 1024))
        else -> String.format(Locale.ROOT, "%.1f GB/s", bytesPerSecond / (1024.0 * 1024 * 1024))
    }

    @Synchronized
    private fun promoteToForeground() {
        ensureChannel()
        startForeground(NOTIFICATION_ID, buildNotification())
    }

    @Synchronized
    private fun refreshNotification(force: Boolean = false) {
        val now = System.currentTimeMillis()
        if (!force && now - lastNotificationAtMs < 2_000L) return
        lastNotificationAtMs = now
        val manager = getSystemService(NotificationManager::class.java)
        manager.notify(NOTIFICATION_ID, buildNotification())
    }

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = getSystemService(NotificationManager::class.java)
        if (manager.getNotificationChannel(CHANNEL_ID) == null) {
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "内核运行状态", NotificationManager.IMPORTANCE_LOW),
            )
        }
    }

    private fun buildNotification(): Notification {
        val open = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val stopIntent = Intent(this, ClashVpnService::class.java).apply {
            action = ACTION_STOP
            putExtra(EXTRA_FROM_ACTION, true)
        }
        val stop = PendingIntent.getService(
            this,
            1,
            stopIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val profile = RuntimePrefs.profileName(this)
        val exit = RuntimePrefs.globalExit(this)
        val state = RuntimePrefs.kernelState(this)
        val title = when (state) {
            RuntimePrefs.STATE_RUNNING -> "ClashDeck · 已连接"
            RuntimePrefs.STATE_STARTING -> "ClashDeck · 启动中"
            RuntimePrefs.STATE_STOPPING -> "ClashDeck · 正在停止"
            RuntimePrefs.STATE_ERROR -> "ClashDeck · 启动失败"
            else -> "ClashDeck · 未连接"
        }
        val detail = listOfNotNull(
            profile?.takeIf { it.isNotBlank() },
            exit?.takeIf { it.isNotBlank() },
        ).joinToString(" · ").ifBlank { "轻点打开 ClashDeck" }
        val rates = if (state == RuntimePrefs.STATE_RUNNING) notificationRates ?: "↓ —  ·  ↑ —" else null
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Notification.Builder(this, CHANNEL_ID)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(this)
        }
        if (rates != null) {
            builder.setStyle(Notification.BigTextStyle().bigText("$rates\n$detail"))
        }
        return builder
            .setContentTitle(title)
            .setContentText(rates ?: detail)
            .setSmallIcon(android.R.drawable.stat_sys_upload)
            .setContentIntent(open)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .addAction(
                android.R.drawable.ic_menu_close_clear_cancel,
                "停止",
                stop,
            )
            .build()
    }

    private fun stopForegroundCompat() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } else {
            @Suppress("DEPRECATION")
            stopForeground(true)
        }
    }
}
