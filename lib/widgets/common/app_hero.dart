import 'package:flutter/material.dart';

class AppHero extends StatelessWidget {
  final String? tag;
  final bool enabled;
  final Widget child;

  const AppHero({
    super.key,
    required this.tag,
    this.enabled = true,
    required this.child,
  });

  @override
  Widget build(BuildContext context) {
    if (tag == null || !enabled) {
      return child;
    }
    return Hero(
      tag: tag!,
      createRectTween: (begin, end) => RectTween(begin: begin, end: end),
      flightShuttleBuilder: (
        BuildContext flightContext,
        Animation<double> animation,
        HeroFlightDirection flightDirection,
        BuildContext fromHeroContext,
        BuildContext toHeroContext,
      ) {
        final toHero = toHeroContext.widget as Hero;
        return FadeTransition(
          opacity: CurvedAnimation(
            parent: animation,
            curve: Curves.easeOut,
          ),
          child: toHero.child,
        );
      },
      child: child,
    );
  }
}
