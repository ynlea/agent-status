import 'package:flutter/material.dart';

/// 全局根级 SnackBar 通道，用于在切换页面或关闭抽屉后仍能提示后台同步失败与回滚结果。
final GlobalKey<ScaffoldMessengerState> rootScaffoldMessengerKey =
    GlobalKey<ScaffoldMessengerState>();

/// 通过根级 ScaffoldMessenger 弹出全局提示；在无 UI 挂接的单元测试中安全空操作。
void showGlobalNotice(
  String message, {
  bool isError = false,
  Duration duration = const Duration(seconds: 3),
}) {
  final text = message.trim();
  if (text.isEmpty) return;
  ScaffoldMessengerState? messenger;
  try {
    messenger = rootScaffoldMessengerKey.currentState;
  } catch (_) {
    // 无 WidgetsBinding 的纯单元测试环境直接静默跳过。
    return;
  }
  if (messenger == null) return;
  final context = messenger.context;
  final scheme = Theme.of(context).colorScheme;
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(
      SnackBar(
        duration: duration,
        behavior: SnackBarBehavior.floating,
        backgroundColor: isError ? scheme.errorContainer : null,
        content: Text(
          text,
          style: isError
              ? TextStyle(
                  color: scheme.onErrorContainer,
                  fontWeight: FontWeight.w500,
                )
              : null,
        ),
      ),
    );
}
