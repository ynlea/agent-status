import 'local_proxy.dart';

Future<LocalProxyConfig> resolveLocalProxyConfig({
  bool forceRefresh = false,
}) async {
  return const LocalProxyConfig();
}

Future<Map<String, String>> buildLocalProxyProcessEnv({
  Map<String, String> extra = const {},
}) async {
  return Map<String, String>.from(extra);
}
