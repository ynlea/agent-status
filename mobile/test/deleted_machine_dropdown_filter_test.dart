import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/models/skill_models.dart';
import 'package:qingya/data/repo/mcp_repository.dart';
import 'package:qingya/data/repo/skill_repository.dart';
import 'package:qingya/data/repo/status_repository.dart';
import 'package:qingya/domain/mcp_models.dart';
import 'package:qingya/domain/mcp_service_catalog.dart';
import 'package:qingya/domain/models.dart';
import 'package:qingya/ui/widgets/mcp/mcp_linkage_cards.dart';
import 'package:qingya/ui/widgets/skills/skill_common_widgets.dart';
import 'package:qingya/ui/widgets/workspace/workspace_navigation.dart';

void main() {
  group('Deleted machines are excluded from workspace / MCP / skill dropdowns', () {
    final activeMachines = [
      const Machine(
        machineId: 'm-work',
        machineName: '笔记本#公司',
        platform: 'windows',
        online: true,
      ),
      const Machine(
        machineId: 'm-home',
        machineName: '笔记本#家',
        platform: 'windows',
        online: true,
      ),
    ];

    final mcpStateWithDeleted = McpGatewayState(
      initialized: true,
      overview: const MCPMachinesOverviewResponse(
        configVersion: 3,
        machines: [
          MCPMachineOverviewItem(
            machineId: 'm-work',
            machineName: '笔记本#公司',
            online: true,
          ),
          MCPMachineOverviewItem(
            machineId: 'm-deleted',
            machineName: '台式机#home',
            online: false,
          ),
        ],
      ),
      config: const MCPConfigSnapshot(
        version: 3,
        deviceOverrides: [
          MCPDeviceOverride(machineId: 'm-work'),
          MCPDeviceOverride(machineId: 'm-deleted-ov'),
        ],
      ),
      machineDetails: const {
        'm-deleted-detail': MCPMachineDetailResponse(
          machineId: 'm-deleted-detail',
          machineName: '旧设备',
          online: false,
          override: MCPDeviceOverride(machineId: 'm-deleted-detail'),
        ),
      },
    );

    final skillStateWithDeleted = SkillState(
      initialized: true,
      machines: const [
        SkillMachineStatus(
          machineId: 'm-work',
          machineName: '笔记本#公司',
          online: true,
          managedSkillCount: 14,
        ),
        SkillMachineStatus(
          machineId: 'm-deleted',
          machineName: '台式机#home',
          online: false,
        ),
      ],
    );

    test('collectKnownMcpMachines excludes machines absent from authoritative status list', () {
      final filtered = collectKnownMcpMachines(
        mcpStateWithDeleted,
        allowedMachineIds: {'m-work', 'm-home'},
      );
      expect(filtered.map((m) => m.machineId), ['m-work']);
    });

    test('collectKnownSkillMachines excludes deleted machines when status list is authoritative', () {
      final filtered = collectKnownSkillMachines(
        skillStateWithDeleted,
        activeMachines,
      );
      expect(filtered.map((m) => m.machineId).toSet(), {'m-work', 'm-home'});
      expect(filtered.any((m) => m.machineId == 'm-deleted'), isFalse);

      // 删除最后一台设备后 statusMachines 为空且 restrictToStatusMachines=true，应返回空列表
      final emptyAfterAllDeleted = collectKnownSkillMachines(
        skillStateWithDeleted,
        const [],
        restrictToStatusMachines: true,
      );
      expect(emptyAfterAllDeleted, isEmpty);
    });

    test('collectWorkspaceMachines excludes deleted machines from both MCP and skill caches', () {
      final workspaceMachines = collectWorkspaceMachines(
        statusMachines: activeMachines,
        mcpState: mcpStateWithDeleted,
        skillState: skillStateWithDeleted,
        restrictToStatusMachines: true,
      );
      expect(
        workspaceMachines.map((m) => m.machineId).toSet(),
        {'m-work', 'm-home'},
      );
      expect(
        workspaceMachines.any((m) => m.machineId.startsWith('m-deleted')),
        isFalse,
      );
    });

    test('StatusSnapshot.authoritativeMachineIds distinguishes uninitialized vs empty synced state', () {
      const uninitialized = StatusSnapshot();
      expect(uninitialized.authoritativeMachineIds, isNull);

      const connectedEmpty = StatusSnapshot(connected: true);
      expect(connectedEmpty.authoritativeMachineIds, isEmpty);

      const deletedLast = StatusSnapshot(machineDeletedSeq: 1);
      expect(deletedLast.authoritativeMachineIds, isEmpty);

      final populated = StatusSnapshot(machines: activeMachines);
      expect(populated.authoritativeMachineIds, {'m-work', 'm-home'});
    });
  });

  group('Session MCP connection chip grouping', () {
    test('groupSessionMcpConnections collapses identical client/route/status connections with count and picks most active primary', () {
      final t1 = DateTime(2026, 12, 11, 13, 0);
      final t2 = DateTime(2026, 12, 11, 13, 5);
      final groups = groupSessionMcpConnections([
        MCPActiveSession(
          sessionId: 'conn-old',
          clientName: 'antigravity-client',
          toolCount: 84,
          lastActiveAt: t1,
        ),
        MCPActiveSession(
          sessionId: 'conn-new',
          clientName: 'antigravity-client',
          toolCount: 84,
          lastActiveAt: t2,
        ),
        MCPActiveSession(
          sessionId: 'conn-proj',
          clientName: 'antigravity-client',
          projectId: 'agent-status',
          toolCount: 12,
          lastActiveAt: t2,
        ),
      ]);

      expect(groups.length, 2);
      expect(groups[0].clientLabel, 'antigravity-client');
      expect(groups[0].routeLabel, '全局路由');
      expect(groups[0].count, 2);
      expect(groups[0].primary.sessionId, 'conn-new');
      expect(groups[1].routeLabel, 'agent-status');
      expect(groups[1].count, 1);
    });
  });
}
