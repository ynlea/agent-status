import 'package:flutter/material.dart';

import '../../theme/qingya_theme.dart';

/// 响应式视口形态（按宽度断点自动适配，解耦平台判断）。
enum QingyaViewport {
  /// `< 720`：手机单列 + 底部 5 栏导航
  compact,

  /// `720 ~ 1079`：窄窗桌面 / 平板（64px 图标轨 + 双栏仪表盘）
  medium,

  /// `>= 1080`：标准桌面宽屏（可折叠侧栏 + 高密度数据表 + 右侧叠层详情抽屉）
  expanded,
}

QingyaViewport viewportOf(BuildContext context) {
  final width = MediaQuery.sizeOf(context).width;
  if (width >= 1080) return QingyaViewport.expanded;
  if (width >= 720) return QingyaViewport.medium;
  return QingyaViewport.compact;
}

bool isWideLayout(BuildContext context) =>
    MediaQuery.sizeOf(context).width >= 720;

/// 抽屉内部单层路由项。
class QingyaDrawerEntry {
  const QingyaDrawerEntry({
    required this.title,
    required this.child,
  });

  final String title;
  final Widget child;
}

/// 叠层右侧详情抽屉控制器：支持主会话 › 子代理、设备 › 会话等同抽屉内平滑下钻与面包屑返回，
/// 彻底避免多层黑遮罩叠加或丢失左侧列表滚动与筛选上下文。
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

/// 在宽屏下从右侧滑出叠层详情抽屉；如果当前已经身处抽屉内，则直接向现有抽屉栈推进一层。
Future<T?> showQingyaDetailDrawer<T>(
  BuildContext context, {
  required Widget child,
  String title = '详情',
  double width = 540,
}) {
  final existing = QingyaDrawerStack.maybeOf(context);
  if (existing != null) {
    existing.push(title: title, child: child);
    return Future<T?>.value(null);
  }

  return showGeneralDialog<T>(
    context: context,
    barrierDismissible: true,
    barrierLabel: '关闭详情',
    barrierColor: Colors.black.withValues(alpha: 0.36),
    transitionDuration: const Duration(milliseconds: 180),
    pageBuilder: (ctx, _, __) {
      final maxW = MediaQuery.sizeOf(ctx).width;
      final effectiveWidth = width.clamp(360.0, maxW * 0.92);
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

  void _push({required String title, required Widget child}) {
    setState(() {
      _stack.add(QingyaDrawerEntry(title: title, child: child));
    });
  }

  void _pop() {
    if (_stack.length <= 1) {
      widget.onClose();
      return;
    }
    setState(() => _stack.removeLast());
  }

  void _popToIndex(int index) {
    if (index < 0 || index >= _stack.length - 1) return;
    setState(() {
      _stack.removeRange(index + 1, _stack.length);
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final crumbs = [for (final e in _stack) e.title];

    return Material(
      color: c.scaffold,
      elevation: 0,
      child: Container(
        width: widget.width,
        height: double.infinity,
        decoration: BoxDecoration(
          color: c.scaffold,
          border: Border(left: BorderSide(color: c.border)),
          boxShadow: [
            BoxShadow(
              color: Colors.black.withValues(alpha: c.isDark ? 0.55 : 0.12),
              blurRadius: 28,
              offset: const Offset(-6, 0),
            ),
          ],
        ),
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
                  height: 36,
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  decoration: BoxDecoration(
                    color: c.surfaceSubtle,
                    border: Border(bottom: BorderSide(color: c.border)),
                  ),
                  child: Row(
                    children: [
                      InkWell(
                        borderRadius: BorderRadius.circular(6),
                        onTap: _pop,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 4,
                          ),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.arrow_back_rounded,
                                size: 14,
                                color: c.primary,
                              ),
                              const SizedBox(width: 4),
                              Text(
                                '返回',
                                style: TextStyle(
                                  fontSize: 11.5,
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
                                      size: 13,
                                      color: c.textTertiary,
                                    ),
                                  ),
                                InkWell(
                                  borderRadius: BorderRadius.circular(4),
                                  onTap: i < _stack.length - 1
                                      ? () => _popToIndex(i)
                                      : null,
                                  child: Padding(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 3,
                                      vertical: 2,
                                    ),
                                    child: Text(
                                      _stack[i].title,
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontWeight: i == _stack.length - 1
                                            ? FontWeight.w700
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
                child: AnimatedSwitcher(
                  duration: const Duration(milliseconds: 140),
                  child: KeyedSubtree(
                    key: ValueKey('drawer-layer-${_stack.length}-${_stack.last.title}'),
                    child: _stack.last.child,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
