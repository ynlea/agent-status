package com.qingya.qingya.monitor

import android.app.Notification
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.BufferOverflow
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Dedicated `:monitor` process service.
 * Owns WebSocket + alert notifications so UI process freeze/kill cannot drop delivery.
 */
class StatusMonitorService : Service() {
    companion object {
        private const val TAG = "QingyaMonitor"
        private const val ONGOING_ID = Notifier.ONGOING_NOTIF_ID
        private const val WATCHDOG_INTERVAL_MS = 15_000L
        private const val STATS_FALLBACK_INTERVAL_MS = 60_000L
        private const val STATS_EVENT_MIN_GAP_MS = 8_000L
        private const val NOTIFY_WAKELOCK_MS = 2_500L

        fun start(context: Context) {
            runCatching {
                ContextCompat.startForegroundService(
                    context.applicationContext,
                    Intent(context.applicationContext, StatusMonitorService::class.java),
                )
                Log.i(TAG, "start requested")
            }.onFailure { Log.e(TAG, "start failed: ${it.message}", it) }
        }

        fun stop(context: Context) {
            runCatching {
                context.applicationContext.stopService(
                    Intent(context.applicationContext, StatusMonitorService::class.java),
                )
            }
        }
    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private var jobs: Job? = null
    private lateinit var notifier: Notifier
    private lateinit var ws: WsClient
    private val statsFetcher = LiveStatsFetcher()
    private var wakeLock: PowerManager.WakeLock? = null
    private val connected = AtomicBoolean(false)
    private val statsRefreshRequests = MutableSharedFlow<Boolean>(
        extraBufferCapacity = 1,
        onBufferOverflow = BufferOverflow.DROP_OLDEST,
    )
    @Volatile private var lastUrl: String = ""
    @Volatile private var lastKey: String = ""
    @Volatile private var lastStats: LiveStats = LiveStats()
    @Volatile private var lastStatsFetchElapsedMs: Long = 0L
    @Volatile private var lastOngoingKey: String = ""
    @Volatile private var foregroundPromoted: Boolean = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        notifier = Notifier(this).also { it.ensureChannel() }
        ws = WsClient()
        promoteForeground(false, "启动中…", force = true)
        Log.i(TAG, "onCreate pid=${android.os.Process.myPid()}")

        jobs = scope.launch {
            // 串行节流刷新常驻通知统计：推送事件驱动为主，避免后台高频轮询耗电。
            launch {
                statsRefreshRequests.collect { urgent ->
                    val now = SystemClock.elapsedRealtime()
                    val elapsed = now - lastStatsFetchElapsedMs
                    if (!urgent && elapsed < STATS_EVENT_MIN_GAP_MS) {
                        delay(STATS_EVENT_MIN_GAP_MS - elapsed)
                    }
                    if (!connected.get()) return@collect
                    refreshStatsIfPossible()
                    lastStatsFetchElapsedMs = SystemClock.elapsedRealtime()
                    promoteForeground(connected.get(), statsDetail(connected.get()))
                }
            }
            launch {
                ws.events.collect { ev ->
                    when (ev) {
                        is WsEvent.Connected -> {
                            connected.set(ev.ok)
                            promoteForeground(ev.ok, statsDetail(ev.ok))
                            if (ev.ok) {
                                requestStatsRefresh(urgent = true)
                            }
                        }
                        is WsEvent.Failure -> {
                            connected.set(false)
                            promoteForeground(false, statsDetail(false))
                        }
                        is WsEvent.StatsDirty -> {
                            requestStatsRefresh(urgent = false)
                        }
                        is WsEvent.Notification -> {
                            // 仅在投递提醒的短窗口内短暂持锁，确保息屏时弹窗与震动稳定完成。
                            acquireBriefWakeLock()
                            val cfg = MonitorConfigStore.read(this@StatusMonitorService)
                            val level = cfg.resolveLevel(
                                payload = ev.payload,
                                isForeground = MonitorConfigStore.isAppForeground(this@StatusMonitorService),
                            )
                            when (level) {
                                MonitorConfigStore.LEVEL_ALERT ->
                                    notifier.notifyState(ev.payload, silent = false)
                                MonitorConfigStore.LEVEL_SILENT ->
                                    notifier.notifyState(ev.payload, silent = true)
                            }
                            requestStatsRefresh(urgent = true)
                        }
                    }
                }
            }
            while (isActive) {
                syncConnectionFromDisk()
                delay(WATCHDOG_INTERVAL_MS)
            }
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        promoteForeground(connected.get(), statsDetail(connected.get()), force = true)
        scope.launch {
            syncConnectionFromDisk(forceRefresh = true)
        }
        return START_STICKY
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        Log.i(TAG, "onTaskRemoved")
        start(applicationContext)
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        Log.i(TAG, "onDestroy")
        jobs?.cancel()
        scope.cancel()
        runCatching { ws.close() }
        releaseWakeLock()
        super.onDestroy()
    }

    private fun syncConnectionFromDisk(forceRefresh: Boolean = false) {
        val cfg = MonitorConfigStore.read(this)
        if (!cfg.configured) {
            lastStats = LiveStats()
            lastStatsFetchElapsedMs = 0L
            promoteForeground(false, "未配置服务（请在 App 内保存地址和密钥）")
            ws.close()
            lastUrl = ""
            lastKey = ""
            return
        }
        val changed = cfg.serverUrl != lastUrl || cfg.key != lastKey
        lastUrl = cfg.serverUrl
        lastKey = cfg.key
        if (changed || !connected.get()) {
            Log.i(TAG, "ws connect/changed=$changed")
            ws.connect(cfg.serverUrl, cfg.key)
            if (changed) {
                requestStatsRefresh(urgent = true)
            }
        } else {
            ws.ensureConnected()
            val stale = SystemClock.elapsedRealtime() - lastStatsFetchElapsedMs >= STATS_FALLBACK_INTERVAL_MS
            if (forceRefresh || stale) {
                requestStatsRefresh(urgent = forceRefresh)
            }
        }
    }

    private fun requestStatsRefresh(urgent: Boolean) {
        statsRefreshRequests.tryEmit(urgent)
    }

    private fun refreshStatsIfPossible() {
        val cfg = MonitorConfigStore.read(this)
        if (!cfg.configured) return
        val next = statsFetcher.fetch(cfg.serverUrl, cfg.key) ?: return
        lastStats = next
    }

    private fun statsDetail(isConnected: Boolean): String {
        val line = lastStats.summaryLine()
        return if (isConnected) line else "重连中 · $line"
    }

    private fun acquireBriefWakeLock() {
        runCatching {
            val pm = getSystemService(PowerManager::class.java) ?: return
            val wl = wakeLock ?: pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "qingya:notify").apply {
                setReferenceCounted(false)
                wakeLock = this
            }
            wl.acquire(NOTIFY_WAKELOCK_MS)
        }
    }

    private fun releaseWakeLock() {
        runCatching { wakeLock?.let { if (it.isHeld) it.release() } }
        wakeLock = null
    }

    private fun promoteForeground(isConnected: Boolean, detail: String, force: Boolean = false) {
        val key = "$isConnected|$detail"
        if (!force && foregroundPromoted && key == lastOngoingKey) return
        val notification = buildOngoing(isConnected, detail)
        try {
            val type = if (Build.VERSION.SDK_INT >= 34) {
                ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
            } else {
                0
            }
            ServiceCompat.startForeground(this, ONGOING_ID, notification, type)
            foregroundPromoted = true
            lastOngoingKey = key
        } catch (t: Throwable) {
            Log.e(TAG, "startForeground typed failed: ${t.message}")
            runCatching {
                startForeground(ONGOING_ID, notification)
                foregroundPromoted = true
                lastOngoingKey = key
            }
        }
    }

    private fun buildOngoing(isConnected: Boolean, detail: String): Notification {
        return notifier.buildOngoing(isConnected, detail)
    }
}
