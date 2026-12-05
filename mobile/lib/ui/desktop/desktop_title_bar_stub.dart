import 'package:flutter/material.dart';

/// Web / 非 IO 平台无自定义桌面标题栏。
class DesktopTitleBar extends StatelessWidget {
  const DesktopTitleBar({super.key});

  static const double height = 34;

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
