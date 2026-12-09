import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'about.dart';
import 'chrome.dart';
import 'desktop_frame.dart';
import 'desktop_guest.dart';
import 'desktop_performance.dart';
import 'desktop_preferences.dart';
import 'desktop_session.dart';
import 'desktop_swipe.dart';
import 'localization.dart';
import 'motion.dart';
import 'settings.dart';

class DesktopConsole extends StatefulWidget {
  const DesktopConsole({
    super.key,
    this.startOnLaunch = false,
    this.onThemeChanged,
    this.onMotionChanged,
    this.onLanguageChanged,
    this.preferencesFile,
    this.guestDataDirectory,
  });

  final bool startOnLaunch;
  final ValueChanged<bool>? onThemeChanged;
  final ValueChanged<bool>? onMotionChanged;
  final ValueChanged<String>? onLanguageChanged;
  final File? preferencesFile;
  final Directory? guestDataDirectory;

  @override
  State<DesktopConsole> createState() => _DesktopConsoleState();
}

class _DesktopConsoleState extends State<DesktopConsole> {
  late final AppLifecycleListener _lifecycle;
  final _runtime = TextEditingController(
    text:
        Platform.environment['BRIGHTON_RUNTIME_DIR'] ?? defaultDesktopRuntime(),
  );
  final _guest = TextEditingController(
    text: Platform.environment['BRIGHTON_GUEST_DIR'] ?? '',
  );
  final _logs = ValueNotifier('');
  final _panelScroll = ScrollController();
  final _preferences = ValueNotifier<DesktopPreferences>(desktopDefaults);
  late final _preferencesFile =
      widget.preferencesFile ?? desktopPreferencesFile();
  var _preferencesEdited = false;
  late final _dataDirectory = widget.guestDataDirectory ?? desktopGuestData();
  var _diskReady = false;
  Future<void> _preferenceWrites = Future.value();
  final _performance = ValueNotifier<List<DesktopPerformanceSample>>(const []);
  DesktopSession? _session;
  Future<void>? _starting;
  bool? _downloading;
  ui.Image? _frame;
  DesktopFrame? _pendingFrame;
  DesktopGuest get _selected => _preferences.value.profile;
  DesktopGuest? _activeGuest;
  var _decoding = false;
  var _logsOpen = false;
  var _stopping = false;
  var _run = 0;
  int? _pointer;
  late final _swipe = DesktopSwipe(_sendSwipe);
  Size? _swipeSize;
  int? _sshPort;

  @override
  void initState() {
    super.initState();
    _diskReady = _checkDisk();
    _lifecycle = AppLifecycleListener(
      onExitRequested: _exit,
      onResume: _refreshDisk,
    );
    unawaited(_loadPreferences());
    if (widget.startOnLaunch) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _begin();
      });
    }
  }

  bool _checkDisk() {
    final path = _guest.text.trim();
    return hasDesktopGuestFiles(
      path.isEmpty ? managedDesktopGuestPath(_selected, _dataDirectory) : path,
    );
  }

  void _refreshDisk() {
    final ready = _checkDisk();
    if (ready != _diskReady) setState(() => _diskReady = ready);
  }

  Future<void> _loadPreferences() async {
    try {
      final value = await readDesktopPreferences(_preferencesFile);
      if (!mounted || _preferencesEdited) return;
      _applyPreferences(value);
    } catch (error) {
      _log('$error\n');
    }
  }

  void _applyPreferences(DesktopPreferences value) {
    _preferences.value = value;
    widget.onThemeChanged?.call(value.light);
    widget.onMotionChanged?.call(value.reduceMotion);
    widget.onLanguageChanged?.call(value.language);
    setState(() => _diskReady = _checkDisk());
  }

  void _savePreferences(DesktopPreferences value) {
    _preferencesEdited = true;
    _applyPreferences(value);
    _preferenceWrites = _preferenceWrites.then((_) async {
      try {
        await writeDesktopPreferences(_preferencesFile, value);
      } catch (error) {
        _log('$error\n');
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(context.strings.preferencesSaveError)),
          );
        }
      }
    });
  }

  String _languageName(BuildContext context, String code) => switch (code) {
    'en' => 'English',
    'ru' => 'Русский',
    'zh' => '简体中文',
    _ => context.strings.systemLanguage,
  };

  Future<void> _selectLanguage(BuildContext context, String current) async {
    FocusManager.instance.primaryFocus?.unfocus();
    final language = await showBrightonDialog<String>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text(context.strings.appLanguage),
        children: [
          for (final code in ['', 'en', 'ru', 'zh'])
            ListTile(
              title: Text(_languageName(context, code)),
              selected: current == code,
              trailing: current == code
                  ? const Icon(Icons.check_rounded)
                  : null,
              onTap: () => Navigator.pop(context, code),
            ),
        ],
      ),
    );
    if (!mounted || language == null || language == current) return;
    final value = _preferences.value;
    _savePreferences((
      light: value.light,
      reduceMotion: value.reduceMotion,
      scale: value.scale,
      performance: value.performance,
      profile: value.profile,
      language: language,
    ));
  }

  Future<void> _showSettings() async {
    FocusManager.instance.primaryFocus?.unfocus();
    await Navigator.of(context).push(
      brightonRoute<void>(
        '/settings',
        ValueListenableBuilder(
          valueListenable: _preferences,
          builder: (context, value, _) {
            final strings = context.strings;
            return Scaffold(
              appBar: brightonSettingsAppBar(context, strings.settings),
              body: BrightonBackdrop(
                child: BrightonSettingsList(
                  adaptive: true,
                  children: [
                    BrightonSettingsGroup(
                      strings.deviceAndDisk,
                      Icons.storage_rounded,
                      [
                        Padding(
                          padding: const EdgeInsets.all(16),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              ..._pathFields(
                                strings,
                                enabled:
                                    _session == null &&
                                    _starting == null &&
                                    !_stopping,
                              ),
                              const SizedBox(height: 12),
                              ListenableBuilder(
                                listenable: _guest,
                                builder: (context, _) => _guestPicker(
                                  strings,
                                  enabled:
                                      _guest.text.trim().isEmpty &&
                                      _session == null &&
                                      _starting == null &&
                                      !_stopping,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                    BrightonSettingsGroup(
                      strings.display,
                      Icons.palette_outlined,
                      [
                        SwitchListTile(
                          secondary: const Icon(Icons.light_mode_outlined),
                          title: Text(strings.lightTheme),
                          value: value.light,
                          onChanged: (light) => _savePreferences((
                            light: light,
                            reduceMotion: value.reduceMotion,
                            scale: value.scale,
                            performance: value.performance,
                            profile: value.profile,
                            language: value.language,
                          )),
                        ),
                        SwitchListTile(
                          secondary: const Icon(
                            Icons.motion_photos_off_outlined,
                          ),
                          title: Text(strings.reduceMotion),
                          subtitle: Text(strings.reduceMotionHint),
                          value: value.reduceMotion,
                          onChanged: (reduceMotion) => _savePreferences((
                            light: value.light,
                            reduceMotion: reduceMotion,
                            scale: value.scale,
                            performance: value.performance,
                            profile: value.profile,
                            language: value.language,
                          )),
                        ),
                        ListTile(
                          leading: const Icon(Icons.language_rounded),
                          title: Text(strings.appLanguage),
                          subtitle: Text(
                            _languageName(context, value.language),
                          ),
                          trailing: const Icon(Icons.chevron_right_rounded),
                          onTap: () => _selectLanguage(context, value.language),
                        ),
                        ListTile(
                          leading: const Icon(Icons.zoom_out_map_rounded),
                          title: Text(strings.frameScale),
                          subtitle: Text('${value.scale}%'),
                          trailing: const Icon(Icons.chevron_right_rounded),
                          onTap: () async {
                            final scale = await chooseBrightonSettingSize(
                              context,
                              title: strings.frameScale,
                              initial: value.scale,
                              minimum: 60,
                              maximum: 100,
                              suffix: '%',
                            );
                            if (!mounted || scale == null) return;
                            final current = _preferences.value;
                            _savePreferences((
                              light: current.light,
                              reduceMotion: current.reduceMotion,
                              scale: scale,
                              performance: current.performance,
                              profile: current.profile,
                              language: current.language,
                            ));
                          },
                        ),
                      ],
                    ),
                    BrightonSettingsGroup(
                      strings.diagnostics,
                      Icons.monitor_heart_outlined,
                      [
                        SwitchListTile(
                          secondary: const Icon(Icons.show_chart_rounded),
                          title: Text(strings.showPerformance),
                          value: value.performance,
                          onChanged: (performance) => _savePreferences((
                            light: value.light,
                            reduceMotion: value.reduceMotion,
                            scale: value.scale,
                            performance: performance,
                            profile: value.profile,
                            language: value.language,
                          )),
                        ),
                        ListTile(
                          leading: const Icon(Icons.receipt_long_outlined),
                          title: Text(strings.journal),
                          onTap: _showLogs,
                        ),
                      ],
                    ),
                    brightonAboutGroup(context),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
    if (mounted) setState(() => _diskReady = _checkDisk());
  }

  void _log(String line) {
    if (!mounted) return;
    final output = _logs.value + line;
    _logs.value = output.length > 65536
        ? output.substring(output.length - 65536)
        : output;
  }

  void _begin() {
    final guest = _guest.text.trim();
    final runtime = _runtime.text.trim();
    if (runtime.isEmpty || _starting != null || _session != null) return;
    setState(() {
      _logs.value = '';
      _performance.value = const [];
      _starting = _start(runtime, guest, _selected);
    });
  }

  Future<void> _start(
    String runtime,
    String guest,
    DesktopGuest selected,
  ) async {
    final run = ++_run;
    try {
      final path = guest.isEmpty
          ? await prepareDesktopGuest(
              profile: selected,
              dataDirectory: _dataDirectory,
              runtime: runtime,
              log: _log,
              onPreparation: (downloading) {
                if (mounted) setState(() => _downloading = downloading);
              },
            )
          : guest;
      final profile = guest.isEmpty
          ? selected
          : await DesktopGuest.fromTree(File('$path/tree.bin'));
      if (!mounted) return;
      setState(() {
        _activeGuest = profile;
        _downloading = null;
      });
      final session = await DesktopSession.start(
        runtime,
        path,
        profile,
        DesktopFrames(
          onEndpoint: (port) {
            if (mounted && _run == run) setState(() => _sshPort = port);
          },
          onFrame: (frame) {
            if (!mounted || _run != run) return;
            _pendingFrame = frame;
            _decode();
          },
        ),
        (sample) {
          if (!mounted || _run != run) return;
          final history = _performance.value;
          _performance.value = [
            ...history.skip(
              history.length == desktopPerformanceHistory ? 1 : 0,
            ),
            sample,
          ];
        },
        _log,
      );
      if (!mounted) {
        await session.stop();
        return;
      }
      setState(() => _session = session);
      unawaited(_watch(session));
    } catch (error) {
      _log('$error\n');
      if (mounted) _showLogs();
    } finally {
      if (mounted) {
        setState(() {
          _starting = null;
          _diskReady = _checkDisk();
          _downloading = null;
          if (_session == null) _activeGuest = null;
        });
      }
    }
  }

  Future<void> _watch(DesktopSession session) async {
    var failed = false;
    try {
      final code = await session.done;
      failed = code != 0;
      if (failed) _log('brighton-desktop: $code\n');
    } catch (error) {
      failed = true;
      _log('$error\n');
    }
    if (!mounted) return;
    _finishSwipe();
    setState(() {
      ++_run;
      _session = null;
      _activeGuest = null;
      _stopping = false;
      _sshPort = null;
      _pointer = null;
      _pendingFrame = null;
      _frame?.dispose();
      _frame = null;
    });
    if (failed) _showLogs();
  }

  Future<int> _stop(DesktopSession session) {
    _finishSwipe();
    setState(() => _stopping = true);
    return session.stop();
  }

  Future<ui.AppExitResponse> _exit() async {
    await _preferenceWrites;
    await _starting;
    final session = _session;
    if (session == null || !mounted) return ui.AppExitResponse.exit;
    try {
      if (await _stop(session) == 0) return ui.AppExitResponse.exit;
    } catch (error) {
      _log('$error\n');
    }
    return ui.AppExitResponse.cancel;
  }

  void _decode() {
    final frame = _pendingFrame;
    if (_decoding || frame == null) return;
    _pendingFrame = null;
    _decoding = true;
    final run = _run;
    ui.decodeImageFromPixels(
      frame.pixels,
      frame.width,
      frame.height,
      ui.PixelFormat.rgba8888,
      (image) {
        _decoding = false;
        if (mounted && _run == run) {
          setState(() {
            _frame?.dispose();
            _frame = image;
          });
        } else {
          image.dispose();
        }
        if (mounted) _decode();
      },
    );
  }

  void _key(int kind) {
    _session?.input(kind, 1, 0);
    _session?.input(kind, 0, 0);
  }

  void _touch(PointerEvent event, int kind, Size size) {
    if (_stopping || _session == null || _frame == null) return;
    if (kind == 0) {
      if (_pointer != null || event.buttons != 1) return;
      _finishSwipe();
      _pointer = event.pointer;
    }
    if (event.pointer != _pointer) return;
    _sendTouch(kind, event.localPosition, size);
    if (kind == 2) _pointer = null;
  }

  void _sendTouch(int kind, Offset point, Size size) {
    final profile = _activeGuest;
    if (profile == null) return;
    final x = (point.dx * profile.width / size.width).floor().clamp(
      0,
      profile.width - 1,
    );
    final y = (point.dy * profile.height / size.height).floor().clamp(
      0,
      profile.height - 1,
    );
    _session?.input(kind, x, y);
  }

  bool get _canSwipe =>
      !_stopping && _session != null && _frame != null && _pointer == null;

  void _sendSwipe(int kind, Offset point) {
    final size = _swipeSize;
    if (size != null) _sendTouch(kind, point, size);
  }

  void _finishSwipe() {
    _swipe.finish();
    _swipeSize = null;
  }

  void _scrollSwipe(Offset origin, Offset delta, Size size) {
    if (!_canSwipe || size.isEmpty) return;
    if (_swipeSize != size) _finishSwipe();
    _swipeSize = size;
    _swipe.add(origin, delta, size);
  }

  Future<void> _showLogs() async {
    if (_logsOpen) return;
    _logsOpen = true;
    await showBrightonDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.strings.journal),
        content: SizedBox(
          width: 640,
          child: ValueListenableBuilder(
            valueListenable: _logs,
            builder: (context, log, _) => SingleChildScrollView(
              child: SelectableText(
                log.isEmpty ? context.strings.journalEmpty : log,
              ),
            ),
          ),
        ),
      ),
    );
    _logsOpen = false;
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _finishSwipe();
    final session = _session;
    if (session != null) {
      unawaited(
        session.stop().then<void>(
          (_) {},
          onError: (Object error) {
            debugPrint('$error');
          },
        ),
      );
    }
    _frame?.dispose();
    _logs.dispose();
    _panelScroll.dispose();
    _performance.dispose();
    _preferences.dispose();
    _runtime.dispose();
    _guest.dispose();
    super.dispose();
  }

  Widget _screen(BrightonStrings strings) {
    final frame = _frame;
    final profile = _activeGuest ?? _selected;
    final screen = Semantics(
      label: strings.iosScreen,
      container: true,
      explicitChildNodes: true,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final size = constraints.biggest;
          return Listener(
            onPointerDown: (event) => _touch(event, 0, size),
            onPointerMove: (event) => _touch(event, 1, size),
            onPointerUp: (event) => _touch(event, 2, size),
            onPointerCancel: (event) => _touch(event, 2, size),
            onPointerSignal: (event) {
              if (event is PointerScrollEvent && _canSwipe) {
                GestureBinding.instance.pointerSignalResolver.register(event, (
                  _,
                ) {
                  _scrollSwipe(event.localPosition, -event.scrollDelta, size);
                });
              }
            },
            onPointerPanZoomUpdate: (event) =>
                _scrollSwipe(event.localPosition, event.localPanDelta, size),
            child: ColoredBox(
              color: Colors.black,
              child: frame != null
                  ? RawImage(image: frame, fit: BoxFit.fill)
                  : const SizedBox.expand(),
            ),
          );
        },
      ),
    );
    return FractionallySizedBox(
      widthFactor: _preferences.value.scale / 100,
      heightFactor: _preferences.value.scale / 100,
      child: DesktopDeviceFrame(
        profile: profile,
        landscape: frame != null && frame.width > frame.height,
        onButton: _session != null && !_stopping
            ? (kind, pressed) => _session?.input(kind, pressed ? 1 : 0, 0)
            : null,
        screen: screen,
      ),
    );
  }

  Future<void> _window(String operation) async {
    try {
      await const MethodChannel(
        'dev.brighton.app/window',
      ).invokeMethod<void>(operation);
    } catch (error) {
      _log('$error\n');
    }
  }

  List<Widget> _pathFields(
    BrightonStrings strings, {
    required bool enabled,
  }) => [
    TextField(
      controller: _runtime,
      enabled: enabled,
      autocorrect: false,
      textInputAction: TextInputAction.next,
      decoration: InputDecoration(labelText: strings.desktopRuntimeDirectory),
    ),
    const SizedBox(height: 12),
    TextField(
      controller: _guest,
      enabled: enabled,
      autocorrect: false,
      textInputAction: TextInputAction.done,
      decoration: InputDecoration(
        labelText: strings.desktopGuestDirectory,
        helperText: 'kernel.macho, tree.bin, disk.hfs',
        helperMaxLines: 2,
      ),
    ),
  ];

  Widget _guestPicker(BrightonStrings strings, {required bool enabled}) {
    return DropdownButtonFormField<DesktopGuest>(
      key: ValueKey(_selected),
      initialValue: _selected,
      isExpanded: true,
      borderRadius: BorderRadius.circular(20),
      dropdownColor: Theme.of(context).colorScheme.surfaceContainerHigh,
      decoration: InputDecoration(labelText: strings.guestSystems),
      items: [
        for (final profile in DesktopGuest.values)
          DropdownMenuItem(
            value: profile,
            child: Text('${profile.release} · ${profile.build}'),
          ),
      ],
      onChanged: enabled
          ? (profile) {
              if (profile == null) return;
              final current = _preferences.value;
              _savePreferences((
                light: current.light,
                reduceMotion: current.reduceMotion,
                scale: current.scale,
                performance: current.performance,
                profile: profile,
                language: current.language,
              ));
            }
          : null,
    );
  }

  Widget _panel(BrightonStrings strings, {required bool horizontal}) {
    final running = _session != null;
    final busy = _starting != null || _stopping;
    final port = _sshPort;
    return Scrollbar(
      controller: _panelScroll,
      child: SingleChildScrollView(
        controller: _panelScroll,
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (horizontal) ...[
              const Align(
                alignment: AlignmentDirectional.centerStart,
                child: BrightonWordmark(height: 48),
              ),
              const SizedBox(height: 16),
            ],
            BrightonConsoleCard(
              padding: 20,
              details: [
                if (busy)
                  LinearProgressIndicator(
                    semanticsLabel: switch (_downloading) {
                      true => strings.downloadFirmware,
                      false => strings.prepareDisk,
                      null => strings.busy,
                    },
                  ),
                if (!running) ...[
                  if (!_diskReady || busy) ...[
                    if (busy) const SizedBox(height: 12),
                    BrightonConsoleHeading(
                      icon: Icons.system_update_alt_rounded,
                      title: strings.iosPreparation,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      switch (_downloading) {
                        true => strings.downloadFirmware,
                        false => strings.prepareDisk,
                        null =>
                          _guest.text.trim().isEmpty
                              ? strings.desktopManagedHint
                              : strings.desktopCustomHint,
                      },
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 16),
                  ],
                  if (_guest.text.trim().isEmpty)
                    _guestPicker(strings, enabled: !busy)
                  else
                    Text(
                      _guest.text.trim(),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  if (busy) ...[
                    const SizedBox(height: 8),
                    TextButton.icon(
                      onPressed: _showLogs,
                      icon: const Icon(Icons.receipt_long_outlined),
                      label: Text(strings.journal),
                    ),
                  ],
                ],
                if (running)
                  Wrap(
                    alignment: WrapAlignment.center,
                    children: [
                      IconButton(
                        tooltip: strings.homeButton,
                        onPressed: busy ? null : () => _key(3),
                        icon: const Icon(Icons.home_rounded),
                      ),
                      IconButton(
                        tooltip: strings.sleepButton,
                        onPressed: busy ? null : () => _key(4),
                        icon: const Icon(Icons.power_settings_new_rounded),
                      ),
                      if (_activeGuest != DesktopGuest.ios3) ...[
                        IconButton(
                          tooltip: strings.volumeUp,
                          onPressed: busy ? null : () => _key(5),
                          icon: const Icon(Icons.volume_up_rounded),
                        ),
                        IconButton(
                          tooltip: strings.volumeDown,
                          onPressed: busy ? null : () => _key(6),
                          icon: const Icon(Icons.volume_down_rounded),
                        ),
                      ],
                    ],
                  ),
                if (port != null)
                  SelectableText(
                    'SSH  127.0.0.1:$port',
                    textAlign: TextAlign.center,
                  ),
              ],
              action: running
                  ? FilledButton.tonalIcon(
                      label: Text(strings.stop),
                      icon: const Icon(Icons.stop_rounded),
                      onPressed: busy
                          ? null
                          : () async {
                              try {
                                await _stop(_session!);
                              } catch (_) {
                                // the session watcher reports the same failure
                              }
                            },
                    )
                  : ListenableBuilder(
                      listenable: Listenable.merge([_runtime, _guest]),
                      builder: (context, _) => FilledButton.icon(
                        onPressed: busy || _runtime.text.trim().isEmpty
                            ? null
                            : _begin,
                        icon: const Icon(Icons.play_arrow_rounded),
                        label: Text(strings.start),
                      ),
                    ),
            ),
            if (busy || running) ...[
              const SizedBox(height: 8),
              BrightonConsoleStatus(
                label: busy
                    ? strings.busy
                    : _frame != null
                    ? strings.iosRunning
                    : strings.connecting,
                error: false,
              ),
            ],
            if (running && _preferences.value.performance) ...[
              const SizedBox(height: 8),
              ValueListenableBuilder(
                valueListenable: _performance,
                builder: (context, samples, _) =>
                    DesktopPerformance(samples: samples),
              ),
            ],
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final strings = context.strings;
    final size = MediaQuery.sizeOf(context);
    final insets = MediaQuery.paddingOf(context);
    final horizontal =
        size.width - insets.horizontal >= 772 && size.width > size.height;
    final windowButtons = Platform.isLinux && size.width >= 460;
    final title = horizontal
        ? const SizedBox(width: double.infinity, height: 48)
        : const BrightonWordmark(height: 48);
    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: brightonAppBar(
        context,
        Platform.isLinux
            ? Listener(
                behavior: HitTestBehavior.opaque,
                onPointerDown: (event) {
                  if (event.buttons == 1) _window('move');
                },
                child: Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: title,
                ),
              )
            : title,
        blurBackdrop: false,
        actions: [
          IconButton(
            tooltip: strings.settings,
            onPressed: _showSettings,
            icon: const Icon(Icons.settings_outlined),
          ),
          BrightonConsoleMenu(
            onAbout: () => Navigator.of(
              context,
            ).push(brightonRoute<void>('/about', const BrightonAbout())),
            onJournal: _showLogs,
            extra: [
              if (Platform.isLinux && !windowButtons) ...[
                PopupMenuItem(
                  onTap: () => _window('minimize'),
                  child: Text(strings.desktopMinimize),
                ),
                PopupMenuItem(
                  onTap: () => _window('maximize'),
                  child: Text(strings.desktopMaximize),
                ),
                PopupMenuItem(
                  onTap: () => _window('close'),
                  child: Text(
                    MaterialLocalizations.of(context).closeButtonTooltip,
                  ),
                ),
              ],
            ],
          ),
          if (windowButtons) ...[
            IconButton(
              tooltip: strings.desktopMinimize,
              onPressed: () => _window('minimize'),
              icon: const Icon(Icons.remove_rounded),
            ),
            IconButton(
              tooltip: strings.desktopMaximize,
              onPressed: () => _window('maximize'),
              icon: const Icon(Icons.crop_square_rounded),
            ),
            IconButton(
              tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
              onPressed: () => _window('close'),
              icon: const Icon(Icons.close_rounded),
            ),
          ],
        ],
      ),
      body: BrightonBackdrop(
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 64, 16, 16),
            child: LayoutBuilder(
              builder: (context, bounds) {
                final screen = _screen(strings);
                final panel = _panel(strings, horizontal: horizontal);
                if (horizontal) {
                  return Center(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 1440),
                      child: Row(
                        children: [
                          Expanded(child: screen),
                          const SizedBox(width: 24),
                          SizedBox(width: 400, child: panel),
                        ],
                      ),
                    ),
                  );
                }
                return Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 480),
                    child: Column(
                      children: [
                        if (_session != null || bounds.maxHeight > 420)
                          Flexible(child: screen),
                        const SizedBox(height: 12),
                        Flexible(child: panel),
                      ],
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
