import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/update/app_update_controller.dart';
import 'package:qingya/data/update/app_update_service.dart';
import 'package:qingya/domain/changelog_parser.dart';

class _FakeUpdateService extends AppUpdateService {
  _FakeUpdateService(this.result);
  AppUpdateCheckResult result;
  int checks = 0;

  @override
  Future<AppUpdateCheckResult> checkLatest(
    String currentVersion, {
    String? serverBaseUrl,
    String? apiKey,
  }) async {
    checks++;
    return result;
  }

  @override
  Future<String?> findCachedInstaller({
    required String tag,
    int? expectedSize,
    String? expectedSha256,
  }) async =>
      null;
}

void main() {
  test('parseChangelogMarkdown parses Arke-style sections and badges', () {
    const md = '''
# 更新日志

## 2.1.0 (2026-12-31)

### 重点

- **历史日志**：设置页支持离线查看历史版本更新日志

### 用起来不一样的地方

- `变更` 默认开启启动自动检查更新

### 用量与调用记录

- `新增` 调用记录新增思考等级列
- `修复` 修复价表同步卡死问题

## 2.0.13 (2026-12-30)

### 采集端与兼容性

- `新增` 支持读取 Codex 思考等级
''';

    final entries = parseChangelogMarkdown(md);
    expect(entries.length, 2);
    expect(entries.first.version, '2.1.0');
    expect(entries.first.date, '2026-12-31');
    expect(entries.first.sections.length, 3);
    expect(entries.first.sections.first.items.first.kind,
        ChangelogItemKind.highlight);
    expect(entries.first.firstSummary, '历史日志：设置页支持离线查看历史版本更新日志');
    expect(entries.first.sections[1].items.first.kind,
        ChangelogItemKind.changed);
    expect(
        entries.first.sections[2].items.first.kind, ChangelogItemKind.added);
    expect(
        entries.first.sections[2].items.last.kind, ChangelogItemKind.fixed);
  });

  test('mergeChangelogEntries deduplicates and sorts descending', () {
    final bundled = parseChangelogMarkdown('''
## 2.0.12 (2026-12-29)

### 设置与更新

- `修复` 优化价表同步
''');
    final merged = mergeChangelogEntries(
      bundled: bundled,
      remote: [
        const ReleaseHistoryItem(
          version: '2.0.13',
          tag: 'v2.0.13',
          notes: '### 用量与调用记录\n\n- `新增` 新增思考等级列',
        ),
        const ReleaseHistoryItem(
          version: '2.0.12',
          tag: 'v2.0.12',
          notes: '### 远端重复\n\n- `修复` 重复',
        ),
      ],
    );
    expect(merged.map((e) => e.version).toList(), ['2.0.13', '2.0.12']);
    expect(merged.last.sections.first.title, '设置与更新');
  });

  test('AppUpdateController shows floating banner on available and respects ignore',
      () async {
    final svc = _FakeUpdateService(
      const AppUpdateCheckResult(
        ok: true,
        hasUpdate: true,
        tag: 'v2.0.14',
        remoteVersion: '2.0.14',
        localVersion: '2.0.13',
        apkUrl: 'https://example.com/app.apk',
        releaseNotes: '### 设置与更新\n\n- `新增` 支持自动检查更新',
      ),
    );
    final ctrl = AppUpdateController(service: svc, isDesktop: () => true);
    addTearDown(ctrl.dispose);

    await ctrl.checkForUpdate(currentVersion: '2.0.13', silent: true);
    expect(ctrl.state.phase, AppUpdatePhase.available);
    expect(ctrl.state.shouldShowFloatingBanner, isTrue);

    String? savedIgnored;
    await ctrl.ignoreCurrentVersion((tag) async {
      savedIgnored = tag;
    });
    expect(savedIgnored, 'v2.0.14');
    expect(ctrl.state.shouldShowFloatingBanner, isFalse);

    // 同一被忽略版本再次静默检查不再弹条。
    await ctrl.checkForUpdate(currentVersion: '2.0.13', silent: true);
    expect(ctrl.state.shouldShowFloatingBanner, isFalse);
    expect(svc.checks, 2);

    // 定时检查可按配置触发。
    ctrl.configureAutoCheck(
      enabled: true,
      initialDelay: const Duration(milliseconds: 20),
      interval: const Duration(hours: 6),
      contextLoader: () async => (
        currentVersion: '2.0.13',
        serverBaseUrl: null,
        apiKey: null,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(svc.checks, greaterThanOrEqualTo(3));
    ctrl.stopAutoCheck();
  });
}
