import 'dart:ui';

import 'package:flutter/material.dart';

import 'localization.dart';

AppBar brightonAppBar(
  BuildContext context,
  Widget title, {
  List<Widget>? actions,
  Widget? leading,
  double toolbarHeight = kToolbarHeight,
  bool blurBackdrop = true,
}) => AppBar(
  toolbarHeight: toolbarHeight,
  title: title,
  leading: leading,
  actions: actions,
  backgroundColor: Colors.transparent,
  forceMaterialTransparency: !blurBackdrop,
  surfaceTintColor: Colors.transparent,
  scrolledUnderElevation: 0,
  flexibleSpace: blurBackdrop
      ? const BrightonGlass(radius: BorderRadius.zero, child: SizedBox.expand())
      : null,
);

class BrightonBackdrop extends StatelessWidget {
  const BrightonBackdrop({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: RadialGradient(
          center: const Alignment(-.8, -.9),
          radius: 1.15,
          colors: [colors.primaryContainer, colors.surface],
        ),
      ),
      child: child,
    );
  }
}

class BrightonGlass extends StatelessWidget {
  const BrightonGlass({
    super.key,
    this.radius = const BorderRadius.all(Radius.circular(28)),
    this.blurBackdrop = true,
    this.child,
  });

  final BorderRadius radius;
  final bool blurBackdrop;
  final Widget? child;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final surface = DecoratedBox(
      decoration: BoxDecoration(
        color: colors.surfaceContainerHigh.withValues(alpha: .78),
        borderRadius: radius,
        border: Border.all(color: colors.outlineVariant.withValues(alpha: .48)),
      ),
      child: child,
    );
    return ClipRRect(
      borderRadius: radius,
      child: blurBackdrop
          ? BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 22, sigmaY: 22),
              child: surface,
            )
          : surface,
    );
  }
}

class BrightonWordmark extends StatelessWidget {
  const BrightonWordmark({super.key, required this.height});

  final double height;

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final credit = dark ? const Color(0xffd0d0d0) : const Color(0xff383838);
    return SizedBox(
      height: height,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        alignment: AlignmentDirectional.centerStart,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ShaderMask(
              blendMode: BlendMode.srcIn,
              shaderCallback: (bounds) => LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: dark
                    ? const [Color(0xffffc27a), Color(0xffff8a1f)]
                    : const [Color(0xfff08a24), Color(0xffc85f00)],
              ).createShader(bounds),
              child: Text(
                'brighton',
                style: TextStyle(
                  height: 1.2,
                  fontSize: 34,
                  letterSpacing: -.68,
                  fontVariations: const [FontVariation.weight(500)],
                ),
              ),
            ),
            Text(
              'by sqmrak :3',
              style: TextStyle(
                height: 1.15,
                color: credit.withValues(alpha: .78),
                fontSize: 13,
                fontVariations: const [FontVariation.weight(600)],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

Future<T?> showBrightonDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
}) => Navigator.of(
  context,
  rootNavigator: true,
).push(brightonDialogRoute<T>(context: context, builder: builder));

DialogRoute<T> brightonDialogRoute<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool barrierDismissible = true,
  bool blurBackdrop = true,
}) {
  final navigator = Navigator.of(context, rootNavigator: true);
  return _BrightonDialogRoute<T>(
    context: context,
    builder: builder,
    barrierDismissible: barrierDismissible,
    themes: InheritedTheme.capture(from: context, to: navigator.context),
    barrierColor: Colors.black.withValues(alpha: .42),
    blurBackdrop: blurBackdrop && !MediaQuery.disableAnimationsOf(context),
    animationStyle: MediaQuery.disableAnimationsOf(context)
        ? AnimationStyle.noAnimation
        : const AnimationStyle(
            duration: Duration(milliseconds: 260),
            reverseDuration: Duration(milliseconds: 160),
            curve: Curves.easeOutCubic,
          ),
  );
}

class _BrightonDialogRoute<T> extends DialogRoute<T> {
  _BrightonDialogRoute({
    required super.context,
    required super.builder,
    required super.barrierDismissible,
    required super.themes,
    required super.barrierColor,
    required super.animationStyle,
    required this.blurBackdrop,
  });

  final bool blurBackdrop;

  @override
  Widget buildModalBarrier() {
    final barrier = super.buildModalBarrier();
    final progress = animation;
    if (!blurBackdrop || progress == null) return barrier;
    return AnimatedBuilder(
      animation: progress,
      child: barrier,
      builder: (_, child) {
        final sigma = 10 * Curves.easeOutCubic.transform(progress.value);
        return sigma <= 0
            ? child!
            : BackdropFilter(
                filter: ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
                child: child,
              );
      },
    );
  }
}

class BrightonLoading extends StatelessWidget {
  const BrightonLoading({super.key, required this.label});

  final String label;

  @override
  Widget build(BuildContext context) => CircularProgressIndicator(
    value: MediaQuery.disableAnimationsOf(context) ? 0 : null,
    semanticsLabel: label,
    strokeWidth: 5,
    constraints: const BoxConstraints.tightFor(width: 44, height: 44),
  );
}

class BrightonConsoleStatus extends StatelessWidget {
  const BrightonConsoleStatus({
    super.key,
    required this.label,
    this.detail,
    required this.error,
  });

  final String? label;
  final String? detail;
  final bool error;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Semantics(
      liveRegion: true,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: colors.surfaceContainerHigh,
          border: Border.all(color: colors.outlineVariant),
          borderRadius: BorderRadius.circular(20),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (label case final text?)
                Text(
                  text,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: colors.onSurface,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              if (detail case final text?)
                Tooltip(
                  message: text,
                  child: Text(
                    text,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: error ? colors.error : colors.onSurfaceVariant,
                      fontSize: 12,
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

class BrightonConsoleCard extends StatelessWidget {
  const BrightonConsoleCard({
    super.key,
    required this.padding,
    required this.details,
    this.action,
  });

  final double padding;
  final List<Widget> details;
  final Widget? action;

  @override
  Widget build(BuildContext context) => BrightonGlass(
    blurBackdrop: false,
    child: Padding(
      padding: EdgeInsets.all(padding),
      child: LayoutBuilder(
        builder: (context, bounds) {
          final content = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: details,
          );
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (details.isNotEmpty)
                if (bounds.hasBoundedHeight)
                  Flexible(
                    child: Scrollbar(
                      child: SingleChildScrollView(
                        primary: true,
                        child: content,
                      ),
                    ),
                  )
                else
                  content,
              if (action != null) ...[
                if (details.isNotEmpty) const SizedBox(height: 12),
                action!,
              ],
            ],
          );
        },
      ),
    ),
  );
}

class BrightonConsoleHeading extends StatelessWidget {
  const BrightonConsoleHeading({
    super.key,
    required this.icon,
    required this.title,
  });

  final IconData icon;
  final String title;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Row(
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            color: colors.primaryContainer,
            borderRadius: BorderRadius.circular(18),
          ),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Icon(icon, color: colors.onPrimaryContainer),
          ),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: Semantics(
            header: true,
            child: Text(title, style: theme.textTheme.titleLarge),
          ),
        ),
      ],
    );
  }
}

class BrightonConsoleInfo extends StatelessWidget {
  const BrightonConsoleInfo({
    super.key,
    required this.icon,
    required this.title,
    this.detail,
  });

  final IconData icon;
  final String title;
  final String? detail;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: colors.secondaryContainer,
        borderRadius: BorderRadius.circular(18),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          children: [
            Icon(icon, color: colors.onSecondaryContainer),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: theme.textTheme.titleSmall?.copyWith(
                      color: colors.onSecondaryContainer,
                    ),
                  ),
                  if (detail case final text?)
                    Text(
                      text,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colors.onSecondaryContainer,
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class BrightonConsoleMenu extends StatelessWidget {
  const BrightonConsoleMenu({
    super.key,
    required this.onAbout,
    required this.onJournal,
    this.extra = const [],
  });

  final VoidCallback onAbout;
  final VoidCallback? onJournal;
  final List<PopupMenuEntry<String>> extra;

  @override
  Widget build(BuildContext context) => PopupMenuButton<String>(
    tooltip: context.strings.more,
    position: PopupMenuPosition.under,
    requestFocus: true,
    popUpAnimationStyle: MediaQuery.disableAnimationsOf(context)
        ? AnimationStyle.noAnimation
        : null,
    onSelected: (name) {
      if (name == 'about') onAbout();
      if (name == 'journal') onJournal?.call();
    },
    itemBuilder: (_) => [
      PopupMenuItem(
        value: 'about',
        child: _menuLabel(Icons.info_outline_rounded, context.strings.about),
      ),
      PopupMenuItem(
        value: 'journal',
        enabled: onJournal != null,
        child: _menuLabel(Icons.receipt_long_outlined, context.strings.journal),
      ),
      if (extra.isNotEmpty) const PopupMenuDivider(),
      ...extra,
    ],
  );
}

Widget _menuLabel(IconData icon, String label) => Row(
  children: [
    Icon(icon, size: 20),
    const SizedBox(width: 12),
    Expanded(child: Text(label)),
  ],
);
