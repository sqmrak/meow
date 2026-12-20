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
import 'journal.dart';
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

  /// the folder of the running (or last run) guest: its disk.hfs is where dropped apps go
  String? _activePath;
  static const _dropChannel = MethodChannel('dev.brighton.app/drop');
  var _installing = false;
  Completer<(int, String)>? _installAnswer;

  /// installs one file in the running ios through brighton_keys: the runtime reads the file and sends it, the
  /// helper runs brighton_ctl. Null when the session ended first
  Future<(int, String)?> _installLive(DesktopSession session, String path) async {
    final answer = Completer<(int, String)>();
    _installAnswer = answer;
    for (final rune in path.runes) {
      session.input(_installCharacterEvent, rune & 0xffff, rune >> 16);
    }
    session.input(_installEvent, 0, 0);
    // the app goes over the emulated network and is unpacked in the ios: a large one takes minutes
    return answer.future.timeout(const Duration(minutes: 10), onTimeout: () => (1, 'no answer from the ios'));
  }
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
  final _display = DesktopDisplay();
  ui.Image? get _frame => _display.value;
  DesktopFrame? _pendingFrame;
  DesktopGuest get _selected => _preferences.value.profile;
  DesktopGuest? _activeGuest;
  var _decoding = false;
  // frames that arrived, were shown, and the time spent turning them into images, logged every 5 s
  var _framesReceived = 0;
  var _framesShown = 0;
  var _decodeMicros = 0;
  final _frameClock = Stopwatch();
  final _decodeClock = Stopwatch();
  var _logsOpen = false;
  var _stopping = false;
  var _run = 0;
  int? _pointer;
  late final _swipe = DesktopSwipe(_sendSwipe);
  Size? _swipeSize;
  final _sshPort = ValueNotifier<int?>(null);
  bool _guestView = false;

  bool _compact = false;

  @override
  void initState() {
    super.initState();
    _diskReady = _checkDisk();
    _lifecycle = AppLifecycleListener(
      onExitRequested: _exit,
      onResume: _refreshDisk,
    );
    unawaited(_loadPreferences());
    if (Platform.isWindows) _dropChannel.setMethodCallHandler(_dropped);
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
    final navigator = Navigator.of(context, rootNavigator: true);
    final dialog = brightonDialogRoute<String>(
      context: context,
      blurBackdrop: false,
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
    final language = await navigator.push(dialog);
    if (language == null || language == current) return;
    await dialog.completed;
    if (!mounted) return;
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

  bool get _canSelectGuest =>
      _guest.text.trim().isEmpty &&
      _session == null &&
      _starting == null &&
      !_stopping;

  void _selectGuest(DesktopGuest profile) {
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

  Future<void> _showProfiles() async {
    FocusManager.instance.primaryFocus?.unfocus();
    if (!_canSelectGuest) return;
    final selected = await showBrightonDialog<DesktopGuest>(
      context: context,
      builder: (context) => SimpleDialog(
        title: Text(context.strings.deviceProfiles),
        children: [
          for (final profile in DesktopGuest.values)
            ListTile(
              selected: profile == _selected,
              leading: Icon(
                profile == _selected
                    ? Icons.radio_button_checked
                    : Icons.radio_button_unchecked,
              ),
              title: Text('${profile.release} · ${profile.build}'),
              subtitle: Text(
                hasDesktopGuestFiles(
                      managedDesktopGuestPath(profile, _dataDirectory),
                    )
                    ? context.strings.diskReadyToStart
                    : context.strings.diskNotPrepared,
              ),
              onTap: () => Navigator.pop(context, profile),
            ),
        ],
      ),
    );
    if (mounted &&
        _canSelectGuest &&
        selected != null &&
        selected != _selected) {
      _selectGuest(selected);
    }
  }

  String _sshAddress(int port) => '127.0.0.1:$port';

  void _copySsh(BuildContext context, int port) => unawaited(
    copyBrightonText(
      context,
      _sshAddress(port),
      confirmation: context.strings.linkCopied,
    ),
  );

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
                        ListenableBuilder(
                          listenable: _guest,
                          builder: (context, _) => ListTile(
                            leading: const Icon(Icons.devices_rounded),
                            title: Text(strings.deviceProfiles),
                            subtitle: Text(
                              _guest.text.trim().isEmpty
                                  ? '${value.profile.release} · ${value.profile.build}'
                                  : strings.desktopGuestDirectory,
                            ),
                            trailing: const Icon(Icons.chevron_right_rounded),
                            onTap: _canSelectGuest ? _showProfiles : null,
                          ),
                        ),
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
                      strings.terminalAndSsh,
                      Icons.terminal_rounded,
                      [
                        ValueListenableBuilder(
                          valueListenable: _sshPort,
                          builder: (context, port, _) => ListTile(
                            leading: const Icon(Icons.link_rounded),
                            title: Text(strings.copySshAddress),
                            subtitle: Text(
                              port == null
                                  ? strings.terminalUnavailable
                                  : _sshAddress(port),
                            ),
                            trailing: const Icon(Icons.copy_rounded),
                            onTap: port == null
                                ? null
                                : () => _copySsh(context, port),
                          ),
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
      _activePath = path;
      final profile = guest.isEmpty
          ? selected
          : await DesktopGuest.fromTree(
              File('$path/tree.bin'),
              preferred: selected,
            );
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
            if (mounted && _run == run) setState(() => _sshPort.value = port);
          },
          onClipboard: (text) {
            if (mounted && _run == run) _clipboardFromIOS(text);
          },
          onInstall: (status, message) {
            final waiting = _installAnswer;
            _installAnswer = null;
            if (waiting != null && !waiting.isCompleted) waiting.complete((status, message));
          },
          onFrame: (frame) {
            if (!mounted || _run != run) return;
            _pendingFrame = frame;
            _framesReceived++;
            if (!_frameClock.isRunning) _frameClock.start();
            if (_frameClock.elapsedMilliseconds >= 5000) {
              _log('[brighton] display: $_framesReceived frames received, $_framesShown shown, '
                  'decode ${_decodeMicros ~/ 1000} ms of ${_frameClock.elapsedMilliseconds}\n');
              _framesReceived = _framesShown = _decodeMicros = 0;
              _frameClock.reset();
            }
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
      _sshPort.value = null;
      _guestView = false;
      _pointer = null;
      _pendingFrame = null;
      _display.present(null);
    });
    if (_compact) unawaited(_setCompact(false));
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
    _decodeClock
      ..reset()
      ..start();
    final run = _run;
    ui.decodeImageFromPixels(
      frame.pixels,
      frame.width,
      frame.height,
      ui.PixelFormat.rgba8888,
      (image) {
        _decoding = false;
        _decodeMicros += _decodeClock.elapsedMicroseconds;
        _framesShown++;
        if (mounted && _run == run) {
          if (_display.present(image)) {
            setState(() {});
            if (_compact) unawaited(_sizeWindow(true));
          }
        } else {
          image.dispose();
        }
        if (mounted) _decode();
      },
    );
  }

  /// the ios screen takes the PC keyboard once it was clicked: what is typed goes to the focused ios text field
  final _screenFocus = FocusNode(debugLabel: 'ios screen');

  String _say(String russian, String english) =>
      Localizations.localeOf(context).languageCode == 'en' ? english : russian;

  void _notify(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  /// .ipa files dropped on the window are installed with BrightonDiskTool, which edits the disk of a stopped ios:
  /// a running one is stopped for it and started again
  Future<void> _dropped(MethodCall call) async {
    if (call.method != 'drop' || !mounted || _installing) return;
    final ipas = [
      for (final path in (call.arguments as List).cast<String>())
        if (path.toLowerCase().endsWith('.ipa')) path,
    ];
    if (ipas.isEmpty) {
      _notify(_say('Перетащите файл .ipa, чтобы установить приложение', 'Drop an .ipa file to install the app'));
      return;
    }
    final runtime = _runtime.text.trim();
    final guest = _guest.text.trim();
    final path = _session != null && _activePath != null
        ? _activePath!
        : guest.isEmpty
        ? managedDesktopGuestPath(_selected, _dataDirectory) ?? ''
        : guest;
    final disk = File('$path/disk.hfs');
    final tool = File('$runtime/BrightonDiskTool$desktopExecutableSuffix');
    if (!disk.existsSync() || !tool.existsSync()) {
      _notify(_say('Нет диска iOS или BrightonDiskTool', 'No iOS disk or BrightonDiskTool'));
      return;
    }
    final names = ipas.map((ipa) => ipa.split(RegExp(r'[\\/]')).last).join(', ');
    final session = _session;
    if (session != null) {
      // first in the running ios, as an ipa installer does it; the helper missing, by restarting the ios
      setState(() => _installing = true);
      final left = <String>[];
      final failed = <String>[];
      try {
        for (final ipa in ipas) {
          final name = ipa.split(RegExp(r'[\\/]')).last;
          _notify(_say('Устанавливаю $name…', 'Installing $name…'));
          final result = await _installLive(session, ipa);
          if (result == null || !mounted || _session != session) return;
          _log('[brighton] install $name: ${result.$1} ${result.$2}\n');
          if (result.$1 == 0x30) {
            _notify(_say('Установлено: $name', 'Installed: $name'));
          } else if (result.$1 == 0x32) {
            left.add(ipa);
          } else {
            failed.add('$name (${result.$2})');
          }
        }
      } finally {
        if (mounted) setState(() => _installing = false);
      }
      if (failed.isNotEmpty) {
        _notify(_say('Не удалось: ${failed.join(', ')}', 'Failed: ${failed.join(', ')}'));
      }
      if (left.isEmpty || !mounted) return;
      ipas
        ..clear()
        ..addAll(left);
    }
    if (session != null) {
      final go = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(_say('Установить $names?', 'Install $names?')),
          content: Text(_say(
            'iOS перезапустится: приложение ставится на диск выключенной системы.',
            'iOS will restart: apps are installed on the disk of a stopped system.',
          )),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: Text(_say('Отмена', 'Cancel'))),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: Text(_say('Установить', 'Install'))),
          ],
        ),
      );
      if (go != true || !mounted || _session != session) return;
    }
    setState(() => _installing = true);
    try {
      if (session != null) {
        await _stop(session);
        while (mounted && _session != null) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
      }
      _notify(_say('Устанавливаю $names…', 'Installing $names…'));
      final result = await Process.run(tool.path, ['install', disk.path, ...ipas], workingDirectory: runtime);
      _log('${result.stdout}${result.stderr}');
      if (result.exitCode == 0) {
        _notify(_say('Установлено: $names', 'Installed: $names'));
      } else {
        _notify(_say('Не удалось установить $names (подробности в логах)', 'Could not install $names (see the logs)'));
      }
    } catch (error) {
      _log('$error\n');
      _notify(_say('Не удалось установить $names', 'Could not install $names'));
    } finally {
      if (mounted) setState(() => _installing = false);
    }
    if (mounted && session != null) _begin();
  }

  /// keys that type nothing, as the function key characters iOS knows them by (U+F700...)
  static final _functionKeys = <LogicalKeyboardKey, int>{
    LogicalKeyboardKey.arrowUp: 0xF700,
    LogicalKeyboardKey.arrowDown: 0xF701,
    LogicalKeyboardKey.arrowLeft: 0xF702,
    LogicalKeyboardKey.arrowRight: 0xF703,
    LogicalKeyboardKey.home: 0xF729,
    LogicalKeyboardKey.end: 0xF72B,
    LogicalKeyboardKey.pageUp: 0xF72C,
    LogicalKeyboardKey.pageDown: 0xF72D,
    LogicalKeyboardKey.delete: 0xF728,
    LogicalKeyboardKey.backspace: 8,
    LogicalKeyboardKey.enter: 10,
    LogicalKeyboardKey.numpadEnter: 10,
    LogicalKeyboardKey.tab: 9,
  };

  KeyEventResult _keyboard(FocusNode node, KeyEvent event) {
    if ((_compact || _guestView) && event.logicalKey == LogicalKeyboardKey.escape) {
      return KeyEventResult.ignored;
    }
    final session = _session;
    if (session == null || _stopping || event is KeyUpEvent) return KeyEventResult.ignored;
    final keyboard = HardwareKeyboard.instance;
    final shift = keyboard.isShiftPressed ? 1 : 0;
    if (keyboard.isControlPressed && !keyboard.isAltPressed) {
      if (event.physicalKey == PhysicalKeyboardKey.keyV) {
        if (event is KeyDownEvent) unawaited(_pasteFromPC(session));
        return KeyEventResult.handled;
      }
      // Ctrl with an arrow moves by words, as Option does on an iOS keyboard. iOS 6 takes no copy, cut or
      // select all from a keyboard (its UIKit only knows keys that move or delete): what is copied with the
      // iOS menu reaches the PC clipboard by itself. Other shortcuts stay with the app
      final function = _functionKeys[event.logicalKey];
      if (function != null && function >= 0xF700 && function <= 0xF703) {
        session.input(_textEvent, function, 4 | shift);
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (keyboard.isAltPressed || keyboard.isMetaPressed) return KeyEventResult.ignored;
    final function = _functionKeys[event.logicalKey];
    if (function != null) {
      session.input(_textEvent, function, function >= 0xF700 ? shift : 0);
      return KeyEventResult.handled;
    }
    final character = event.character;
    if (character == null || character.isEmpty) return KeyEventResult.ignored;
    var sent = false;
    for (final rune in character.runes) {
      if (rune < 0x20 || rune == 0x7f || rune > 0xffff) continue;
      session.input(_textEvent, rune, 0);
      sent = true;
    }
    return sent ? KeyEventResult.handled : KeyEventResult.ignored;
  }

  /// Ctrl+V on the ios screen: the PC clipboard goes on the ios pasteboard and is typed where the cursor is
  Future<void> _pasteFromPC(DesktopSession session) async {
    final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    if (text == null || text.isEmpty || _session != session || _stopping) return;
    final runes = text.replaceAll('\r\n', '\n').runes.take(20000).toList();
    for (final rune in runes) {
      session.input(_pasteCharacterEvent, rune & 0xffff, rune >> 16);
    }
    session.input(_pasteEndEvent, 0, 0);
    // typed a few hundred characters at a time, so the ios keeps up
    var count = 0;
    for (final rune in runes) {
      if (_session != session || _stopping) return;
      if (rune > 0xffff) continue;
      if (rune < 0x20 && rune != 10 && rune != 9) continue;
      session.input(_textEvent, rune, 0);
      if (++count % 200 == 0) await Future<void>.delayed(const Duration(milliseconds: 300));
    }
  }

  /// text copied in the ios, onto the PC clipboard
  void _clipboardFromIOS(String text) {
    if (text.isEmpty) return;
    unawaited(Clipboard.setData(ClipboardData(text: text)));
  }

  /// the runtime's input event for one typed character, see tools/desktop/main.c
  static const _textEvent = 7, _pasteCharacterEvent = 8, _pasteEndEvent = 9;
  static const _installCharacterEvent = 10, _installEvent = 11;

  void _key(int kind) {
    _session?.input(kind, 1, 0);
    _session?.input(kind, 0, 0);
  }

  void _touch(PointerEvent event, int kind, Size size) {
    if (_stopping || _session == null || _frame == null) return;
    if (kind == 0 && !_screenFocus.hasFocus) _screenFocus.requestFocus();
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
    try {
      await Navigator.of(context).push(
        brightonRoute<void>(
          '/journal',
          ValueListenableBuilder(
            valueListenable: _logs,
            builder: (context, log, _) => BrightonJournal(log: log),
          ),
        ),
      );
    } finally {
      _logsOpen = false;
    }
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
    _display.dispose();
    _logs.dispose();
    _sshPort.dispose();
    _screenFocus.dispose();
    _panelScroll.dispose();
    _performance.dispose();
    _preferences.dispose();
    _runtime.dispose();
    _guest.dispose();
    super.dispose();
  }

  Widget _screen(BrightonStrings strings, {bool fitWindow = false}) {
    final frame = _frame;
    final profile = _activeGuest ?? _selected;
    final screen = Semantics(
      label: strings.iosScreen,
      container: true,
      explicitChildNodes: true,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final size = constraints.biggest;
          return Focus(
            focusNode: _screenFocus,
            onKeyEvent: _keyboard,
            child: Listener(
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
            child: DesktopPanel(display: _display),
          ),
          );
        },
      ),
    );
    return FractionallySizedBox(
      widthFactor: fitWindow ? 1 : _preferences.value.scale / 100,
      heightFactor: fitWindow ? 1 : _preferences.value.scale / 100,
      child: DesktopDeviceFrame(
        profile: profile,
        landscape: frame != null && frame.width > frame.height,
        onButton: _session != null && !_stopping
            ? (kind, pressed) => _session?.input(kind, pressed ? 1 : 0, 0)
            : null,
        onMove: _compact ? () => _window('move') : null,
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
              if (profile != null) _selectGuest(profile);
            }
          : null,
    );
  }

  Widget _panel(BrightonStrings strings, {required bool horizontal}) {
    final running = _session != null;
    final busy = _starting != null || _stopping;
    final port = _sshPort.value;
    final custom = _guest.text.trim().isNotEmpty;
    final profile = _activeGuest ?? (custom ? null : _selected);
    final resolution = profile == null
        ? null
        : '${profile.width} × ${profile.height} · armv7';
    const wordmark = Align(
      alignment: AlignmentDirectional.centerStart,
      child: BrightonWordmark(height: 48),
    );
    final card = BrightonConsoleCard(
      padding: 16,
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
            const SizedBox(height: 8),
            Text(
              switch (_downloading) {
                true => strings.downloadFirmware,
                false => strings.prepareDisk,
                null =>
                  custom
                      ? strings.desktopCustomHint
                      : strings.desktopManagedHint,
              },
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 12),
          ],
          if (!custom)
            _guestPicker(strings, enabled: !busy)
          else
            Text(
              _guest.text.trim(),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          if (!busy) ...[
            const SizedBox(height: 12),
            BrightonConsoleInfo(
              icon: _diskReady
                  ? Icons.check_circle_outline_rounded
                  : Icons.storage_rounded,
              title: _diskReady
                  ? strings.diskReadyToStart
                  : strings.diskNotPrepared,
              detail: resolution,
            ),
            if (custom && !_diskReady)
              TextButton.icon(
                onPressed: _showSettings,
                icon: const Icon(Icons.settings_outlined),
                label: Text(strings.desktopGuestDirectory),
              ),
          ],
          if (busy) ...[
            const SizedBox(height: 8),
            TextButton.icon(
              onPressed: _showLogs,
              icon: const Icon(Icons.receipt_long_outlined),
              label: Text(strings.journal),
            ),
          ],
        ],
        if (running) ...[
          if (profile != null) ...[
            BrightonConsoleInfo(
              icon: Icons.phone_android_outlined,
              title: '${profile.release} · ${profile.build}',
              detail: resolution,
            ),
            const SizedBox(height: 12),
          ],
          Wrap(
            spacing: 8,
            runSpacing: 4,
            alignment: WrapAlignment.center,
            children: [
              IconButton.filledTonal(
                tooltip: strings.homeButton,
                onPressed: busy ? null : () => _key(3),
                icon: const Icon(Icons.home_rounded),
              ),
              IconButton.filledTonal(
                tooltip: strings.sleepButton,
                onPressed: busy ? null : () => _key(4),
                icon: const Icon(Icons.power_settings_new_rounded),
              ),
              if (_activeGuest != DesktopGuest.ios3) ...[
                IconButton.filledTonal(
                  tooltip: strings.volumeUp,
                  onPressed: busy ? null : () => _key(5),
                  icon: const Icon(Icons.volume_up_rounded),
                ),
                IconButton.filledTonal(
                  tooltip: strings.volumeDown,
                  onPressed: busy ? null : () => _key(6),
                  icon: const Icon(Icons.volume_down_rounded),
                ),
              ],
            ],
          ),
        ],
        if (port != null) ...[
          const SizedBox(height: 12),
          TextButton.icon(
            onPressed: () => _copySsh(context, port),
            icon: const Icon(Icons.copy_rounded),
            label: Text('SSH  ${_sshAddress(port)}'),
          ),
        ],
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
                onPressed: busy || _runtime.text.trim().isEmpty ? null : _begin,
                icon: const Icon(Icons.play_arrow_rounded),
                label: Text(strings.start),
              ),
            ),
    );
    final status = BrightonConsoleStatus(
      label: busy ? strings.busy : strings.connecting,
      error: false,
    );
    if (!running) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (horizontal) ...[wordmark, const SizedBox(height: 16)],
          Flexible(child: card),
          if (busy) ...[const SizedBox(height: 8), status],
        ],
      );
    }
    return Scrollbar(
      controller: _panelScroll,
      child: SingleChildScrollView(
        controller: _panelScroll,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (horizontal) ...[wordmark, const SizedBox(height: 16)],
            card,
            if (busy || _frame == null) ...[const SizedBox(height: 8), status],
            if (_preferences.value.performance) ...[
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

  Future<void> _setCompact(bool on) async {
    _finishSwipe();
    setState(() => _compact = on);
    await _sizeWindow(on);
  }

  Future<void> _sizeWindow(bool on) async {
    final frame = _frame;
    final aspect = desktopDeviceAspect(
      _activeGuest ?? _selected,
      landscape: frame != null && frame.width > frame.height,
    );
    try {
      await const MethodChannel('dev.brighton.app/window')
          .invokeMethod<void>(on ? 'compact' : 'restore', on ? aspect : null);
    } catch (error) {
      _log('$error\n');
    }
  }

  Widget _buildCompact(BrightonStrings strings) => CallbackShortcuts(
    bindings: {
      const SingleActivator(LogicalKeyboardKey.escape): () => _setCompact(false),
    },
    child: Focus(
      autofocus: true,
      child: Scaffold(
        backgroundColor: Colors.black,
        body: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onSecondaryTap: () => _setCompact(false),
          child: _screen(strings, fitWindow: true),
        ),
      ),
    ),
  );

  void _setGuestView(bool visible) {
    _finishSwipe();
    setState(() => _guestView = visible);
  }

  Widget _buildGuestView(BrightonStrings strings) => CallbackShortcuts(
    bindings: {
      const SingleActivator(LogicalKeyboardKey.escape): () =>
          _setGuestView(false),
    },
    child: Focus(
      autofocus: true,
      child: Scaffold(
        appBar: brightonAppBar(
          context,
          Text(strings.iosScreen),
          leading: IconButton(
            tooltip: strings.exitGuestView,
            onPressed: () => _setGuestView(false),
            icon: const Icon(Icons.fullscreen_exit_rounded),
          ),
        ),
        body: BrightonBackdrop(
          child: SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: _screen(strings, fitWindow: true),
            ),
          ),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final strings = context.strings;
    if (_compact) return _buildCompact(strings);
    if (_guestView) return _buildGuestView(strings);
    final size = MediaQuery.sizeOf(context);
    final insets = MediaQuery.paddingOf(context);
    final horizontal =
        size.width - insets.horizontal >= 772 && size.width > size.height;
    final windowButtons = Platform.isLinux && size.width >= 460;
    final title = horizontal
        ? const SizedBox(width: double.infinity, height: 48)
        : const BrightonWordmark(height: 48);
    return PrimaryScrollController(
      controller: _panelScroll,
      child: Scaffold(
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
            if (_session != null && !_stopping)
              IconButton(
                tooltip: strings.deviceOnly,
                onPressed: () => _setCompact(true),
                icon: const Icon(Icons.phone_iphone_rounded),
              ),
            if (_session != null && !_stopping)
              IconButton(
                tooltip: strings.expandGuestView,
                onPressed: () => _setGuestView(true),
                icon: const Icon(Icons.fullscreen_rounded),
              ),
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
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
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
                          if (_session != null || bounds.maxHeight > 420) ...[
                            Flexible(child: screen),
                            const SizedBox(height: 12),
                          ],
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
      ),
    );
  }
}
