import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../data/desktop/desktop_platform.dart';
import '../../data/prefs/settings_store.dart';
import '../../theme/qingya_theme.dart';
import '../shell/responsive_layout.dart';
import '../widgets/common/brand_mark.dart';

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

    Widget brandPanel({required bool horizontal}) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment:
            horizontal ? CrossAxisAlignment.start : CrossAxisAlignment.center,
        children: [
          const QingyaBrandMark(size: 56),
          const SizedBox(height: 16),
          Text(
            widget.showBack ? '连接设置' : '轻芽 · Agent Console',
            style: TextStyle(
              fontSize: 21,
              fontWeight: FontWeight.w800,
              color: c.textPrimary,
              letterSpacing: -0.3,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            isDesktopMonitorSupported
                ? '连接中心服务端后，桌面端将自动托管本机代理采集并停用旧独立服务。'
                : '多设备 26 渠道代理用量分析、全量历史会话检索与远程运维管理。',
            textAlign: horizontal ? TextAlign.left : TextAlign.center,
            style: TextStyle(
              fontSize: 12.5,
              color: c.textSecondary,
              height: 1.5,
            ),
          ),
          if (horizontal) ...[
            const SizedBox(height: 18),
            const _FeatureHint(
              icon: Icons.manage_search_rounded,
              text: '全量历史会话 FTS5 检索与主子代理下钻',
            ),
            const SizedBox(height: 8),
            const _FeatureHint(
              icon: Icons.bar_chart_rounded,
              text: '26 渠道令牌构成、5m/1h 缓存与精准费用统计',
            ),
            const SizedBox(height: 8),
            const _FeatureHint(
              icon: Icons.dns_outlined,
              text: '10 分钟一次性配对、远程热升级与配置下发',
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
          _FieldLabel('服务地址'),
          const SizedBox(height: 6),
          TextField(
            controller: _url,
            keyboardType: TextInputType.url,
            decoration: const InputDecoration(
              hintText: 'https://api.example.com',
              prefixIcon: Icon(Icons.link_rounded, size: 18),
            ),
          ),
          const SizedBox(height: 14),
          _FieldLabel('访问密钥'),
          const SizedBox(height: 6),
          TextField(
            controller: _key,
            obscureText: _obscure,
            onSubmitted: (_) => _save(),
            decoration: InputDecoration(
              hintText: '请输入访问密钥',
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
          const SizedBox(height: 22),
          FilledButton(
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
                minimumSize: const Size.fromHeight(44),
              ),
              child: const Text('跳过，先用演示数据预览'),
            ),
          ],
        ],
      );
    }

    return Scaffold(
      backgroundColor: c.scaffold,
      body: SafeArea(
        child: Stack(
          children: [
            if (widget.showBack)
              Positioned(
                left: 8,
                top: 8,
                child: IconButton(
                  onPressed: () => context.pop(),
                  icon: Icon(
                    Icons.arrow_back_ios_new_rounded,
                    size: 18,
                    color: c.textPrimary,
                  ),
                ),
              ),
            Center(
              child: SingleChildScrollView(
                padding: EdgeInsets.symmetric(
                  horizontal: wide ? 28 : 20,
                  vertical: 28,
                ),
                child: wide
                    ? ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 740),
                        child: Container(
                          padding: const EdgeInsets.all(28),
                          decoration: BoxDecoration(
                            color: c.card,
                            borderRadius: BorderRadius.circular(18),
                            border: Border.all(color: c.border),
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
                                height: 240,
                                margin:
                                    const EdgeInsets.symmetric(horizontal: 26),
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
                            const SizedBox(height: 24),
                            Container(
                              padding: const EdgeInsets.all(18),
                              decoration: BoxDecoration(
                                color: c.card,
                                borderRadius: BorderRadius.circular(16),
                                border: Border.all(color: c.border),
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
        fontSize: 12.5,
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
      children: [
        Icon(icon, size: 15, color: c.primary),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            text,
            style: TextStyle(fontSize: 12, color: c.textSecondary),
          ),
        ),
      ],
    );
  }
}
