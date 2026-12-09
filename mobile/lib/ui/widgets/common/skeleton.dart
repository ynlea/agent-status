import 'package:flutter/material.dart';

import '../../../theme/qingya_motion.dart';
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
    final disableAnim = QingyaMotion.isReduced(context);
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
    final disableAnim = QingyaMotion.isReduced(context);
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

/// 渠道分布条形骨架（用于总览今日渠道尚未就绪时替代空态占位）。
class QingyaChannelBarsSkeleton extends StatelessWidget {
  const QingyaChannelBarsSkeleton({
    super.key,
    this.itemCount = 4,
    this.shimmer = true,
  });

  final int itemCount;
  final bool shimmer;

  static const _barWidths = <double>[0.88, 0.66, 0.48, 0.34, 0.24];

  @override
  Widget build(BuildContext context) {
    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < itemCount; i++) ...[
          if (i > 0) const SizedBox(height: 10),
          FractionallySizedBox(
            alignment: Alignment.centerLeft,
            widthFactor: _barWidths[i % _barWidths.length],
            child: const QingyaSkeletonBox(
              height: 34,
              radius: QingyaRadius.sm,
            ),
          ),
        ],
      ],
    );
    return shimmer ? QingyaShimmer(child: body) : body;
  }
}

/// 今日总览首屏骨架：贴合 4 格核心指标 + 趋势/渠道双区 + 设备/动态卡片节奏。
class QingyaHomeSkeleton extends StatelessWidget {
  const QingyaHomeSkeleton({super.key});

  @override
  Widget build(BuildContext context) {
    final viewport = viewportOf(context);
    final wide = viewport.isWide;
    final expanded = viewport.isExpanded;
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
                  QingyaSkeletonBox(width: 52, height: 11, radius: 99),
                ],
              ),
              SizedBox(height: 12),
              QingyaSkeletonBox(width: 86, height: 24, radius: 6),
              SizedBox(height: 10),
              QingyaSkeletonBox(height: 22, radius: 6),
              SizedBox(height: 8),
              QingyaSkeletonBox(width: 96, height: 10, radius: 99),
            ],
          ),
        );

    Widget compactRowCard({int rows = 3}) => _SkeletonCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Row(
                children: [
                  QingyaSkeletonBox(width: 74, height: 14, radius: 99),
                  Spacer(),
                  QingyaSkeletonBox(width: 40, height: 11, radius: 99),
                ],
              ),
              const SizedBox(height: 14),
              for (var i = 0; i < rows; i++) ...[
                if (i > 0) const SizedBox(height: 12),
                const Row(
                  children: [
                    QingyaSkeletonBox(width: 24, height: 24, radius: 8),
                    SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          QingyaSkeletonBox(width: 128, height: 12, radius: 99),
                          SizedBox(height: 6),
                          QingyaSkeletonBox(width: 82, height: 10, radius: 99),
                        ],
                      ),
                    ),
                    SizedBox(width: 10),
                    QingyaSkeletonBox(width: 46, height: 12, radius: 99),
                  ],
                ),
              ],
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
          if (expanded) ...[
            SizedBox(
              height: 332,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    flex: 8,
                    child: _SkeletonCard(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: const [
                          QingyaSkeletonBox(width: 72, height: 14, radius: 99),
                          SizedBox(height: 14),
                          Expanded(
                            child: QingyaChartSkeleton(
                              height: 248,
                              shimmer: false,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 18),
                  const Expanded(
                    flex: 4,
                    child: _SkeletonCard(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          QingyaSkeletonBox(width: 72, height: 14, radius: 99),
                          SizedBox(height: 14),
                          QingyaChannelBarsSkeleton(
                            itemCount: 5,
                            shimmer: false,
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 18),
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: compactRowCard(rows: 3)),
                const SizedBox(width: 18),
                Expanded(child: compactRowCard(rows: 3)),
              ],
            ),
          ] else if (wide) ...[
            const _SkeletonCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  QingyaSkeletonBox(width: 72, height: 14, radius: 99),
                  SizedBox(height: 14),
                  QingyaChartSkeleton(height: 210, shimmer: false),
                ],
              ),
            ),
            const SizedBox(height: 16),
            const _SkeletonCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  QingyaSkeletonBox(width: 72, height: 14, radius: 99),
                  SizedBox(height: 14),
                  QingyaChannelBarsSkeleton(itemCount: 4, shimmer: false),
                ],
              ),
            ),
            const SizedBox(height: 16),
            compactRowCard(rows: 3),
          ] else ...[
            const _SkeletonCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      QingyaSkeletonBox(width: 68, height: 14, radius: 99),
                      Spacer(),
                      QingyaSkeletonBox(width: 86, height: 24, radius: 8),
                    ],
                  ),
                  SizedBox(height: 14),
                  QingyaChannelBarsSkeleton(itemCount: 4, shimmer: false),
                ],
              ),
            ),
            const SizedBox(height: 14),
            compactRowCard(rows: 3),
          ],
        ],
      ),
    );
  }
}

/// 实时会话网格骨架：按桌面/手机列数对齐会话卡片结构，避免冷启动闪现空态。
class QingyaSessionsSkeleton extends StatelessWidget {
  const QingyaSessionsSkeleton({
    super.key,
    this.columns = 1,
    this.itemCount,
  });

  final int columns;
  final int? itemCount;

  @override
  Widget build(BuildContext context) {
    final cols = columns.clamp(1, 3);
    final count = itemCount ?? (cols == 1 ? 4 : cols * 2);
    final rowCount = (count + cols - 1) ~/ cols;

    Widget card() => const _SkeletonCard(
          padding: EdgeInsets.fromLTRB(14, 12, 14, 11),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              QingyaSkeletonBox(width: 3, height: 74, radius: 3),
              SizedBox(width: 11),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        QingyaSkeletonBox(width: 48, height: 12, radius: 99),
                        SizedBox(width: 8),
                        QingyaSkeletonBox(width: 58, height: 16, radius: 99),
                        Spacer(),
                        QingyaSkeletonBox(width: 32, height: 11, radius: 99),
                      ],
                    ),
                    SizedBox(height: 10),
                    QingyaSkeletonBox(height: 14, radius: 6),
                    SizedBox(height: 7),
                    QingyaSkeletonBox(width: 142, height: 11, radius: 99),
                    SizedBox(height: 12),
                    Row(
                      children: [
                        QingyaSkeletonBox(width: 46, height: 11, radius: 99),
                        SizedBox(width: 12),
                        QingyaSkeletonBox(width: 54, height: 11, radius: 99),
                      ],
                    ),
                  ],
                ),
              ),
            ],
          ),
        );

    return QingyaShimmer(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var r = 0; r < rowCount; r++) ...[
            if (r > 0) SizedBox(height: cols == 1 ? 10 : 12),
            if (cols == 1)
              card()
            else
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (var cIdx = 0; cIdx < cols; cIdx++) ...[
                    if (cIdx > 0) const SizedBox(width: 12),
                    Expanded(
                      child: r * cols + cIdx < count
                          ? card()
                          : const SizedBox.shrink(),
                    ),
                  ],
                ],
              ),
          ],
        ],
      ),
    );
  }
}

/// 设备管理页首屏骨架：宽屏贴合数据表行结构，手机与窄窗贴合设备卡片流。
class QingyaDevicesSkeleton extends StatelessWidget {
  const QingyaDevicesSkeleton({
    super.key,
    required this.useTable,
  });

  final bool useTable;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;

    if (useTable) {
      return QingyaShimmer(
        child: Container(
          decoration: BoxDecoration(
            color: c.card,
            borderRadius: BorderRadius.circular(QingyaRadius.md),
            border: Border.all(color: c.hairline),
            boxShadow: c.cardShadow,
          ),
          clipBehavior: Clip.antiAlias,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                height: 40,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                decoration: BoxDecoration(
                  color: c.surfaceSubtle.withValues(alpha: 0.55),
                  border: Border(bottom: BorderSide(color: c.divider)),
                ),
                child: const Row(
                  children: [
                    QingyaSkeletonBox(width: 42, height: 11, radius: 99),
                    Spacer(),
                    QingyaSkeletonBox(width: 56, height: 11, radius: 99),
                    SizedBox(width: 48),
                    QingyaSkeletonBox(width: 48, height: 11, radius: 99),
                  ],
                ),
              ),
              for (var i = 0; i < 4; i++) ...[
                if (i > 0) Divider(height: 1, color: c.divider),
                const Padding(
                  padding: EdgeInsets.symmetric(horizontal: 16, vertical: 15),
                  child: Row(
                    children: [
                      QingyaSkeletonBox(width: 8, height: 8, radius: 99),
                      SizedBox(width: 10),
                      Expanded(
                        flex: 4,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            QingyaSkeletonBox(width: 124, height: 13, radius: 6),
                            SizedBox(height: 6),
                            QingyaSkeletonBox(width: 78, height: 10, radius: 99),
                          ],
                        ),
                      ),
                      SizedBox(width: 12),
                      QingyaSkeletonBox(width: 68, height: 18, radius: 99),
                      SizedBox(width: 24),
                      QingyaSkeletonBox(width: 86, height: 16, radius: 6),
                      SizedBox(width: 24),
                      QingyaSkeletonBox(width: 56, height: 13, radius: 99),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      );
    }

    Widget deviceCard() => const _SkeletonCard(
          padding: EdgeInsets.all(15),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  QingyaSkeletonBox(width: 8, height: 8, radius: 99),
                  SizedBox(width: 8),
                  QingyaSkeletonBox(width: 112, height: 15, radius: 6),
                  Spacer(),
                  QingyaSkeletonBox(width: 52, height: 18, radius: 99),
                ],
              ),
              SizedBox(height: 12),
              QingyaSkeletonBox(height: 18, radius: 6),
              SizedBox(height: 12),
              Row(
                children: [
                  QingyaSkeletonBox(width: 72, height: 11, radius: 99),
                  SizedBox(width: 12),
                  QingyaSkeletonBox(width: 64, height: 11, radius: 99),
                  Spacer(),
                  QingyaSkeletonBox(width: 44, height: 11, radius: 99),
                ],
              ),
            ],
          ),
        );

    return QingyaShimmer(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(2, 0, 2, 10),
            child: Align(
              alignment: Alignment.centerLeft,
              child: QingyaSkeletonBox(width: 96, height: 12, radius: 99),
            ),
          ),
          for (var i = 0; i < 3; i++) ...[
            if (i > 0) const SizedBox(height: 12),
            deviceCard(),
          ],
        ],
      ),
    );
  }
}

/// 轻芽温室首屏骨架：对齐主舞台、精选花架、概览指标与花圃日历，替代居中转圈。
class QingyaSproutGardenSkeleton extends StatelessWidget {
  const QingyaSproutGardenSkeleton({super.key});

  @override
  Widget build(BuildContext context) {
    final wide = isWideLayout(context);

    Widget heroStage() => const _SkeletonCard(
          padding: EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Row(
                children: [
                  QingyaSkeletonBox(width: 84, height: 15, radius: 99),
                  Spacer(),
                  QingyaSkeletonBox(width: 64, height: 20, radius: 99),
                ],
              ),
              SizedBox(height: 22),
              QingyaSkeletonBox(width: 96, height: 96, radius: 99),
              SizedBox(height: 16),
              QingyaSkeletonBox(width: 132, height: 16, radius: 6),
              SizedBox(height: 8),
              QingyaSkeletonBox(width: 176, height: 11, radius: 99),
              SizedBox(height: 16),
              QingyaSkeletonBox(height: 8, radius: 99),
              SizedBox(height: 14),
              QingyaSkeletonBox(width: 124, height: 34, radius: 99),
            ],
          ),
        );

    Widget showcaseShelf() => const _SkeletonCard(
          padding: EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  QingyaSkeletonBox(width: 72, height: 14, radius: 99),
                  Spacer(),
                  QingyaSkeletonBox(width: 48, height: 11, radius: 99),
                ],
              ),
              SizedBox(height: 14),
              Row(
                children: [
                  Expanded(child: QingyaSkeletonBox(height: 76, radius: 12)),
                  SizedBox(width: 10),
                  Expanded(child: QingyaSkeletonBox(height: 76, radius: 12)),
                  SizedBox(width: 10),
                  Expanded(child: QingyaSkeletonBox(height: 76, radius: 12)),
                  SizedBox(width: 10),
                  Expanded(child: QingyaSkeletonBox(height: 76, radius: 12)),
                ],
              ),
            ],
          ),
        );

    Widget summaryCard() => const _SkeletonCard(
          padding: EdgeInsets.all(16),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    QingyaSkeletonBox(width: 44, height: 10, radius: 99),
                    SizedBox(height: 8),
                    QingyaSkeletonBox(width: 58, height: 20, radius: 6),
                  ],
                ),
              ),
              SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    QingyaSkeletonBox(width: 44, height: 10, radius: 99),
                    SizedBox(height: 8),
                    QingyaSkeletonBox(width: 58, height: 20, radius: 6),
                  ],
                ),
              ),
              SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    QingyaSkeletonBox(width: 44, height: 10, radius: 99),
                    SizedBox(height: 8),
                    QingyaSkeletonBox(width: 58, height: 20, radius: 6),
                  ],
                ),
              ),
            ],
          ),
        );

    Widget calendarCard() => _SkeletonCard(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Row(
                children: [
                  QingyaSkeletonBox(width: 72, height: 14, radius: 99),
                  Spacer(),
                  QingyaSkeletonBox(width: 68, height: 20, radius: 99),
                ],
              ),
              const SizedBox(height: 14),
              for (var r = 0; r < 4; r++) ...[
                if (r > 0) const SizedBox(height: 8),
                Row(
                  children: [
                    for (var col = 0; col < 7; col++) ...[
                      if (col > 0) const SizedBox(width: 6),
                      const Expanded(
                        child: QingyaSkeletonBox(height: 30, radius: 8),
                      ),
                    ],
                  ],
                ),
              ],
            ],
          ),
        );

    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: kQingyaFluidMaxWidth),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final availW = constraints.maxWidth;
            final splitDesktop = availW >= 880;
            final horizontalPad = availW >= 1800
                ? 36.0
                : (splitDesktop ? 28.0 : (availW >= 600 ? 20.0 : 16.0));
            return ListView(
              physics: const NeverScrollableScrollPhysics(),
              padding: EdgeInsets.fromLTRB(
                horizontalPad,
                16,
                horizontalPad,
                wide ? 32 : 40,
              ),
              children: [
                QingyaShimmer(
                  child: splitDesktop
                      ? Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              flex: 11,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  heroStage(),
                                  const SizedBox(height: 14),
                                  showcaseShelf(),
                                ],
                              ),
                            ),
                            const SizedBox(width: 16),
                            Expanded(
                              flex: 13,
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  summaryCard(),
                                  const SizedBox(height: 14),
                                  calendarCard(),
                                ],
                              ),
                            ),
                          ],
                        )
                      : Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            heroStage(),
                            const SizedBox(height: 14),
                            showcaseShelf(),
                            const SizedBox(height: 14),
                            summaryCard(),
                            const SizedBox(height: 14),
                            calendarCard(),
                          ],
                        ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
