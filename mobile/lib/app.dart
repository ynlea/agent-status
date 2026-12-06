import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import 'data/desktop/window_controller.dart';
import 'data/prefs/settings_store.dart';
import 'domain/models.dart';
import 'theme/qingya_theme.dart';
import 'ui/desktop/desktop_host.dart';
import 'ui/pages/devices_page.dart';
import 'ui/pages/home_page.dart';
import 'ui/pages/island_preview_page.dart';
import 'ui/pages/quotas_page.dart';
import 'ui/pages/request_records_page.dart';
import 'ui/pages/session_detail_page.dart';
import 'ui/pages/sessions_page.dart';
import 'ui/pages/settings_page.dart';
import 'ui/pages/usage_page.dart';
import 'ui/pages/welcome_page.dart';
import 'ui/shell/main_shell.dart';

final rootNavigatorKey = GlobalKey<NavigatorState>();

final routerProvider = Provider<GoRouter>((ref) {
  final configured = ref.watch(settingsProvider.select((s) => s.isConfigured));

  return GoRouter(
    navigatorKey: rootNavigatorKey,
    initialLocation: configured ? '/home' : '/welcome',
    refreshListenable: _SettingsRefresh(ref),
    redirect: (context, state) {
      final loggingIn = state.matchedLocation == '/welcome' ||
          state.matchedLocation == '/setup';
      if (!configured && !loggingIn) return '/welcome';
      if (configured && state.matchedLocation == '/welcome') return '/home';
      return null;
    },
    routes: [
      GoRoute(
        path: '/welcome',
        builder: (_, __) => const WelcomePage(),
      ),
      GoRoute(
        path: '/setup',
        builder: (_, __) => const SetupPage(),
      ),
      GoRoute(
        path: '/island-preview',
        builder: (_, __) => const IslandPreviewPage(),
      ),
      GoRoute(
        path: '/sessions/:machineId/:agent/:sessionId',
        builder: (_, state) => SessionDetailPage(
          machineId: state.pathParameters['machineId']!,
          agent: state.pathParameters['agent']!,
          sessionId: state.pathParameters['sessionId']!,
        ),
      ),
      // 手机端顶层推入路由（独立于底部栏分支，避免跨分支 push 冲突并保留原页滚动位置）
      GoRoute(
        path: '/history',
        builder: (_, __) => const SessionHistoryListPage(),
      ),
      GoRoute(
        path: '/device/:machineId',
        builder: (_, state) => DeviceDetailPage(
          machineId: state.pathParameters['machineId']!,
        ),
      ),
      GoRoute(
        path: '/mobile-quotas',
        builder: (_, __) => const QuotasPage(),
      ),
      GoRoute(
        path: '/mobile-records',
        builder: (_, __) => const RequestRecordsPage(),
      ),
      GoRoute(
        path: '/mobile-settings',
        builder: (_, __) => const SettingsPage(),
      ),
      StatefulShellRoute.indexedStack(
        builder: (context, state, navigationShell) {
          return MainShell(
            navigationShell: navigationShell,
            location: state.matchedLocation,
          );
        },
        branches: [
          // 0: 今日总览
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/home',
                builder: (_, __) => const HomePage(),
              ),
            ],
          ),
          // 1: 实时会话（默认实时优先，历史独立子页）
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/sessions',
                builder: (_, __) => const SessionsPage(),
                routes: [
                  GoRoute(
                    path: 'history',
                    builder: (_, __) => const SessionHistoryListPage(),
                  ),
                ],
              ),
            ],
          ),
          // 2: 设备管理
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/devices',
                builder: (_, __) => const DevicesPage(),
                routes: [
                  GoRoute(
                    path: ':machineId',
                    builder: (_, state) => DeviceDetailPage(
                      machineId: state.pathParameters['machineId']!,
                    ),
                    routes: [
                      GoRoute(
                        path: 'sessions/:agent/:sessionId',
                        parentNavigatorKey: rootNavigatorKey,
                        builder: (_, state) => SessionDetailPage(
                          machineId: state.pathParameters['machineId']!,
                          agent: state.pathParameters['agent']!,
                          sessionId: state.pathParameters['sessionId']!,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ],
          ),
          // 3: 用量分析
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/usage',
                builder: (_, __) => const UsagePage(),
              ),
            ],
          ),
          // 4: 订阅额度（桌面侧栏直达 / 手机由顶栏快捷按钮或预警条进入）
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/quotas',
                builder: (_, __) => const QuotasPage(),
              ),
            ],
          ),
          // 5: 调用记录（桌面侧栏直达 / 手机由用量与会话下钻进入）
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/records',
                builder: (_, __) => const RequestRecordsPage(),
              ),
            ],
          ),
          // 6: 设置（桌面侧栏底部 / 手机由顶栏右上角图标进入）
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/settings',
                builder: (_, __) => const SettingsPage(),
              ),
            ],
          ),
        ],
      ),
    ],
  );
});

class _SettingsRefresh extends ChangeNotifier {
  _SettingsRefresh(this.ref) {
    ref.listen<bool>(
      settingsProvider.select((s) => s.isConfigured),
      (_, __) => notifyListeners(),
    );
  }

  final Ref ref;
}

class QingyaApp extends ConsumerWidget {
  const QingyaApp({super.key, this.theme, this.darkTheme});

  final ThemeData? theme;
  final ThemeData? darkTheme;

  void _openSession(WidgetRef ref, Session session) {
    unawaited(QingyaWindowController.instance.showMain());
    final router = ref.read(routerProvider);
    final path =
        '/sessions/${Uri.encodeComponent(session.machineId)}/${Uri.encodeComponent(session.agent)}/${Uri.encodeComponent(session.sessionId)}';
    Future<void>.delayed(const Duration(milliseconds: 100), () {
      router.go('/sessions');
      Future<void>.delayed(const Duration(milliseconds: 16), () {
        router.push(path);
      });
    });
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final router = ref.watch(routerProvider);
    final themeMode = ref.watch(
      settingsProvider.select((s) => s.themeMode),
    );
    final colorPreset = ref.watch(
      settingsProvider.select((s) => s.colorPreset),
    );
    return MaterialApp.router(
      title: '轻芽',
      debugShowCheckedModeBanner: false,
      theme: theme ?? QingyaTheme.light(preset: colorPreset),
      darkTheme: darkTheme ?? QingyaTheme.dark(preset: colorPreset),
      themeMode: switch (themeMode) {
        AppThemeMode.system => ThemeMode.system,
        AppThemeMode.light => ThemeMode.light,
        AppThemeMode.dark => ThemeMode.dark,
      },
      routerConfig: router,
      builder: (context, child) {
        final mq = MediaQuery.of(context);
        final scale = mq.textScaler.scale(14) / 14.0;
        final clamped = scale.clamp(0.9, 1.25);
        final content = DesktopHost(
          onOpenSession: (session) => _openSession(ref, session),
          child: child ?? const SizedBox.shrink(),
        );
        if (clamped == scale) return content;
        return MediaQuery(
          data: mq.copyWith(textScaler: TextScaler.linear(clamped)),
          child: content,
        );
      },
    );
  }
}
