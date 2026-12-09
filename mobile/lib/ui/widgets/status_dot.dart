import 'package:flutter/material.dart';

import '../../domain/models.dart';
import '../../theme/qingya_motion.dart';
import '../../theme/qingya_theme.dart';

class StatusDot extends StatelessWidget {
  const StatusDot({
    super.key,
    required this.state,
    this.size = 10,
    this.animate = true,
  });

  final SessionState state;
  final double size;
  final bool animate;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    final color = switch (state) {
      SessionState.confirm => c.confirm,
      SessionState.working => c.working,
      SessionState.done => c.done,
      SessionState.idle => c.idle,
    };
    final shouldBreathe = animate &&
        (state == SessionState.confirm || state == SessionState.working);
    return QingyaBreathingDot(
      color: color,
      size: size,
      breathing: shouldBreathe,
    );
  }
}

class OnlineDot extends StatelessWidget {
  const OnlineDot({super.key, required this.online, this.size = 10});

  final bool online;
  final double size;

  @override
  Widget build(BuildContext context) {
    final c = context.qingya;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: online ? c.online : c.offline,
        shape: BoxShape.circle,
      ),
    );
  }
}
