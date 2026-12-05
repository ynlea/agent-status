import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/desktop/desktop_platform.dart';
import '../../data/prefs/settings_store.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/common/brand_mark.dart';
import '../widgets/common/glass_surface.dart';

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

  Future<void> _save() async {
    if (_url.text.trim().isEmpty || _key.text.trim().isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请填写服务地址和访问密钥')),
      );
      return;
    }
    setState(() => _saving = true);
    final current = ref.read(settingsProvider);
    await ref.read(settingsProvider.notifier).save(
          current.copyWith(
            baseUrl: _url.text.trim(),
            apiKey: _key.text.trim(),
            demoMode: false,
          ),
        );
    if (!mounted) return;
    setState(() => _saving = false);
    context.go('/home');
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final wide = isWideLayout(context);

    final subtitle = widget.showBack
        ? '修改服务端地址与访问密钥'
        : (isDesktopMonitorSupported
            ? '连接服务端，实时掌握多设备会话动态与每日用量'
            : '随时查看设备在线状态、实时会话与每日用量');

    Widget brandPanel({required bool horizontal}) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment:
            horizontal ? CrossAxisAlignment.start : CrossAxisAlignment.center,
        children: [
          const QingyaBrandMark(size: 56),
          const SizedBox(height: 18),
          Text(
            widget.showBack ? '连接设置' : '轻芽',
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
            const _FeatureHint(
              icon: Icons.bolt_rounded,
              text: '实时掌握所有设备的活跃会话与待确认提醒',
            ),
            const SizedBox(height: 10),
            const _FeatureHint(
              icon: Icons.insights_rounded,
              text: '清晰呈现每日用量趋势、缓存命中率与费用估算',
            ),
            const SizedBox(height: 10),
            const _FeatureHint(
              icon: Icons.devices_outlined,
              text: '随时配对新设备并统一管理在线状态',
            ),
          ],
        ],
      );
    }

    Widget formPanel() {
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
          const SizedBox(height: 16),
          const _FieldLabel('访问密钥'),
          const SizedBox(height: 7),
          TextField(
            controller: _key,
            obscureText: _obscure,
            textInputAction: TextInputAction.done,
            onSubmitted: (_) => _save(),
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
          const SizedBox(height: 24),
          FilledButton(
            style: FilledButton.styleFrom(
              minimumSize: const Size.fromHeight(46),
            ),
            onPressed: _saving ? null : _save,
            child: Text(_saving ? '连接中…' : '保存并连接'),
          ),
          if (!widget.showBack) ...[
            const SizedBox(height: 10),
            OutlinedButton(
              onPressed: () async {
                await ref.read(settingsProvider.notifier).enableDemo();
                if (context.mounted) context.go('/home');
              },
              style: OutlinedButton.styleFrom(
                minimumSize: const Size.fromHeight(46),
              ),
              child: const Text('先用演示数据体验'),
            ),
          ],
        ],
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
                      onTap: () => context.pop(),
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
                            constraints: const BoxConstraints(maxWidth: 740),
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
                            constraints: const BoxConstraints(maxWidth: 420),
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
