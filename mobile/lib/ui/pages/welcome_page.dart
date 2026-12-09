import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/desktop/desktop_platform.dart';
import '../../data/prefs/active_connection.dart';
import '../../data/prefs/settings_store.dart';
import '../../data/repo/mcp_repository.dart';
import '../../domain/mcp_models.dart';
import '../../domain/models.dart';
import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/common/brand_mark.dart';
import '../widgets/common/glass_surface.dart';
import '../widgets/mcp/mcp_common_widgets.dart';

class WelcomePage extends ConsumerWidget {
  const WelcomePage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return const _ConnectionSetup(showBack: false);
  }
}

class SetupPage extends ConsumerWidget {
  const SetupPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return const _ConnectionSetup(showBack: true);
  }
}

class _ConnectionSetup extends ConsumerStatefulWidget {
  const _ConnectionSetup({required this.showBack});

  final bool showBack;

  @override
  ConsumerState<_ConnectionSetup> createState() => _ConnectionSetupState();
}

class _ConnectionSetupState extends ConsumerState<_ConnectionSetup> {
  late final TextEditingController _url;
  late final TextEditingController _key;
  bool _obscure = true;
  bool _saving = false;
  bool _startingLocal = false;
  bool _showOnlineForm = false;

  @override
  void initState() {
    super.initState();
    final settings = ref.read(settingsProvider);
    _url = TextEditingController(text: settings.baseUrl);
    _key = TextEditingController(text: settings.apiKey);
  }

  @override
  void dispose() {
    _url.dispose();
    _key.dispose();
    super.dispose();
  }

  bool get _busy => _saving || _startingLocal;

  Future<void> _startLocalMode() async {
    if (_busy) return;
    setState(() => _startingLocal = true);
    try {
      await ref.read(settingsProvider.notifier).enableLocalMode();
      if (!mounted) return;
      GoRouter.maybeOf(context)?.go('/home');
    } finally {
      if (mounted) setState(() => _startingLocal = false);
    }
  }

  Future<void> _saveOnline() async {
    if (_busy) return;
    if (_url.text.trim().isEmpty || _key.text.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请填写服务地址和访问密钥')),
      );
      return;
    }
    setState(() => _saving = true);
    try {
      final wasLocal = widget.showBack && ref.read(settingsProvider).isLocalMode;
      var connectedClients = const <MCPClientSetupStatus>[];
      if (wasLocal) {
        final localMid = ref.read(activeConnectionProvider).localMachineId;
        connectedClients = await ref
            .read(mcpGatewayRepositoryProvider.notifier)
            .detectConnectedLocalGatewayClients(machineId: localMid);
      }
      await ref.read(settingsProvider.notifier).switchToOnlineMode(
            baseUrl: _url.text.trim(),
            apiKey: _key.text.trim(),
          );
      if (!mounted) return;
      setState(() => _saving = false);
      if (wasLocal && connectedClients.isNotEmpty) {
        final goGateway = await showGatewayModeSwitchReminderDialog(
          context,
          clients: connectedClients,
          targetMode: ConnectionMode.online,
        );
        if (!mounted) return;
        if (goGateway) {
          navigateToMcpGateway(context, ref, tabIndex: kMcpTabClients);
          return;
        }
      }
      final router = GoRouter.maybeOf(context);
      if (router != null) {
        router.go('/home');
      } else {
        Navigator.of(context).maybePop(true);
      }
    } finally {
      if (mounted && _saving) setState(() => _saving = false);
    }
  }

  Future<void> _enterDemo() async {
    if (_busy) return;
    await ref.read(settingsProvider.notifier).enableDemo();
    if (!mounted) return;
    GoRouter.maybeOf(context)?.go('/home');
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final wide = isWideLayout(context);
    final showDesktopDualEntry = !widget.showBack && isLocalModeSupported;
    final hasSavedOnline = ref.watch(
      settingsProvider.select((s) => s.hasOnlineCredentials),
    );

    final subtitle = widget.showBack
        ? '填写或修改远端服务端地址与访问密钥，保存后将切换至联机模式'
        : (showDesktopDualEntry
            ? '可直接在本机免部署使用，也可随时连接远端服务端同步多台设备'
            : '随时查看设备在线状态、实时会话与每日用量');

    Widget brandPanel({required bool horizontal}) {
      return QingyaEntrance(
        index: 0,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment:
              horizontal ? CrossAxisAlignment.start : CrossAxisAlignment.center,
          children: [
            const QingyaBrandMark(size: 56),
            const SizedBox(height: 18),
            Text(
              widget.showBack ? '联机服务端设置' : '轻芽',
              style: TextStyle(
                fontSize: 24,
                fontWeight: FontWeight.w700,
                color: c.textPrimary,
                letterSpacing: -0.5,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              subtitle,
              textAlign: horizontal ? TextAlign.left : TextAlign.center,
              style: TextStyle(
                fontSize: 13.5,
                color: c.textSecondary,
                height: 1.5,
              ),
            ),
            if (horizontal && !widget.showBack) ...[
              const SizedBox(height: 22),
              QingyaEntrance(
                index: 1,
                child: _FeatureHint(
                  icon: Icons.bolt_rounded,
                  text: showDesktopDualEntry
                      ? '实时掌握本机或多设备的活跃会话与待确认提醒'
                      : '实时掌握所有设备的活跃会话与待确认提醒',
                ),
              ),
              const SizedBox(height: 10),
              const QingyaEntrance(
                index: 2,
                child: _FeatureHint(
                  icon: Icons.insights_rounded,
                  text: '清晰呈现每日用量趋势、缓存命中率与费用估算',
                ),
              ),
              const SizedBox(height: 10),
              QingyaEntrance(
                index: 3,
                child: _FeatureHint(
                  icon: showDesktopDualEntry
                      ? Icons.hub_outlined
                      : Icons.devices_outlined,
                  text: showDesktopDualEntry
                      ? '内置本地服务与 MCP 网关，后续随时无痛切换联机'
                      : '随时配对新设备并统一管理在线状态',
                ),
              ),
            ],
          ],
        ),
      );
    }

    Widget onlineFormFields({bool compact = false}) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const _FieldLabel('服务地址'),
          const SizedBox(height: 7),
          TextField(
            controller: _url,
            keyboardType: TextInputType.url,
            textInputAction: TextInputAction.next,
            decoration: const InputDecoration(
              hintText: 'https://api.example.com',
              prefixIcon: Icon(Icons.link_rounded, size: 18),
            ),
          ),
          SizedBox(height: compact ? 12 : 16),
          const _FieldLabel('访问密钥'),
          const SizedBox(height: 7),
          TextField(
            controller: _key,
            obscureText: _obscure,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _saveOnline(),
            decoration: InputDecoration(
              hintText: '输入访问密钥',
              prefixIcon: const Icon(Icons.key_outlined, size: 18),
              suffixIcon: IconButton(
                onPressed: () => setState(() => _obscure = !_obscure),
                icon: Icon(
                  _obscure
                      ? Icons.visibility_off_outlined
                      : Icons.visibility_outlined,
                  size: 18,
                  color: c.textSecondary,
                ),
              ),
            ),
          ),
          SizedBox(height: compact ? 16 : 24),
          FilledButton(
            style: FilledButton.styleFrom(
              minimumSize: Size.fromHeight(compact ? 42 : 46),
            ),
            onPressed: _busy ? null : _saveOnline,
            child: Text(_saving ? '连接中…' : '保存并连接'),
          ),
        ],
      );
    }

    Widget desktopDualEntryPanel() {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // 主入口：本地单机模式（免部署）
          Container(
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              color: c.primarySoft.withValues(alpha: c.isDark ? 0.55 : 0.72),
              borderRadius: BorderRadius.circular(QingyaRadius.md),
              border: Border.all(
                color: c.primary.withValues(alpha: c.isDark ? 0.42 : 0.30),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Container(
                      width: 34,
                      height: 34,
                      decoration: BoxDecoration(
                        color: c.primary.withValues(alpha: 0.16),
                        borderRadius: BorderRadius.circular(QingyaRadius.sm),
                      ),
                      child: Icon(
                        Icons.computer_rounded,
                        size: 18,
                        color: c.primary,
                      ),
                    ),
                    const SizedBox(width: 11),
                    Expanded(
                      child: Text(
                        '本机直接使用（免部署）',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w700,
                          color: c.textPrimary,
                        ),
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 2.5,
                      ),
                      decoration: BoxDecoration(
                        color: c.primary,
                        borderRadius: BorderRadius.circular(QingyaRadius.pill),
                      ),
                      child: Text(
                        '推荐',
                        style: TextStyle(
                          fontSize: 11,
                          fontWeight: FontWeight.w600,
                          color: c.isDark ? c.scaffold : Colors.white,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                Text(
                  '自动拉起本机内置服务并独立保存数据，无需部署服务端即可监控会话、用量与 MCP 网关。',
                  style: TextStyle(
                    fontSize: 12.5,
                    color: c.textSecondary,
                    height: 1.48,
                  ),
                ),
                const SizedBox(height: 14),
                FilledButton.icon(
                  style: FilledButton.styleFrom(
                    minimumSize: const Size.fromHeight(44),
                  ),
                  onPressed: _busy ? null : _startLocalMode,
                  icon: _startingLocal
                      ? SizedBox(
                          width: 15,
                          height: 15,
                          child: CircularProgressIndicator(
                            strokeWidth: 2,
                            color: c.isDark ? c.scaffold : Colors.white,
                          ),
                        )
                      : const Icon(Icons.play_arrow_rounded, size: 19),
                  label: Text(_startingLocal ? '正在进入本机模式…' : '立即使用本机模式'),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          // 并列次入口：连接远端服务端（多设备同步）
          Container(
            decoration: BoxDecoration(
              color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.55 : 0.7),
              borderRadius: BorderRadius.circular(QingyaRadius.md),
              border: Border.all(color: c.hairline),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Material(
                  color: Colors.transparent,
                  child: InkWell(
                    borderRadius: BorderRadius.circular(QingyaRadius.md),
                    onTap: _busy
                        ? null
                        : () => setState(() => _showOnlineForm = !_showOnlineForm),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 14,
                      ),
                      child: Row(
                        children: [
                          Icon(
                            Icons.cloud_outlined,
                            size: 19,
                            color: c.textSecondary,
                          ),
                          const SizedBox(width: 11),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  '连接远端服务端（多设备同步）',
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: FontWeight.w600,
                                    color: c.textPrimary,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  hasSavedOnline
                                      ? '已保留上次服务端地址，展开即可连接'
                                      : '已有自托管服务端时，可同步多台电脑与手机',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: c.textTertiary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          Icon(
                            _showOnlineForm
                                ? Icons.expand_less_rounded
                                : Icons.expand_more_rounded,
                            size: 20,
                            color: c.textTertiary,
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
                AnimatedCrossFade(
                  duration: QingyaMotion.duration(
                    context,
                    QingyaMotion.standard,
                  ),
                  sizeCurve: QingyaMotion.enterCurve,
                  crossFadeState: _showOnlineForm
                      ? CrossFadeState.showSecond
                      : CrossFadeState.showFirst,
                  firstChild: const SizedBox.shrink(),
                  secondChild: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Divider(height: 1, color: c.divider),
                        const SizedBox(height: 14),
                        onlineFormFields(compact: true),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          OutlinedButton(
            onPressed: _busy ? null : _enterDemo,
            style: OutlinedButton.styleFrom(
              minimumSize: const Size.fromHeight(44),
            ),
            child: const Text('先用演示数据体验'),
          ),
        ],
      );
    }

    Widget formPanel() {
      if (showDesktopDualEntry) {
        return QingyaEntrance(index: 1, child: desktopDualEntryPanel());
      }
      return QingyaEntrance(
        index: 1,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            onlineFormFields(),
            if (!widget.showBack) ...[
              const SizedBox(height: 10),
              OutlinedButton(
                onPressed: _busy ? null : _enterDemo,
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size.fromHeight(46),
                ),
                child: const Text('先用演示数据体验'),
              ),
            ],
          ],
        ),
      );
    }

    return Scaffold(
      backgroundColor: c.scaffold,
      body: Stack(
        children: [
          // 顶部极轻环境柔光，增加背景通透纵深
          Positioned.fill(
            child: IgnorePointer(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: RadialGradient(
                    center: const Alignment(0.0, -0.75),
                    radius: 1.15,
                    colors: [
                      c.primary.withValues(alpha: c.isDark ? 0.12 : 0.06),
                      Colors.transparent,
                    ],
                  ),
                ),
              ),
            ),
          ),
          SafeArea(
            child: Stack(
              children: [
                if (widget.showBack)
                  Positioned(
                    left: 16,
                    top: 12,
                    child: QingyaHeaderIconButton(
                      icon: Icons.arrow_back_ios_new_rounded,
                      tooltip: '返回',
                      onTap: () {
                        final router = GoRouter.maybeOf(context);
                        if (router != null && router.canPop()) {
                          router.pop();
                        } else {
                          Navigator.of(context).maybePop();
                        }
                      },
                    ),
                  ),
                Center(
                  child: SingleChildScrollView(
                    physics: const BouncingScrollPhysics(),
                    padding: EdgeInsets.symmetric(
                      horizontal: wide ? 28 : 20,
                      vertical: 32,
                    ),
                    child: wide
                        ? ConstrainedBox(
                            constraints: BoxConstraints(
                              maxWidth: isUltraWideLayout(context)
                                  ? (showDesktopDualEntry ? 960 : 840)
                                  : (showDesktopDualEntry ? 820 : 740),
                            ),
                            child: Container(
                              padding: const EdgeInsets.all(32),
                              decoration: BoxDecoration(
                                color: c.card,
                                borderRadius:
                                    BorderRadius.circular(QingyaRadius.lg),
                                border: Border.all(color: c.hairline),
                                boxShadow: c.floatingShadow,
                              ),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.center,
                                children: [
                                  Expanded(
                                    flex: 5,
                                    child: brandPanel(horizontal: true),
                                  ),
                                  Container(
                                    width: 1,
                                    height: 230,
                                    margin: const EdgeInsets.symmetric(
                                      horizontal: 28,
                                    ),
                                    color: c.divider,
                                  ),
                                  Expanded(flex: 6, child: formPanel()),
                                ],
                              ),
                            ),
                          )
                        : ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 440),
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                brandPanel(horizontal: false),
                                const SizedBox(height: 26),
                                Container(
                                  padding: const EdgeInsets.all(20),
                                  decoration: BoxDecoration(
                                    color: c.card,
                                    borderRadius:
                                        BorderRadius.circular(QingyaRadius.lg),
                                    border: Border.all(color: c.hairline),
                                    boxShadow: c.floatingShadow,
                                  ),
                                  child: formPanel(),
                                ),
                              ],
                            ),
                          ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _FieldLabel extends StatelessWidget {
  const _FieldLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    return Text(
      text,
      style: TextStyle(
        fontSize: 13,
        fontWeight: FontWeight.w600,
        color: context.qingya.textPrimary,
      ),
    );
  }
}

class _FeatureHint extends StatelessWidget {
  const _FeatureHint({required this.icon, required this.text});

  final IconData icon;
  final String text;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: Icon(icon, size: 15, color: c.primary),
        ),
        const SizedBox(width: 9),
        Expanded(
          child: Text(
            text,
            style: TextStyle(
              fontSize: 12.5,
              color: c.textSecondary,
              height: 1.4,
            ),
          ),
        ),
      ],
    );
  }
}
