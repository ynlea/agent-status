import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

/// GitHub Release 检查 / 下载 / 调起系统安装。
class AppUpdateService {
  AppUpdateService({
    http.Client? client,
    this.repoOwner = 'ynlea',
    this.repoName = 'agent-status',
    this.apkAssetName = 'qingya-android-release.apk',
    this.windowsSetupAssetName = 'qingya-windows-setup.exe',
    this.cacheRootPath,
  }) : _client = client ?? http.Client();

  final http.Client _client;
  final String repoOwner;
  final String repoName;
  final String apkAssetName;
  final String windowsSetupAssetName;
  final String? cacheRootPath;

  static const _installChannel = MethodChannel('qingya/updater');

  /// 当前平台期望的安装包资产名。
  String get platformAssetName {
    if (Platform.isAndroid) return apkAssetName;
    if (Platform.isWindows) return windowsSetupAssetName;
    return apkAssetName;
  }

  Uri get _latestUri => Uri.https(
        'api.github.com',
        '/repos/$repoOwner/$repoName/releases/latest',
      );

  Map<String, String> get _headers => {
        'Accept': 'application/vnd.github+json',
        'User-Agent': Platform.isWindows ? 'qingya-windows' : 'qingya-android',
        'X-GitHub-Api-Version': '2022-11-28',
      };

  /// 查询最新版本：若配置了私有服务端且其已同步客户端安装包，优先走服务端国内直连源，失败时自动回退 GitHub Release。
  Future<AppUpdateCheckResult> checkLatest(
    String currentVersion, {
    String? serverBaseUrl,
    String? apiKey,
  }) async {
    final base = (serverBaseUrl ?? '').trim().replaceAll(RegExp(r'/+$'), '');
    final key = (apiKey ?? '').trim();
    if (base.isNotEmpty && key.isNotEmpty) {
      final fromServer = await _tryCheckFromServer(
        currentVersion: currentVersion,
        baseUrl: base,
        apiKey: key,
      );
      if (fromServer != null) return fromServer;
    }
    return _checkFromGitHub(currentVersion);
  }

  Future<AppUpdateCheckResult?> _tryCheckFromServer({
    required String currentVersion,
    required String baseUrl,
    required String apiKey,
  }) async {
    try {
      final uri = Uri.parse('$baseUrl/api/v1/releases/latest?refresh=1');
      final res = await _client
          .get(
            uri,
            headers: {
              'Authorization': 'Bearer $apiKey',
              'Accept': 'application/json',
              'User-Agent':
                  Platform.isWindows ? 'qingya-windows' : 'qingya-android',
            },
          )
          .timeout(const Duration(seconds: 15));
      if (res.statusCode != 200) return null;
      final body = jsonDecode(res.body);
      if (body is! Map<String, dynamic>) return null;
      final tag = '${body['tag'] ?? body['version'] ?? ''}'.trim();
      final remote = normalizeVersion(tag);
      final local = normalizeVersion(currentVersion);
      if (tag.isEmpty || remote.isEmpty) return null;

      final wantOs = Platform.isWindows ? 'windows' : 'android';
      final rawAppAssets = body['app_assets'];
      String? assetUrl;
      int? assetSize;
      if (rawAppAssets is List) {
        for (final a in rawAppAssets) {
          if (a is! Map) continue;
          final os = '${a['os'] ?? ''}'.trim().toLowerCase();
          final name = '${a['name'] ?? ''}'.trim();
          if (os == wantOs || name == platformAssetName) {
            final proxyPath = '${a['proxy_path'] ?? ''}'.trim();
            if (proxyPath.isNotEmpty) {
              assetUrl = proxyPath.startsWith('http://') ||
                      proxyPath.startsWith('https://')
                  ? proxyPath
                  : '$baseUrl$proxyPath';
            }
            final rawSize = a['size'];
            if (rawSize is num && rawSize > 0) {
              assetSize = rawSize.toInt();
            }
            break;
          }
        }
      }
      final newer = compareSemver(remote, local) > 0;
      // 服务端尚未托管当前平台安装包时，回退 GitHub 源，避免用户因旧版服务端错过更新。
      if (newer && (assetUrl == null || assetUrl.isEmpty)) {
        return null;
      }
      final notes = '${body['notes'] ?? ''}'.trim();
      return AppUpdateCheckResult(
        ok: true,
        hasUpdate: newer,
        tag: tag.startsWith('v') || tag.startsWith('V') ? tag : 'v$tag',
        remoteVersion: remote,
        localVersion: local.isEmpty ? currentVersion : local,
        apkUrl: assetUrl,
        assetSize: assetSize,
        authToken: apiKey,
        releaseNotes: notes,
        message: newer ? null : '已是最新版本',
      );
    } catch (_) {
      return null;
    }
  }

  /// 查询 GitHub latest；[currentVersion] 为 package_info 的 version（不含 v）。
  Future<AppUpdateCheckResult> _checkFromGitHub(String currentVersion) async {
    final res = await _client
        .get(_latestUri, headers: _headers)
        .timeout(const Duration(seconds: 20));
    if (res.statusCode == 404) {
      return AppUpdateCheckResult.failure('暂无公开 Release');
    }
    if (res.statusCode != 200) {
      return AppUpdateCheckResult.failure(
        '检查失败（HTTP ${res.statusCode}）',
      );
    }
    final body = jsonDecode(res.body);
    if (body is! Map<String, dynamic>) {
      return AppUpdateCheckResult.failure('Release 数据格式异常');
    }
    final tag = '${body['tag_name'] ?? ''}'.trim();
    if (tag.isEmpty) {
      return AppUpdateCheckResult.failure('Release 缺少版本号');
    }
    final remote = normalizeVersion(tag);
    final local = normalizeVersion(currentVersion);
    if (remote.isEmpty) {
      return AppUpdateCheckResult.failure('无法解析版本 $tag');
    }

    final want = platformAssetName;
    String? assetUrl;
    int? assetSize;
    final assets = body['assets'];
    if (assets is List) {
      for (final a in assets) {
        if (a is! Map) continue;
        final name = '${a['name'] ?? ''}';
        if (name == want) {
          final url = '${a['browser_download_url'] ?? ''}'.trim();
          if (url.isNotEmpty) assetUrl = url;
          final rawSize = a['size'];
          if (rawSize is num && rawSize > 0) {
            assetSize = rawSize.toInt();
          }
          break;
        }
      }
    }
    final notes = '${body['body'] ?? ''}'.trim();
    final newer = compareSemver(remote, local) > 0;
    return AppUpdateCheckResult(
      ok: true,
      hasUpdate: newer,
      tag: tag.startsWith('v') || tag.startsWith('V') ? tag : 'v$tag',
      remoteVersion: remote,
      localVersion: local.isEmpty ? currentVersion : local,
      apkUrl: assetUrl,
      assetSize: assetSize,
      releaseNotes: notes,
      message: newer
          ? (assetUrl == null ? '发现新版本，但未找到安装包' : null)
          : '已是最新版本',
    );
  }

  Future<File> _installerFileForTag(String tag) async {
    final rawRoot = cacheRootPath != null && cacheRootPath!.trim().isNotEmpty
        ? cacheRootPath!.trim()
        : (await getTemporaryDirectory()).path;
    final sep = Platform.pathSeparator;
    final root = Platform.isWindows
        ? normalizeWindowsInstallerPath(rawRoot)
        : rawRoot;
    final baseDir = root.endsWith(sep)
        ? root.substring(0, root.length - 1)
        : root;
    final outDir = Directory('$baseDir${sep}updates');
    if (!await outDir.exists()) {
      await outDir.create(recursive: true);
    }
    final safeTag = tag.replaceAll(RegExp(r'[^0-9A-Za-z._-]'), '_');
    final ext = Platform.isWindows ? 'exe' : 'apk';
    return File('${outDir.path}${sep}qingya-$safeTag.$ext');
  }

  /// 检查本地是否已有对应版本的完整缓存安装包；存在且校验通过时直接返回路径以复用。
  Future<String?> findCachedInstaller({
    required String tag,
    int? expectedSize,
  }) async {
    if (tag.trim().isEmpty) return null;
    try {
      final file = await _installerFileForTag(tag);
      if (!await file.exists()) return null;
      final len = await file.length();
      if (len <= 0) return null;
      if (expectedSize != null && expectedSize > 0 && len != expectedSize) {
        return null;
      }
      if (Platform.isWindows && !await hasValidWindowsPeHeaderFile(file)) {
        try {
          await file.delete();
        } catch (_) {}
        return null;
      }
      return Platform.isWindows
          ? normalizeWindowsInstallerPath(file.path)
          : file.path;
    } catch (_) {
      return null;
    }
  }

  /// 下载安装包（默认优先复用本地完整缓存；使用 .part 临时文件原子落盘，避免中断污染缓存）。
  Future<File> downloadApk({
    required String url,
    required String tag,
    int? expectedSize,
    String? authToken,
    bool forceRedownload = false,
    void Function(int received, int? total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    if (!forceRedownload) {
      final cachedPath = await findCachedInstaller(
        tag: tag,
        expectedSize: expectedSize,
      );
      if (cachedPath != null) {
        final cached = File(cachedPath);
        final len = await cached.length();
        onProgress?.call(len, len);
        return cached;
      }
    }

    final req = http.Request('GET', Uri.parse(url));
    final tok = (authToken ?? '').trim();
    if (tok.isNotEmpty) {
      req.headers['Authorization'] = 'Bearer $tok';
      req.headers['User-Agent'] =
          Platform.isWindows ? 'qingya-windows' : 'qingya-android';
    } else {
      req.headers.addAll(_headers);
    }
    final streamed = await _client.send(req).timeout(const Duration(seconds: 30));
    if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
      throw AppUpdateException('下载失败（HTTP ${streamed.statusCode}）');
    }
    final rawTotal = streamed.contentLength;
    final total = (rawTotal != null && rawTotal > 0)
        ? rawTotal
        : ((expectedSize != null && expectedSize > 0) ? expectedSize : null);

    final finalFile = await _installerFileForTag(tag);
    final partFile = File('${finalFile.path}.part');
    if (await partFile.exists()) {
      await partFile.delete();
    }
    final sink = partFile.openWrite();
    var received = 0;
    try {
      await for (final chunk in streamed.stream) {
        if (isCancelled?.call() == true) {
          throw AppUpdateException('已取消下载');
        }
        sink.add(chunk);
        received += chunk.length;
        onProgress?.call(received, total);
      }
      await sink.flush();
    } catch (e) {
      await sink.close();
      if (await partFile.exists()) {
        await partFile.delete();
      }
      rethrow;
    }
    await sink.close();
    if (received <= 0) {
      if (await partFile.exists()) await partFile.delete();
      throw AppUpdateException('下载文件为空');
    }
    final wantBytes = (expectedSize != null && expectedSize > 0)
        ? expectedSize
        : total;
    if (wantBytes != null && wantBytes > 0 && received != wantBytes) {
      if (await partFile.exists()) await partFile.delete();
      throw AppUpdateException('安装包下载不完整，请重试');
    }
    if (Platform.isWindows && !await hasValidWindowsPeHeaderFile(partFile)) {
      if (await partFile.exists()) await partFile.delete();
      throw AppUpdateException('安装包文件格式异常，请重试');
    }
    if (await finalFile.exists()) {
      await finalFile.delete();
    }
    await partFile.rename(finalFile.path);
    await _pruneOldInstallers(finalFile);
    return finalFile;
  }

  /// 清理旧版本的缓存安装包，避免临时目录堆积。
  Future<void> _pruneOldInstallers(File keep) async {
    try {
      final parent = keep.parent;
      final keepPath = keep.path;
      await for (final entity in parent.list()) {
        if (entity is! File) continue;
        if (entity.path == keepPath) continue;
        final name = entity.uri.pathSegments.isNotEmpty
            ? entity.uri.pathSegments.last
            : '';
        if (name.startsWith('qingya-')) {
          try {
            await entity.delete();
          } catch (_) {}
        }
      }
    } catch (_) {}
  }

  /// 安装：Android 走 MethodChannel；Windows 调起 setup.exe。
  Future<void> installApk(String path) async {
    if (Platform.isWindows) {
      await installWindowsSetup(path);
      return;
    }
    if (!Platform.isAndroid) {
      throw AppUpdateException('当前平台不支持应用内安装');
    }
    try {
      await _installChannel.invokeMethod<void>('installApk', {'path': path});
    } on PlatformException catch (e) {
      throw AppUpdateException(e.message ?? e.code);
    }
  }

  /// 调起 Windows 安装程序（Inno Setup 生成的 setup.exe）。
  ///
  /// 优先通过 Win32 原生通道（ShellExecuteExW）启动，确保正确经过系统外壳处理
  /// UAC 提权与 SmartScreen；旧版未注册通道环境回退至 explorer.exe。
  Future<void> installWindowsSetup(String path) async {
    if (!Platform.isWindows) {
      throw AppUpdateException('仅支持 Windows 安装');
    }
    final normalized = normalizeWindowsInstallerPath(path);
    if (normalized.isEmpty) {
      throw AppUpdateException('安装包路径为空');
    }
    final file = File(normalized);
    if (!await file.exists()) {
      throw AppUpdateException('安装包不存在，请重新下载');
    }
    final len = await file.length();
    if (len <= 0 || !await hasValidWindowsPeHeaderFile(file)) {
      try {
        await file.delete();
      } catch (_) {}
      throw AppUpdateException('安装包已损坏，请点击重下');
    }
    try {
      await _installChannel.invokeMethod<bool>(
        'launchInstaller',
        {'path': normalized},
      );
      return;
    } on MissingPluginException {
      // 未注册原生通道时回退至系统外壳，避免直接 CreateProcess 遇到提权报错。
    } on PlatformException catch (e) {
      if (e.code == 'cancelled') {
        throw AppUpdateException('已取消安装');
      }
      if (e.code == 'file_not_found') {
        throw AppUpdateException('安装包不存在，请重新下载');
      }
      throw AppUpdateException('无法打开安装程序：${e.message ?? e.code}');
    }
    try {
      await Process.start(
        'explorer.exe',
        [normalized],
        mode: ProcessStartMode.detached,
      );
    } catch (e) {
      throw AppUpdateException('无法打开安装程序：$e');
    }
  }

  /// 将 Windows 安装包路径统一规范为反斜杠分隔，避免混合斜杠导致外壳启动异常。
  static String normalizeWindowsInstallerPath(String path) {
    return path.trim().replaceAll('/', r'\');
  }

  /// 校验字节头是否为有效 Windows PE 可执行文件魔数（MZ）。
  static bool isValidWindowsPeHeader(List<int> bytes) {
    return bytes.length >= 2 && bytes[0] == 0x4D && bytes[1] == 0x5A;
  }

  /// 读取文件前两个字节并校验是否为有效 Windows PE 可执行文件。
  static Future<bool> hasValidWindowsPeHeaderFile(File file) async {
    RandomAccessFile? raf;
    try {
      if (!await file.exists()) return false;
      raf = await file.open(mode: FileMode.read);
      final header = await raf.read(2);
      return isValidWindowsPeHeader(header);
    } catch (_) {
      return false;
    } finally {
      try {
        await raf?.close();
      } catch (_) {}
    }
  }

  /// 去掉 v 前缀，只保留数字段用 `.` 连接的主体。
  static String normalizeVersion(String raw) {
    var s = raw.trim();
    if (s.startsWith('v') || s.startsWith('V')) {
      s = s.substring(1);
    }
    // 去掉 +build 与预发布后缀的前置处理：1.2.3-beta → 1.2.3
    final plus = s.indexOf('+');
    if (plus >= 0) s = s.substring(0, plus);
    final dash = s.indexOf('-');
    if (dash >= 0) s = s.substring(0, dash);
    return s.trim();
  }

  /// a>b → 1；a==b → 0；a<b → -1
  static int compareSemver(String a, String b) {
    List<int> parts(String v) {
      if (v.isEmpty) return const [0];
      return v.split('.').map((e) => int.tryParse(e) ?? 0).toList();
    }

    final pa = parts(a);
    final pb = parts(b);
    final n = pa.length > pb.length ? pa.length : pb.length;
    for (var i = 0; i < n; i++) {
      final x = i < pa.length ? pa[i] : 0;
      final y = i < pb.length ? pb[i] : 0;
      if (x != y) return x > y ? 1 : -1;
    }
    return 0;
  }
}

class AppUpdateCheckResult {
  const AppUpdateCheckResult({
    required this.ok,
    this.hasUpdate = false,
    this.tag = '',
    this.remoteVersion = '',
    this.localVersion = '',
    this.apkUrl,
    this.assetSize,
    this.authToken,
    this.releaseNotes = '',
    this.message,
  });

  factory AppUpdateCheckResult.failure(String message) => AppUpdateCheckResult(
        ok: false,
        message: message,
      );

  final bool ok;
  final bool hasUpdate;
  final String tag;
  final String remoteVersion;
  final String localVersion;
  /// 下载地址（历史字段名 apkUrl；Windows 下为 setup.exe URL）。
  final String? apkUrl;
  /// 资产字节大小，用于复用本地缓存安装包时的完整性校验。
  final int? assetSize;
  /// 若走私有服务端本地镜像源，携带对应鉴权令牌。
  final String? authToken;
  final String releaseNotes;
  final String? message;
}

class AppUpdateException implements Exception {
  AppUpdateException(this.message);
  final String message;
  @override
  String toString() => message;
}
