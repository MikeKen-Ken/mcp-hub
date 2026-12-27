import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Central motion values so transitions stay consistent and honor accessibility.
abstract final class AppMotion {
  static const Duration fast = Duration(milliseconds: 160);
  static const Duration standard = Duration(milliseconds: 240);
  static const Curve emphasized = Curves.easeOutCubic;

  static Duration durationOf(BuildContext context, Duration duration) {
    return MediaQuery.disableAnimationsOf(context) ? Duration.zero : duration;
  }
}

Future<T?> pushAppPage<T>(BuildContext context, Widget page) {
  final duration = AppMotion.durationOf(context, AppMotion.standard);
  return Navigator.of(context).push<T>(
    PageRouteBuilder<T>(
      pageBuilder: (routeContext, animation, secondaryAnimation) =>
          CallbackShortcuts(
            bindings: <ShortcutActivator, VoidCallback>{
              const SingleActivator(LogicalKeyboardKey.escape): () {
                Navigator.maybePop(routeContext);
              },
            },
            child: Focus(
              autofocus: true,
              skipTraversal: true,
              child: page,
            ),
          ),
      transitionDuration: duration,
      reverseTransitionDuration: duration,
      transitionsBuilder: (context, animation, secondaryAnimation, child) {
        final curved = CurvedAnimation(
          parent: animation,
          curve: AppMotion.emphasized,
          reverseCurve: Curves.easeInCubic,
        );
        return FadeTransition(
          opacity: curved,
          child: SlideTransition(
            position: Tween<Offset>(
              begin: const Offset(0.025, 0),
              end: Offset.zero,
            ).animate(curved),
            child: child,
          ),
        );
      },
    ),
  );
}
