import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'app.dart';
import 'data/desktop/desktop_platform.dart';
import 'data/desktop/island_ipc_models.dart';
import 'data/desktop/tray_controller.dart';
import 'data/desktop/window_controller.dart';
import 'data/prefs/settings_store.dart';
import 'ui/desktop/desktop_host.dart';
import 'ui/desktop/island_process_app.dart';

/// Web 预览容器运行时支持通过同源 `/preview-config.json` 注入后端地址与密钥（不写入源码或镜像）。
Future<void> _applyWebPreviewConfig(SharedPreferences prefs) async {
  if (!kIsWeb) return;
  final savedUrl = (prefs.getString('base_url') ?? '').trim();
  final isDemo = prefs.getBool('demo_mode') ?? false;
  // 若用户已手动配置真实服务且非演示模式，则保留用户本地设置。
  if (savedUrl.isNotEmpty && !isDemo) return;
  try {
    final res = await http
        .get(Uri.base.resolve('preview-config.json'))
        .timeout(const Duration(seconds: 3));
    if (res.statusCode != 200) return;
    final data = jsonDecode(res.body);
    if (data is! Map<String, dynamic>) return;
    final url = '${data['base_url'] ?? ''}'.trim();
    final key = '${data['api_key'] ?? ''}'.trim();
    if (url.isEmpty || key.isEmpty) return;
    await prefs.setString('base_url', url);
    await prefs.setString('api_key', key);
    await prefs.setBool('demo_mode', false);
  } catch (_) {
    // 非预览容器或未配置运行时后端时静默跳过。
  }
}

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  // 开启触控按帧重采样，消除高刷屏慢滑时采样率与刷新率不同步造成的微抖动。
  GestureBinding.instance.resamplingEnabled = true;

  // 独立灵动岛子进程入口：跳过托盘、本地监测托管与主窗路由，仅承载轻量化透明灵动岛。
  final islandLaunch = parseIslandLaunchArgs(args);
  if (!kIsWeb && isQingyaDesktop && islandLaunch != null) {
    await runIslandProcessApp(islandLaunch);
    return;
  }

  if (!kIsWeb && !isQingyaDesktop) {
    unawaited(SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge));
  }

  if (isQingyaDesktop) {
    await initDesktopShell(
      onShowMain: () {
        unawaited(QingyaWindowController.instance.showMain());
      },
      onQuit: () {
        unawaited(TrayController.instance.quit());
      },
    );
  }

  final prefs = await SharedPreferences.getInstance();
  await _applyWebPreviewConfig(prefs);
  runApp(
    ProviderScope(
      overrides: [
        sharedPrefsProvider.overrideWithValue(prefs),
      ],
      child: const QingyaApp(),
    ),
  );
}
