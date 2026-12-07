import '../../domain/models.dart';
import 'island_models.dart';

/// 桌面系统原生通知的发送结果。
class DesktopNotifyResult {
  const DesktopNotifyResult({
    required this.ok,
    this.error,
  });

  const DesktopNotifyResult.success()
      : ok = true,
        error = null;

  const DesktopNotifyResult.failure(String message)
      : ok = false,
        error = message;

  final bool ok;
  final String? error;
}

/// 用户点击系统原生通知后的解析结果。
class DesktopNotificationActivation {
  const DesktopNotificationActivation({
    required this.rawPayload,
    this.machineId,
    this.agent,
    this.sessionId,
    this.isTest = false,
  });

  final String rawPayload;
  final String? machineId;
  final String? agent;
  final String? sessionId;
  final bool isTest;

  bool get hasSession =>
      (machineId ?? '').isNotEmpty &&
      (agent ?? '').isNotEmpty &&
      (sessionId ?? '').isNotEmpty;

  static String encodeSessionPayload({
    required String machineId,
    required String agent,
    required String sessionId,
  }) {
    return 'session|'
        '${Uri.encodeComponent(machineId)}|'
        '${Uri.encodeComponent(agent)}|'
        '${Uri.encodeComponent(sessionId)}';
  }

  static DesktopNotificationActivation parse(String raw) {
    final trimmed = raw.trim();
    if (trimmed == 'test') {
      return DesktopNotificationActivation(rawPayload: trimmed, isTest: true);
    }
    if (trimmed.startsWith('session|')) {
      final parts = trimmed.split('|');
      if (parts.length == 4) {
        try {
          final machineId = Uri.decodeComponent(parts[1]);
          final agent = Uri.decodeComponent(parts[2]);
          final sessionId = Uri.decodeComponent(parts[3]);
          if (machineId.isNotEmpty &&
              agent.isNotEmpty &&
              sessionId.isNotEmpty) {
            return DesktopNotificationActivation(
              rawPayload: trimmed,
              machineId: machineId,
              agent: agent,
              sessionId: sessionId,
            );
          }
        } catch (_) {
          // 畸形负载退化为仅拉起主窗口
        }
      }
    }
    return DesktopNotificationActivation(rawPayload: trimmed);
  }
}

/// 一条待发送的桌面原生通知（已按规则分级并拼装好展示文案）。
class DesktopNotificationItem {
  const DesktopNotificationItem({
    required this.sessionKey,
    required this.state,
    required this.title,
    required this.body,
    required this.attribution,
    required this.tag,
    required this.group,
    required this.payload,
    required this.silent,
  });

  final String sessionKey;
  final SessionState state;
  final String title;
  final String body;
  final String attribution;

  /// Windows Toast 通知标签（<=16 字符），同一会话更新时自动覆盖旧通知。
  final String tag;
  final String group;
  final String payload;

  /// true 表示仅安静进入系统通知中心，不弹窗也不响铃。
  final bool silent;

  Map<String, Object> toChannelArgs() => <String, Object>{
        'title': title,
        'body': body,
        'attribution': attribution,
        'tag': tag,
        'group': group,
        'payload': payload,
        'silent': silent,
      };
}

/// 桌面端系统原生通知规划器（纯函数，便于单元测试覆盖全部过滤与分级规则）。
class DesktopNotificationPlanner {
  static const String sessionGroup = 'qingya_sessions';
  static const String testTag = 'q_test';

  /// 根据前后两拍会话快照与当前设置，计算需要发出的系统原生通知列表。
  static List<DesktopNotificationItem> diffNotifications({
    required List<Session> previous,
    required List<Session> next,
    required AppSettings settings,
    required bool isMainWindowForeground,
    DateTime? now,
  }) {
    if (settings.desktopNotifyChannel != DesktopNotifyChannel.native) {
      return const [];
    }
    if (!settings.notifyEnabled) {
      return const [];
    }
    if (isMainWindowForeground && settings.notifyMuteInForeground) {
      return const [];
    }

    // 只处理主会话；子会话状态变更由主会话聚合反映。
    final prevMap = <String, Session>{
      for (final s in previous)
        if (s.isRoot) IslandViewModel.sessionKey(s): s,
    };

    final items = <DesktopNotificationItem>[];
    for (final s in next) {
      if (!s.isRoot) continue;
      final level = settings.effectiveNotificationLevel(
        state: s.state,
        machineId: s.machineId,
        agent: s.agent,
        now: now,
      );
      if (!level.isEnabled) continue;

      final key = IslandViewModel.sessionKey(s);
      final old = prevMap[key];
      if (old != null && old.state == s.state) continue;

      items.add(
        fromSession(
          s,
          silent: level == NotificationLevel.silent,
        ),
      );
    }

    items.sort((a, b) {
      if (a.silent != b.silent) return a.silent ? 1 : -1;
      return a.state.sortRank.compareTo(b.state.sortRank);
    });
    return items;
  }

  static DesktopNotificationItem fromSession(
    Session session, {
    required bool silent,
  }) {
    final ann = IslandAnnouncement.fromSession(session);
    final key = IslandViewModel.sessionKey(session);
    final prompt = ann.prompt == '（无提示词）' ? '' : ann.prompt;
    final project = ann.projectLabel == '未知项目' ? '' : ann.projectLabel;

    final body = prompt.isNotEmpty
        ? prompt
        : (project.isNotEmpty ? project : '${session.state.labelZh}状态更新');

    final attributionParts = <String>[
      ann.machineName,
      ann.agentLabel,
      if (project.isNotEmpty && project != body) project,
    ];

    return DesktopNotificationItem(
      sessionKey: key,
      state: session.state,
      title: '轻芽 · ${session.state.labelZh}',
      body: body,
      attribution: attributionParts.join(' · '),
      tag: sessionTag(key),
      group: sessionGroup,
      payload: DesktopNotificationActivation.encodeSessionPayload(
        machineId: session.machineId,
        agent: session.agent,
        sessionId: session.sessionId,
      ),
      silent: silent,
    );
  }

  static DesktopNotificationItem buildTestNotification() {
    return const DesktopNotificationItem(
      sessionKey: 'test',
      state: SessionState.done,
      title: '轻芽 · 测试通知',
      body: '系统原生通知已就绪，点击可回到轻芽主窗口。',
      attribution: '桌面端设置',
      tag: testTag,
      group: sessionGroup,
      payload: 'test',
      silent: false,
    );
  }

  /// 生成固定长度 10 字符（<=16）的 FNV-1a 哈希标签，满足全版本 Windows Toast 限制。
  static String sessionTag(String sessionKey) {
    var hash = 0x811c9dc5;
    for (final unit in sessionKey.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0xffffffff;
    }
    return 'q_${hash.toRadixString(16).padLeft(8, '0')}';
  }
}
