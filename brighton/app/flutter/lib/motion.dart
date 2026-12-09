import 'package:flutter/material.dart';

Route<T> brightonRoute<T>(String name, Widget page) => PageRouteBuilder<T>(
  settings: RouteSettings(name: name),
  transitionDuration: const Duration(milliseconds: 300),
  reverseTransitionDuration: const Duration(milliseconds: 200),
  pageBuilder: (_, _, _) => page,
  transitionsBuilder: (context, animation, _, child) {
    if (MediaQuery.disableAnimationsOf(context)) return child;
    final movement = animation.drive(
      CurveTween(curve: Curves.easeInOutCubicEmphasized),
    );
    return FadeTransition(
      opacity: animation.drive(CurveTween(curve: Curves.easeOut)),
      child: SlideTransition(
        position: movement.drive(
          Tween(begin: const Offset(0, .035), end: Offset.zero),
        ),
        child: child,
      ),
    );
  },
);

class BrightonMipsTransition extends StatelessWidget {
  const BrightonMipsTransition({
    super.key,
    required this.mips,
    required this.builder,
  });

  final double? mips;
  final Widget Function(double? value) builder;

  @override
  Widget build(BuildContext context) {
    final value = mips;
    if (value == null || !value.isFinite || value < 0) return builder(null);
    if (MediaQuery.disableAnimationsOf(context)) return builder(value);
    return TweenAnimationBuilder<double>(
      tween: Tween(end: value),
      duration: const Duration(milliseconds: 400),
      curve: const Cubic(0.05, 0.7, 0.1, 1),
      builder: (_, current, _) => builder(current),
    );
  }
}
