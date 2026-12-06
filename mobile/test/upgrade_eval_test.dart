import 'package:flutter_test/flutter_test.dart';
import 'package:qingya/data/repo/release_provider.dart';
import 'package:qingya/domain/models.dart';

void main() {
  const officialSha =
      '1111111111111111111111111111111111111111111111111111111111111111';
  const otherSha =
      '2222222222222222222222222222222222222222222222222222222222222222';

  const latest = ReleaseInfo(
    version: '0.7.0',
    tag: 'v0.7.0',
    assets: [
      ReleaseAssetInfo(
        name: 'agent-status-monitor-linux-amd64',
        os: 'linux',
        arch: 'amd64',
        sha256: officialSha,
      ),
      ReleaseAssetInfo(
        name: 'agent-status-monitor-linux-arm64',
        os: 'linux',
        arch: 'arm64',
        sha256: otherSha,
      ),
    ],
  );

  test('same version and matching sha256 reports upToDate with verified digest', () {
    const m = Machine(
      machineId: 'm1',
      machineName: 'Box',
      platform: 'linux',
      arch: 'amd64',
      version: 'v0.7.0',
      binarySha256: officialSha,
      online: true,
    );
    final eval = evaluateMonitorUpgrade(m, latest);
    expect(eval.status, MonitorUpgradeStatus.upToDate);
    expect(eval.needsUpgrade, isFalse);
    expect(eval.hasDigestVerified, isTrue);
  });

  test('same version but different sha256 reports digestMismatch', () {
    const m = Machine(
      machineId: 'm1',
      machineName: 'Box',
      platform: 'linux',
      arch: 'amd64',
      version: 'v0.7.0',
      binarySha256: otherSha,
      online: true,
    );
    final eval = evaluateMonitorUpgrade(m, latest);
    expect(eval.status, MonitorUpgradeStatus.digestMismatch);
    expect(eval.needsUpgrade, isTrue);
    expect(eval.remoteSha256, officialSha);
  });

  test('older semver reports newerVersion', () {
    const m = Machine(
      machineId: 'm1',
      machineName: 'Box',
      platform: 'linux',
      arch: 'amd64',
      version: 'v0.6.1',
      binarySha256: otherSha,
      online: true,
    );
    final eval = evaluateMonitorUpgrade(m, latest);
    expect(eval.status, MonitorUpgradeStatus.newerVersion);
    expect(eval.needsUpgrade, isTrue);
  });

  test('dev build reports devOrUnknown and allows upgrade', () {
    const m = Machine(
      machineId: 'm1',
      machineName: 'Box',
      platform: 'linux',
      arch: 'amd64',
      version: 'dev',
      binarySha256: otherSha,
      online: true,
    );
    final eval = evaluateMonitorUpgrade(m, latest);
    expect(eval.status, MonitorUpgradeStatus.devOrUnknown);
    expect(eval.needsUpgrade, isTrue);
  });

  test('legacy monitor without sha256 falls back cleanly on same version', () {
    const m = Machine(
      machineId: 'm1',
      machineName: 'Box',
      platform: 'linux',
      version: 'v0.7.0',
      online: true,
    );
    final eval = evaluateMonitorUpgrade(m, latest);
    expect(eval.status, MonitorUpgradeStatus.upToDate);
    expect(eval.needsUpgrade, isFalse);
    expect(eval.hasDigestVerified, isFalse);
  });
}
