package com.qingya.qingya.monitor

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.Typeface
import android.media.AudioAttributes
import android.media.RingtoneManager
import android.os.Build
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import android.text.SpannableStringBuilder
import android.text.Spanned
import android.text.style.StyleSpan
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import androidx.core.graphics.ColorUtils
import com.qingya.qingya.MainActivity
import com.qingya.qingya.R
import java.util.EnumMap

class Notifier(private val context: Context) {
    companion object {
        // Bump when channel defaults change — Android freezes channel settings after first create.
        const val CHANNEL_ID = "qingya_alert_v3"
        const val SILENT_CHANNEL_ID = "qingya_silent_v1"
        const val ONGOING_CHANNEL_ID = "qingya_ongoing_v2"
        const val ONGOING_NOTIF_ID = 42
        const val LATEST_STATE_NOTIF_ID = 100
        const val UPDATE_NOTIF_ID = 9001
        const val ACTION_OPEN_FROM_NOTIFICATION = "com.qingya.qingya.OPEN_FROM_NOTIFICATION"
        private val VIBRATE_PATTERN = longArrayOf(0, 220, 120, 220)
    }

    private val badgeCache = EnumMap<SessionState, Bitmap>(SessionState::class.java)

    fun ensureChannel() {
        val mgr = context.getSystemService(NotificationManager::class.java) ?: return
        // Drop older channel ids so users pick up new defaults.
        listOf("qingya_alert_v1", "qingya_alert_v2", "qingya_ongoing_v1").forEach { id ->
            runCatching { mgr.deleteNotificationChannel(id) }
        }

        val sound = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_NOTIFICATION)
        val audio = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_NOTIFICATION)
            .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
            .build()

        val alert = NotificationChannel(
            CHANNEL_ID,
            context.getString(R.string.qingya_channel_name),
            NotificationManager.IMPORTANCE_HIGH,
        ).apply {
            description = context.getString(R.string.qingya_channel_desc)
            enableVibration(true)
            vibrationPattern = VIBRATE_PATTERN
            enableLights(true)
            lightColor = ContextCompat.getColor(context, R.color.qingya_brand)
            setShowBadge(true)
            setSound(sound, audio)
            lockscreenVisibility = Notification.VISIBILITY_PUBLIC
        }
        mgr.createNotificationChannel(alert)

        val silent = NotificationChannel(
            SILENT_CHANNEL_ID,
            context.getString(R.string.qingya_silent_channel_name),
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = context.getString(R.string.qingya_silent_channel_desc)
            enableVibration(false)
            enableLights(false)
            setShowBadge(true)
            setSound(null, null)
            lockscreenVisibility = Notification.VISIBILITY_PUBLIC
        }
        mgr.createNotificationChannel(silent)

        val ongoing = NotificationChannel(
            ONGOING_CHANNEL_ID,
            context.getString(R.string.qingya_ongoing_channel_name),
            NotificationManager.IMPORTANCE_LOW,
        ).apply {
            description = context.getString(R.string.qingya_ongoing_channel_desc)
            enableVibration(false)
            setSound(null, null)
            setShowBadge(false)
        }
        mgr.createNotificationChannel(ongoing)
    }

    fun notifyState(payload: NotificationPayload, silent: Boolean = false) {
        ensureChannel()
        val formatted = NotificationFormatter.format(payload) ?: return
        val accent = accentColorRes(formatted.state)

        val openApp = openAppIntent(
            requestCode = LATEST_STATE_NOTIF_ID,
            machineId = payload.machineId,
            agent = payload.agent,
            sessionId = payload.sessionId,
            state = payload.state,
        )

        val bigText: CharSequence = if (formatted.expandedLead != null) {
            SpannableStringBuilder().apply {
                val leadEnd = formatted.expandedLead.length
                append(formatted.expandedLead)
                setSpan(
                    StyleSpan(Typeface.BOLD),
                    0,
                    leadEnd,
                    Spanned.SPAN_EXCLUSIVE_EXCLUSIVE,
                )
                append('\n')
                append(formatted.expandedBody)
            }
        } else {
            formatted.expandedBody
        }

        val bigStyle = NotificationCompat.BigTextStyle()
            .setBigContentTitle(formatted.title)
            .bigText(bigText)
        if (formatted.subText != null) {
            bigStyle.setSummaryText(formatted.subText)
        }

        val channelId = if (silent) SILENT_CHANNEL_ID else CHANNEL_ID
        val builder = NotificationCompat.Builder(context, channelId)
            .setSmallIcon(R.drawable.ic_stat_qingya)
            .setContentTitle(formatted.title)
            .setContentText(formatted.collapsedText)
            .setStyle(bigStyle)
            .setColor(ContextCompat.getColor(context, accent))
            .setColorized(false)
            .setPriority(if (silent) NotificationCompat.PRIORITY_LOW else NotificationCompat.PRIORITY_HIGH)
            .setCategory(NotificationCompat.CATEGORY_STATUS)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setAutoCancel(true)
            .setOnlyAlertOnce(silent)
            .setSilent(silent)
            .setBadgeIconType(NotificationCompat.BADGE_ICON_SMALL)
            .setContentIntent(openApp)
            .setTicker(formatted.ticker)
            .setWhen(System.currentTimeMillis())
            .setShowWhen(true)
            .setNumber(1)

        formatted.subText?.let { builder.setSubText(it) }

        if (!silent) {
            builder
                .setDefaults(NotificationCompat.DEFAULT_ALL)
                .setVibrate(VIBRATE_PATTERN)
        }

        stateBadge(formatted.state)?.let { builder.setLargeIcon(it) }

        val mgr = context.getSystemService(NotificationManager::class.java)
        prepareSingleSlot(
            mgr = mgr,
            targetChannelId = channelId,
            forceResetSlot = !silent,
        )
        runCatching {
            NotificationManagerCompat.from(context).notify(LATEST_STATE_NOTIF_ID, builder.build())
        }
        if (!silent) {
            vibrate()
        }
    }

    private fun accentColorRes(state: SessionState): Int = when (state) {
        SessionState.Confirm -> R.color.qingya_confirm
        SessionState.Working -> R.color.qingya_working
        SessionState.Done -> R.color.qingya_done
        SessionState.Idle -> R.color.qingya_brand
    }

    /**
     * 维护单槽位状态通知：
     * - 清理旧版本遗留的其他状态通知（不影响常驻监听与更新下载通知）；
     * - 强提醒或跨通道切换（静默 <-> 强提醒）时先取消同槽位旧通知，确保重新弹窗与通道生效。
     */
    private fun prepareSingleSlot(
        mgr: NotificationManager?,
        targetChannelId: String,
        forceResetSlot: Boolean,
    ) {
        if (mgr == null) return
        runCatching {
            var slotActive = false
            var channelChanged = false
            for (active in mgr.activeNotifications) {
                val id = active.id
                if (id == ONGOING_NOTIF_ID || id == UPDATE_NOTIF_ID) continue
                if (id == LATEST_STATE_NOTIF_ID) {
                    slotActive = true
                    if (active.notification?.channelId != targetChannelId) {
                        channelChanged = true
                    }
                } else {
                    mgr.cancel(active.tag, id)
                }
            }
            if (slotActive && (forceResetSlot || channelChanged)) {
                mgr.cancel(LATEST_STATE_NOTIF_ID)
            }
        }
    }

    private fun stateBadge(state: SessionState): Bitmap? {
        synchronized(badgeCache) {
            badgeCache[state]?.takeIf { !it.isRecycled }?.let { return it }
        }
        val badge = runCatching { drawStateBadge(state) }.getOrNull() ?: return null
        synchronized(badgeCache) {
            badgeCache[state] = badge
        }
        return badge
    }

    private fun drawStateBadge(state: SessionState): Bitmap {
        val size = runCatching {
            context.resources.getDimensionPixelSize(android.R.dimen.notification_large_icon_width)
        }.getOrDefault(128).coerceAtLeast(96)
        val bitmap = Bitmap.createBitmap(size, size, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        val cx = size / 2f
        val cy = size / 2f
        val fillColor = ContextCompat.getColor(context, accentColorRes(state))

        // 外层柔和光晕 + 内层实心状态圆底，深浅主题下边缘保持清晰且有呼吸留白。
        val haloPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.FILL
            color = ColorUtils.setAlphaComponent(fillColor, 38)
        }
        canvas.drawCircle(cx, cy, size * 0.46f, haloPaint)

        val coreRadius = size * 0.37f
        val corePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.FILL
            color = fillColor
        }
        canvas.drawCircle(cx, cy, coreRadius, corePaint)

        val glyphFill = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.FILL
            color = Color.WHITE
        }
        val glyphStroke = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            color = Color.WHITE
            strokeCap = Paint.Cap.ROUND
            strokeJoin = Paint.Join.ROUND
        }

        when (state) {
            SessionState.Confirm -> {
                glyphStroke.strokeWidth = coreRadius * 0.24f
                canvas.drawLine(
                    cx,
                    cy - coreRadius * 0.42f,
                    cx,
                    cy + coreRadius * 0.08f,
                    glyphStroke,
                )
                canvas.drawCircle(cx, cy + coreRadius * 0.40f, coreRadius * 0.135f, glyphFill)
            }
            SessionState.Working -> {
                val sidePaint = Paint(glyphFill).apply { alpha = 190 }
                val offset = coreRadius * 0.44f
                canvas.drawCircle(cx - offset, cy, coreRadius * 0.125f, sidePaint)
                canvas.drawCircle(cx, cy, coreRadius * 0.155f, glyphFill)
                canvas.drawCircle(cx + offset, cy, coreRadius * 0.125f, sidePaint)
            }
            SessionState.Done -> {
                glyphStroke.strokeWidth = coreRadius * 0.22f
                val path = Path().apply {
                    moveTo(cx - coreRadius * 0.38f, cy + coreRadius * 0.02f)
                    lineTo(cx - coreRadius * 0.10f, cy + coreRadius * 0.30f)
                    lineTo(cx + coreRadius * 0.42f, cy - coreRadius * 0.28f)
                }
                canvas.drawPath(path, glyphStroke)
            }
            SessionState.Idle -> Unit
        }
        return bitmap
    }

    /**
     * 发送一条复用单槽位新样式的测试通知，方便手机端在设置页一键验收权限与样式。
     */
    fun notifyTest() {
        ensureChannel()
        val title = "测试通知 · 轻芽"
        val subText = "本机测试"
        val body = "通知样式与提醒通道已就绪，点击可回到轻芽"
        val openApp = openAppIntent(requestCode = LATEST_STATE_NOTIF_ID)

        val bigStyle = NotificationCompat.BigTextStyle()
            .setBigContentTitle(title)
            .bigText(body)
            .setSummaryText(subText)

        val builder = NotificationCompat.Builder(context, CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_qingya)
            .setContentTitle(title)
            .setContentText(body)
            .setSubText(subText)
            .setStyle(bigStyle)
            .setColor(ContextCompat.getColor(context, R.color.qingya_done))
            .setColorized(false)
            .setPriority(NotificationCompat.PRIORITY_HIGH)
            .setCategory(NotificationCompat.CATEGORY_STATUS)
            .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)
            .setAutoCancel(true)
            .setOnlyAlertOnce(false)
            .setSilent(false)
            .setBadgeIconType(NotificationCompat.BADGE_ICON_SMALL)
            .setDefaults(NotificationCompat.DEFAULT_ALL)
            .setVibrate(VIBRATE_PATTERN)
            .setContentIntent(openApp)
            .setTicker(title)
            .setWhen(System.currentTimeMillis())
            .setShowWhen(true)
            .setNumber(1)

        stateBadge(SessionState.Done)?.let { builder.setLargeIcon(it) }

        val mgr = context.getSystemService(NotificationManager::class.java)
        prepareSingleSlot(
            mgr = mgr,
            targetChannelId = CHANNEL_ID,
            forceResetSlot = true,
        )
        runCatching {
            NotificationManagerCompat.from(context).notify(LATEST_STATE_NOTIF_ID, builder.build())
        }
        vibrate()
    }

    fun buildOngoing(isConnected: Boolean, detail: String): Notification {
        ensureChannel()
        val title = if (isConnected) "轻芽 · 监听中" else "轻芽 · 重连中"
        val text = detail.ifBlank {
            if (isConnected) "统计刷新中…" else "正在恢复连接…"
        }
        val openApp = openAppIntent(requestCode = 1)

        // 只保留左侧 smallIcon，不设 largeIcon（右侧大图标）。
        return NotificationCompat.Builder(context, ONGOING_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_qingya)
            .setContentTitle(title)
            .setContentText(text)
            .setStyle(NotificationCompat.BigTextStyle().bigText(text))
            .setColor(ContextCompat.getColor(context, R.color.qingya_ongoing))
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setSilent(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setCategory(NotificationCompat.CATEGORY_SERVICE)
            .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            .setContentIntent(openApp)
            .setShowWhen(false)
            .build()
    }

    private fun openAppIntent(
        requestCode: Int,
        machineId: String = "",
        agent: String = "",
        sessionId: String = "",
        state: String = "",
    ): PendingIntent {
        val intent = Intent(context, MainActivity::class.java).apply {
            action = ACTION_OPEN_FROM_NOTIFICATION
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_CLEAR_TOP or
                Intent.FLAG_ACTIVITY_SINGLE_TOP
            putExtra("from_notification", true)
            if (machineId.isNotBlank()) putExtra("machine_id", machineId)
            if (agent.isNotBlank()) putExtra("agent", agent)
            if (sessionId.isNotBlank()) putExtra("session_id", sessionId)
            if (state.isNotBlank()) putExtra("state", state)
        }
        return PendingIntent.getActivity(
            context,
            requestCode,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    private fun vibrate() {
        runCatching {
            val vibrator = if (Build.VERSION.SDK_INT >= 31) {
                val vm = context.getSystemService(VibratorManager::class.java)
                vm?.defaultVibrator
            } else {
                @Suppress("DEPRECATION")
                context.getSystemService(Context.VIBRATOR_SERVICE) as? Vibrator
            } ?: return
            if (!vibrator.hasVibrator()) return
            if (Build.VERSION.SDK_INT >= 26) {
                vibrator.vibrate(
                    VibrationEffect.createWaveform(VIBRATE_PATTERN, -1),
                )
            } else {
                @Suppress("DEPRECATION")
                vibrator.vibrate(VIBRATE_PATTERN, -1)
            }
        }
    }
}
