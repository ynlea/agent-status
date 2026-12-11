import 'dart:math' as math;

import 'package:animations/animations.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models.dart';
import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';

/// 桌面宽屏/超宽屏统一流式最大版心宽度（2560×1440 下几乎铺满主内容区并保持精致边距）。
const double kQingyaFluidMaxWidth = 2240.0;

/// 超宽屏桌面双栏设置工作区最大宽度。
const double kQingyaSettingsSplitMaxWidth = 1680.0;

/// 响应式视口形态（按宽度断点自动适配）。
enum QingyaViewport {
  /// `< 720`：手机单列 + 悬浮 4 项液态毛玻璃底栏
  compact,

  /// `720 ~ 1079`：窄窗桌面 / 平板（紧凑图标轨 + 卡片列表优先，杜绝挤压）
  medium,

  /// `1080 ~ 1679`：标准桌面宽屏（可折叠侧栏 + 宽裕数据表 + 毛玻璃右侧抽屉）
  expanded,

  /// `>= 1680`：大屏 / 2K / 超宽屏（流式全景版心 + 高密度多列矩阵 + 宽幅抽屉）
  ultraWide,
}

extension QingyaViewportX on QingyaViewport {
  bool get isCompact => this == QingyaViewport.compact;
  bool get isWide => this != QingyaViewport.compact;
  bool get isExpanded =>
      this == QingyaViewport.expanded || this == QingyaViewport.ultraWide;
  bool get isUltraWide => this == QingyaViewport.ultraWide;
}

QingyaViewport viewportOf(BuildContext context) {
  final width = MediaQuery.sizeOf(context).width;
  if (width >= 1680) return QingyaViewport.ultraWide;
  if (width >= 1080) return QingyaViewport.expanded;
  if (width >= 720) return QingyaViewport.medium;
  return QingyaViewport.compact;
}

bool isWideLayout(BuildContext context) =>
    MediaQuery.sizeOf(context).width >= 720;

bool isExpandedLayout(BuildContext context) =>
    MediaQuery.sizeOf(context).width >= 1080;

bool isUltraWideLayout(BuildContext context) =>
    MediaQuery.sizeOf(context).width >= 1680;

/// 按屏幕宽度自适应页面左右留白：手机 16、标准桌面 24、1080p/2K 大屏 30~36。
double qingyaHorizontalPadding(BuildContext context) {
  final width = MediaQuery.sizeOf(context).width;
  if (width >= 2100) return 36.0;
  if (width >= 1680) return 30.0;
  if (width >= 720) return 24.0;
  return 16.0;
}

/// 根据可用宽度动态计算等宽卡片列数，避免大屏下卡片被硬截断在 3 列造成过宽拉伸。
int qingyaGridColumns(
  double availableWidth, {
  double minCardWidth = 340,
  int maxColumns = 5,
  double gap = 12,
}) {
  if (availableWidth <= 0) return 1;
  return ((availableWidth + gap) / (minCardWidth + gap))
      .floor()
      .clamp(1, maxColumns);
}

/// 桌面端侧栏折叠状态作用域：由 MainShell 注入，供页面顶栏渲染收起/展开面包屑按钮。
class QingyaSidebarScope extends InheritedWidget {
  const QingyaSidebarScope({
    super.key,
    required this.collapsed,
    required this.onToggle,
    required super.child,
  });

  final bool collapsed;
  final VoidCallback onToggle;

  static QingyaSidebarScope? maybeOf(BuildContext context) {
    return context.dependOnInheritedWidgetOfExactType<QingyaSidebarScope>();
  }

  @override
  bool updateShouldNotify(covariant QingyaSidebarScope oldWidget) {
    return collapsed != oldWidget.collapsed;
  }
}

/// 全局深浅主题快捷切换回调：可传入按钮全局中心坐标作为圆形揭露动画圆心。
typedef QingyaThemeToggleCallback = void Function({Offset? origin});

/// 指定目标主题模式的切换回调：支持携带触发源坐标播放圆形揭露过渡。
typedef QingyaThemeModeChangeCallback = void Function(
  AppThemeMode mode, {
  Offset? origin,
});

/// 全局深浅主题快捷切换作用域：由 [QingyaApp] 在应用根部注入，
/// 供桌面端顶栏最右侧按钮、设置页分段切换条及快捷面板统一触发圆形揭露主题切换。
class QingyaThemeToggleScope extends InheritedWidget {
  const QingyaThemeToggleScope({
    super.key,
    required this.onToggle,
    this.onSetThemeMode,
    required super.child,
  });

  final QingyaThemeToggleCallback onToggle;
  final QingyaThemeModeChangeCallback? onSetThemeMode;

  static QingyaThemeToggleScope? maybeOf(BuildContext context) {
    return context
        .dependOnInheritedWidgetOfExactType<QingyaThemeToggleScope>();
  }

  @override
  bool updateShouldNotify(covariant QingyaThemeToggleScope oldWidget) => false;
}

/// 主导航分支可见状态作用域：由壳层分支容器注入，隐藏页签借此暂停 Riverpod 订阅与后台重排。
class ShellBranchScope extends InheritedWidget {
  const ShellBranchScope({
    super.key,
    required this.visible,
    required super.child,
  });

  final bool visible;

  /// 未处于壳层内（如独立路由或单页测试）时默认返回 true。
  static bool isVisibleOf(BuildContext context) {
    final scope =
        context.dependOnInheritedWidgetOfExactType<ShellBranchScope>();
    return scope?.visible ?? true;
  }

  /// 非 build 回调（如定时器）查询当前分支是否可见，不建立依赖订阅。
  static bool isVisibleNow(BuildContext context) {
    final scope =
        context.getInheritedWidgetOfExactType<ShellBranchScope>();
    return scope?.visible ?? true;
  }

  @override
  bool updateShouldNotify(covariant ShellBranchScope oldWidget) {
    return visible != oldWidget.visible;
  }
}

/// 隐藏页签自动冻结容器：
/// - 分支隐藏时跳过 builder 并返回上次构建的同一 Widget 引用，让 Flutter 命中同引用短路，
///   既完整保留滚动位置与内部状态，又主动退订高频 Provider 避免后台页签跟着全量重建。
/// - 切回可见时立刻重新构建并同步最新状态。
class ShellFreezeConsumer extends ConsumerStatefulWidget {
  const ShellFreezeConsumer({
    super.key,
    required this.builder,
  });

  final Widget Function(BuildContext context, WidgetRef ref) builder;

  @override
  ConsumerState<ShellFreezeConsumer> createState() =>
      _ShellFreezeConsumerState();
}

class _ShellFreezeConsumerState extends ConsumerState<ShellFreezeConsumer> {
  Widget? _cached;

  @override
  Widget build(BuildContext context) {
    final visible = ShellBranchScope.isVisibleOf(context);
    if (!visible && _cached != null) {
      return _cached!;
    }
    return _cached = widget.builder(context, ref);
  }
}

/// 抽屉内部单层路由项。
class QingyaDrawerEntry {
  const QingyaDrawerEntry({
    required this.title,
    required this.child,
  });

  final String title;
  final Widget child;
}

/// 叠层右侧详情抽屉控制器：支持主会话 › 子代理、设备 › 会话等同抽屉内平滑下钻与面包屑返回。
class QingyaDrawerStack extends InheritedWidget {
  const QingyaDrawerStack({
    super.key,
    required this.depth,
    required this.breadcrumbs,
    required this.push,
    required this.pop,
    required this.popToIndex,
    required this.closeAll,
    required super.child,
  });

  final int depth;
  final List<String> breadcrumbs;
  final void Function({required String title, required Widget child}) push;
  final VoidCallback pop;
  final ValueChanged<int> popToIndex;
  final VoidCallback closeAll;

  bool get canPop => depth > 1;

  static QingyaDrawerStack? maybeOf(BuildContext context) {
    return context.dependOnInheritedWidgetOfExactType<QingyaDrawerStack>();
  }

  @override
  bool updateShouldNotify(covariant QingyaDrawerStack oldWidget) {
    return depth != oldWidget.depth ||
        breadcrumbs.length != oldWidget.breadcrumbs.length ||
        (breadcrumbs.isNotEmpty &&
            oldWidget.breadcrumbs.isNotEmpty &&
            breadcrumbs.last != oldWidget.breadcrumbs.last);
  }
}

/// 在宽屏下从右侧滑出通透毛玻璃详情抽屉；如果当前已在抽屉内，则推入下一层。
Future<T?> showQingyaDetailDrawer<T>(
  BuildContext context, {
  required Widget child,
  String title = '详情',
  double width = 800,
}) {
  final existing = QingyaDrawerStack.maybeOf(context);
  if (existing != null) {
    existing.push(title: title, child: child);
    return Future<T?>.value(null);
  }

  final disableAnim = QingyaMotion.isReduced(context);

  return showGeneralDialog<T>(
    context: context,
    useRootNavigator: true,
    barrierDismissible: true,
    barrierLabel: '关闭详情',
    barrierColor: Colors.black.withValues(alpha: 0.28),
    transitionDuration:
        disableAnim ? Duration.zero : QingyaMotion.standard,
    pageBuilder: (ctx, _, __) {
      final maxW = MediaQuery.sizeOf(ctx).width;
      final scaledWidth = maxW >= 2200
          ? math.max(width, math.min(width * 1.32, 1080.0))
          : (maxW >= 1760
              ? math.max(width, math.min(width * 1.18, 960.0))
              : width);
      final effectiveWidth = scaledWidth.clamp(420.0, maxW * 0.88).toDouble();
      return Align(
        alignment: Alignment.centerRight,
        child: _StackedDrawerHost(
          width: effectiveWidth,
          initialEntry: QingyaDrawerEntry(title: title, child: child),
          onClose: () => Navigator.of(ctx).pop(),
        ),
      );
    },
    transitionBuilder: (_, animation, __, dialogChild) {
      if (disableAnim) return dialogChild;
      final curved = CurvedAnimation(
        parent: animation,
        curve: Curves.easeOutCubic,
        reverseCurve: Curves.easeInCubic,
      );
      return SlideTransition(
        position: Tween<Offset>(
          begin: const Offset(1, 0),
          end: Offset.zero,
        ).animate(curved),
        child: dialogChild,
      );
    },
  );
}

class _StackedDrawerHost extends StatefulWidget {
  const _StackedDrawerHost({
    required this.width,
    required this.initialEntry,
    required this.onClose,
  });

  final double width;
  final QingyaDrawerEntry initialEntry;
  final VoidCallback onClose;

  @override
  State<_StackedDrawerHost> createState() => _StackedDrawerHostState();
}

class _StackedDrawerHostState extends State<_StackedDrawerHost> {
  late final List<QingyaDrawerEntry> _stack = [widget.initialEntry];
  bool _reversing = false;

  void _push({required String title, required Widget child}) {
    setState(() {
      _reversing = false;
      _stack.add(QingyaDrawerEntry(title: title, child: child));
    });
  }

  void _pop() {
    if (_stack.length <= 1) {
      widget.onClose();
      return;
    }
    setState(() {
      _reversing = true;
      _stack.removeLast();
    });
  }

  void _popToIndex(int index) {
    if (index < 0 || index >= _stack.length - 1) return;
    setState(() {
      _reversing = true;
      _stack.removeRange(index + 1, _stack.length);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final crumbs = [for (final e in _stack) e.title];

    return Material(
      color: Colors.transparent,
      elevation: 0,
      child: Container(
        width: widget.width,
        height: double.infinity,
        decoration: BoxDecoration(
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: c.isDark ? 0.55 : 0.14),
              blurRadius: 34,
              offset: const Offset(-8, 0),
            ),
          ],
        ),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: c.scaffold,
            border: Border(left: BorderSide(color: c.hairline)),
          ),
          child: RepaintBoundary(
            child: QingyaDrawerStack(
              depth: _stack.length,
              breadcrumbs: crumbs,
              push: _push,
              pop: _pop,
              popToIndex: _popToIndex,
              closeAll: widget.onClose,
              child: Column(
                children: [
                  if (_stack.length > 1)
                    Container(
                      height: 40,
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      decoration: BoxDecoration(
                        color: c.glassSubtle,
                        border: Border(bottom: BorderSide(color: c.hairline)),
                      ),
                      child: Row(
                        children: [
                          InkWell(
                            borderRadius:
                                BorderRadius.circular(QingyaRadius.xs),
                            onTap: _pop,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 5,
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.arrow_back_ios_new_rounded,
                                    size: 13,
                                    color: c.primary,
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    '返回',
                                    style: TextStyle(
                                      fontSize: 12,
                                      fontWeight: FontWeight.w600,
                                      color: c.primary,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              child: Row(
                                children: [
                                  for (var i = 0; i < _stack.length; i++) ...[
                                    if (i > 0)
                                      Padding(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 4,
                                        ),
                                        child: Icon(
                                          Icons.chevron_right_rounded,
                                          size: 14,
                                          color: c.textTertiary,
                                        ),
                                      ),
                                    InkWell(
                                      borderRadius: BorderRadius.circular(
                                        QingyaRadius.xs,
                                      ),
                                      onTap: i < _stack.length - 1
                                          ? () => _popToIndex(i)
                                          : null,
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 4,
                                          vertical: 3,
                                        ),
                                        child: Text(
                                          _stack[i].title,
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontWeight: i == _stack.length - 1
                                                ? FontWeight.w600
                                                : FontWeight.w500,
                                            color: i == _stack.length - 1
                                                ? c.textPrimary
                                                : c.textSecondary,
                                          ),
                                        ),
                                      ),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  Expanded(
                    child: QingyaSharedAxisSwitcher(
                      transitionType: SharedAxisTransitionType.horizontal,
                      reverse: _reversing,
                      duration: QingyaMotion.standard,
                      fillAvailableSpace: true,
                      child: KeyedSubtree(
                        key: ValueKey(
                          'drawer-layer-${_stack.length}-${_stack.last.title}',
                        ),
                        child: _stack.last.child,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
