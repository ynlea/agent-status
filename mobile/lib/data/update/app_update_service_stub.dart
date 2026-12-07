import 'package:http/http.dart' as http;

/// 单个候选更新下载源（Web 空实现兼容声明）。
class UpdateDownloadSource {
  const UpdateDownloadSource({
    required this.id,
    required this.label,
    required this.url,
    this.authToken,
  });

  final String id;
  final String label;
  final String url;
  final String? authToken;
}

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
    String? expectedSha256,
  }) async {
    return null;
  }

  Future<WebDownloadStub> downloadApk({
    required String url,
    required String tag,
    List<UpdateDownloadSource>? sources,
    int? expectedSize,
    String? expectedSha256,
    String? authToken,
    bool forceRedownload = false,
    void Function(int received, int? total)? onProgress,
    void Function(UpdateDownloadSource source)? onSourceSelected,
    bool Function()? isCancelled,
  }) async {
    throw AppUpdateException('网页预览模式不支持下载安装');
  }

  Future<void> updateDownloadNotification({
    required String tag,
    required String title,
    required String detail,
    int? progress,
    int? max,
  }) async {}

  Future<void> showDownloadReadyNotification({
    required String tag,
    required String path,
  }) async {}

  Future<void> cancelDownloadNotification() async {}

  Future<void> installApk(String path) async {
    throw AppUpdateException('网页预览模式不支持应用内安装');
  }

  Future<void> installWindowsSetup(String path) async {
    throw AppUpdateException('网页预览模式不支持应用内安装');
  }

  static bool isInvalidInstallerContentType(String? rawContentType) => false;

  static String normalizeWindowsInstallerPath(String path) =>
      path.trim().replaceAll('/', r'\');

  static bool isValidWindowsPeHeader(List<int> bytes) =>
      bytes.length >= 2 && bytes[0] == 0x4D && bytes[1] == 0x5A;

  static bool isValidAndroidApkHeader(List<int> bytes) =>
      bytes.length >= 4 &&
      bytes[0] == 0x50 &&
      bytes[1] == 0x4B &&
      bytes[2] == 0x03 &&
      bytes[3] == 0x04;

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
    this.expectedSha256,
    this.authToken,
    this.sources = const [],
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
  final String? expectedSha256;
  final String? authToken;
  final List<UpdateDownloadSource> sources;
  final String releaseNotes;
  final String? message;

  List<UpdateDownloadSource> get effectiveSources => sources;
  bool get hasDownloadSource => effectiveSources.isNotEmpty;
}

class AppUpdateException implements Exception {
  AppUpdateException(this.message);
  final String message;
  @override
  String toString() => message;
}
