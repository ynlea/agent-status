package com.qingya.qingya

import android.Manifest
import android.app.PendingIntent
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.PowerManager
import android.provider.Settings
import android.util.Log
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import com.qingya.qingya.monitor.MonitorConfigStore
import com.qingya.qingya.monitor.Notifier
import com.qingya.qingya.monitor.StatusMonitorService
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.security.MessageDigest

class MainActivity : FlutterActivity() {
    companion object {
        private const val CHANNEL = "qingya/monitor"
        private const val UPDATER_CHANNEL = "qingya/updater"
        private const val TAG = "QingyaMain"
        private const val REQ_POST_NOTIFICATIONS = 1001
        private const val UPDATE_NOTIF_ID = 9001
        private const val ACTION_INSTALL_READY_UPDATE = "com.qingya.qingya.INSTALL_READY_UPDATE"
        private const val EXTRA_INSTALL_APK_PATH = "install_apk_path"
    }

    private var pendingStartAfterPermission = false
    private var monitorChannel: MethodChannel? = null
    @Volatile
    private var flutterReadyForNotificationOpen = false
    @Volatile
    private var pendingNotificationTarget: Map<String, String>? = null
    @Volatile
    private var lastNotifiedApkPath: String? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, UPDATER_CHANNEL)
            .setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "installApk" -> {
                            val args = call.arguments as? Map<*, *> ?: emptyMap<Any, Any>()
                            val path = argString(args, "path")
                            if (path.isBlank()) {
                                result.error("bad_args", "path required", null)
                                return@setMethodCallHandler
                            }
                            installApk(path)
                            result.success(mapOf("ok" to true))
                        }
                        "fileSha256" -> {
                            val args = call.arguments as? Map<*, *> ?: emptyMap<Any, Any>()
                            val path = argString(args, "path")
                            if (path.isBlank()) {
                                result.success(null)
                                return@setMethodCallHandler
                            }
                            Thread {
                                val digest = runCatching { computeFileSha256(path) }.getOrNull()
                                runOnUiThread { result.success(digest) }
                            }.start()
                        }
                        "updateDownloadNotification" -> {
                            val args = call.arguments as? Map<*, *> ?: emptyMap<Any, Any>()
                            val title = argString(args, "title").ifBlank { "轻芽 · 正在后台下载更新" }
                            val detail = argString(args, "detail")
                            val progress = argInt(args, "progress", -1)
                            val max = argInt(args, "max", -1)
                            showUpdateProgressNotification(title, detail, progress, max)
                            result.success(true)
                        }
                        "showDownloadReadyNotification" -> {
                            val args = call.arguments as? Map<*, *> ?: emptyMap<Any, Any>()
                            val tag = argString(args, "tag")
                            val path = argString(args, "path")
                            showUpdateReadyNotification(tag, path)
                            result.success(true)
                        }
                        "cancelDownloadNotification" -> {
                            cancelUpdateNotification()
                            result.success(true)
                        }
                        else -> result.notImplemented()
                    }
                } catch (t: Throwable) {
                    Log.e(TAG, "updater ${call.method} failed: ${t.message}", t)
                    result.error("updater_error", t.message, null)
                }
            }
        val channel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
        monitorChannel = channel
        channel.setMethodCallHandler { call, result ->
                try {
                    when (call.method) {
                        "syncAndStart" -> {
                            val args = call.arguments as? Map<*, *> ?: emptyMap<Any, Any>()
                            val url = argString(args, "serverUrl")
                            val key = argString(args, "apiKey")
                            val notifyEnabled = argBool(args, "notifyEnabled", true)
                            val notifyRed = argBool(args, "notifyConfirm", true)
                            val notifyYellow = argBool(args, "notifyWorking", true)
                            val notifyGreen = argBool(args, "notifyDone", true)
                            val confirmLevel = MonitorConfigStore.normalizeLevel(
                                argString(args, "notifyConfirmLevel").takeIf { it.isNotEmpty() },
                                if (notifyRed) MonitorConfigStore.LEVEL_ALERT else MonitorConfigStore.LEVEL_OFF,
                            )
                            val workingLevel = MonitorConfigStore.normalizeLevel(
                                argString(args, "notifyWorkingLevel").takeIf { it.isNotEmpty() },
                                if (notifyYellow) MonitorConfigStore.LEVEL_SILENT else MonitorConfigStore.LEVEL_OFF,
                            )
                            val doneLevel = MonitorConfigStore.normalizeLevel(
                                argString(args, "notifyDoneLevel").takeIf { it.isNotEmpty() },
                                if (notifyGreen) MonitorConfigStore.LEVEL_ALERT else MonitorConfigStore.LEVEL_OFF,
                            )
                            val mutedMachines = argStringSet(args, "notifyMutedMachines", lowercase = false)
                            val mutedAgents = argStringSet(args, "notifyMutedAgents", lowercase = true)
                            val muteInForeground = argBool(args, "notifyMuteInForeground", true)
                            val dndEnabled = argBool(args, "notifyDndEnabled", false)
                            val dndStartMinute = argInt(args, "notifyDndStartMinute", 23 * 60).coerceIn(0, 1439)
                            val dndEndMinute = argInt(args, "notifyDndEndMinute", 8 * 60).coerceIn(0, 1439)
                            val dndAllowConfirm = argBool(args, "notifyDndAllowConfirm", true)
                            Log.i(TAG, "syncAndStart urlLen=${url.length} keyLen=${key.length} enabled=$notifyEnabled")
                            ensureNotificationPermission(requestIfNeeded = true)
                            Notifier(this).ensureChannel()
                            MonitorConfigStore.write(
                                this,
                                MonitorConfigStore.Config(
                                    serverUrl = url,
                                    key = key,
                                    notifyEnabled = notifyEnabled,
                                    confirmLevel = confirmLevel,
                                    workingLevel = workingLevel,
                                    doneLevel = doneLevel,
                                    mutedMachines = mutedMachines,
                                    mutedAgents = mutedAgents,
                                    muteInForeground = muteInForeground,
                                    dndEnabled = dndEnabled,
                                    dndStartMinute = dndStartMinute,
                                    dndEndMinute = dndEndMinute,
                                    dndAllowConfirm = dndAllowConfirm,
                                ),
                            )
                            if (url.isNotBlank() && key.isNotBlank()) {
                                pendingStartAfterPermission = !hasPostNotificationsPermission()
                                StatusMonitorService.start(this)
                                result.success(
                                    mapOf(
                                        "ok" to true,
                                        "started" to true,
                                        "notificationPermission" to hasPostNotificationsPermission(),
                                        "ignoringBatteryOptimizations" to isIgnoringBatteryOptimizations(),
                                    ),
                                )
                            } else {
                                pendingStartAfterPermission = false
                                StatusMonitorService.stop(this)
                                result.success(
                                    mapOf(
                                        "ok" to true,
                                        "started" to false,
                                        "notificationPermission" to hasPostNotificationsPermission(),
                                        "ignoringBatteryOptimizations" to isIgnoringBatteryOptimizations(),
                                    ),
                                )
                            }
                        }
                        "stop" -> {
                            pendingStartAfterPermission = false
                            StatusMonitorService.stop(this)
                            result.success(mapOf("ok" to true, "started" to false))
                        }
                        "status" -> {
                            val cfg = MonitorConfigStore.read(this)
                            result.success(
                                mapOf(
                                    "configured" to cfg.configured,
                                    "serverUrl" to cfg.serverUrl,
                                    "notificationPermission" to hasPostNotificationsPermission(),
                                    "ignoringBatteryOptimizations" to isIgnoringBatteryOptimizations(),
                                ),
                            )
                        }
                        "consumePendingNotification" -> {
                            flutterReadyForNotificationOpen = true
                            val target = pendingNotificationTarget
                            pendingNotificationTarget = null
                            result.success(target)
                        }
                        "sendTestNotification" -> {
                            if (!hasPostNotificationsPermission()) {
                                ensureNotificationPermission(requestIfNeeded = true)
                                result.success(
                                    mapOf(
                                        "ok" to false,
                                        "error" to "请先授予系统通知权限后再试",
                                    ),
                                )
                                return@setMethodCallHandler
                            }
                            Notifier(this).notifyTest()
                            result.success(mapOf("ok" to true))
                        }
                        "openNotificationSettings" -> {
                            result.success(openAppNotificationSettings())
                        }
                        "openBatteryOptimizationSettings" -> {
                            result.success(openBatteryOptimizationSettings())
                        }
                        else -> result.notImplemented()
                    }
                } catch (t: Throwable) {
                    Log.e(TAG, "channel ${call.method} failed: ${t.message}", t)
                    result.error("monitor_error", t.message, null)
                }
            }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        requestHighRefreshRate()
        ensureNotificationPermission(requestIfNeeded = true)
        ensureMonitorFromDisk("onCreate")
        handleUpdateInstallIntent(intent)
        handleNotificationOpenIntent(intent)
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        requestHighRefreshRate()
    }

    /// 优先锁定当前分辨率下的最高屏幕刷新率（90/120/144Hz），避免高刷与 LTPO 安卓机型回落到 60Hz。
    @Suppress("DEPRECATION")
    private fun requestHighRefreshRate() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
        runCatching {
            val currentDisplay = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                display ?: windowManager.defaultDisplay
            } else {
                windowManager.defaultDisplay
            } ?: return
            val active = currentDisplay.mode
            val best = currentDisplay.supportedModes
                .filter {
                    it.physicalWidth == active.physicalWidth &&
                        it.physicalHeight == active.physicalHeight
                }
                .maxByOrNull { it.refreshRate } ?: return
            val lp = window.attributes
            if (lp.preferredDisplayModeId != best.modeId ||
                kotlin.math.abs(lp.preferredRefreshRate - best.refreshRate) > 0.1f
            ) {
                lp.preferredDisplayModeId = best.modeId
                lp.preferredRefreshRate = best.refreshRate
                window.attributes = lp
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleUpdateInstallIntent(intent)
        handleNotificationOpenIntent(intent)
    }

    override fun onResume() {
        super.onResume()
        requestHighRefreshRate()
        MonitorConfigStore.setAppForeground(this, true)
        ensureMonitorFromDisk("onResume")
    }

    override fun onPause() {
        MonitorConfigStore.setAppForeground(this, false)
        super.onPause()
    }

    override fun onDestroy() {
        flutterReadyForNotificationOpen = false
        monitorChannel = null
        MonitorConfigStore.setAppForeground(this, false)
        super.onDestroy()
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode == REQ_POST_NOTIFICATIONS) {
            val granted = grantResults.isNotEmpty() &&
                grantResults[0] == PackageManager.PERMISSION_GRANTED
            Log.i(TAG, "POST_NOTIFICATIONS granted=$granted")
            if (granted || pendingStartAfterPermission) {
                ensureMonitorFromDisk("permissionResult")
            }
            pendingStartAfterPermission = false
        }
    }

    private fun ensureMonitorFromDisk(reason: String) {
        runCatching {
            val cfg = MonitorConfigStore.read(this)
            if (cfg.configured) {
                Log.i(TAG, "ensureMonitor ($reason) start")
                Notifier(this).ensureChannel()
                StatusMonitorService.start(this)
            }
        }.onFailure {
            Log.e(TAG, "ensureMonitor ($reason) failed: ${it.message}", it)
        }
    }

    private fun hasPostNotificationsPermission(): Boolean {
        if (Build.VERSION.SDK_INT < 33) return true
        return ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.POST_NOTIFICATIONS,
        ) == PackageManager.PERMISSION_GRANTED
    }

    private fun ensureNotificationPermission(requestIfNeeded: Boolean) {
        if (Build.VERSION.SDK_INT < 33) return
        if (hasPostNotificationsPermission()) return
        if (!requestIfNeeded) return
        ActivityCompat.requestPermissions(
            this,
            arrayOf(Manifest.permission.POST_NOTIFICATIONS),
            REQ_POST_NOTIFICATIONS,
        )
    }

    private fun handleNotificationOpenIntent(intent: Intent?) {
        if (intent == null) return
        val fromNotif = intent.action == Notifier.ACTION_OPEN_FROM_NOTIFICATION ||
            intent.getBooleanExtra("from_notification", false)
        if (!fromNotif) return
        val machineId = intent.getStringExtra("machine_id")?.trim().orEmpty()
        val agent = intent.getStringExtra("agent")?.trim().orEmpty()
        val sessionId = intent.getStringExtra("session_id")?.trim().orEmpty()
        // 消费完立刻清掉 Intent 附加参数，避免旋转屏幕或重建 Activity 时重复跳转。
        intent.removeExtra("from_notification")
        intent.removeExtra("machine_id")
        intent.removeExtra("agent")
        intent.removeExtra("session_id")
        intent.removeExtra("state")
        if (machineId.isEmpty() || agent.isEmpty() || sessionId.isEmpty()) return

        val target = mapOf(
            "machineId" to machineId,
            "agent" to agent,
            "sessionId" to sessionId,
        )
        val ch = monitorChannel
        if (flutterReadyForNotificationOpen && ch != null) {
            runOnUiThread {
                runCatching { ch.invokeMethod("openNotificationSession", target) }
            }
        } else {
            pendingNotificationTarget = target
        }
    }

    private fun isIgnoringBatteryOptimizations(): Boolean {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return true
        return runCatching {
            val pm = getSystemService(PowerManager::class.java)
            pm?.isIgnoringBatteryOptimizations(packageName) == true
        }.getOrDefault(false)
    }

    private fun openAppNotificationSettings(): Boolean {
        val primary = Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
            putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        val fallback = Intent(
            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
            Uri.parse("package:$packageName"),
        ).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        return runCatching {
            startActivity(primary)
            true
        }.recoverCatching {
            startActivity(fallback)
            true
        }.getOrDefault(false)
    }

    private fun openBatteryOptimizationSettings(): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M && !isIgnoringBatteryOptimizations()) {
            val direct = Intent(
                Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS,
                Uri.parse("package:$packageName"),
            ).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            if (runCatching { startActivity(direct); true }.getOrDefault(false)) {
                return true
            }
        }
        val listIntent = Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        val fallback = Intent(
            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
            Uri.parse("package:$packageName"),
        ).apply {
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        }
        return runCatching {
            startActivity(listIntent)
            true
        }.recoverCatching {
            startActivity(fallback)
            true
        }.getOrDefault(false)
    }

    private fun installApk(path: String) {
        val file = File(path)
        if (!file.exists() || !file.canRead()) {
            throw IllegalStateException("安装包不存在或不可读")
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            if (!packageManager.canRequestPackageInstalls()) {
                val settings = Intent(
                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.parse("package:$packageName"),
                )
                settings.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                startActivity(settings)
                throw IllegalStateException("请允许安装未知应用后重试")
            }
        }
        val uri = FileProvider.getUriForFile(
            this,
            "$packageName.fileprovider",
            file,
        )
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, "application/vnd.android.package-archive")
            addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        startActivity(intent)
    }

    private fun handleUpdateInstallIntent(intent: Intent?) {
        if (intent?.action != ACTION_INSTALL_READY_UPDATE) return
        val path = intent.getStringExtra(EXTRA_INSTALL_APK_PATH)?.trim().orEmpty()
        // 仅允许安装本次下载完成并由本应用记录在内存中的缓存包，防止外部 Intent 伪造路径。
        if (path.isEmpty() || path != lastNotifiedApkPath) return
        intent.removeExtra(EXTRA_INSTALL_APK_PATH)
        cancelUpdateNotification()
        runCatching { installApk(path) }.onFailure {
            Log.w(TAG, "install from ready notification failed: ${it.message}")
        }
    }

    private fun computeFileSha256(path: String): String? {
        val file = File(path)
        if (!file.exists() || !file.isFile) return null
        val md = MessageDigest.getInstance("SHA-256")
        val buf = ByteArray(64 * 1024)
        file.inputStream().use { input ->
            while (true) {
                val n = input.read(buf)
                if (n <= 0) break
                md.update(buf, 0, n)
            }
        }
        return md.digest().joinToString("") { "%02x".format(it) }
    }

    private fun showUpdateProgressNotification(
        title: String,
        detail: String,
        progress: Int,
        max: Int,
    ) {
        if (!hasPostNotificationsPermission()) return
        Notifier(this).ensureChannel()
        val openIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_CLEAR_TOP or
                Intent.FLAG_ACTIVITY_SINGLE_TOP
        }
        val pi = PendingIntent.getActivity(
            this,
            UPDATE_NOTIF_ID,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val indeterminate = max <= 0 || progress < 0
        val builder = NotificationCompat.Builder(this, Notifier.ONGOING_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_qingya)
            .setContentTitle(title)
            .setContentText(detail.ifBlank { "正在下载更新包…" })
            .setColor(ContextCompat.getColor(this, R.color.qingya_brand))
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setCategory(NotificationCompat.CATEGORY_PROGRESS)
            .setProgress(if (indeterminate) 0 else max, if (indeterminate) 0 else progress, indeterminate)
            .setContentIntent(pi)
        runCatching {
            NotificationManagerCompat.from(this).notify(UPDATE_NOTIF_ID, builder.build())
        }
    }

    private fun showUpdateReadyNotification(tag: String, path: String) {
        if (!hasPostNotificationsPermission()) return
        Notifier(this).ensureChannel()
        lastNotifiedApkPath = path.takeIf { it.isNotBlank() }
        val openIntent = Intent(this, MainActivity::class.java).apply {
            action = ACTION_INSTALL_READY_UPDATE
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_CLEAR_TOP or
                Intent.FLAG_ACTIVITY_SINGLE_TOP
            if (path.isNotBlank()) {
                putExtra(EXTRA_INSTALL_APK_PATH, path)
            }
        }
        val pi = PendingIntent.getActivity(
            this,
            UPDATE_NOTIF_ID + 1,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val label = if (tag.isNotBlank()) "轻芽 $tag 已下载完成" else "轻芽新版本已下载完成"
        val builder = NotificationCompat.Builder(this, Notifier.SILENT_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_qingya)
            .setContentTitle(label)
            .setContentText("点击立即安装更新")
            .setColor(ContextCompat.getColor(this, R.color.qingya_done))
            .setAutoCancel(true)
            .setOngoing(false)
            .setPriority(NotificationCompat.PRIORITY_DEFAULT)
            .setCategory(NotificationCompat.CATEGORY_STATUS)
            .setContentIntent(pi)
        runCatching {
            NotificationManagerCompat.from(this).notify(UPDATE_NOTIF_ID, builder.build())
        }
    }

    private fun cancelUpdateNotification() {
        runCatching {
            NotificationManagerCompat.from(this).cancel(UPDATE_NOTIF_ID)
        }
    }

    private fun argString(args: Map<*, *>, key: String): String {
        val v = args[key] ?: return ""
        return v.toString().trim()
    }

    private fun argBool(args: Map<*, *>, key: String, default: Boolean): Boolean {
        return when (val v = args[key]) {
            is Boolean -> v
            is String -> v.equals("true", ignoreCase = true)
            is Number -> v.toInt() != 0
            else -> default
        }
    }

    private fun argInt(args: Map<*, *>, key: String, default: Int): Int {
        return when (val v = args[key]) {
            is Number -> v.toInt()
            is String -> v.trim().toIntOrNull() ?: default
            else -> default
        }
    }

    private fun argStringSet(args: Map<*, *>, key: String, lowercase: Boolean): Set<String> {
        val raw = args[key] as? Iterable<*> ?: return emptySet()
        val out = LinkedHashSet<String>()
        for (item in raw) {
            val s = item?.toString()?.trim().orEmpty()
            if (s.isNotEmpty()) {
                out.add(if (lowercase) s.lowercase() else s)
            }
        }
        return out
    }
}
