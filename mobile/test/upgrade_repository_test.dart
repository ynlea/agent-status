import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/api/rest_client.dart';
import 'package:qingya/data/prefs/settings_store.dart';
import 'package:qingya/data/repo/status_repository.dart';
import 'package:qingya/data/repo/upgrade_repository.dart';
import 'package:qingya/domain/models.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _ControlledUpgradeClient extends RestClient {
  _ControlledUpgradeClient({required super.baseUrl, required super.apiKey});

  Future<List<MachineCommand>> Function()? onFetchCommands;

  @override
  Future<List<MachineCommand>> fetchCommands({
    String? machineId,
    String? type,
    bool activeOnly = false,
    int recentSec = 900,
    int limit = 50,
  }) {
    final handler = onFetchCommands;
    if (handler != null) {
      return handler();
    }
    return Future.value(const []);
  }
}

class _SpyStatusRepository extends StatusRepository {
  _SpyStatusRepository(super.ref);

  int softRefreshCalls = 0;

  @override
  Future<void> refresh() async {}

  @override
  Future<void> softRefresh() async {
    softRefreshCalls++;
  }
}

void main() {
  test(
    'stale HTTP syncFromServer does not roll back newer WS command state or wipe newly arrived WS machine',
    () async {
      SharedPreferences.setMockInitialValues({
        'base_url': 'https://a.example.test',
        'api_key': 'secret',
        'demo_mode': false,
        'desktop_monitor_enabled': false,
      });
      final prefs = await SharedPreferences.getInstance();

      final completer = Completer<List<MachineCommand>>();
      var fetchCount = 0;
      final client = _ControlledUpgradeClient(
        baseUrl: 'https://a.example.test',
        apiKey: 'secret',
      )..onFetchCommands = () {
          fetchCount++;
          if (fetchCount == 1) return completer.future;
          return Future.value(const []);
        };

      final container = ProviderContainer(
        overrides: [
          sharedPrefsProvider.overrideWithValue(prefs),
          statusRepositoryProvider.overrideWith(
            (ref) => _SpyStatusRepository(ref),
          ),
          upgradeRepositoryProvider.overrideWith(
            (ref) => UpgradeRepository(
              ref,
              clientFactory: (_, __) => client,
              pollInterval: const Duration(hours: 1),
              statusSyncDelay: const Duration(milliseconds: 20),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      final repo = container.read(upgradeRepositoryProvider.notifier);
      // 触发构造里的初次 syncFromServer，此时请求仍在飞行中
      expect(fetchCount, 1);

      final t1 = DateTime(2026, 12, 7, 10, 0, 0);
      final t2 = DateTime(2026, 12, 7, 10, 0, 5);

      // HTTP 未返回前，WS 先推来了更新的 verifying 状态，以及另一台新设备 m2 的升级指令
      repo.onCommandUpdated(
        MachineCommand(
          id: 'cmd-m1',
          machineId: 'm1',
          app: 'monitor',
          type: 'self_update',
          status: 'running',
          stage: UpgradeStage.verifying,
          progress: 100,
          updatedAt: t2,
        ),
      );
      repo.onCommandUpdated(
        MachineCommand(
          id: 'cmd-m2',
          machineId: 'm2',
          app: 'monitor',
          type: 'self_update',
          status: 'running',
          stage: UpgradeStage.downloading,
          progress: 25,
          updatedAt: t2,
        ),
      );

      // 较旧的 HTTP 快照晚到：m1 仍停留在 downloading 30%（t1），且列表里尚无 m2
      completer.complete([
        MachineCommand(
          id: 'cmd-m1',
          machineId: 'm1',
          app: 'monitor',
          type: 'self_update',
          status: 'running',
          stage: UpgradeStage.downloading,
          progress: 30,
          updatedAt: t1,
        ),
      ]);
      await Future<void>.delayed(const Duration(milliseconds: 10));

      final st = container.read(upgradeRepositoryProvider);
      expect(st.forMachine('m1')?.stage, UpgradeStage.verifying);
      expect(st.forMachine('m1')?.progress, 100);
      expect(st.forMachine('m2')?.id, 'cmd-m2');
    },
  );

  test(
    'server switch and dispose epoch guards discard in-flight HTTP results without throwing',
    () async {
      SharedPreferences.setMockInitialValues({
        'base_url': 'https://server-a.test',
        'api_key': 'key-a',
        'demo_mode': false,
        'desktop_monitor_enabled': false,
      });
      final prefs = await SharedPreferences.getInstance();

      final serverACompleter = Completer<List<MachineCommand>>();
      final serverBCompleter = Completer<List<MachineCommand>>();

      final container = ProviderContainer(
        overrides: [
          sharedPrefsProvider.overrideWithValue(prefs),
          statusRepositoryProvider.overrideWith(
            (ref) => _SpyStatusRepository(ref),
          ),
          upgradeRepositoryProvider.overrideWith(
            (ref) => UpgradeRepository(
              ref,
              clientFactory: (baseUrl, apiKey) {
                final c = _ControlledUpgradeClient(
                  baseUrl: baseUrl,
                  apiKey: apiKey,
                );
                c.onFetchCommands = () => baseUrl.contains('server-a')
                    ? serverACompleter.future
                    : serverBCompleter.future;
                return c;
              },
              pollInterval: const Duration(hours: 1),
            ),
          ),
        ],
      );

      // 读取 provider 启动针对 server-a 的初次 sync
      container.read(upgradeRepositoryProvider.notifier);

      // 切换到 server-b
      final cur = container.read(settingsProvider);
      await container.read(settingsProvider.notifier).save(
            cur.copyWith(baseUrl: 'https://server-b.test'),
          );

      // server-a 的旧请求此刻返回，必须被 epoch 丢弃，绝不污染 server-b 状态
      serverACompleter.complete([
        const MachineCommand(
          id: 'old-a-cmd',
          machineId: 'm-from-a',
          app: 'monitor',
          type: 'self_update',
          status: 'running',
          stage: UpgradeStage.downloading,
        ),
      ]);
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(
        container.read(upgradeRepositoryProvider).forMachine('m-from-a'),
        isNull,
      );

      // 销毁容器后 server-b 请求再返回，不能抛 StateError
      container.dispose();
      serverBCompleter.complete([
        const MachineCommand(
          id: 'late-b-cmd',
          machineId: 'm-from-b',
          app: 'monitor',
          type: 'self_update',
          status: 'succeeded',
          stage: UpgradeStage.completed,
        ),
      ]);
      await Future<void>.delayed(const Duration(milliseconds: 10));
    },
  );

  test(
    'syncFromServer polling triggers machine status softRefresh when command becomes succeeded or rolled_back',
    () async {
      SharedPreferences.setMockInitialValues({
        'base_url': 'https://poll.example.test',
        'api_key': 'secret',
        'demo_mode': false,
        'desktop_monitor_enabled': false,
      });
      final prefs = await SharedPreferences.getInstance();

      final t1 = DateTime(2026, 12, 7, 11, 0, 0);
      final t2 = DateTime(2026, 12, 7, 11, 0, 10);
      final t3 = DateTime(2026, 12, 7, 11, 1, 0);
      final t4 = DateTime(2026, 12, 7, 11, 1, 10);
      var callNum = 0;

      late _SpyStatusRepository statusRepo;

      final client = _ControlledUpgradeClient(
        baseUrl: 'https://poll.example.test',
        apiKey: 'secret',
      )..onFetchCommands = () async {
          callNum++;
          if (callNum == 1) {
            return [
              MachineCommand(
                id: 'cmd-poll',
                machineId: 'm-poll',
                app: 'monitor',
                type: 'self_update',
                status: 'running',
                stage: UpgradeStage.awaitingOnline,
                updatedAt: t1,
              ),
            ];
          }
          if (callNum == 2) {
            return [
              MachineCommand(
                id: 'cmd-poll',
                machineId: 'm-poll',
                app: 'monitor',
                type: 'self_update',
                status: 'succeeded',
                stage: UpgradeStage.completed,
                updatedAt: t2,
              ),
            ];
          }
          if (callNum == 3) {
            return [
              MachineCommand(
                id: 'cmd-rb',
                machineId: 'm-rb',
                app: 'monitor',
                type: 'self_update',
                status: 'running',
                stage: UpgradeStage.awaitingOnline,
                updatedAt: t3,
              ),
            ];
          }
          return [
            MachineCommand(
              id: 'cmd-rb',
              machineId: 'm-rb',
              app: 'monitor',
              type: 'self_update',
              status: 'rolled_back',
              stage: UpgradeStage.rolledBack,
              updatedAt: t4,
            ),
          ];
        };

      final container = ProviderContainer(
        overrides: [
          sharedPrefsProvider.overrideWithValue(prefs),
          statusRepositoryProvider.overrideWith((ref) {
            statusRepo = _SpyStatusRepository(ref);
            return statusRepo;
          }),
          upgradeRepositoryProvider.overrideWith(
            (ref) => UpgradeRepository(
              ref,
              clientFactory: (_, __) => client,
              pollInterval: const Duration(hours: 1),
              statusSyncDelay: const Duration(milliseconds: 20),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      container.read(statusRepositoryProvider.notifier);
      final repo = container.read(upgradeRepositoryProvider.notifier);
      // 首次加载进入 running/awaiting_online
      await Future<void>.delayed(const Duration(milliseconds: 10));
      expect(
        container.read(upgradeRepositoryProvider).forMachine('m-poll')?.isActive,
        isTrue,
      );
      expect(statusRepo.softRefreshCalls, 0);

      // 轮询观察到终态 succeeded -> 触发 softRefresh 刷新设备版本号
      await repo.syncFromServer();
      expect(
        container.read(upgradeRepositoryProvider).forMachine('m-poll')?.isSuccess,
        isTrue,
      );
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(statusRepo.softRefreshCalls, 1);

      // 另一台设备轮询观察到 rolled_back -> 同样触发 softRefresh
      await repo.syncFromServer();
      await repo.syncFromServer();
      expect(
        container.read(upgradeRepositoryProvider).forMachine('m-rb')?.isRolledBack,
        isTrue,
      );
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(statusRepo.softRefreshCalls, 2);
    },
  );

  test(
    'BatchUpgradeResult accurately distinguishes started, already queued, and failed targets',
    () {
      // 1 台新提交（m1）、1 台已在队列（m2 同时出现在 commands 与 skipped）、1 台提交失败（m3 仅在 skipped）
      const mixed = BatchUpgradeResult(
        commands: [
          MachineCommand(
            id: 'c1',
            machineId: 'm1',
            app: 'monitor',
            type: 'self_update',
            status: 'pending',
          ),
          MachineCommand(
            id: 'c2',
            machineId: 'm2',
            app: 'monitor',
            type: 'self_update',
            status: 'running',
          ),
        ],
        skipped: ['m2', 'm3'],
      );
      expect(mixed.startedCount, 1);
      expect(mixed.alreadyQueuedCount, 1);
      expect(mixed.failedCount, 1);
      expect(mixed.buildFeedbackMessage(), contains('已提交 1 台'));
      expect(mixed.buildFeedbackMessage(), contains('1 台已在队列中'));
      expect(mixed.buildFeedbackMessage(), contains('1 台提交失败'));

      // 全部提交失败（commands 为空，skipped 有 2 台）：不能误报「均已在升级队列中」
      const allFailed = BatchUpgradeResult(
        commands: [],
        skipped: ['m1', 'm2'],
      );
      expect(allFailed.startedCount, 0);
      expect(allFailed.alreadyQueuedCount, 0);
      expect(allFailed.failedCount, 2);
      expect(allFailed.buildFeedbackMessage(), contains('2 台设备提交升级失败'));
      expect(allFailed.buildFeedbackMessage(), isNot(contains('均已在升级队列中')));

      // 全部已在队列中
      const allQueued = BatchUpgradeResult(
        commands: [
          MachineCommand(
            id: 'c1',
            machineId: 'm1',
            app: 'monitor',
            type: 'self_update',
            status: 'running',
          ),
        ],
        skipped: ['m1'],
      );
      expect(allQueued.startedCount, 0);
      expect(allQueued.alreadyQueuedCount, 1);
      expect(allQueued.failedCount, 0);
      expect(allQueued.buildFeedbackMessage(), '目标设备均已在升级队列中');
    },
  );
}
