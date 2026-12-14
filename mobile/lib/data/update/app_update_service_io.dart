import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';

/// 单个候选更新下载源。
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

/// 应用更新服务：支持多源并发测速优选、自动回退、完整性校验与调起系统安装。
class AppUpdateService {
  AppUpdateService({
    http.Client? client,
    this.repoOwner = 'ynlea',
    this.repoName = 'agent-status',
    this.apkAssetName = 'qingya-android-release.apk',
    this.windowsSetupAssetName = 'qingya-windows-setup.exe',
    this.cacheRootPath,
    this.githubProxies = defaultGithubProxies,
    this.raceThresholdBytes = 512 * 1024,
    this.raceDecideWindow = const Duration(seconds: 3),
    this.connectTimeout = const Duration(seconds: 12),
    this.stallTimeout = const Duration(seconds: 25),
    Future<String?> Function(File file)? sha256Hasher,
  })  : _injectedClient = client,
        _client = client ?? http.Client(),
        _sha256Hasher = sha256Hasher;

  /// 与发版工作流保持一致的默认公共加速源列表。
  static const List<({String id, String label, String prefix})>
      defaultGithubProxies = [
    (id: 'ghfast', label: 'ghfast 加速源', prefix: 'https://ghfast.top/'),
    (id: 'gh-proxy', label: 'gh-proxy 加速源', prefix: 'https://gh-proxy.com/'),
  ];

  final http.Client? _injectedClient;
  final http.Client _client;
  final Future<String?> Function(File file)? _sha256Hasher;
  final String repoOwner;
  final String repoName;
  final String apkAssetName;
  final String windowsSetupAssetName;
  final String? cacheRootPath;
  final List<({String id, String label, String prefix})> githubProxies;
  final int raceThresholdBytes;
  final Duration raceDecideWindow;
  final Duration connectTimeout;
  final Duration stallTimeout;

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

  String get _userAgent =>
      Platform.isWindows ? 'qingya-windows' : 'qingya-android';

  Map<String, String> get _githubApiHeaders => {
        'Accept': 'application/vnd.github+json',
        'User-Agent': _userAgent,
        'X-GitHub-Api-Version': '2022-11-28',
      };

  /// 根据私有服务端与 GitHub 发行版地址组装全部候选下载源并去重。
  static List<UpdateDownloadSource> buildDownloadSources({
    String? serverUrl,
    String? authToken,
    String? githubAssetUrl,
    List<({String id, String label, String prefix})> proxies =
        defaultGithubProxies,
  }) {
    final out = <UpdateDownloadSource>[];
    final seen = <String>{};

    void addSource(UpdateDownloadSource src) {
      final u = src.url.trim();
      if (u.isEmpty || !seen.add(u)) return;
      out.add(
        UpdateDownloadSource(
          id: src.id,
          label: src.label,
          url: u,
          authToken: src.authToken,
        ),
      );
    }

    final srv = (serverUrl ?? '').trim();
    if (srv.isNotEmpty) {
      addSource(
        UpdateDownloadSource(
          id: 'server',
          label: '私有服务端',
          url: srv,
          authToken: (authToken ?? '').trim().isEmpty ? null : authToken!.trim(),
        ),
      );
    }

    final gh = (githubAssetUrl ?? '').trim();
    if (gh.isNotEmpty) {
      if (gh.startsWith('https://github.com/')) {
        for (final p in proxies) {
          final prefix = p.prefix.endsWith('/') ? p.prefix : '${p.prefix}/';
          addSource(
            UpdateDownloadSource(
              id: p.id,
              label: p.label,
              url: '$prefix$gh',
            ),
          );
        }
        addSource(
          UpdateDownloadSource(
            id: 'github',
            label: 'GitHub 直连',
            url: gh,
          ),
        );
      } else {
        addSource(
          UpdateDownloadSource(
            id: 'direct',
            label: '官方直连',
            url: gh,
          ),
        );
      }
    }

    return out;
  }

  /// 查询最新版本：优先从私有服务端获取元数据，并附带全部候选下载源供下载时并发测速优选；
  /// 若服务端不可用或未托管当前平台安装包，自动回退至 GitHub Release。
  Future<AppUpdateCheckResult> checkLatest(
    String currentVersion, {
    String? serverBaseUrl,
    String? apiKey,
  }) async {
    var base = (serverBaseUrl ?? '').trim().replaceAll(RegExp(r'/+$'), '');
    if (base.endsWith('/api/v2')) {
      base = base.substring(0, base.length - '/api/v2'.length);
    } else if (base.endsWith('/api/v1')) {
      base = base.substring(0, base.length - '/api/v1'.length);
    } else if (base.endsWith('/api')) {
      base = base.substring(0, base.length - '/api'.length);
    }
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
      final uri = Uri.parse('$baseUrl/api/v2/releases/latest?refresh=1');
      final res = await _client
          .get(
            uri,
            headers: {
              'Authorization': 'Bearer $apiKey',
              'X-Qingya-Key': apiKey,
              'Accept': 'application/json',
              'User-Agent': _userAgent,
            },
          )
          .timeout(const Duration(seconds: 15));
      if (res.statusCode != 200) return null;
      final body = jsonDecode(res.body);
      if (body is! Map<String, dynamic>) return null;
      final rawTag = '${body['tag'] ?? body['version'] ?? ''}'.trim();
      final remote = normalizeVersion(rawTag);
      final local = normalizeVersion(currentVersion);
      if (rawTag.isEmpty || remote.isEmpty) return null;

      final displayTag =
          rawTag.startsWith('v') || rawTag.startsWith('V') ? rawTag : 'v$rawTag';
      final wantOs = Platform.isWindows ? 'windows' : 'android';
      final rawAppAssets = body['app_assets'];
      String? assetUrl;
      String? matchedAssetName;
      int? assetSize;
      String? expectedSha256;
      if (rawAppAssets is List) {
        for (final a in rawAppAssets) {
          if (a is! Map) continue;
          final os = '${a['os'] ?? ''}'.trim().toLowerCase();
          final name = '${a['name'] ?? ''}'.trim();
          if (os == wantOs || name == platformAssetName) {
            matchedAssetName = name.isNotEmpty ? name : platformAssetName;
            final proxyPath = '${a['proxy_path'] ?? ''}'.trim();
            final dlUrl = '${a['download_url'] ?? ''}'.trim();
            final rawUrl = proxyPath.isNotEmpty ? proxyPath : dlUrl;
            if (rawUrl.isNotEmpty) {
              assetUrl = rawUrl.startsWith('http://') ||
                      rawUrl.startsWith('https://')
                  ? rawUrl
                  : '$baseUrl$rawUrl';
            }
            final rawSize = a['size'];
            if (rawSize is num && rawSize > 0) {
              assetSize = rawSize.toInt();
            }
            final rawSha = '${a['sha256'] ?? ''}'.trim().toLowerCase();
            if (_isValidSha256Hex(rawSha)) {
              expectedSha256 = rawSha;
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

      String? githubAssetUrl;
      if (rawTag.toLowerCase() != 'local' &&
          repoOwner.trim().isNotEmpty &&
          repoName.trim().isNotEmpty) {
        final fileName = matchedAssetName ?? platformAssetName;
        githubAssetUrl =
            'https://github.com/$repoOwner/$repoName/releases/download/'
            '${Uri.encodeComponent(displayTag)}/${Uri.encodeComponent(fileName)}';
      }
      final sources = buildDownloadSources(
        serverUrl: assetUrl,
        authToken: apiKey,
        githubAssetUrl: githubAssetUrl,
        proxies: githubProxies,
      );
      final notes = '${body['notes'] ?? ''}'.trim();
      return AppUpdateCheckResult(
        ok: true,
        hasUpdate: newer,
        tag: displayTag,
        remoteVersion: remote,
        localVersion: local.isEmpty ? currentVersion : local,
        apkUrl: assetUrl ?? (sources.isNotEmpty ? sources.first.url : null),
        assetSize: assetSize,
        expectedSha256: expectedSha256,
        authToken: apiKey,
        sources: sources,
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
        .get(_latestUri, headers: _githubApiHeaders)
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
    String? expectedSha256;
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
          final digest = '${a['digest'] ?? ''}'.trim().toLowerCase();
          if (digest.startsWith('sha256:')) {
            final hex = digest.substring('sha256:'.length).trim();
            if (_isValidSha256Hex(hex)) {
              expectedSha256 = hex;
            }
          }
          break;
        }
      }
    }
    final sources = buildDownloadSources(
      githubAssetUrl: assetUrl,
      proxies: githubProxies,
    );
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
      expectedSha256: expectedSha256,
      sources: sources,
      releaseNotes: notes,
      message: newer
          ? (sources.isEmpty ? '发现新版本，但未找到安装包' : null)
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
    String? expectedSha256,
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
        await _safeDelete(file);
        return null;
      }
      if (Platform.isAndroid && !await hasValidAndroidApkHeaderFile(file)) {
        await _safeDelete(file);
        return null;
      }
      final wantSha = (expectedSha256 ?? '').trim().toLowerCase();
      if (_isValidSha256Hex(wantSha)) {
        final gotSha = await _computeFileSha256(file);
        if (gotSha != null && gotSha != wantSha) {
          await _safeDelete(file);
          return null;
        }
      }
      return Platform.isWindows
          ? normalizeWindowsInstallerPath(file.path)
          : file.path;
    } catch (_) {
      return null;
    }
  }

  /// 下载安装包：
  /// - 默认优先复用本地完整缓存；
  /// - 提供多个候选源时自动并发测速，最快达到阈值（或测速窗口内吞吐最高）的源胜出并直接续传；
  /// - 胜出源中断、超时或校验失败时自动切换下一个候选源；
  /// - 使用 `.part` 临时文件原子落盘，避免中断污染缓存。
  Future<File> downloadApk({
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
    if (!forceRedownload) {
      final cachedPath = await findCachedInstaller(
        tag: tag,
        expectedSize: expectedSize,
        expectedSha256: expectedSha256,
      );
      if (cachedPath != null) {
        final cached = File(cachedPath);
        final len = await cached.length();
        onProgress?.call(len, len);
        return cached;
      }
    }

    final candidates = _normalizeCandidates(
      url: url,
      authToken: authToken,
      sources: sources,
    );
    if (candidates.isEmpty) {
      throw AppUpdateException('没有可用的下载源');
    }

    if (candidates.length == 1) {
      onSourceSelected?.call(candidates.first);
      return _downloadFromSingleSource(
        source: candidates.first,
        tag: tag,
        expectedSize: expectedSize,
        expectedSha256: expectedSha256,
        onProgress: onProgress,
        isCancelled: isCancelled,
      );
    }

    return _raceAndDownload(
      candidates: candidates,
      tag: tag,
      expectedSize: expectedSize,
      expectedSha256: expectedSha256,
      onProgress: onProgress,
      onSourceSelected: onSourceSelected,
      isCancelled: isCancelled,
    );
  }

  List<UpdateDownloadSource> _normalizeCandidates({
    required String url,
    required String? authToken,
    required List<UpdateDownloadSource>? sources,
  }) {
    final out = <UpdateDownloadSource>[];
    final seen = <String>{};
    final raw = (sources != null && sources.isNotEmpty)
        ? sources
        : <UpdateDownloadSource>[
            UpdateDownloadSource(
              id: 'primary',
              label: '默认下载源',
              url: url,
              authToken: authToken,
            ),
          ];
    for (final s in raw) {
      final u = s.url.trim();
      if (u.isEmpty || !seen.add(u)) continue;
      out.add(
        UpdateDownloadSource(
          id: s.id,
          label: s.label,
          url: u,
          authToken: s.authToken,
        ),
      );
    }
    return out;
  }

  http.Client _acquireClient() {
    return _injectedClient ?? http.Client();
  }

  void _releaseClient(http.Client? client) {
    if (client == null || identical(client, _injectedClient)) return;
    try {
      client.close();
    } catch (_) {}
  }

  http.Request _buildDownloadRequest(UpdateDownloadSource source) {
    final req = http.Request('GET', Uri.parse(source.url));
    req.headers['User-Agent'] = _userAgent;
    req.headers['Accept'] = 'application/octet-stream, */*';
    final tok = (source.authToken ?? '').trim();
    if (tok.isNotEmpty) {
      req.headers['Authorization'] = 'Bearer $tok';
      req.headers['X-Qingya-Key'] = tok;
    }
    return req;
  }

  /// 并发向全部候选源发起下载流，按实际数据到达速度选出最快源并无缝落盘；
  /// 若胜出源中途异常或校验失败，按测速排序自动回退剩余候选源。
  Future<File> _raceAndDownload({
    required List<UpdateDownloadSource> candidates,
    required String tag,
    required int? expectedSize,
    required String? expectedSha256,
    required void Function(int received, int? total)? onProgress,
    required void Function(UpdateDownloadSource source)? onSourceSelected,
    required bool Function()? isCancelled,
  }) async {
    final attempts = <_RaceAttempt>[
      for (final s in candidates) _RaceAttempt(source: s),
    ];
    final winnerCompleter = Completer<_RaceAttempt>();
    var finishedCount = 0;
    var pickOnNextValidByte = false;
    Object? lastError;

    void failAttempt(_RaceAttempt attempt, Object error) {
      if (attempt.failed || attempt.won) return;
      attempt.failed = true;
      attempt.error = error;
      lastError = error;
      attempt.dispose(_releaseClient);
      finishedCount++;
      if (!winnerCompleter.isCompleted && finishedCount >= attempts.length) {
        winnerCompleter.completeError(
          error is AppUpdateException
              ? error
              : AppUpdateException('所有下载源均不可用：$error'),
        );
      }
    }

    void declareWinner(_RaceAttempt winner) {
      if (winnerCompleter.isCompleted) return;
      winner.won = true;
      // 同步暂停胜出流，避免切入写盘前遗漏分片。
      if (!winner.streamDone) {
        winner.subscription?.pause();
      }
      winnerCompleter.complete(winner);
    }

    Timer? decideTimer;
    Timer? cancelPollTimer;

    decideTimer = Timer(raceDecideWindow, () {
      if (winnerCompleter.isCompleted) return;
      _RaceAttempt? best;
      for (final a in attempts) {
        if (!a.failed && a.headerValidated && a.bufferedBytes > 0) {
          if (best == null || a.bufferedBytes > best.bufferedBytes) {
            best = a;
          }
        }
      }
      if (best != null) {
        declareWinner(best);
      } else {
        pickOnNextValidByte = true;
      }
    });

    if (isCancelled != null) {
      cancelPollTimer = Timer.periodic(const Duration(milliseconds: 120), (_) {
        if (!winnerCompleter.isCompleted && isCancelled()) {
          winnerCompleter.completeError(AppUpdateException('已取消下载'));
        }
      });
    }

    Future<void> probeOne(_RaceAttempt attempt) async {
      final client = _acquireClient();
      attempt.client = client;
      final headerKind = _expectedHeaderKind(attempt.source.url);
      try {
        if (isCancelled?.call() == true) {
          failAttempt(attempt, AppUpdateException('已取消下载'));
          return;
        }
        final streamed = await client
            .send(_buildDownloadRequest(attempt.source))
            .timeout(connectTimeout);
        if (winnerCompleter.isCompleted || attempt.aborted) {
          unawaited(
            streamed.stream.listen((_) {}).cancel().catchError((_) {}),
          );
          _releaseClient(client);
          attempt.client = null;
          return;
        }
        if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
          failAttempt(
            attempt,
            AppUpdateException(
              '${attempt.source.label} 响应异常（HTTP ${streamed.statusCode}）',
            ),
          );
          return;
        }
        if (isInvalidInstallerContentType(streamed.headers['content-type'])) {
          failAttempt(
            attempt,
            AppUpdateException('${attempt.source.label} 返回非安装包内容'),
          );
          return;
        }
        final rawLen = streamed.contentLength;
        if (expectedSize != null &&
            expectedSize > 0 &&
            rawLen != null &&
            rawLen > 0 &&
            rawLen != expectedSize) {
          failAttempt(
            attempt,
            AppUpdateException('${attempt.source.label} 文件大小不匹配'),
          );
          return;
        }
        attempt.streamTotal = (rawLen != null && rawLen > 0)
            ? rawLen
            : ((expectedSize != null && expectedSize > 0)
                ? expectedSize
                : null);

        attempt.subscription = streamed.stream.listen(
          (chunk) {
            if (attempt.won || attempt.failed || attempt.aborted) return;
            if (isCancelled?.call() == true) {
              if (!winnerCompleter.isCompleted) {
                winnerCompleter.completeError(AppUpdateException('已取消下载'));
              }
              return;
            }
            if (winnerCompleter.isCompleted) return;
            if (chunk.isEmpty) return;

            attempt.bufferedChunks.add(chunk);
            attempt.bufferedBytes += chunk.length;
            if (attempt.prefixBytes.length < 4) {
              final need = 4 - attempt.prefixBytes.length;
              attempt.prefixBytes.addAll(
                chunk.length <= need ? chunk : chunk.sublist(0, need),
              );
            }
            if (!attempt.headerValidated) {
              final ok = _validatePrefixBytes(attempt.prefixBytes, headerKind);
              if (ok == false) {
                failAttempt(
                  attempt,
                  AppUpdateException('${attempt.source.label} 文件头异常'),
                );
                return;
              }
              if (ok == true) {
                attempt.headerValidated = true;
              }
            }

            if (attempt.headerValidated &&
                (attempt.bufferedBytes >= raceThresholdBytes ||
                    pickOnNextValidByte)) {
              declareWinner(attempt);
            }
          },
          onError: (Object err) {
            if (!attempt.won) {
              failAttempt(attempt, err);
            }
          },
          onDone: () {
            attempt.streamDone = true;
            if (attempt.won || attempt.failed || attempt.aborted) return;
            if (attempt.bufferedBytes <= 0) {
              failAttempt(
                attempt,
                AppUpdateException('${attempt.source.label} 下载文件为空'),
              );
              return;
            }
            if (!attempt.headerValidated) {
              final ok = _validatePrefixBytes(attempt.prefixBytes, headerKind);
              if (ok != true) {
                failAttempt(
                  attempt,
                  AppUpdateException('${attempt.source.label} 文件头异常'),
                );
                return;
              }
              attempt.headerValidated = true;
            }
            if (expectedSize != null &&
                expectedSize > 0 &&
                attempt.bufferedBytes != expectedSize) {
              failAttempt(
                attempt,
                AppUpdateException('${attempt.source.label} 返回文件不完整'),
              );
              return;
            }
            declareWinner(attempt);
          },
          cancelOnError: true,
        );
      } catch (e) {
        failAttempt(attempt, e);
      }
    }

    for (final a in attempts) {
      unawaited(probeOne(a));
    }

    _RaceAttempt winner;
    try {
      winner = await winnerCompleter.future;
    } catch (e) {
      decideTimer.cancel();
      cancelPollTimer?.cancel();
      for (final a in attempts) {
        a.dispose(_releaseClient);
      }
      rethrow;
    }

    decideTimer.cancel();
    cancelPollTimer?.cancel();

    // 在中止败者前，按已收到有效字节数记录备用回退顺序（排除已明确失败的源）。
    final runnersUp = <_RaceAttempt>[
      for (final a in attempts)
        if (!identical(a, winner) && !a.failed) a,
    ]..sort((a, b) => b.bufferedBytes.compareTo(a.bufferedBytes));
    final fallbackSources = <UpdateDownloadSource>[
      for (final r in runnersUp) r.source,
    ];

    for (final a in attempts) {
      if (!identical(a, winner)) {
        a.dispose(_releaseClient);
      }
    }

    onSourceSelected?.call(winner.source);
    try {
      return await _pipeWinnerToFile(
        winner: winner,
        tag: tag,
        expectedSize: expectedSize,
        expectedSha256: expectedSha256,
        onProgress: onProgress,
        isCancelled: isCancelled,
      );
    } catch (e) {
      lastError = e;
      if (isCancelled?.call() == true ||
          (e is AppUpdateException && e.message == '已取消下载')) {
        rethrow;
      }
    }

    // 胜出源中途异常或校验失败时，自动按测速优先级依次回退其余候选源。
    for (final fallback in fallbackSources) {
      if (isCancelled?.call() == true) {
        throw AppUpdateException('已取消下载');
      }
      onSourceSelected?.call(fallback);
      try {
        return await _downloadFromSingleSource(
          source: fallback,
          tag: tag,
          expectedSize: expectedSize,
          expectedSha256: expectedSha256,
          onProgress: onProgress,
          isCancelled: isCancelled,
        );
      } catch (e) {
        lastError = e;
        if (isCancelled?.call() == true ||
            (e is AppUpdateException && e.message == '已取消下载')) {
          rethrow;
        }
      }
    }

    final err = lastError;
    if (err is AppUpdateException) {
      throw err;
    }
    throw AppUpdateException('下载失败：$err');
  }

  Future<File> _pipeWinnerToFile({
    required _RaceAttempt winner,
    required String tag,
    required int? expectedSize,
    required String? expectedSha256,
    required void Function(int received, int? total)? onProgress,
    required bool Function()? isCancelled,
  }) async {
    final finalFile = await _installerFileForTag(tag);
    final partFile = File('${finalFile.path}.part');
    await _safeDelete(partFile);
    final sink = partFile.openWrite();
    final total = winner.streamTotal;
    var received = 0;

    try {
      for (final chunk in winner.bufferedChunks) {
        if (isCancelled?.call() == true) {
          throw AppUpdateException('已取消下载');
        }
        sink.add(chunk);
        received += chunk.length;
      }
      winner.bufferedChunks.clear();
      onProgress?.call(received, total);

      if (!winner.streamDone && winner.subscription != null) {
        final sub = winner.subscription!;
        final done = Completer<void>();
        Timer? stallTimer;
        Timer? cancelTimer;

        void resetStallTimer() {
          stallTimer?.cancel();
          stallTimer = Timer(stallTimeout, () {
            if (!done.isCompleted) {
              done.completeError(AppUpdateException('下载超时，正在尝试切换下载源'));
            }
          });
        }

        resetStallTimer();
        if (isCancelled != null) {
          cancelTimer =
              Timer.periodic(const Duration(milliseconds: 150), (_) {
            if (!done.isCompleted && isCancelled()) {
              done.completeError(AppUpdateException('已取消下载'));
            }
          });
        }

        sub.onData((chunk) {
          if (done.isCompleted) return;
          if (isCancelled?.call() == true) {
            done.completeError(AppUpdateException('已取消下载'));
            return;
          }
          if (chunk.isEmpty) return;
          resetStallTimer();
          sink.add(chunk);
          received += chunk.length;
          onProgress?.call(received, total);
        });
        sub.onError((Object err, StackTrace st) {
          if (!done.isCompleted) {
            done.completeError(err, st);
          }
        });
        sub.onDone(() {
          winner.streamDone = true;
          if (!done.isCompleted) {
            done.complete();
          }
        });

        sub.resume();
        try {
          await done.future;
        } finally {
          stallTimer?.cancel();
          cancelTimer?.cancel();
        }
      }

      await sink.flush();
      await sink.close();
    } catch (e) {
      await sink.close();
      await _safeDelete(partFile);
      winner.dispose(_releaseClient);
      rethrow;
    }

    winner.dispose(_releaseClient);

    try {
      await _verifyAndCommitPartFile(
        partFile: partFile,
        finalFile: finalFile,
        received: received,
        expectedSize: expectedSize,
        streamTotal: total,
        headerKind: _expectedHeaderKind(winner.source.url),
        expectedSha256: expectedSha256,
      );
      return finalFile;
    } catch (_) {
      await _safeDelete(partFile);
      rethrow;
    }
  }

  Future<File> _downloadFromSingleSource({
    required UpdateDownloadSource source,
    required String tag,
    required int? expectedSize,
    required String? expectedSha256,
    required void Function(int received, int? total)? onProgress,
    required bool Function()? isCancelled,
  }) async {
    final client = _acquireClient();
    final finalFile = await _installerFileForTag(tag);
    final partFile = File('${finalFile.path}.part');
    await _safeDelete(partFile);

    try {
      if (isCancelled?.call() == true) {
        throw AppUpdateException('已取消下载');
      }
      final streamed = await client
          .send(_buildDownloadRequest(source))
          .timeout(connectTimeout);
      if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
        throw AppUpdateException('下载失败（HTTP ${streamed.statusCode}）');
      }
      if (isInvalidInstallerContentType(streamed.headers['content-type'])) {
        throw AppUpdateException('下载内容格式异常，请重试');
      }
      final rawTotal = streamed.contentLength;
      final total = (rawTotal != null && rawTotal > 0)
          ? rawTotal
          : ((expectedSize != null && expectedSize > 0) ? expectedSize : null);

      final sink = partFile.openWrite();
      var received = 0;
      StreamSubscription<List<int>>? sub;
      Timer? stallTimer;
      Timer? cancelTimer;
      final done = Completer<void>();

      void resetStallTimer() {
        stallTimer?.cancel();
        stallTimer = Timer(stallTimeout, () {
          if (!done.isCompleted) {
            done.completeError(AppUpdateException('下载超时，请重试'));
          }
        });
      }

      try {
        resetStallTimer();
        if (isCancelled != null) {
          cancelTimer =
              Timer.periodic(const Duration(milliseconds: 150), (_) {
            if (!done.isCompleted && isCancelled()) {
              done.completeError(AppUpdateException('已取消下载'));
            }
          });
        }
        sub = streamed.stream.listen(
          (chunk) {
            if (done.isCompleted) return;
            if (isCancelled?.call() == true) {
              done.completeError(AppUpdateException('已取消下载'));
              return;
            }
            if (chunk.isEmpty) return;
            resetStallTimer();
            sink.add(chunk);
            received += chunk.length;
            onProgress?.call(received, total);
          },
          onError: (Object err, StackTrace st) {
            if (!done.isCompleted) done.completeError(err, st);
          },
          onDone: () {
            if (!done.isCompleted) done.complete();
          },
          cancelOnError: true,
        );
        await done.future;
        await sink.flush();
      } catch (e) {
        unawaited(sub?.cancel().catchError((_) {}));
        await sink.close();
        await _safeDelete(partFile);
        rethrow;
      } finally {
        stallTimer?.cancel();
        cancelTimer?.cancel();
      }
      await sink.close();

      await _verifyAndCommitPartFile(
        partFile: partFile,
        finalFile: finalFile,
        received: received,
        expectedSize: expectedSize,
        streamTotal: total,
        headerKind: _expectedHeaderKind(source.url),
        expectedSha256: expectedSha256,
      );
      return finalFile;
    } catch (_) {
      await _safeDelete(partFile);
      rethrow;
    } finally {
      _releaseClient(client);
    }
  }

  Future<void> _verifyAndCommitPartFile({
    required File partFile,
    required File finalFile,
    required int received,
    required int? expectedSize,
    required int? streamTotal,
    required String? headerKind,
    required String? expectedSha256,
  }) async {
    if (received <= 0) {
      throw AppUpdateException('下载文件为空');
    }
    final wantBytes = (expectedSize != null && expectedSize > 0)
        ? expectedSize
        : streamTotal;
    if (wantBytes != null && wantBytes > 0 && received != wantBytes) {
      throw AppUpdateException('安装包下载不完整，请重试');
    }
    if (headerKind == 'pe' && !await hasValidWindowsPeHeaderFile(partFile)) {
      throw AppUpdateException('安装包文件格式异常，请重试');
    }
    if (headerKind == 'apk' && !await hasValidAndroidApkHeaderFile(partFile)) {
      throw AppUpdateException('安装包文件格式异常，请重试');
    }
    final wantSha = (expectedSha256 ?? '').trim().toLowerCase();
    if (_isValidSha256Hex(wantSha)) {
      final gotSha = await _computeFileSha256(partFile);
      if (gotSha != null && gotSha != wantSha) {
        throw AppUpdateException('安装包校验未通过，请重试');
      }
    }
    await _safeDelete(finalFile);
    await partFile.rename(finalFile.path);
    await _pruneOldInstallers(finalFile);
  }

  Future<String?> _computeFileSha256(File file) async {
    if (_sha256Hasher != null) {
      final v = await _sha256Hasher(file);
      return v?.trim().toLowerCase();
    }
    if (!Platform.isAndroid) return null;
    try {
      final hex = await _installChannel.invokeMethod<String>(
        'fileSha256',
        {'path': file.path},
      );
      final normalized = (hex ?? '').trim().toLowerCase();
      return _isValidSha256Hex(normalized) ? normalized : null;
    } catch (_) {
      return null;
    }
  }

  /// 更新 Android 系统通知栏的后台下载进度（其他平台自动忽略）。
  Future<void> updateDownloadNotification({
    required String tag,
    required String title,
    required String detail,
    int? progress,
    int? max,
  }) async {
    if (!Platform.isAndroid) return;
    try {
      await _installChannel.invokeMethod<void>(
        'updateDownloadNotification',
        {
          'tag': tag,
          'title': title,
          'detail': detail,
          if (progress != null) 'progress': progress,
          if (max != null) 'max': max,
        },
      );
    } catch (_) {}
  }

  /// 在 Android 系统通知栏提示安装包已就绪，点击可直接拉起安装。
  Future<void> showDownloadReadyNotification({
    required String tag,
    required String path,
  }) async {
    if (!Platform.isAndroid) return;
    try {
      await _installChannel.invokeMethod<void>(
        'showDownloadReadyNotification',
        {
          'tag': tag,
          'path': path,
        },
      );
    } catch (_) {}
  }

  /// 清理 Android 系统通知栏中的更新下载通知。
  Future<void> cancelDownloadNotification() async {
    if (!Platform.isAndroid) return;
    try {
      await _installChannel.invokeMethod<void>('cancelDownloadNotification');
    } catch (_) {}
  }

  String? _expectedHeaderKind(String url) {
    if (Platform.isWindows) return 'pe';
    if (Platform.isAndroid) return 'apk';
    final path = (Uri.tryParse(url)?.path ?? url).toLowerCase();
    if (path.endsWith('.exe')) return 'pe';
    if (path.endsWith('.apk')) return 'apk';
    return null;
  }

  bool? _validatePrefixBytes(List<int> bytes, String? kind) {
    if (kind == null) return true;
    if (kind == 'pe') {
      if (bytes.length < 2) return null;
      return isValidWindowsPeHeader(bytes);
    }
    if (kind == 'apk') {
      if (bytes.length < 4) return null;
      return isValidAndroidApkHeader(bytes);
    }
    return true;
  }

  static bool _isValidSha256Hex(String value) {
    if (value.length != 64) return false;
    return RegExp(r'^[0-9a-f]{64}$').hasMatch(value);
  }

  static Future<void> _safeDelete(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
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
          await _safeDelete(entity);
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
      await _safeDelete(file);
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

  /// 过滤公共代理异常时常返回的 HTML/JSON 错误页。
  static bool isInvalidInstallerContentType(String? rawContentType) {
    final ct = (rawContentType ?? '').split(';').first.trim().toLowerCase();
    if (ct.isEmpty) return false;
    return ct == 'text/html' ||
        ct == 'text/plain' ||
        ct == 'application/json' ||
        ct == 'application/xml' ||
        ct == 'text/xml' ||
        ct == 'application/xhtml+xml';
  }

  /// 将 Windows 安装包路径统一规范为反斜杠分隔，避免混合斜杠导致外壳启动异常。
  static String normalizeWindowsInstallerPath(String path) {
    return path.trim().replaceAll('/', r'\');
  }

  /// 校验字节头是否为有效 Windows PE 可执行文件魔数（MZ）。
  static bool isValidWindowsPeHeader(List<int> bytes) {
    return bytes.length >= 2 && bytes[0] == 0x4D && bytes[1] == 0x5A;
  }

  /// 校验字节头是否为有效 Android APK（ZIP 本地文件头 PK\x03\x04）。
  static bool isValidAndroidApkHeader(List<int> bytes) {
    return bytes.length >= 4 &&
        bytes[0] == 0x50 &&
        bytes[1] == 0x4B &&
        bytes[2] == 0x03 &&
        bytes[3] == 0x04;
  }

  /// 读取文件前两个字节并校验是否为有效 Windows PE 可执行文件。
  static Future<bool> hasValidWindowsPeHeaderFile(File file) async {
    return _checkFileHeader(file, 2, isValidWindowsPeHeader);
  }

  /// 读取文件前四个字节并校验是否为有效 Android APK（ZIP 头）。
  static Future<bool> hasValidAndroidApkHeaderFile(File file) async {
    return _checkFileHeader(file, 4, isValidAndroidApkHeader);
  }

  static Future<bool> _checkFileHeader(
    File file,
    int length,
    bool Function(List<int>) validator,
  ) async {
    RandomAccessFile? raf;
    try {
      if (!await file.exists()) return false;
      raf = await file.open(mode: FileMode.read);
      final header = await raf.read(length);
      return validator(header);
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

class _RaceAttempt {
  _RaceAttempt({required this.source});

  final UpdateDownloadSource source;
  http.Client? client;
  StreamSubscription<List<int>>? subscription;
  final List<List<int>> bufferedChunks = <List<int>>[];
  final List<int> prefixBytes = <int>[];
  int bufferedBytes = 0;
  int? streamTotal;
  bool headerValidated = false;
  bool streamDone = false;
  bool won = false;
  bool failed = false;
  bool aborted = false;
  Object? error;

  void dispose(void Function(http.Client?) releaseClient) {
    aborted = true;
    bufferedChunks.clear();
    final sub = subscription;
    subscription = null;
    if (sub != null) {
      unawaited(sub.cancel().catchError((_) {}));
    }
    final c = client;
    client = null;
    releaseClient(c);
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

  /// 主下载地址（兼容历史字段名；多源竞速优先读取 [sources]）。
  final String? apkUrl;

  /// 资产字节大小，用于复用本地缓存安装包及下载完整性校验。
  final int? assetSize;

  /// 可选的 SHA-256 摘要（用于校验第三方加速源及本地缓存完整性）。
  final String? expectedSha256;

  /// 若走私有服务端本地镜像源，携带对应鉴权令牌。
  final String? authToken;

  /// 候选下载源列表（私有服务端、公共加速源、GitHub 直连等）。
  final List<UpdateDownloadSource> sources;

  final String releaseNotes;
  final String? message;

  /// 归一化后的有效候选下载源列表。
  List<UpdateDownloadSource> get effectiveSources {
    if (sources.isNotEmpty) return sources;
    final u = (apkUrl ?? '').trim();
    if (u.isEmpty) return const [];
    return [
      UpdateDownloadSource(
        id: 'primary',
        label: '默认下载源',
        url: u,
        authToken: authToken,
      ),
    ];
  }

  bool get hasDownloadSource => effectiveSources.isNotEmpty;
}

class AppUpdateException implements Exception {
  AppUpdateException(this.message);
  final String message;
  @override
  String toString() => message;
}
