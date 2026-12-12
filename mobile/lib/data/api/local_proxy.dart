import 'local_proxy_stub.dart'
    if (dart.library.io) 'local_proxy_io.dart' as impl;

/// 本机已解析的代理配置（支持环境变量与 Windows / macOS / Linux 系统代理）。
class LocalProxyConfig {
  const LocalProxyConfig({
    this.httpProxy = '',
    this.httpsProxy = '',
    this.allProxy = '',
    this.noProxy = '',
    this.source = 'none',
  });

  final String httpProxy;
  final String httpsProxy;
  final String allProxy;
  final String noProxy;
  final String source;

  bool get hasProxy =>
      httpProxy.isNotEmpty || httpsProxy.isNotEmpty || allProxy.isNotEmpty;

  String get primaryUrl {
    for (final u in [httpsProxy, httpProxy, allProxy]) {
      if (u.trim().isNotEmpty) return u.trim();
    }
    return '';
  }

  /// 为指定目标 URL 选择适合 Dart HttpClient.findProxy 的 HTTP/HTTPS 代理地址（忽略不支持的 socks 协议）。
  Uri? selectHttpProxyUri(Uri target) {
    if (!hasProxy || shouldBypassLocalProxy(target, noProxy)) {
      return null;
    }
    final candidates = target.scheme.toLowerCase() == 'http'
        ? [httpProxy, httpsProxy, allProxy]
        : [httpsProxy, httpProxy, allProxy];
    for (final raw in candidates) {
      final parsed = Uri.tryParse(raw.trim());
      if (parsed == null || parsed.host.isEmpty) continue;
      final scheme = parsed.scheme.toLowerCase();
      if (scheme == 'http' || scheme == 'https') {
        return parsed;
      }
    }
    return null;
  }

  /// 生成供 Dart `HttpClient.findProxy` 使用的代理指令字符串。
  String findProxyDirective(Uri target) {
    final proxyUri = selectHttpProxyUri(target);
    if (proxyUri == null) return 'DIRECT';
    final port = proxyUri.hasPort
        ? proxyUri.port
        : (proxyUri.scheme.toLowerCase() == 'https' ? 443 : 80);
    return 'PROXY ${proxyUri.host}:$port; DIRECT';
  }
}

/// 探测当前设备生效的环境变量或操作系统代理（桌面端短时缓存 30 秒，Web 端返回空配置）。
Future<LocalProxyConfig> resolveLocalProxyConfig({bool forceRefresh = false}) {
  return impl.resolveLocalProxyConfig(forceRefresh: forceRefresh);
}

/// 构造包含系统代理环境变量的子进程环境表（供本机 `git clone` 等命令使用）。
Future<Map<String, String>> buildLocalProxyProcessEnv({
  Map<String, String> extra = const {},
}) {
  return impl.buildLocalProxyProcessEnv(extra: extra);
}

/// 规范化代理地址，为缺省协议头的 `host:port` 补齐默认协议。
String normalizeLocalProxyAddress(
  String raw, {
  String defaultScheme = 'http',
}) {
  var s = raw.trim();
  if (s.isEmpty) return '';
  if (!s.contains('://')) {
    s = '$defaultScheme://$s';
  }
  final parsed = Uri.tryParse(s);
  if (parsed == null || parsed.host.isEmpty) return '';
  final scheme = parsed.scheme.toLowerCase();
  switch (scheme) {
    case 'http':
    case 'https':
    case 'socks5':
    case 'socks5h':
      return parsed.toString();
    case 'socks':
    case 'socks4':
    case 'socks4a':
      return parsed.replace(scheme: 'socks5').toString();
    default:
      return '';
  }
}

/// 合并多段 `NO_PROXY` / `ProxyOverride` 直连白名单，自动包含本机回环地址。
String mergeLocalNoProxyLists(Iterable<String> lists) {
  final seen = <String>{};
  final out = <String>[];
  void add(String item) {
    final v = item.trim();
    if (v.isEmpty || v.toLowerCase() == '<local>') return;
    final key = v.toLowerCase();
    if (seen.add(key)) out.add(v);
  }

  for (final base in const ['localhost', '127.0.0.1', '::1']) {
    add(base);
  }
  for (final raw in lists) {
    for (final part in raw.split(RegExp(r'[,;\s]+'))) {
      add(part);
    }
  }
  return out.join(',');
}

/// 判断目标地址是否命中回环地址或 `NO_PROXY` 直连规则。
bool shouldBypassLocalProxy(Uri target, String noProxy) {
  final host = target.host.trim().toLowerCase();
  if (host.isEmpty ||
      host == 'localhost' ||
      host == '127.0.0.1' ||
      host == '::1') {
    return true;
  }
  if (noProxy.trim().isEmpty) return false;
  final port = target.hasPort
      ? '${target.port}'
      : (target.scheme.toLowerCase() == 'https' ? '443' : '80');
  for (final raw in noProxy.split(RegExp(r'[,;\s]+'))) {
    var rule = raw.trim().toLowerCase();
    if (rule.isEmpty || rule == '<local>') continue;
    if (rule == '*') return true;
    String ruleHost = rule;
    String rulePort = '';
    final colonIdx = rule.lastIndexOf(':');
    if (colonIdx > 0 && !rule.contains(']')) {
      final maybePort = rule.substring(colonIdx + 1);
      if (int.tryParse(maybePort) != null) {
        ruleHost = rule.substring(0, colonIdx);
        rulePort = maybePort;
      }
    }
    if (rulePort.isNotEmpty && rulePort != port) continue;
    if (ruleHost.startsWith('*')) {
      ruleHost = ruleHost.substring(1);
    }
    if (ruleHost.startsWith('.')) {
      final bare = ruleHost.substring(1);
      if (host == bare || host.endsWith(ruleHost)) return true;
    } else if (host == ruleHost || host.endsWith('.$ruleHost')) {
      return true;
    }
  }
  return false;
}

/// 解析环境变量中的代理配置。
LocalProxyConfig parseEnvProxyMap(Map<String, String> env) {
  String pick(List<String> keys) {
    for (final k in keys) {
      final direct = env[k];
      if (direct != null && direct.trim().isNotEmpty) return direct.trim();
      for (final entry in env.entries) {
        if (entry.key.toLowerCase() == k.toLowerCase() &&
            entry.value.trim().isNotEmpty) {
          return entry.value.trim();
        }
      }
    }
    return '';
  }

  final httpRaw = pick(const ['HTTP_PROXY', 'http_proxy']);
  final httpsRaw = pick(const ['HTTPS_PROXY', 'https_proxy']);
  final allRaw = pick(const ['ALL_PROXY', 'all_proxy']);
  final noProxyRaw = pick(const ['NO_PROXY', 'no_proxy']);

  final httpUrl = normalizeLocalProxyAddress(httpRaw, defaultScheme: 'http');
  final httpsUrl = normalizeLocalProxyAddress(httpsRaw, defaultScheme: 'http');
  final allUrl = normalizeLocalProxyAddress(allRaw, defaultScheme: 'http');
  if (httpUrl.isEmpty && httpsUrl.isEmpty && allUrl.isEmpty) {
    return LocalProxyConfig(noProxy: mergeLocalNoProxyLists([noProxyRaw]));
  }
  return LocalProxyConfig(
    httpProxy: httpUrl.isNotEmpty ? httpUrl : (httpsUrl.isNotEmpty ? httpsUrl : allUrl),
    httpsProxy: httpsUrl.isNotEmpty ? httpsUrl : (httpUrl.isNotEmpty ? httpUrl : allUrl),
    allProxy: allUrl.isNotEmpty ? allUrl : (httpsUrl.isNotEmpty ? httpsUrl : httpUrl),
    noProxy: mergeLocalNoProxyLists([noProxyRaw]),
    source: 'env',
  );
}

/// 解析 Windows 注册表 `Internet Settings` 中的 `ProxyServer` 与 `ProxyOverride`。
LocalProxyConfig parseWindowsProxyServer(
  String proxyServer,
  String proxyOverride,
) {
  final raw = proxyServer.trim();
  if (raw.isEmpty) return const LocalProxyConfig();
  String httpUrl = '';
  String httpsUrl = '';
  String socksUrl = '';
  if (raw.contains('=')) {
    for (final seg in raw.split(';')) {
      final idx = seg.indexOf('=');
      if (idx <= 0) continue;
      final scheme = seg.substring(0, idx).trim().toLowerCase();
      final val = seg.substring(idx + 1).trim();
      switch (scheme) {
        case 'http':
          httpUrl = normalizeLocalProxyAddress(val, defaultScheme: 'http');
        case 'https':
          httpsUrl = normalizeLocalProxyAddress(val, defaultScheme: 'http');
        case 'socks':
        case 'socks5':
          socksUrl = normalizeLocalProxyAddress(val, defaultScheme: 'socks5');
      }
    }
  } else {
    final norm = normalizeLocalProxyAddress(raw, defaultScheme: 'http');
    httpUrl = norm;
    httpsUrl = norm;
  }
  if (httpUrl.isEmpty && httpsUrl.isEmpty && socksUrl.isEmpty) {
    return const LocalProxyConfig();
  }
  return LocalProxyConfig(
    httpProxy: httpUrl.isNotEmpty ? httpUrl : httpsUrl,
    httpsProxy: httpsUrl.isNotEmpty ? httpsUrl : httpUrl,
    allProxy: socksUrl.isNotEmpty
        ? socksUrl
        : (httpsUrl.isNotEmpty ? httpsUrl : httpUrl),
    noProxy: mergeLocalNoProxyLists([proxyOverride]),
    source: 'windows_registry',
  );
}

/// 解析 macOS `scutil --proxy` 输出。
LocalProxyConfig parseScutilProxyOutput(String output) {
  final values = <String, String>{};
  final exceptions = <String>[];
  var inExceptions = false;
  for (final rawLine in output.split('\n')) {
    final line = rawLine.trim();
    if (line.startsWith('ExceptionsList')) {
      inExceptions = true;
      continue;
    }
    if (inExceptions) {
      if (line == '}') {
        inExceptions = false;
        continue;
      }
      final idx = line.indexOf(':');
      if (idx > 0) {
        final v = line.substring(idx + 1).trim();
        if (v.isNotEmpty) exceptions.add(v);
      }
      continue;
    }
    final idx = line.indexOf(':');
    if (idx <= 0) continue;
    final k = line.substring(0, idx).trim();
    final v = line.substring(idx + 1).trim();
    values[k] = v;
  }

  String buildAddr(String enableKey, String hostKey, String portKey, String scheme) {
    if (values[enableKey] != '1') return '';
    final host = (values[hostKey] ?? '').trim();
    final port = (values[portKey] ?? '').trim();
    if (host.isEmpty) return '';
    final hostPort = port.isNotEmpty && port != '0' ? '$host:$port' : host;
    return normalizeLocalProxyAddress(hostPort, defaultScheme: scheme);
  }

  final httpUrl = buildAddr('HTTPEnable', 'HTTPProxy', 'HTTPPort', 'http');
  final httpsUrl = buildAddr('HTTPSEnable', 'HTTPSProxy', 'HTTPSPort', 'http');
  final socksUrl = buildAddr('SOCKSEnable', 'SOCKSProxy', 'SOCKSPort', 'socks5');
  if (httpUrl.isEmpty && httpsUrl.isEmpty && socksUrl.isEmpty) {
    return const LocalProxyConfig();
  }
  return LocalProxyConfig(
    httpProxy: httpUrl.isNotEmpty ? httpUrl : httpsUrl,
    httpsProxy: httpsUrl.isNotEmpty ? httpsUrl : httpUrl,
    allProxy: socksUrl.isNotEmpty
        ? socksUrl
        : (httpsUrl.isNotEmpty ? httpsUrl : httpUrl),
    noProxy: mergeLocalNoProxyLists(exceptions),
    source: 'macos_scutil',
  );
}
