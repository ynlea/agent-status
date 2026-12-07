package com.qingya.qingya.monitor

/**
 * 格式化后的单条状态通知内容（不依赖 Android 框架，便于单元测试覆盖全部边界场景）。
 */
data class FormattedStateNotification(
    val state: SessionState,
    val stateLabel: String,
    val title: String,
    val subText: String?,
    val collapsedText: String,
    val expandedLead: String?,
    val expandedBody: String,
    val ticker: String,
)

/**
 * 状态通知文案与元信息格式化器：
 * - 统一渠道展示名、提炼项目短名、过滤裸会话 ID；
 * - 避免标题重复应用名、展开正文重复设备与渠道信息；
 * - 需确认态优先突出关注原因，折叠态压缩换行、展开态保留原始分段。
 */
object NotificationFormatter {
    private const val MAX_PROJECT_LEN = 28
    private const val MAX_TICKER_MSG_LEN = 36

    private val knownAgentLabels = mapOf(
        "claude" to "Claude",
        "codex" to "Codex",
        "pi" to "Pi",
        "omp" to "Oh My Pi",
        "omo" to "OmO",
        "opencode" to "OpenCode",
        "gemini" to "Gemini CLI",
        "dsh" to "DeepSeek",
        "antigravity" to "Antigravity",
        "copilot" to "Copilot CLI",
        "kimi" to "Kimi",
        "qwen" to "Qwen",
        "openclaw" to "OpenClaw",
        "hermes" to "Hermes",
        "cline" to "Cline",
        "roo" to "Roo Code",
        "kilo" to "Kilo",
        "amp" to "Amp",
        "droid" to "Droid",
        "goose" to "Goose",
        "zed" to "Zed",
        "kiro" to "Kiro",
        "grok" to "Grok",
        "zcode" to "ZCode",
        "codebuddy" to "CodeBuddy",
        "workbuddy" to "WorkBuddy",
    )

    private val uuidRegex = Regex("^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
    private val opaqueTokenRegex = Regex("^[0-9a-zA-Z_-]{16,}$")
    private val windowsDriveRegex = Regex("^[A-Za-z]:[\\\\/].*")
    private val multiSpaceRegex = Regex("\\s+")
    private val excessiveNewlineRegex = Regex("\\n{3,}")

    fun format(payload: NotificationPayload): FormattedStateNotification? {
        val state = SessionState.parse(payload.state)
        if (state == SessionState.Idle) return null

        val stateLabel = when (state) {
            SessionState.Confirm -> "需确认"
            SessionState.Working -> "工作中"
            SessionState.Done -> "已完成"
            SessionState.Idle -> return null
        }

        val machine = payload.machineName.trim().ifEmpty { payload.machineId.trim() }
        val agent = formatAgentName(payload.agent)
        val project = formatProjectName(payload.displayName, payload.sessionId)

        // 标题优先展示「状态 · 项目」，无项目时退化到设备或渠道，避免和顶栏「轻芽」重复。
        val title: String
        val subText: String?
        when {
            project.isNotEmpty() -> {
                title = "$stateLabel · $project"
                subText = joinDot(machine, agent)
            }
            machine.isNotEmpty() -> {
                title = "$stateLabel · $machine"
                subText = agent.ifEmpty { null }
            }
            agent.isNotEmpty() -> {
                title = "$stateLabel · $agent"
                subText = null
            }
            else -> {
                title = when (state) {
                    SessionState.Confirm -> "等待确认"
                    SessionState.Working -> "任务进行中"
                    SessionState.Done -> "任务已完成"
                    SessionState.Idle -> ""
                }
                subText = null
            }
        }

        val reason = if (state == SessionState.Confirm) {
            normalizeInline(payload.attentionReason)
        } else {
            ""
        }

        val normalizedMessage = normalizeMultiline(payload.message)
        val rawDisplay = payload.displayName.trim()
        val message = if (
            normalizedMessage.isNotEmpty() &&
            project.isNotEmpty() &&
            (normalizedMessage.equals(project, ignoreCase = true) ||
                normalizedMessage.equals(rawDisplay, ignoreCase = true))
        ) {
            ""
        } else {
            normalizedMessage
        }

        val inlineMessage = normalizeInline(message)
        val fallback = when (state) {
            SessionState.Confirm -> "会话正在等待你的确认"
            SessionState.Working -> "会话正在处理任务"
            SessionState.Done -> "当前任务已执行完成"
            SessionState.Idle -> ""
        }

        val collapsedText: String
        val expandedLead: String?
        val expandedBody: String
        when {
            reason.isNotEmpty() && inlineMessage.isNotEmpty() && !inlineMessage.contains(reason, ignoreCase = true) -> {
                collapsedText = "$reason · $inlineMessage"
                expandedLead = reason
                expandedBody = message
            }
            inlineMessage.isNotEmpty() -> {
                collapsedText = inlineMessage
                expandedLead = null
                expandedBody = message
            }
            reason.isNotEmpty() -> {
                collapsedText = reason
                expandedLead = null
                expandedBody = reason
            }
            else -> {
                collapsedText = fallback
                expandedLead = null
                expandedBody = fallback
            }
        }

        val tickerPreview = (if (reason.isNotEmpty()) reason else inlineMessage)
            .let { if (it.length > MAX_TICKER_MSG_LEN) it.take(MAX_TICKER_MSG_LEN - 1) + "…" else it }
        val ticker = joinDot(stateLabel, project.ifEmpty { machine }, tickerPreview) ?: stateLabel

        return FormattedStateNotification(
            state = state,
            stateLabel = stateLabel,
            title = title,
            subText = subText,
            collapsedText = collapsedText,
            expandedLead = expandedLead,
            expandedBody = expandedBody,
            ticker = ticker,
        )
    }

    fun formatAgentName(raw: String): String {
        val key = raw.trim().lowercase()
        if (key.isEmpty() || key == "unknown") return ""
        knownAgentLabels[key]?.let { return it }
        return key.replaceFirstChar { it.uppercase() }
    }

    fun formatProjectName(displayName: String, sessionId: String = ""): String {
        val trimmed = displayName.trim()
        if (trimmed.isEmpty()) return ""
        if (isOpaqueId(trimmed, sessionId.trim())) return ""

        val candidate = if (looksLikePath(trimmed)) {
            val parts = trimmed.replace('\\', '/').split('/').filter { it.isNotBlank() }
            when {
                parts.isEmpty() -> trimmed
                parts.size >= 2 && parts.last().length < 4 -> "${parts[parts.size - 2]}/${parts.last()}"
                else -> parts.last()
            }
        } else {
            trimmed
        }

        val clean = normalizeInline(candidate)
        if (clean.isEmpty()) return ""
        return if (clean.length > MAX_PROJECT_LEN) {
            clean.take(MAX_PROJECT_LEN - 1) + "…"
        } else {
            clean
        }
    }

    private fun isOpaqueId(value: String, sessionId: String): Boolean {
        if (uuidRegex.matches(value)) return true
        if (sessionId.isNotEmpty() && value == sessionId && opaqueTokenRegex.matches(value)) {
            return true
        }
        return false
    }

    private fun looksLikePath(value: String): Boolean {
        if (value.startsWith("/") || value.startsWith("~/") || value.startsWith("\\\\")) return true
        if (windowsDriveRegex.matches(value)) return true
        return !value.contains(' ') && (value.count { it == '/' || it == '\\' } >= 2)
    }

    private fun normalizeInline(raw: String): String =
        raw.trim().replace(multiSpaceRegex, " ")

    private fun normalizeMultiline(raw: String): String {
        if (raw.isBlank()) return ""
        val unified = raw
            .replace("\r\n", "\n")
            .replace('\r', '\n')
            .lines()
            .joinToString("\n") { it.trimEnd() }
            .trim()
        return unified.replace(excessiveNewlineRegex, "\n\n")
    }

    private fun joinDot(vararg parts: String): String? {
        val clean = parts.map { it.trim() }.filter { it.isNotEmpty() }
        return if (clean.isEmpty()) null else clean.joinToString(" · ")
    }
}
