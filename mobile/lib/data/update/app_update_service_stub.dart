import 'package:http/http.dart' as http;

class WebDownloadStub {
  const WebDownloadStub(this.path);
  final String path;
}

/// Web / 非 IO 平台的更新器空实现。
class AppUpdateService {
  AppUpdateService({
    http.Client? client,
    this.repoOwner = 'ynlea',
    this.repoName = 'agent-status',
    this.apkAssetName = 'qingya-android-release.apk',
    this.windowsSetupAssetName = 'qingya-windows-setup.exe',
    this.cacheRootPath,
  });

  final String repoOwner;
  final String repoName;
  final String apkAssetName;
  final String windowsSetupAssetName;
  final String? cacheRootPath;

  String get platformAssetName => apkAssetName;

  Future<AppUpdateCheckResult> checkLatest(
    String currentVersion, {
    String? serverBaseUrl,
    String? apiKey,
  }) async {
    return AppUpdateCheckResult.failure('网页预览模式不支持应用内更新');
  }

  Future<String?> findCachedInstaller({
    required String tag,
    int? expectedSize,
  }) async {
    return null;
  }

  Future<WebDownloadStub> downloadApk({
    required String url,
    required String tag,
    int? expectedSize,
    String? authToken,
    bool forceRedownload = false,
    void Function(int received, int? total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    throw AppUpdateException('网页预览模式不支持下载安装');
  }

  Future<void> installApk(String path) async {
    throw AppUpdateException('网页预览模式不支持应用内安装');
  }

  Future<void> installWindowsSetup(String path) async {
    throw AppUpdateException('网页预览模式不支持应用内安装');
  }

  static String normalizeWindowsInstallerPath(String path) =>
      path.trim().replaceAll('/', r'\');

  static bool isValidWindowsPeHeader(List<int> bytes) =>
      bytes.length >= 2 && bytes[0] == 0x4D && bytes[1] == 0x5A;

  static String normalizeVersion(String raw) => raw.trim();

  static int compareSemver(String a, String b) => 0;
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
  final String? apkUrl;
  final int? assetSize;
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
