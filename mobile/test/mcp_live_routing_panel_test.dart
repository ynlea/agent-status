import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/data/repo/mcp_repository.dart';
import 'package:qingya/domain/mcp_models.dart';
import 'package:qingya/theme/qingya_theme.dart';
import 'package:qingya/ui/widgets/mcp/mcp_live_routing_panel.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('McpLiveRoutingPanel primitives', () {
    test(
      'computeDistributedArcAngles spreads docks symmetrically without crossings on both hemispheres',
      () {
        // 左侧弧面（以 π 为中心）：上方节点角度更大（sin < 0），下方节点角度更小（sin > 0）
        final leftAngles = computeDistributedArcAngles(
          portYs: const [120, 220, 320, 420, 520],
          leftSide: true,
        );
        expect(leftAngles.length, 5);
        for (var i = 1; i < leftAngles.length; i++) {
          expect(leftAngles[i], lessThan(leftAngles[i - 1]));
          // sin(angle) 严格自上而下递增（无交叉）
          expect(
            math.sin(leftAngles[i]),
            greaterThan(math.sin(leftAngles[i - 1])),
          );
          expect(math.cos(leftAngles[i]), lessThan(0));
        }

        // 右侧弧面（以 0 为中心）：上方节点负角度，下方节点正角度，sin 严格递增
        final rightAngles = computeDistributedArcAngles(
          portYs: const [100, 260, 420, 580],
          leftSide: false,
        );
        expect(rightAngles.length, 4);
        for (var i = 1; i < rightAngles.length; i++) {
          expect(rightAngles[i], greaterThan(rightAngles[i - 1]));
          expect(
            math.sin(rightAngles[i]),
            greaterThan(math.sin(rightAngles[i - 1])),
          );
          expect(math.cos(rightAngles[i]), greaterThan(0));
        }

        // 滚动视口模式：按视口相对位置平滑映射并夹紧在 ±maxHalfAngle 内
        final scrollAngles = computeDistributedArcAngles(
          portYs: const [40, 200, 360],
          leftSide: false,
          laneViewport: const Rect.fromLTWH(0, 100, 300, 200),
          isScrollable: true,
          maxHalfAngle: 0.66,
        );
        expect(scrollAngles[0], closeTo(-0.66, 1e-6));
        expect(scrollAngles[1], closeTo(0.0, 1e-6));
        expect(scrollAngles[2], closeTo(0.66, 1e-6));
      },
    );

    test(
      'McpRoutingAnimationClock advances in-flight phases smoothly and settles finite replay pulses',
      () {
        final clock = McpRoutingAnimationClock();
        clock.syncInFlightRoutes(const {'agent:claude'}, const {'global/c7'});

        final initialL = clock.phaseFor('L:agent:claude');
        final initialR = clock.phaseFor('R:global/c7');
        clock.advance(const Duration(milliseconds: 32));
        expect(clock.phaseFor('L:agent:claude'), greaterThan(initialL));
        expect(clock.phaseFor('R:global/c7'), greaterThan(initialR));

        // 触发单次回放脉冲并在 1.22s 内平稳收敛结束
        clock.startPulse();
        expect(clock.isPulseActive, isTrue);
        var finished = false;
        for (var i = 0; i < 30; i++) {
          if (clock.advance(const Duration(milliseconds: 50))) {
            finished = true;
            break;
          }
        }
        expect(finished, isTrue);
        expect(clock.isPulseActive, isFalse);
        expect(clock.pulseProgress, closeTo(1.0, 1e-6));
      },
    );
  });

  group('McpLiveRoutingCard many-node scaling & viewport-locked lanes', () {
    testWidgets(
      'locks center circular hub, folds dormant upstreams > 6, and scrolls both side lanes independently',
      (tester) async {
        tester.view.physicalSize = const Size(1440, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        const machineId = 'm-scale';
        final now = DateTime.now();

        // 构造 8 个不同代理连接（超过 6 项，触发左栏紧凑卡 + 独立滚动）
        final activeSessions = [
          for (var i = 0; i < 8; i++)
            MCPActiveSession(
              sessionId: 'sess-$i',
              clientName: 'AgentClient-$i',
              clientKind: 'custom-agent-$i',
              toolCount: 6 + i,
              inFlightCalls: i == 0 ? 1 : 0,
              connectedAt: now.subtract(Duration(minutes: 15 - i)),
              lastActiveAt: now.subtract(Duration(seconds: 10 + i)),
            ),
        ];

        // 构造 10 个上游服务：3 个运行中 + 7 个休眠待命（触发右栏自动折叠休眠分组）
        final upstreams = <MCPUpstreamTemplate>[
          for (var i = 0; i < 10; i++)
            MCPUpstreamTemplate(
              id: 'svc_$i',
              title: i < 3 ? '活跃服务 #$i' : '休眠服务 #$i',
              scope: kMCPScopeGlobal,
              transport: kMCPTransportStdio,
              enabled: true,
              command: 'npx',
            ),
        ];
        final runtimes = <MCPUpstreamRuntime>[
          for (var i = 0; i < 10; i++)
            MCPUpstreamRuntime(
              serviceId: 'global/svc_$i',
              upstreamId: 'svc_$i',
              scope: kMCPScopeGlobal,
              transport: kMCPTransportStdio,
              enabled: true,
              status: i < 3 ? kMCPLifecycleRunning : kMCPLifecycleSleeping,
              exposedTools: 4 + i,
            ),
        ];

        final machine = MCPMachineOverviewItem(
          machineId: machineId,
          machineName: 'Scale-Workstation',
          platform: 'windows',
          online: true,
          summary: const MCPMachineSummary(
            enabled: true,
            state: kMCPGatewayStateRunning,
            listenAddr: '127.0.0.1:18790',
            activeSessions: 8,
            upstreamCount: 10,
            exposedTools: 60,
            inFlightCalls: 1,
          ),
        );
        final detail = MCPMachineDetailResponse(
          machineId: machineId,
          machineName: 'Scale-Workstation',
          platform: 'windows',
          online: true,
          configVersion: 1,
          summary: machine.summary,
          override: const MCPDeviceOverride(machineId: machineId),
          upstreams: runtimes,
          activeSessions: activeSessions,
        );
        final state = McpGatewayState(
          initialized: true,
          config: MCPConfigSnapshot(version: 1, upstreams: upstreams),
          overview: MCPMachinesOverviewResponse(machines: [machine]),
          machineDetails: {machineId: detail},
        );

        await tester.pumpWidget(
          ProviderScope(
            child: MaterialApp(
              theme: QingyaTheme.dark(),
              home: Scaffold(
                body: SizedBox(
                  width: 1380,
                  height: 760,
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: McpLiveRoutingCard(
                      state: state,
                      machine: machine,
                      liveConnected: true,
                      liveInFlight: [
                        MCPLiveCallEvent(
                          callId: 'live-1',
                          machineId: machineId,
                          sessionId: 'sess-0',
                          clientName: 'AgentClient-0',
                          clientKind: 'custom-agent-0',
                          upstreamId: 'svc_0',
                          serviceId: 'global/svc_0',
                          toolName: 'svc_0__search',
                          phase: kMCPLiveCallPhaseStarted,
                          startedAt: now,
                          at: now,
                        ),
                      ],
                      liveRecentCalls: const [],
                      onJumpToClients: () {},
                      onJumpToCalls: () {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        );

        // 推进若干动画帧，确认在途连续流光与呼吸无异常
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 32));
        }
        expect(tester.takeException(), isNull);

        // 记录中心圆形网关枢纽的位置，确认后续展开与独立滚动时中枢纹丝不动
        final hubBefore = tester.getCenter(find.text('轻芽网关'));

        // 1. 活跃服务可见，7 项休眠服务默认折叠为「休眠待命」分组卡
        expect(find.text('活跃服务 #0'), findsOneWidget);
        expect(find.text('活跃服务 #2'), findsOneWidget);
        expect(find.text('休眠待命'), findsOneWidget);
        expect(find.text('7 项未激活上游 · 点击展开'), findsOneWidget);
        expect(find.text('休眠服务 #3'), findsNothing);

        // 2. 点击展开休眠待命分组，7 项休眠服务出现在右栏且显示「收起」分割条
        await tester.tap(find.text('休眠待命'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(tester.takeException(), isNull);
        expect(find.text('休眠待命 · 7 项'), findsOneWidget);
        expect(find.text('收起'), findsOneWidget);
        expect(find.text('休眠服务 #3'), findsOneWidget);

        // 3. 在左栏与右栏各自独立滚动，中枢位置保持锁定不变
        final scrollViews = find.byType(SingleChildScrollView);
        expect(scrollViews, findsNWidgets(2));

        await tester.drag(scrollViews.first, const Offset(0, -180));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 120));
        await tester.drag(scrollViews.last, const Offset(0, -240));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 120));
        expect(tester.takeException(), isNull);

        final hubAfter = tester.getCenter(find.text('轻芽网关'));
        expect((hubAfter.dy - hubBefore.dy).abs(), lessThan(1.0));

        // 4. 点击收起，休眠服务重新折叠
        await tester.drag(scrollViews.last, const Offset(0, 260));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 120));
        await tester.tap(find.text('收起'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 220));
        expect(tester.takeException(), isNull);
        expect(find.text('7 项未激活上游 · 点击展开'), findsOneWidget);
      },
    );

    testWidgets(
      'idle gateway replay pulse converges cleanly with pumpAndSettle and narrow mobile renders without overflow',
      (tester) async {
        const machineId = 'm-idle';
        final now = DateTime.now();
        final machine = MCPMachineOverviewItem(
          machineId: machineId,
          machineName: 'Idle-Workstation',
          platform: 'windows',
          online: true,
          summary: const MCPMachineSummary(
            enabled: true,
            state: kMCPGatewayStateRunning,
            listenAddr: '127.0.0.1:18790',
            activeSessions: 1,
            upstreamCount: 2,
            exposedTools: 10,
            inFlightCalls: 0,
          ),
        );
        final detail = MCPMachineDetailResponse(
          machineId: machineId,
          machineName: 'Idle-Workstation',
          platform: 'windows',
          online: true,
          configVersion: 1,
          summary: machine.summary,
          override: const MCPDeviceOverride(machineId: machineId),
          upstreams: const [
            MCPUpstreamRuntime(
              serviceId: 'global/c7',
              upstreamId: 'c7',
              scope: kMCPScopeGlobal,
              transport: kMCPTransportStdio,
              enabled: true,
              status: kMCPLifecycleRunning,
              exposedTools: 5,
            ),
            MCPUpstreamRuntime(
              serviceId: 'global/fs',
              upstreamId: 'fs',
              scope: kMCPScopeGlobal,
              transport: kMCPTransportStdio,
              enabled: true,
              status: kMCPLifecycleSleeping,
              exposedTools: 5,
            ),
          ],
          activeSessions: [
            MCPActiveSession(
              sessionId: 's-1',
              clientName: 'Claude Code',
              clientKind: 'claude-code',
              toolCount: 10,
              inFlightCalls: 0,
              connectedAt: now.subtract(const Duration(minutes: 5)),
              lastActiveAt: now.subtract(const Duration(seconds: 20)),
            ),
          ],
        );
        final call = MCPCallSummary(
          callId: 'call-replay-1',
          machineId: machineId,
          machineName: 'Idle-Workstation',
          sessionId: 's-1',
          clientName: 'Claude Code',
          clientKind: 'claude-code',
          upstreamId: 'c7',
          serviceId: 'global/c7',
          toolName: 'c7__query_docs',
          status: kMCPCallStatusOK,
          durationMs: 145,
          occurredAt: now.subtract(const Duration(seconds: 15)),
        );
        final state = McpGatewayState(
          initialized: true,
          config: const MCPConfigSnapshot(
            version: 1,
            upstreams: [
              MCPUpstreamTemplate(
                id: 'c7',
                title: 'Context7',
                scope: kMCPScopeGlobal,
                transport: kMCPTransportStdio,
                enabled: true,
              ),
              MCPUpstreamTemplate(
                id: 'fs',
                title: 'Filesystem',
                scope: kMCPScopeGlobal,
                transport: kMCPTransportStdio,
                enabled: true,
              ),
            ],
          ),
          overview: MCPMachinesOverviewResponse(machines: [machine]),
          machineDetails: {machineId: detail},
          callsPage: MCPCallsListResponse(items: [call], total: 1),
        );

        // 1. 桌面宽屏：锁定舞台填充高度，点击回放最近调用后 pumpAndSettle 平稳收敛
        SharedPreferences.setMockInitialValues(const {'demo_mode': true});
        final prefs = await SharedPreferences.getInstance();
        tester.view.physicalSize = const Size(1440, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(
          ProviderScope(
            overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
            child: MaterialApp(
              theme: QingyaTheme.dark(),
              home: Scaffold(
                body: SizedBox(
                  width: 1380,
                  height: 820,
                  child: McpLiveRoutingTab(
                    state: state,
                    machine: machine,
                    liveActive: false,
                    onJumpToServices: () {},
                    onJumpToClients: () {},
                    onJumpToCalls: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        final cardSize = tester.getSize(find.byType(McpLiveRoutingCard));
        expect(cardSize.height, greaterThan(600));

        await tester.tap(find.text('回放最近调用'));
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        // 2. 窄屏 390px 手机端：纵向拓扑无溢出
        tester.view.physicalSize = const Size(390, 844);
        await tester.pumpWidget(
          ProviderScope(
            overrides: [sharedPrefsProvider.overrideWithValue(prefs)],
            child: MaterialApp(
              theme: QingyaTheme.light(),
              home: Scaffold(
                body: McpLiveRoutingTab(
                  state: state,
                  machine: machine,
                  liveActive: false,
                  onJumpToServices: () {},
                  onJumpToClients: () {},
                  onJumpToCalls: () {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('轻芽网关'), findsOneWidget);
        expect(find.text('Context7'), findsOneWidget);
      },
    );
  });
}
