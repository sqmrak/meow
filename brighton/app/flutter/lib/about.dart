import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'chrome.dart';
import 'localization.dart';
import 'motion.dart';
import 'settings.dart';

BrightonSettingsGroup brightonAboutGroup(
  BuildContext context, {
  MethodChannel? commands,
}) => BrightonSettingsGroup(context.strings.about, Icons.info_outline_rounded, [
  ListTile(
    leading: const Icon(Icons.info_outline_rounded),
    title: const Text('Brighton'),
    subtitle: Text(context.strings.aboutDescription),
    trailing: const Icon(Icons.chevron_right_rounded),
    onTap: () => Navigator.of(
      context,
    ).push(brightonRoute<void>('/about', BrightonAbout(commands: commands))),
  ),
]);

class BrightonAbout extends StatefulWidget {
  const BrightonAbout({super.key, this.commands});

  final MethodChannel? commands;

  @override
  State<BrightonAbout> createState() => _BrightonAboutState();
}

class _BrightonAboutState extends State<BrightonAbout> {
  late final _about = widget.commands?.invokeMapMethod<String, Object>('about');

  Future<void> _telegram() async {
    try {
      final commands = widget.commands;
      if (commands != null) {
        await commands.invokeMethod<void>('telegram');
        return;
      }
      await Clipboard.setData(
        const ClipboardData(text: 'https://t.me/sqmrakdev'),
      );
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(context.strings.linkCopied)));
    } on PlatformException {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(context.strings.telegramError)));
    }
  }

  Future<void> _github() async {
    const url = 'https://github.com/sqmrak';
    try {
      final commands = widget.commands;
      if (commands != null) {
        await commands.invokeMethod<void>('github');
        return;
      }
      final (program, arguments) = switch (Platform.operatingSystem) {
        'macos' => ('open', [url]),
        'windows' => ('rundll32.exe', ['url.dll,FileProtocolHandler', url]),
        _ => ('xdg-open', [url]),
      };
      final result = await Process.run(program, arguments);
      if (result.exitCode == 0) return;
    } on PlatformException {
      _githubError();
      return;
    } on ProcessException {
      _githubError();
      return;
    }
    _githubError();
  }

  void _githubError() {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(context.strings.githubError)));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final strings = context.strings;
    final hero = DecoratedBox(
      decoration: BoxDecoration(
        color: colors.primaryContainer,
        borderRadius: BorderRadius.circular(32),
      ),
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          children: [
            Image.asset(
              'assets/brand/brighton.png',
              width: 96,
              height: 96,
              excludeFromSemantics: true,
            ),
            const SizedBox(height: 12),
            Text(
              'Brighton',
              style: theme.textTheme.headlineLarge?.copyWith(
                color: colors.onPrimaryContainer,
              ),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 4),
            Text(
              strings.aboutDescription,
              style: theme.textTheme.bodyLarge?.copyWith(
                color: colors.onPrimaryContainer,
              ),
              textAlign: TextAlign.center,
            ),
            FutureBuilder<Map<String, Object>?>(
              future: _about,
              builder: (context, snapshot) {
                final version = snapshot.data?['name'] as String?;
                final build = snapshot.data?['build'] as int?;
                if (version == null || build == null) {
                  return const SizedBox.shrink();
                }
                return Padding(
                  padding: const EdgeInsets.only(top: 12),
                  child: Text(
                    '$version ($build)',
                    style: theme.textTheme.labelLarge?.copyWith(
                      color: colors.onPrimaryContainer,
                    ),
                  ),
                );
              },
            ),
          ],
        ),
      ),
    );
    final guest =
        BrightonSettingsGroup(strings.aboutGuest, Icons.memory_rounded, [
          ListTile(
            leading: const Icon(Icons.memory_rounded),
            title: Text(strings.guestArchitecture),
            subtitle: const Text('ARMv7'),
          ),
          ListTile(
            leading: const Icon(Icons.devices_rounded),
            title: Text(strings.guestSystems),
            subtitle: const Text('iPhone OS 3.1.1 · iOS 5.1.1 · iOS 6.1.6'),
          ),
        ]);
    final features =
        BrightonSettingsGroup(strings.aboutFeatures, Icons.tune_rounded, [
          ListTile(
            leading: const Icon(Icons.auto_awesome_motion_outlined),
            title: const Text('OpenGL ES'),
            subtitle: Text(strings.aboutGraphics),
          ),
          ListTile(
            leading: const Icon(Icons.terminal_rounded),
            title: const Text('SSH'),
            subtitle: Text(strings.aboutSsh),
          ),
          ListTile(
            leading: const Icon(Icons.speed_rounded),
            title: Text(strings.aboutCpu),
            subtitle: Text(strings.aboutTranslation),
          ),
          ListTile(
            leading: const Icon(Icons.storage_rounded),
            title: const Text('HFS+'),
            subtitle: Text(strings.aboutDisk),
          ),
        ]);
    final developer =
        BrightonSettingsGroup(strings.developer, Icons.person_outline, [
          ListTile(
            leading: const CircleAvatar(
              radius: 19,
              foregroundImage: ResizeImage(
                AssetImage('assets/brand/sqmrak.png'),
                width: 120,
              ),
            ),
            title: const Text('sqmrak'),
            subtitle: const Text('github.com/sqmrak'),
            trailing: const Icon(Icons.open_in_new),
            onTap: _github,
          ),
          ListTile(
            leading: const Icon(Icons.send_outlined),
            title: const Text('Telegram'),
            subtitle: const Text('t.me/sqmrakdev'),
            trailing: Icon(
              widget.commands == null ? Icons.copy_rounded : Icons.open_in_new,
            ),
            onTap: _telegram,
          ),
        ]);

    return Scaffold(
      appBar: brightonSettingsAppBar(context, strings.about),
      body: BrightonBackdrop(
        child: LayoutBuilder(
          builder: (context, bounds) {
            final wide = bounds.maxWidth >= 860;
            final inset = ((bounds.maxWidth - (wide ? 1080 : 640)) / 2).clamp(
              16.0,
              double.infinity,
            );
            final bottom = MediaQuery.viewPaddingOf(context).bottom;
            return Scrollbar(
              child: ListView(
                primary: true,
                padding: EdgeInsets.fromLTRB(
                  inset,
                  wide ? 32 : 16,
                  inset,
                  bottom > 24 ? bottom : 24,
                ),
                children: [
                  if (wide)
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Expanded(
                          flex: 5,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              hero,
                              const SizedBox(height: 24),
                              developer,
                            ],
                          ),
                        ),
                        const SizedBox(width: 24),
                        Expanded(
                          flex: 6,
                          child: Column(
                            children: [
                              guest,
                              const SizedBox(height: 24),
                              features,
                            ],
                          ),
                        ),
                      ],
                    )
                  else ...[
                    hero,
                    const SizedBox(height: 24),
                    guest,
                    const SizedBox(height: 24),
                    features,
                    const SizedBox(height: 24),
                    developer,
                  ],
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}
