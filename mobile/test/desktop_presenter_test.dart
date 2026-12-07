import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/desktop/presenter/presenter_models.dart';
import 'package:qingya/data/repo/status_repository.dart';
import 'package:qingya/domain/models.dart';

Session _makeSession({
  required String id,
  required SessionState state,
  String machineId = 'm1',
  String machineName = 'ThinkPad',
  String agent = 'claude',
  String message = '处理任务',
}) {
  return Session(
    machineId: machineId,
    machineName: machineName,
    agent: agent,
    sessionId: id,
    displayName: id,
    cwd: '/work/agent-status',
    state: state,
    message: message,
  );
}

void main() {
  group('DesktopPresenterMode storage & migration', () {
    test('migrates legacy islandEnabled when presenter mode key is absent', () {
      expect(
        DesktopPresenterMode.fromStorage(null, legacyIslandEnabled: true),
        DesktopPresenterMode.island,
      );
      expect(
        DesktopPresenterMode.fromStorage(null, legacyIslandEnabled: false),
        DesktopPresenterMode.tray,
      );
      expect(
        DesktopPresenterMode.fromStorage('dsh_pet', legacyIslandEnabled: false),
        DesktopPresenterMode.dshPet,
      );
      expect(
        DesktopPresenterMode.fromStorage('tray', legacyIslandEnabled: true),
        DesktopPresenterMode.tray,
      );
    });

    test('AppSettings copyWith keeps islandEnabled and dshPetEnabled mutually exclusive', () {
      const initial = AppSettings();
      expect(initial.islandEnabled, isTrue);
      expect(initial.dshPetEnabled, isFalse);

      final petMode = initial.copyWith(
        desktopPresenterMode: DesktopPresenterMode.dshPet,
      );
      expect(petMode.dshPetEnabled, isTrue);
      expect(petMode.islandEnabled, isFalse);

      // 关闭旧布尔位不应误将桌宠模式回退成仅托盘。
      final stillPet = petMode.copyWith(islandEnabled: false);
      expect(stillPet.desktopPresenterMode, DesktopPresenterMode.dshPet);

      final trayMode = initial.copyWith(islandEnabled: false);
      expect(trayMode.desktopPresenterMode, DesktopPresenterMode.tray);
    });
  });

  group('DesktopPresentationSnapshot filtering & summary', () {
    test('reuses notification levels, muted lists, and quiet hours rules', () {
      const settings = AppSettings(
        notifyEnabled: true,
        notifyConfirmLevel: NotificationLevel.alert,
        notifyWorkingLevel: NotificationLevel.silent,
        notifyDoneLevel: NotificationLevel.alert,
        notifyMutedMachines: ['muted-box'],
        notifyMutedAgents: ['codex'],
        notifyDndEnabled: true,
        notifyDndStartMinute: 23 * 60,
        notifyDndEndMinute: 8 * 60,
        notifyDndAllowConfirm: true,
      );

      final night = DateTime(2026, 12, 7, 1, 30);
      final day = DateTime(2026, 12, 7, 14, 0);

      final confirm = _makeSession(id: 'c1', state: SessionState.confirm);
      final working = _makeSession(id: 'w1', state: SessionState.working);
      final done = _makeSession(id: 'd1', state: SessionState.done);
      final mutedMachine = _makeSession(
        id: 'm1',
        state: SessionState.confirm,
        machineId: 'muted-box',
      );
      final mutedAgent = _makeSession(
        id: 'a1',
        state: SessionState.confirm,
        agent: 'codex',
      );

      // 列表与持续状态联动：working 静默态仍展示，屏蔽设备/渠道被过滤。
      expect(
        DesktopPresentationSnapshot.allowInDesktopList(settings, working),
        isTrue,
      );
      expect(
        DesktopPresentationSnapshot.allowInDesktopList(settings, mutedMachine),
        isFalse,
      );
      expect(
        DesktopPresentationSnapshot.allowInDesktopList(settings, mutedAgent),
        isFalse,
      );

      // 强提醒播报：静默态不播报；夜间免打扰仅放行 confirm。
      expect(
        DesktopPresentationSnapshot.allowDesktopAnnouncement(
          settings,
          working,
          now: day,
        ),
        isFalse,
      );
      expect(
        DesktopPresentationSnapshot.allowDesktopAnnouncement(
          settings,
          done,
          now: day,
        ),
        isTrue,
      );
      expect(
        DesktopPresentationSnapshot.allowDesktopAnnouncement(
          settings,
          done,
          now: night,
        ),
        isFalse,
      );
      expect(
        DesktopPresentationSnapshot.allowDesktopAnnouncement(
          settings,
          confirm,
          now: night,
        ),
        isTrue,
      );
    });

    test('builds priority-ordered snapshot and liveSummaryLine', () {
      const settings = AppSettings(
        desktopPresenterMode: DesktopPresenterMode.dshPet,
      );
      final status = StatusSnapshot(
        connected: true,
        machines: [
          const Machine(
            machineId: 'm1',
            machineName: 'ThinkPad',
            platform: 'windows',
            online: true,
          ),
          const Machine(
            machineId: 'm2',
            machineName: 'LinuxBox',
            platform: 'linux',
            online: true,
          ),
          const Machine(
            machineId: 'm3',
            machineName: 'Offline',
            platform: 'linux',
            online: false,
          ),
        ],
        sessions: [
          _makeSession(id: 'w1', state: SessionState.working),
          _makeSession(id: 'c1', state: SessionState.confirm),
        ],
      );

      final snap = DesktopPresentationSnapshot.build(
        status: status,
        settings: settings,
        mainWindowInForeground: false,
        todayTokens: 172000000,
      );
      expect(snap.primarySession?.sessionId, 'c1');
      expect(snap.onlineMachines, 2);
      expect(snap.workingSessions, 1);
      expect(snap.confirmSessions, 1);
      expect(snap.liveSummaryLine, '2 台在线 · 1 个进行中任务 · 172M');
    });
  });
}
