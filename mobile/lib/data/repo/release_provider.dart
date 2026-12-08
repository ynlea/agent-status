import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models.dart';
import '../api/rest_client.dart';
import '../prefs/settings_store.dart';

/// 设备监测端升级评估状态（结合语义版本号 + 二进制 SHA256 双重比对）。
enum MonitorUpgradeStatus {
  /// 版本一致（且校验和一致，或旧监测端未上报摘要时按版本一致处理）
  upToDate,
  /// 远端版本号高于当前设备版本号
  newerVersion,
  /// 当前为开发版（dev）或未上报有效版本号
  devOrUnknown,
  /// 版本号一致，但二进制文件校验和与官方发行包不同
  digestMismatch,
}

class MonitorUpgradeEvaluation {
  const MonitorUpgradeEvaluation({
    required this.status,
    required this.currentVersion,
    required this.targetTag,
    this.localSha256 = '',
    this.remoteSha256 = '',
    this.matchedAsset,
  });

  final MonitorUpgradeStatus status;
  final String currentVersion;
  final String targetTag;
  final String localSha256;
  final String remoteSha256;
  final ReleaseAssetInfo? matchedAsset;

  bool get needsUpgrade => status != MonitorUpgradeStatus.upToDate;

  bool get hasDigestVerified =>
      localSha256.isNotEmpty &&
      remoteSha256.isNotEmpty &&
      localSha256 == remoteSha256;

  String get shortLocalSha =>
      localSha256.length >= 8 ? localSha256.substring(0, 8) : localSha256;

  String get shortRemoteSha =>
      remoteSha256.length >= 8 ? remoteSha256.substring(0, 8) : remoteSha256;
}

/// 综合比较设备版本号与可执行文件 SHA256，判断是否需要升级或覆盖同步。
MonitorUpgradeEvaluation evaluateMonitorUpgrade(
  Machine machine,
  ReleaseInfo latest,
) {
  final current = machine.version.trim();
  final targetTag =
      latest.tag.trim().isNotEmpty ? latest.tag.trim() : latest.version.trim();
  final matchedAsset = latest.assetFor(machine.platform, machine.arch);
  final localSha = machine.binarySha256.trim().toLowerCase();
  final remoteSha = (matchedAsset?.sha256 ?? '').trim().toLowerCase();

  final curParts = _parseSemver(current);
  final latParts = _parseSemver(targetTag);

  if (latParts == null) {
    final mismatch =
        localSha.isNotEmpty && remoteSha.isNotEmpty && localSha != remoteSha;
    return MonitorUpgradeEvaluation(
      status: mismatch
          ? MonitorUpgradeStatus.digestMismatch
          : MonitorUpgradeStatus.upToDate,
      currentVersion: current,
      targetTag: targetTag,
      localSha256: localSha,
      remoteSha256: remoteSha,
      matchedAsset: matchedAsset,
    );
  }

  if (curParts == null) {
    // 开发版（dev）或未上报版本号：除非二进制校验和与官方包完全一致，否则提示可升级至正式版。
    final sameBin =
        localSha.isNotEmpty && remoteSha.isNotEmpty && localSha == remoteSha;
    return MonitorUpgradeEvaluation(
      status: sameBin
          ? MonitorUpgradeStatus.upToDate
          : MonitorUpgradeStatus.devOrUnknown,
      currentVersion: current,
      targetTag: targetTag,
      localSha256: localSha,
      remoteSha256: remoteSha,
      matchedAsset: matchedAsset,
    );
  }

  var cmp = 0;
  for (var i = 0; i < 3; i++) {
    if (curParts[i] != latParts[i]) {
      cmp = curParts[i] < latParts[i] ? -1 : 1;
      break;
    }
  }
  if (cmp < 0) {
    return MonitorUpgradeEvaluation(
      status: MonitorUpgradeStatus.newerVersion,
      currentVersion: current,
      targetTag: targetTag,
      localSha256: localSha,
      remoteSha256: remoteSha,
      matchedAsset: matchedAsset,
    );
  }
  if (cmp > 0) {
    return MonitorUpgradeEvaluation(
      status: MonitorUpgradeStatus.upToDate,
      currentVersion: current,
      targetTag: targetTag,
      localSha256: localSha,
      remoteSha256: remoteSha,
      matchedAsset: matchedAsset,
    );
  }
  // 版本号一致：进一步比对二进制 SHA256，防止同标签重编译或本地非官方构建漏判。
  if (localSha.isNotEmpty && remoteSha.isNotEmpty && localSha != remoteSha) {
    return MonitorUpgradeEvaluation(
      status: MonitorUpgradeStatus.digestMismatch,
      currentVersion: current,
      targetTag: targetTag,
      localSha256: localSha,
      remoteSha256: remoteSha,
      matchedAsset: matchedAsset,
    );
  }
  return MonitorUpgradeEvaluation(
    status: MonitorUpgradeStatus.upToDate,
    currentVersion: current,
    targetTag: targetTag,
    localSha256: localSha,
    remoteSha256: remoteSha,
    matchedAsset: matchedAsset,
  );
}

/// 快捷判断在线设备是否存在可升级或构建不一致需要同步的情况。
bool isMachineUpgradeAvailable(Machine machine, ReleaseInfo? latest) {
  if (latest == null || !machine.online) return false;
  return evaluateMonitorUpgrade(machine, latest).needsUpgrade;
}

/// 比较两个语义化版本号（如 v0.1.16 与 v0.2.0），判断 current 是否落后于 latest。
bool isMonitorVersionOutdated(String current, String latest) {
  final curParts = _parseSemver(current);
  final latParts = _parseSemver(latest);
  if (curParts == null || latParts == null) return false;
  for (var i = 0; i < 3; i++) {
    if (curParts[i] != latParts[i]) {
      return curParts[i] < latParts[i];
    }
  }
  return false;
}

List<int>? _parseSemver(String raw) {
  var s = raw.trim();
  if (s.isEmpty) return null;
  if (s.startsWith('v') || s.startsWith('V')) {
    s = s.substring(1);
  }
  // 去掉预发布后缀（如 -verify / -rc1）
  final dash = s.indexOf('-');
  if (dash > 0) s = s.substring(0, dash);
  final plus = s.indexOf('+');
  if (plus > 0) s = s.substring(0, plus);
  final segs = s.split('.');
  if (segs.length < 2) return null;
  final out = <int>[];
  for (var i = 0; i < 3; i++) {
    if (i >= segs.length) {
      out.add(0);
      continue;
    }
    final n = int.tryParse(segs[i]);
    if (n == null) return null;
    out.add(n);
  }
  return out;
}

/// 缓存服务端最新监测端版本信息，供侧栏、总览和设备运维台共享。
final latestReleaseProvider = FutureProvider<ReleaseInfo?>((ref) async {
  final conn = ref.watch(
    settingsProvider.select(
      (s) => (baseUrl: s.baseUrl, apiKey: s.apiKey, demoMode: s.demoMode),
    ),
  );
  if (conn.demoMode) {
    return ReleaseInfo(
      version: '0.5.0',
      tag: 'v0.5.0',
      publishedAt: DateTime.now().subtract(const Duration(days: 1)),
      assets: const [
        ReleaseAssetInfo(
          name: 'agent-status-monitor-linux-amd64',
          os: 'linux',
          arch: 'amd64',
          proxyPath: '/api/v1/releases/download?version=v0.5.0&os=linux&arch=amd64',
        ),
        ReleaseAssetInfo(
          name: 'agent-status-monitor-windows-amd64.exe',
          os: 'windows',
          arch: 'amd64',
          proxyPath:
              '/api/v1/releases/download?version=v0.5.0&os=windows&arch=amd64',
        ),
      ],
    );
  }
  if (conn.baseUrl.trim().isEmpty || conn.apiKey.trim().isEmpty) {
    return null;
  }
  try {
    final client = RestClient(
      baseUrl: conn.baseUrl,
      apiKey: conn.apiKey,
    );
    return await client.fetchLatestRelease();
  } catch (_) {
    // 离线或无发版资产时静默降级，不阻塞设备列表渲染。
    return null;
  }
});
