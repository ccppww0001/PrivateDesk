import 'package:flutter/material.dart';

/// 只保留当前页面，避免快速切换时旧页面继续接收输入或占用全局键。
class PanelEntrance extends StatelessWidget {
  const PanelEntrance(
      {super.key, required this.child, this.offset = const Offset(0, 8)});

  final Widget child;
  final Offset offset;

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.disableAnimationsOf(context)) return child;
    return TweenAnimationBuilder<double>(
      duration: const Duration(milliseconds: 170),
      curve: Curves.easeOutCubic,
      tween: Tween(begin: 0, end: 1),
      child: child,
      builder: (context, value, child) => Transform.translate(
        offset: offset * (1 - value),
        child: Opacity(opacity: value, child: child),
      ),
    );
  }
}
