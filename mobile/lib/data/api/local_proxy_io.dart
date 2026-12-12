import 'dart:async';
import 'dart:io';

import 'local_proxy.dart';

const _proxyCacheTtl = Duration(seconds: 30);

LocalProxyConfig? _cachedProxy;
DateTime? _cachedProxyAt;

Future<LocalProxyConfig> resolveLocalProxyConfig({
  bool forceRefresh = false,
}) async {
  final now = DateTime.now();
  if (!forceRefresh &&
      _cachedProxy != null &&
      _cachedProxyAt != null &&
      now.difference(_cachedProxyAt!) < _proxyCacheTtl) {
    return _cachedProxy!;
  }

  final envCfg = parseEnvProxyMap(Platform.environment);
  if (envCfg.hasProxy) {
    _cachedProxy = envCfg;
    _cachedProxyAt = now;
    return envCfg;
  }

  LocalProxyConfig osCfg = const LocalProxyConfig();
  try {
    if (Platform.isWindows) {
      osCfg = await _detectWindowsSystemProxy();
    } else if (Platform.isMacOS) {
      osCfg = await _detectMacOSSystemProxy();
    } else if (Platform.isLinux) {
      osCfg = await _detectLinuxSystemProxy();
    }
  } catch (_) {
    osCfg = const LocalProxyConfig();
  }

  final resolved = osCfg.hasProxy ? osCfg : envCfg;
  _cachedProxy = resolved;
  _cachedProxyAt = now;
  return resolved;
}

/// 创建自动接入本机环境变量/操作系统代理的 Dart `HttpClient`。
Future<HttpClient> createLocalProxyHttpClient({
  Duration connectionTimeout = const Duration(seconds: 8),
  LocalProxyConfig? proxyOverride,
}) async {
  final proxy = proxyOverride ?? await resolveLocalProxyConfig();
  final client = HttpClient()..connectionTimeout = connectionTimeout;
  if (proxy.hasProxy) {
    client.findProxy = proxy.findProxyDirective;
    // 若代理地址携带用户名密码，一并注册代理凭据。
    for (final raw in {proxy.httpsProxy, proxy.httpProxy, proxy.allProxy}) {
      final u = Uri.tryParse(raw.trim());
      if (u == null || u.host.isEmpty || u.userInfo.isEmpty) continue;
      final scheme = u.scheme.toLowerCase();
      if (scheme != 'http' && scheme != 'https') continue;
      final colon = u.userInfo.indexOf(':');
      final user = colon >= 0
          ? Uri.decodeComponent(u.userInfo.substring(0, colon))
          : Uri.decodeComponent(u.userInfo);
      final pass = colon >= 0
          ? Uri.decodeComponent(u.userInfo.substring(colon + 1))
          : '';
      final port = u.hasPort ? u.port : (scheme == 'https' ? 443 : 80);
      client.addProxyCredentials(
        u.host,
        port,
        '',
        HttpClientBasicCredentials(user, pass),
      );
    }
  }
  return client;
}

Future<Map<String, String>> buildLocalProxyProcessEnv({
  Map<String, String> extra = const {},
}) async {
  final proxy = await resolveLocalProxyConfig();
  final env = Map<String, String>.from(Platform.environment);
  if (proxy.hasProxy) {
    if (proxy.httpProxy.isNotEmpty) {
      env['HTTP_PROXY'] = proxy.httpProxy;
      env['http_proxy'] = proxy.httpProxy;
    }
    if (proxy.httpsProxy.isNotEmpty) {
      env['HTTPS_PROXY'] = proxy.httpsProxy;
      env['https_proxy'] = proxy.httpsProxy;
    }
    if (proxy.allProxy.isNotEmpty) {
      env['ALL_PROXY'] = proxy.allProxy;
      env['all_proxy'] = proxy.allProxy;
    }
    if (proxy.noProxy.isNotEmpty) {
      env['NO_PROXY'] = proxy.noProxy;
      env['no_proxy'] = proxy.noProxy;
    }
  }
  env.addAll(extra);
  return env;
}

Future<LocalProxyConfig> _detectWindowsSystemProxy() async {
  final res = await Process.run(
    'reg',
    const [
      'query',
      r'HKCU\Software\Microsoft\Windows\CurrentVersion\Internet Settings',
    ],
  ).timeout(const Duration(seconds: 2));
  if (res.exitCode != 0) return const LocalProxyConfig();
  final stdoutText = '${res.stdout ?? ''}';
  var enabled = false;
  var proxyServer = '';
  var proxyOverride = '';
  for (final rawLine in stdoutText.split('\n')) {
    final line = rawLine.trim();
    final enableMatch = RegExp(
      r'^ProxyEnable\s+REG_DWORD\s+0x([0-9a-fA-F]+)',
      caseSensitive: false,
    ).firstMatch(line);
    if (enableMatch != null) {
      enabled = (int.tryParse(enableMatch.group(1)!, radix: 16) ?? 0) != 0;
      continue;
    }
    final serverMatch = RegExp(
      r'^ProxyServer\s+REG_\w+\s+(.+)$',
      caseSensitive: false,
    ).firstMatch(line);
    if (serverMatch != null) {
      proxyServer = serverMatch.group(1)!.trim();
      continue;
    }
    final overrideMatch = RegExp(
      r'^ProxyOverride\s+REG_\w+\s+(.+)$',
      caseSensitive: false,
    ).firstMatch(line);
    if (overrideMatch != null) {
      proxyOverride = overrideMatch.group(1)!.trim();
    }
  }
  if (!enabled || proxyServer.isEmpty) return const LocalProxyConfig();
  return parseWindowsProxyServer(proxyServer, proxyOverride);
}

Future<LocalProxyConfig> _detectMacOSSystemProxy() async {
  final res = await Process.run('scutil', const ['--proxy'])
      .timeout(const Duration(seconds: 2));
  if (res.exitCode != 0) return const LocalProxyConfig();
  return parseScutilProxyOutput('${res.stdout ?? ''}');
}

Future<LocalProxyConfig> _detectLinuxSystemProxy() async {
  // 1. GNOME gsettings
  try {
    final modeRes = await Process.run(
      'gsettings',
      const ['get', 'org.gnome.system.proxy', 'mode'],
    ).timeout(const Duration(seconds: 2));
    if (modeRes.exitCode == 0 &&
        '${modeRes.stdout ?? ''}'.trim().replaceAll("'", '') == 'manual') {
      Future<String> gget(String schema, String key) async {
        final r = await Process.run('gsettings', ['get', schema, key])
            .timeout(const Duration(seconds: 2));
        if (r.exitCode != 0) return '';
        return '${r.stdout ?? ''}'.trim().replaceAll("'", '');
      }

      final httpHost = await gget('org.gnome.system.proxy.http', 'host');
      final httpPort = await gget('org.gnome.system.proxy.http', 'port');
      final httpsHost = await gget('org.gnome.system.proxy.https', 'host');
      final httpsPort = await gget('org.gnome.system.proxy.https', 'port');
      final socksHost = await gget('org.gnome.system.proxy.socks', 'host');
      final socksPort = await gget('org.gnome.system.proxy.socks', 'port');
      final ignoreHosts =
          await gget('org.gnome.system.proxy', 'ignore-hosts');

      String joinAddr(String h, String p, String scheme) {
        if (h.isEmpty) return '';
        final port = int.tryParse(p) ?? 0;
        final hp = port > 0 ? '$h:$port' : h;
        return normalizeLocalProxyAddress(hp, defaultScheme: scheme);
      }

      final httpUrl = joinAddr(httpHost, httpPort, 'http');
      final httpsUrl = joinAddr(httpsHost, httpsPort, 'http');
      final socksUrl = joinAddr(socksHost, socksPort, 'socks5');
      if (httpUrl.isNotEmpty || httpsUrl.isNotEmpty || socksUrl.isNotEmpty) {
        final cleanedNoProxy =
            ignoreHosts.replaceAll('[', '').replaceAll(']', '');
        return LocalProxyConfig(
          httpProxy: httpUrl.isNotEmpty ? httpUrl : httpsUrl,
          httpsProxy: httpsUrl.isNotEmpty ? httpsUrl : httpUrl,
          allProxy: socksUrl.isNotEmpty
              ? socksUrl
              : (httpsUrl.isNotEmpty ? httpsUrl : httpUrl),
          noProxy: mergeLocalNoProxyLists([cleanedNoProxy]),
          source: 'linux_gnome',
        );
      }
    }
  } catch (_) {}

  // 2. KDE ~/.config/kioslaverc
  try {
    final home = Platform.environment['HOME'] ?? '';
    if (home.isNotEmpty) {
      final f = File('$home/.config/kioslaverc');
      if (await f.exists()) {
        final content = await f.readAsString();
        var inProxy = false;
        var manual = false;
        var httpRaw = '';
        var httpsRaw = '';
        var noProxyRaw = '';
        for (final rawLine in content.split('\n')) {
          final line = rawLine.trim();
          if (line.startsWith('[') && line.endsWith(']')) {
            inProxy = line.toLowerCase().contains('proxy settings');
            continue;
          }
          if (!inProxy || !line.contains('=')) continue;
          final idx = line.indexOf('=');
          final k = line.substring(0, idx).trim();
          final v = line.substring(idx + 1).trim();
          if (k == 'ProxyType' && v == '1') manual = true;
          if (k == 'httpProxy') httpRaw = v.replaceAll(' ', ':');
          if (k == 'httpsProxy') httpsRaw = v.replaceAll(' ', ':');
          if (k == 'NoProxyFor') noProxyRaw = v;
        }
        if (manual) {
          final httpUrl =
              normalizeLocalProxyAddress(httpRaw, defaultScheme: 'http');
          final httpsUrl =
              normalizeLocalProxyAddress(httpsRaw, defaultScheme: 'http');
          if (httpUrl.isNotEmpty || httpsUrl.isNotEmpty) {
            return LocalProxyConfig(
              httpProxy: httpUrl.isNotEmpty ? httpUrl : httpsUrl,
              httpsProxy: httpsUrl.isNotEmpty ? httpsUrl : httpUrl,
              allProxy: httpsUrl.isNotEmpty ? httpsUrl : httpUrl,
              noProxy: mergeLocalNoProxyLists([noProxyRaw]),
              source: 'linux_kde',
            );
          }
        }
      }
    }
  } catch (_) {}

  return const LocalProxyConfig();
}
