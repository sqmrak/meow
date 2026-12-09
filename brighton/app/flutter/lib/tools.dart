import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'about.dart';
import 'chrome.dart';
import 'localization.dart';
import 'motion.dart';
import 'profiles.dart';
import 'settings.dart';
import 'terminal.dart';

const _capacities = [1, 2, 4, 8, 16];
List<(String, String, String)> _addons(BrightonStrings strings) => [
  ('Cydia', strings.cydiaDescription, 'cydia'),
  (strings.rootCertificates, strings.rootCertificatesDescription, 'security'),
  (strings.internetAndTime, strings.internetAndTimeDescription, 'language'),
  (strings.fastBoot, strings.fastBootDescription, 'schedule'),
  (strings.iosLists, strings.iosListsDescription, 'tune'),
];
const _profileIcons = ['ios6', 'ios5', 'iphone-os3'];

class BrightonTools extends StatefulWidget {
  const BrightonTools({
    super.key,
    required this.commands,
    required this.events,
  });

  final MethodChannel commands;
  final Stream<dynamic> events;

  @override
  State<BrightonTools> createState() => _BrightonToolsState();
}

class _BrightonToolsState extends State<BrightonTools> {
  late final StreamSubscription<dynamic> _subscription;
  Map<String, Object?>? _settings;
  String? _error;
  (Object?, Object?, Object?, Object?)? _runtime;
  int _request = 0;

  @override
  void initState() {
    super.initState();
    _subscription = widget.events.listen((event) {
      final status = event as Map<Object?, Object?>;
      final runtime = (
        status['busy'],
        status['hasSession'],
        status['message'],
        status['profile'],
      );
      if (_runtime == runtime) return;
      _runtime = runtime;
      unawaited(_reload());
    }, onError: (Object _) {});
    unawaited(_reload());
  }

  @override
  void dispose() {
    unawaited(_subscription.cancel());
    super.dispose();
  }

  Future<void> _reload() async {
    final request = ++_request;
    try {
      final settings = await widget.commands.invokeMapMethod<String, Object?>(
        'settings',
      );
      if (mounted && request == _request) {
        setState(() {
          _settings = settings;
          _error = null;
        });
      }
    } on PlatformException catch (error) {
      if (mounted && request == _request) {
        setState(
          () => _error = error.message ?? context.strings.settingsReadError,
        );
      }
    }
  }

  Future<void> _run(String command, [Object? value]) async {
    try {
      await widget.commands.invokeMethod<void>(command, value);
      await _reload();
    } on PlatformException catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(error.message ?? context.strings.operationError),
        ),
      );
    }
  }

  Future<void> _confirm(String title, String detail, VoidCallback run) async {
    final confirmed = await showBrightonDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Text(title),
        content: Text(detail),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(context.strings.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(context.strings.confirm),
          ),
        ],
      ),
    );
    if (mounted && confirmed == true) run();
  }

  Future<void> _chooseDiskSize() async {
    final value = await showBrightonDialog<int>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text(context.strings.diskSize),
        children: [
          for (final size in _capacities)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, size),
              child: Text(context.strings.gibibytes(size)),
            ),
        ],
      ),
    );
    if (!mounted || value == null) return;
    await _confirm(
      context.strings.resizeDisk,
      context.strings.newDiskSize(value),
      () => _run('resizeDisk', value),
    );
  }

  Future<void> _preparation(Map<String, Object?> settings) async {
    final selected = await chooseBrightonPreparation(context, settings);
    if (!mounted || selected == null) return;
    final replace = (_settings?['files'] as int? ?? 0) != 0;
    final options = <String, Object>{...selected, 'replace': replace};
    if (replace) {
      await _confirm(
        context.strings.prepareIosAgain,
        context.strings.replaceInstallation,
        () => _run('prepareOptions', options),
      );
    } else {
      await _run('prepareOptions', options);
    }
  }

  Future<void> _profiles(Map<String, Object?> settings) async {
    final firmwares = (settings['profiles'] as List<Object?>? ?? const [])
        .cast<Map<Object?, Object?>>();
    await Navigator.of(context).push(
      brightonRoute<void>(
        '/profiles',
        BrightonProfiles(
          commands: widget.commands,
          firmwares: firmwares,
          guest: settings['guest'] as int? ?? 0,
          capacity: settings['capacity'] as int? ?? 2,
          capacities: _capacities,
          events: widget.events,
          initialStatus: settings,
          onDocument: (kind) => _run('document', kind),
          onApps: _apps,
        ),
      ),
    );
    if (mounted) await _reload();
  }

  void _preference(String key, bool value) {
    final arguments = {'key': key, 'value': value};
    if (key == 'ssh_lan' && value) {
      _confirm(
        context.strings.enableLanSsh,
        context.strings.enableLanSshHint,
        () => _run('preference', arguments),
      );
    } else {
      _run('preference', arguments);
    }
  }

  Widget _toggle(
    String key,
    String title, {
    String? subtitle,
    IconData? icon,
    bool enabled = true,
  }) {
    return SwitchListTile(
      secondary: icon == null ? null : Icon(icon),
      title: Text(title),
      subtitle: subtitle == null ? null : Text(subtitle),
      value: _settings![key] == true,
      onChanged: enabled ? (value) => _preference(key, value) : null,
    );
  }

  Future<void> _displaySize(
    String key,
    String title,
    int minimum,
    int maximum,
  ) async {
    final defaultValue = key == 'deviceScale' ? 100 : 14;
    final selected = await chooseBrightonSettingSize(
      context,
      title: title,
      initial: _settings?[key] as int? ?? defaultValue,
      minimum: minimum,
      maximum: maximum,
      suffix: key == 'deviceScale' ? '%' : '',
    );
    if (mounted && selected != null) {
      await _run('preference', {'key': key, 'value': selected});
    }
  }

  Widget _row(
    IconData icon,
    String title,
    VoidCallback? action, {
    String? subtitle,
  }) {
    return ListTile(
      leading: Icon(icon),
      title: Text(title),
      subtitle: subtitle == null ? null : Text(subtitle),
      trailing: const Icon(Icons.chevron_right_rounded),
      enabled: action != null,
      onTap: action,
    );
  }

  Future<void> _editSshPort(String initial) async {
    String value = initial;
    final text = await showBrightonDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Text(context.strings.sshPort),
        content: TextFormField(
          initialValue: initial,
          autofocus: true,
          autocorrect: false,
          keyboardType: TextInputType.number,
          textInputAction: TextInputAction.done,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          maxLength: 5,
          onChanged: (text) => value = text,
          onFieldSubmitted: (text) => Navigator.pop(context, text),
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
    );
    if (!mounted || text == null) return;
    final port = int.tryParse(text);
    if (port == null || port < 1 || port > 65535) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(context.strings.invalidSshPort)));
      return;
    }
    await _run('preference', {'key': 'ssh_port', 'value': port});
  }

  @override
  Widget build(BuildContext context) {
    final settings = _settings;
    final idle = settings?['busy'] == false && settings?['hasSession'] == false;
    final complete = settings?['files'] == 7;
    final diskSize = settings?['diskSize'] as int? ?? 0;
    final profileName = settings?['profileName'] as String? ?? '';
    final previous = settings?['previousSize'] as int? ?? 0;
    return Scaffold(
      appBar: brightonSettingsAppBar(context, context.strings.settings),
      body: BrightonBackdrop(
        child: _error != null
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(_error!, textAlign: TextAlign.center),
                      const SizedBox(height: 12),
                      FilledButton.tonalIcon(
                        onPressed: _reload,
                        icon: const Icon(Icons.refresh_rounded),
                        label: Text(context.strings.retry),
                      ),
                    ],
                  ),
                ),
              )
            : settings == null
            ? Center(
                child: BrightonLoading(label: context.strings.loadingSettings),
              )
            : BrightonSettingsList(
                adaptive: true,
                children: [
                  BrightonSettingsGroup(
                    context.strings.deviceAndDisk,
                    Icons.storage_rounded,
                    [
                      _row(
                        Icons.download_outlined,
                        context.strings.prepareIos,
                        idle ? () => _preparation(settings) : null,
                        subtitle: context.strings.preparationOptions,
                      ),
                      _row(
                        Icons.devices_rounded,
                        context.strings.deviceProfiles,
                        () => _profiles(settings),
                        subtitle: profileName.isEmpty
                            ? context.strings.defaultProfile
                            : profileName,
                      ),
                      _row(
                        Icons.storage_outlined,
                        context.strings.currentDiskSize,
                        idle && complete ? _chooseDiskSize : null,
                        subtitle: diskSize > 0
                            ? brightonDiskSize(context, diskSize)
                            : context.strings.diskNotPrepared,
                      ),
                      _row(
                        Icons.folder_open_outlined,
                        context.strings.importDevice,
                        idle
                            ? () => _pickImport(settings['files'] as int)
                            : null,
                      ),
                      if (previous > 0) ...[
                        _row(
                          Icons.swap_horiz_rounded,
                          context.strings.restorePreviousDisk,
                          idle
                              ? () => _confirm(
                                  context.strings.swapDisks,
                                  context.strings.preserveBothDisks,
                                  () => _run('swapDisk'),
                                )
                              : null,
                        ),
                        _row(
                          Icons.delete_outline,
                          context.strings.deletePreviousDisk,
                          idle
                              ? () => _confirm(
                                  context.strings.confirmDeletePreviousDisk,
                                  context.strings.permanentDeletion,
                                  () => _run('deletePrevious'),
                                )
                              : null,
                        ),
                      ],
                      if (diskSize > 0)
                        _row(
                          Icons.delete_outline,
                          context.strings.deleteCurrentDisk,
                          idle
                              ? () => _confirm(
                                  context.strings.confirmDeleteCurrentDisk,
                                  context.strings.permanentDeletion,
                                  () => _run('deleteDisk'),
                                )
                              : null,
                        ),
                    ],
                  ),
                  BrightonSettingsGroup(
                    context.strings.terminalAndSsh,
                    Icons.terminal_rounded,
                    [
                      _row(
                        Icons.terminal_rounded,
                        context.strings.iosTerminal,
                        settings['terminal'] == true
                            ? () => Navigator.of(context).push(
                                brightonRoute<void>(
                                  '/terminal',
                                  BrightonTerminal(
                                    commands: widget.commands,
                                    fontSize:
                                        (settings['terminalFont'] as int? ?? 14)
                                            .toDouble(),
                                  ),
                                ),
                              )
                            : null,
                      ),
                      _row(
                        Icons.text_fields_rounded,
                        context.strings.terminalFont,
                        () => _displaySize(
                          'terminalFont',
                          context.strings.terminalFont,
                          10,
                          24,
                        ),
                        subtitle: context.strings.points(
                          settings['terminalFont'] as int? ?? 14,
                        ),
                      ),
                      _toggle(
                        'ssh_enabled',
                        context.strings.sshAccess,
                        subtitle: context.strings.applyNextStart,
                      ),
                      _row(
                        Icons.link_rounded,
                        context.strings.sshPort,
                        settings['ssh_enabled'] == true
                            ? () => _editSshPort('${settings['ssh_port']}')
                            : null,
                        subtitle: '${settings['ssh_port']}',
                      ),
                      _toggle(
                        'ssh_lan',
                        context.strings.lanAccess,
                        enabled: settings['ssh_enabled'] == true,
                        subtitle: context.strings.lanAccessHint,
                      ),
                    ],
                  ),
                  BrightonSettingsGroup(
                    context.strings.display,
                    Icons.palette_outlined,
                    [
                      _toggle(
                        'light',
                        context.strings.lightTheme,
                        icon: Icons.light_mode_outlined,
                      ),
                      _row(
                        Icons.zoom_out_map_rounded,
                        context.strings.frameScale,
                        () => _displaySize(
                          'deviceScale',
                          context.strings.frameScale,
                          60,
                          100,
                        ),
                        subtitle: "${settings['deviceScale']} %",
                      ),
                      if (settings['supportsFullscreen'] != false)
                        _toggle(
                          'fullscreen',
                          context.strings.fullscreenOnStart,
                          icon: Icons.fullscreen_rounded,
                        ),
                      _toggle(
                        'reduceMotion',
                        context.strings.reduceMotion,
                        subtitle: context.strings.reduceMotionHint,
                        icon: Icons.motion_photos_off_outlined,
                      ),
                    ],
                  ),
                  BrightonSettingsGroup(
                    context.strings.diagnostics,
                    Icons.monitor_heart_outlined,
                    [
                      _toggle(
                        'diagnostics',
                        context.strings.collectReport,
                        subtitle: context.strings.reportSavedOnStop,
                      ),
                    ],
                  ),
                  brightonAboutGroup(context, commands: widget.commands),
                  if (settings['message'] case final String message
                      when message != context.strings.deviceStarted &&
                          message != context.strings.deviceRunning &&
                          message != context.strings.iosRunning)
                    Padding(
                      padding: const EdgeInsets.all(12),
                      child: Text(message),
                    ),
                ],
              ),
      ),
    );
  }

  Future<void> _pickImport(int files) async {
    final kind = await showBrightonDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text(context.strings.deviceFiles),
        children: [
          for (final (kind, label) in [
            ('kernel', context.strings.machKernel),
            ('tree', context.strings.deviceTree),
            ('disk', context.strings.diskImage),
            ('archive', context.strings.deviceArchive),
          ])
            SimpleDialogOption(
              onPressed: () => Navigator.pop(context, kind),
              child: Text(label),
            ),
        ],
      ),
    );
    if (!mounted || kind == null) return;
    if (files != 0) {
      await _confirm(
        context.strings.replaceDeviceFiles,
        context.strings.importDeviceHint,
        () => _run('document', kind),
      );
    } else {
      await _run('document', kind);
    }
  }

  Future<void> _apps() async {
    try {
      final apps = await widget.commands
          .invokeListMethod<Map<Object?, Object?>>('diskReport');
      if (!mounted) return;
      await showBrightonDialog<void>(
        context: context,
        builder: (dialogContext) {
          final strings = dialogContext.strings;
          final colors = Theme.of(dialogContext).colorScheme;
          final installed = apps ?? const <Map<Object?, Object?>>[];
          return AlertDialog(
            title: Row(
              children: [
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: colors.primaryContainer,
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(10),
                    child: Icon(
                      Icons.apps_rounded,
                      color: colors.onPrimaryContainer,
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(child: Text(strings.installedApps)),
                IconButton(
                  tooltip: MaterialLocalizations.of(
                    dialogContext,
                  ).closeButtonTooltip,
                  onPressed: () => Navigator.pop(dialogContext),
                  icon: const Icon(Icons.close_rounded),
                ),
              ],
            ),
            contentPadding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
            content: SizedBox(
              width: 400,
              child: installed.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.all(16),
                      child: Text(strings.noApps, textAlign: TextAlign.center),
                    )
                  : ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight:
                            MediaQuery.sizeOf(dialogContext).height * .55,
                      ),
                      child: Scrollbar(
                        child: ListView.separated(
                          primary: true,
                          shrinkWrap: true,
                          itemCount: installed.length,
                          separatorBuilder: (_, _) => const SizedBox(height: 6),
                          itemBuilder: (_, index) {
                            final app = installed[index];
                            return _InstalledAppTile(
                              app: app,
                              onRemove:
                                  app['protected'] == true ||
                                      app['canRemove'] == false
                                  ? null
                                  : () => _confirm(
                                      strings.confirmDeleteApp(
                                        app['name'] as String,
                                      ),
                                      strings.deleteAppHint,
                                      () async {
                                        await _run('removeApp', app['folder']);
                                        if (dialogContext.mounted) {
                                          Navigator.pop(dialogContext);
                                        }
                                      },
                                    ),
                            );
                          },
                        ),
                      ),
                    ),
            ),
          );
        },
      );
    } on PlatformException catch (error) {
      if (mounted)
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(error.message ?? context.strings.diskUnavailable),
          ),
        );
    }
  }
}

class _InstalledAppTile extends StatelessWidget {
  const _InstalledAppTile({required this.app, required this.onRemove});

  final Map<Object?, Object?> app;
  final VoidCallback? onRemove;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final name = app['name'] as String;
    final icon = app['icon'] as Uint8List?;
    final subtitle = [
      app['id'],
      app['version'],
    ].whereType<String>().where((value) => value.isNotEmpty).join(' · ');
    final placeholder = ColoredBox(
      color: colors.secondaryContainer,
      child: Icon(Icons.apps_rounded, color: colors.onSecondaryContainer),
    );
    return Card(
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      child: ListTile(
        contentPadding: const EdgeInsetsDirectional.fromSTEB(16, 8, 8, 8),
        leading: ClipRRect(
          borderRadius: BorderRadius.circular(11),
          child: SizedBox.square(
            dimension: 48,
            child: icon == null
                ? placeholder
                : Image.memory(
                    icon,
                    fit: BoxFit.contain,
                    excludeFromSemantics: true,
                    errorBuilder: (_, _, _) => placeholder,
                  ),
          ),
        ),
        title: Text(name, style: theme.textTheme.titleSmall),
        subtitle: subtitle.isEmpty ? null : Text(subtitle),
        trailing: onRemove == null
            ? null
            : IconButton(
                tooltip: context.strings.confirmDeleteApp(name),
                icon: const Icon(Icons.delete_outline),
                onPressed: onRemove,
              ),
      ),
    );
  }
}

Future<Map<String, Object>?> chooseBrightonPreparation(
  BuildContext context,
  Map<String, Object?> settings,
) {
  final profiles = (settings['profiles'] as List<Object?>)
      .cast<Map<Object?, Object?>>();
  return Navigator.of(context).push<Map<String, Object>>(
    brightonRoute(
      '/prepare',
      _Preparation(
        profiles: profiles,
        guest: settings['guest'] as int,
        capacity: settings['capacity'] as int,
        flags: settings['flags'] as int,
      ),
    ),
  );
}

class _Preparation extends StatefulWidget {
  const _Preparation({
    required this.profiles,
    required this.guest,
    required this.capacity,
    required this.flags,
  });
  final List<Map<Object?, Object?>> profiles;
  final int guest;
  final int capacity;
  final int flags;

  @override
  State<_Preparation> createState() => _PreparationState();
}

class _PreparationState extends State<_Preparation> {
  late int _guest = widget.guest.clamp(0, widget.profiles.length - 1);
  late int _capacity = _capacities.contains(widget.capacity)
      ? widget.capacity
      : 2;
  late int _options =
      widget.flags & ((1 << _addons(context.strings).length) - 1);

  Future<void> _editAddons() async {
    final selection = await showBrightonDialog<int>(
      context: context,
      builder: (context) => _PreparationAddons(options: _options),
    );
    if (!mounted || selection == null) return;
    setState(() => _options = selection);
  }

  Widget? _profileDetails(Map<Object?, Object?> profile) {
    final parts = [
      if (profile['device'] case final String device) device,
      if (profile['build'] case final String build) build,
    ];
    return parts.isEmpty ? null : Text(parts.join(' · '));
  }

  @override
  Widget build(BuildContext context) {
    final count = _addons(
      context.strings,
    ).indexed.where((entry) => _options & (1 << entry.$1) != 0).length;
    return Scaffold(
      appBar: brightonSettingsAppBar(context, context.strings.iosPreparation),
      bottomNavigationBar: SafeArea(
        top: false,
        minimum: const EdgeInsets.fromLTRB(16, 8, 16, 12),
        child: Center(
          heightFactor: 1,
          child: FilledButton.icon(
            onPressed: () => Navigator.pop<Map<String, Object>>(context, {
              'guest': _guest,
              'capacity': _capacity,
              'flags': _options,
            }),
            icon: const Icon(Icons.download_rounded),
            label: Text(context.strings.prepareIos),
          ),
        ),
      ),
      body: BrightonSettingsList(
        children: [
          RadioGroup<int>(
            groupValue: _guest,
            onChanged: (value) => setState(() => _guest = value!),
            child: BrightonSettingsGroup(
              context.strings.device,
              Icons.smartphone_rounded,
              [
                for (var index = 0; index < widget.profiles.length; index++)
                  RadioListTile<int>(
                    title: Text(widget.profiles[index]['label'] as String),
                    secondary: Image.asset(
                      'assets/preparation/${_profileIcons[index]}.png',
                      width: 42,
                      height: 42,
                      fit: BoxFit.contain,
                      cacheWidth: 168,
                      excludeFromSemantics: true,
                    ),
                    subtitle: _profileDetails(widget.profiles[index]),
                    value: index,
                  ),
                ListTile(
                  title: Text(context.strings.diskSize),
                  trailing: DropdownButton<int>(
                    borderRadius: BorderRadius.circular(20),
                    dropdownColor: Theme.of(
                      context,
                    ).colorScheme.surfaceContainerHigh,
                    value: _capacity,
                    items: [
                      for (final size in _capacities)
                        DropdownMenuItem(
                          value: size,
                          child: Text(context.strings.gibibytes(size)),
                        ),
                    ],
                    onChanged: (value) => setState(() => _capacity = value!),
                  ),
                ),
              ],
            ),
          ),
          ListTile(
            leading: const Icon(Icons.extension_outlined),
            title: Text(context.strings.addonsAndPatches),
            subtitle: Text(context.strings.addonsEnabled(count)),
            trailing: const Icon(Icons.chevron_right_rounded),
            onTap: _editAddons,
          ),
        ],
      ),
    );
  }
}

class _PreparationAddons extends StatefulWidget {
  const _PreparationAddons({required this.options});

  final int options;

  @override
  State<_PreparationAddons> createState() => _PreparationAddonsState();
}

class _PreparationAddonsState extends State<_PreparationAddons> {
  late int _options = widget.options;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return AlertDialog(
      scrollable: true,
      title: Text(context.strings.addonsAndPatches),
      contentPadding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final (index, (title, description, asset)) in _addons(
            context.strings,
          ).indexed)
            SwitchListTile(
              secondary: Image.asset(
                'assets/preparation/$asset.png',
                width: 24,
                height: 24,
                color: colors.primary,
                excludeFromSemantics: true,
              ),
              title: Text(title),
              subtitle: Text(description),
              value: _options & (1 << index) != 0,
              onChanged: (_) => setState(() => _options ^= 1 << index),
            ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(context.strings.cancel),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, _options),
          child: Text(context.strings.save),
        ),
      ],
    );
  }
}
