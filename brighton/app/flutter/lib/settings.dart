import 'package:flutter/material.dart';

import 'chrome.dart';
import 'localization.dart';

const brightonSettingsToolbarHeight = 64.0;

AppBar brightonSettingsAppBar(BuildContext context, String title) => AppBar(
  title: FittedBox(
    fit: BoxFit.scaleDown,
    alignment: AlignmentDirectional.centerStart,
    child: Text(title, style: const TextStyle(fontSize: 30)),
  ),
  leading: const BackButton(
    style: ButtonStyle(iconSize: WidgetStatePropertyAll(30)),
  ),
  toolbarHeight: brightonSettingsToolbarHeight,
  backgroundColor: Theme.of(context).colorScheme.surfaceContainer,
  surfaceTintColor: Colors.transparent,
  scrolledUnderElevation: 0,
);

class BrightonSettingsGroup extends StatelessWidget {
  const BrightonSettingsGroup(this.title, this.icon, this.rows);
  final String title;
  final IconData icon;
  final List<Widget> rows;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
          child: Row(
            children: [
              DecoratedBox(
                decoration: BoxDecoration(
                  color: colors.secondaryContainer,
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(9),
                  child: Icon(
                    icon,
                    size: 20,
                    color: colors.onSecondaryContainer,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Semantics(
                  header: true,
                  child: Text(
                    title,
                    style: theme.textTheme.titleMedium?.copyWith(
                      color: colors.onSurface,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
        for (var index = 0; index < rows.length; index++)
          Padding(
            padding: EdgeInsets.only(top: index == 0 ? 0 : 3),
            child: Material(
              color: colors.surfaceContainerHigh,
              borderRadius: BorderRadius.vertical(
                top: Radius.circular(index == 0 ? 28 : 8),
                bottom: Radius.circular(index == rows.length - 1 ? 28 : 8),
              ),
              clipBehavior: Clip.antiAlias,
              child: ListTileTheme(
                data: ListTileThemeData(
                  contentPadding: const EdgeInsets.symmetric(horizontal: 18),
                  minTileHeight: 56,
                  minVerticalPadding: 10,
                  titleTextStyle: theme.textTheme.titleSmall,
                  subtitleTextStyle: theme.textTheme.bodyMedium?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                  iconColor: colors.primary,
                ),
                child: rows[index],
              ),
            ),
          ),
      ],
    );
  }
}

class BrightonSettingsList extends StatelessWidget {
  const BrightonSettingsList({required this.children, this.adaptive = false});
  final List<Widget> children;
  final bool adaptive;

  @override
  Widget build(BuildContext context) {
    final safe = MediaQuery.viewPaddingOf(context);
    return LayoutBuilder(
      builder: (context, bounds) {
        const gap = 20.0;
        final available = bounds.maxWidth - safe.horizontal;
        final wide = adaptive && available >= 840;
        final maxWidth = wide ? 1080.0 : 640.0;
        final inset = ((available - maxWidth) / 2).clamp(16.0, double.infinity);
        final width = (available - 2 * inset).clamp(0.0, double.infinity);
        return ScrollConfiguration(
          behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
          child: Scrollbar(
            child: ListView(
              primary: true,
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              padding: EdgeInsets.fromLTRB(
                safe.left + inset,
                gap,
                safe.right + inset,
                safe.bottom + gap,
              ),
              children: [
                Wrap(
                  spacing: gap,
                  runSpacing: 24,
                  children: [
                    for (final child in children)
                      SizedBox(
                        width: wide && child is BrightonSettingsGroup
                            ? (width - gap) / 2
                            : width,
                        child: child,
                      ),
                  ],
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

Future<int?> chooseBrightonSettingSize(
  BuildContext context, {
  required String title,
  required int initial,
  required int minimum,
  required int maximum,
  String suffix = '',
}) {
  FocusManager.instance.primaryFocus?.unfocus();
  var value = initial.clamp(minimum, maximum);
  return showBrightonDialog<int>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setDialogState) => AlertDialog(
        scrollable: true,
        title: Text(title),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '$value$suffix',
              style: Theme.of(context).textTheme.titleLarge,
            ),
            Slider(
              value: value.toDouble(),
              min: minimum.toDouble(),
              max: maximum.toDouble(),
              divisions: maximum - minimum,
              label: '$value$suffix',
              semanticFormatterCallback: (next) => '${next.round()}$suffix',
              onChanged: (next) => setDialogState(() => value = next.round()),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(context.strings.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, value),
            child: Text(context.strings.save),
          ),
        ],
      ),
    ),
  );
}
