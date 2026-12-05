import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models.dart';
import '../api/rest_client.dart';
import '../prefs/settings_store.dart';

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
  final settings = ref.watch(settingsProvider);
  if (settings.demoMode) {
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
  if (settings.baseUrl.trim().isEmpty || settings.apiKey.trim().isEmpty) {
    return null;
  }
  try {
    final client = RestClient(
      baseUrl: settings.baseUrl,
      apiKey: settings.apiKey,
    );
    return await client.fetchLatestRelease();
  } catch (_) {
    // 离线或无发版资产时静默降级，不阻塞设备列表渲染。
    return null;
  }
});
