import 'package:flutter/material.dart';

import '../../../theme/qingya_theme.dart';
import '../../shell/responsive_layout.dart';

/// 柔和扫光呼吸骨架容器：
/// - 贴合浅色/深色主题低对比柔光质感，避免刺眼闪烁
/// - 自动尊重系统「减少动态效果」无障碍设置
class QingyaShimmer extends StatefulWidget {
  const QingyaShimmer({
    super.key,
    required this.child,
  });

  final Widget child;

  @override
  State<QingyaShimmer> createState() => _QingyaShimmerState();
}

class _QingyaShimmerState extends State<QingyaShimmer>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 1450),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final disableAnim = MediaQuery.disableAnimationsOf(context);
    if (disableAnim) {
      if (_controller.isAnimating) _controller.stop();
    } else if (!_controller.isAnimating) {
      _controller.repeat();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final disableAnim = MediaQuery.disableAnimationsOf(context);
    if (disableAnim) return widget.child;

    final base = c.surfaceSubtle;
    final highlight = c.isDark
        ? Colors.white.withValues(alpha: 0.085)
        : Colors.white.withValues(alpha: 0.72);

    return AnimatedBuilder(
      animation: _controller,
      child: widget.child,
      builder: (context, child) {
        final slide = -1.2 + _controller.value * 2.4;
        return ShaderMask(
          blendMode: BlendMode.srcATop,
          shaderCallback: (bounds) {
            return LinearGradient(
              begin: Alignment(slide - 0.55, -0.25),
              end: Alignment(slide + 0.55, 0.25),
              colors: [
                base.withValues(alpha: 0.0),
                highlight,
                base.withValues(alpha: 0.0),
              ],
              stops: const [0.0, 0.5, 1.0],
            ).createShader(bounds);
          },
          child: child,
        );
      },
    );
  }
}

/// 单个骨架占位条/块。
class QingyaSkeletonBox extends StatelessWidget {
  const QingyaSkeletonBox({
    super.key,
    this.width,
    required this.height,
    this.radius = QingyaRadius.xs,
  });

  final double? width;
  final double height;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      width: width,
      height: height,
      decoration: BoxDecoration(
        color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.92 : 0.95),
        borderRadius: BorderRadius.circular(radius),
      ),
    );
  }
}

class _SkeletonCard extends StatelessWidget {
  const _SkeletonCard({
    required this.child,
    this.padding = const EdgeInsets.all(16),
  });

  final Widget child;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: c.card,
        borderRadius: BorderRadius.circular(QingyaRadius.md),
        border: Border.all(color: c.hairline),
        boxShadow: c.cardShadow,
      ),
      child: child,
    );
  }
}

/// 图表区域定高骨架（模拟柔和柱状节奏，替代孤立转圈）。
class QingyaChartSkeleton extends StatelessWidget {
  const QingyaChartSkeleton({
    super.key,
    required this.height,
    this.shimmer = true,
  });

  final double height;
  final bool shimmer;

  static const _barFactors = <double>[
    0.34,
    0.58,
    0.44,
    0.78,
    0.62,
    0.90,
    0.52,
    0.70,
    0.40,
    0.64,
  ];

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Row(
          children: [
            QingyaSkeletonBox(width: 72, height: 11, radius: 99),
            Spacer(),
            QingyaSkeletonBox(width: 48, height: 11, radius: 99),
          ],
        ),
        const SizedBox(height: 16),
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) {
              final maxH = (constraints.maxHeight - 4).clamp(16.0, 260.0);
              return Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  for (var i = 0; i < _barFactors.length; i++) ...[
                    if (i > 0) const SizedBox(width: 8),
                    Expanded(
                      child: QingyaSkeletonBox(
                        height: maxH * _barFactors[i],
                        radius: QingyaRadius.xs,
                      ),
                    ),
                  ],
                ],
              );
            },
          ),
        ),
        const SizedBox(height: 12),
        const Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            QingyaSkeletonBox(width: 34, height: 9, radius: 99),
            QingyaSkeletonBox(width: 34, height: 9, radius: 99),
            QingyaSkeletonBox(width: 34, height: 9, radius: 99),
            QingyaSkeletonBox(width: 34, height: 9, radius: 99),
          ],
        ),
      ],
    );

    return Container(
      height: height,
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(16, 18, 16, 14),
      decoration: BoxDecoration(
        color: c.surfaceSubtle.withValues(alpha: c.isDark ? 0.32 : 0.42),
        borderRadius: BorderRadius.circular(QingyaRadius.sm),
      ),
      child: shimmer ? QingyaShimmer(child: content) : content,
    );
  }
}

/// 用量页首屏骨架：贴合 4 格核心指标 + 主趋势图 + 词元结构卡的版面节奏。
class QingyaUsageSkeleton extends StatelessWidget {
  const QingyaUsageSkeleton({super.key});

  @override
  Widget build(BuildContext context) {
    final wide = isWideLayout(context);
    final gap = wide ? 18.0 : 14.0;

    Widget statTile() => const _SkeletonCard(
          padding: EdgeInsets.all(15),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  QingyaSkeletonBox(width: 6, height: 6, radius: 99),
                  SizedBox(width: 6),
                  QingyaSkeletonBox(width: 54, height: 12, radius: 99),
                ],
              ),
              SizedBox(height: 12),
              QingyaSkeletonBox(width: 96, height: 24, radius: 6),
              SizedBox(height: 10),
              QingyaSkeletonBox(width: 118, height: 11, radius: 99),
            ],
          ),
        );

    return QingyaShimmer(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (wide)
            Row(
              children: [
                for (var i = 0; i < 4; i++) ...[
                  if (i > 0) const SizedBox(width: 12),
                  Expanded(child: statTile()),
                ],
              ],
            )
          else
            Column(
              children: [
                Row(
                  children: [
                    Expanded(child: statTile()),
                    const SizedBox(width: 10),
                    Expanded(child: statTile()),
                  ],
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(child: statTile()),
                    const SizedBox(width: 10),
                    Expanded(child: statTile()),
                  ],
                ),
              ],
            ),
          SizedBox(height: gap),
          _SkeletonCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const QingyaSkeletonBox(width: 84, height: 15, radius: 99),
                const SizedBox(height: 14),
                QingyaChartSkeleton(height: wide ? 248 : 204, shimmer: false),
              ],
            ),
          ),
          SizedBox(height: gap),
          const _SkeletonCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                QingyaSkeletonBox(width: 76, height: 15, radius: 99),
                SizedBox(height: 14),
                QingyaSkeletonBox(height: 12, radius: 99),
                SizedBox(height: 14),
                Row(
                  children: [
                    Expanded(child: QingyaSkeletonBox(height: 12, radius: 99)),
                    SizedBox(width: 12),
                    Expanded(child: QingyaSkeletonBox(height: 12, radius: 99)),
                    SizedBox(width: 12),
                    Expanded(child: QingyaSkeletonBox(height: 12, radius: 99)),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 订阅额度页首屏骨架：贴合代理卡片与 5 小时 / 周限额进度条结构。
class QingyaQuotasSkeleton extends StatelessWidget {
  const QingyaQuotasSkeleton({super.key});

  @override
  Widget build(BuildContext context) {
    Widget quotaItem() => const _SkeletonCard(
          padding: EdgeInsets.all(15),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  QingyaSkeletonBox(width: 10, height: 10, radius: 99),
                  SizedBox(width: 8),
                  QingyaSkeletonBox(width: 92, height: 15, radius: 99),
                  Spacer(),
                  QingyaSkeletonBox(width: 48, height: 18, radius: 99),
                ],
              ),
              SizedBox(height: 14),
              Row(
                children: [
                  QingyaSkeletonBox(width: 62, height: 11, radius: 99),
                  Spacer(),
                  QingyaSkeletonBox(width: 42, height: 11, radius: 99),
                ],
              ),
              SizedBox(height: 7),
              QingyaSkeletonBox(height: 6, radius: 99),
              SizedBox(height: 12),
              Row(
                children: [
                  QingyaSkeletonBox(width: 54, height: 11, radius: 99),
                  Spacer(),
                  QingyaSkeletonBox(width: 42, height: 11, radius: 99),
                ],
              ),
              SizedBox(height: 7),
              QingyaSkeletonBox(height: 6, radius: 99),
            ],
          ),
        );

    return QingyaShimmer(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          quotaItem(),
          const SizedBox(height: 12),
          quotaItem(),
        ],
      ),
    );
  }
}

/// 列表页通用骨架（适用于历史会话、调用记录等卡片流）。
class QingyaListSkeleton extends StatelessWidget {
  const QingyaListSkeleton({
    super.key,
    this.itemCount = 4,
    this.showMetricsStrip = false,
  });

  final int itemCount;
  final bool showMetricsStrip;

  @override
  Widget build(BuildContext context) {
    return QingyaShimmer(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (showMetricsStrip) ...[
            const _SkeletonCard(
              padding: EdgeInsets.symmetric(horizontal: 15, vertical: 14),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        QingyaSkeletonBox(width: 48, height: 11, radius: 99),
                        SizedBox(height: 8),
                        QingyaSkeletonBox(width: 72, height: 20, radius: 6),
                      ],
                    ),
                  ),
                  SizedBox(width: 14),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        QingyaSkeletonBox(width: 48, height: 11, radius: 99),
                        SizedBox(height: 8),
                        QingyaSkeletonBox(width: 72, height: 20, radius: 6),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
          ],
          for (var i = 0; i < itemCount; i++) ...[
            if (i > 0) const SizedBox(height: 10),
            const _SkeletonCard(
              padding: EdgeInsets.symmetric(horizontal: 15, vertical: 14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      QingyaSkeletonBox(width: 64, height: 18, radius: 99),
                      SizedBox(width: 8),
                      QingyaSkeletonBox(width: 84, height: 13, radius: 99),
                      Spacer(),
                      QingyaSkeletonBox(width: 44, height: 12, radius: 99),
                    ],
                  ),
                  SizedBox(height: 11),
                  QingyaSkeletonBox(width: 210, height: 15, radius: 6),
                  SizedBox(height: 9),
                  Row(
                    children: [
                      QingyaSkeletonBox(width: 96, height: 11, radius: 99),
                      Spacer(),
                      QingyaSkeletonBox(width: 60, height: 11, radius: 99),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}
