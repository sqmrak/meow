import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';

import 'about.dart';
import 'chrome.dart';
import 'desktop.dart';
import 'immersive.dart';
import 'localization.dart';
import 'motion.dart';
import 'terminal.dart';
import 'tools.dart';

const _channel = 'dev.brighton.app';
const _commands = MethodChannel('$_channel/commands');
const _statusEvents = EventChannel('$_channel/status');
final _guestEvents = _statusEvents.receiveBroadcastStream();

void main(List<String> arguments) {
  WidgetsFlutterBinding.ensureInitialized();
  ErrorWidget.builder = (_) => ColoredBox(
    color: const Color(0xff251a13),
    child: Center(
      child: Text(
        lookupBrightonStrings(
          basicLocaleListResolution(
            WidgetsBinding.instance.platformDispatcher.locales,
            BrightonStrings.supportedLocales,
          ),
        ).screenError,
        style: const TextStyle(color: Colors.white),
      ),
    ),
  );
  runApp(BrightonApp(startDesktop: arguments.contains('--start')));
}

class BrightonApp extends StatefulWidget {
  const BrightonApp({super.key, this.startDesktop = false});

  final bool startDesktop;

  @override
  State<BrightonApp> createState() => _BrightonAppState();
}

class _BrightonAppState extends State<BrightonApp> {
  bool _light = false;
  bool _reduceMotion = false;
  Locale? _desktopLocale;

  @override
  Widget build(BuildContext context) {
    void updateTheme(bool light) {
      if (_light != light) setState(() => _light = light);
    }

    void updateMotion(bool reduceMotion) {
      if (_reduceMotion != reduceMotion) {
        setState(() => _reduceMotion = reduceMotion);
      }
    }

    final colors = ColorScheme.fromSeed(
      seedColor: const Color(0xffffa45c),
      brightness: _light ? Brightness.light : Brightness.dark,
      surface: _light ? const Color(0xfffff7ee) : const Color(0xff19120e),
    );
    final base = ThemeData(
      useMaterial3: true,
      fontFamily: 'Rubik',
      colorScheme: colors,
    );
    final type = base.textTheme;
    return MaterialApp(
      title: 'Brighton',
      themeAnimationDuration:
          _reduceMotion || MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : kThemeAnimationDuration,
      builder: (context, child) {
        final media = MediaQuery.of(context);
        return MediaQuery(
          data: media.copyWith(
            disableAnimations: media.disableAnimations || _reduceMotion,
          ),
          child: child!,
        );
      },
      locale: _desktopLocale,
      localizationsDelegates: BrightonStrings.localizationsDelegates,
      supportedLocales: BrightonStrings.supportedLocales,
      debugShowCheckedModeBanner: false,
      theme: base.copyWith(
        textTheme: type.copyWith(
          headlineLarge: type.headlineLarge?.copyWith(
            fontVariations: const [FontVariation.weight(800)],
          ),
          titleLarge: type.titleLarge?.copyWith(
            fontVariations: const [FontVariation.weight(800)],
          ),
          titleMedium: type.titleMedium?.copyWith(
            fontVariations: const [FontVariation.weight(700)],
          ),
          titleSmall: type.titleSmall?.copyWith(
            fontVariations: const [FontVariation.weight(700)],
          ),
          bodyLarge: type.bodyLarge?.copyWith(
            fontVariations: const [FontVariation.weight(500)],
          ),
          bodyMedium: type.bodyMedium?.copyWith(
            fontVariations: const [FontVariation.weight(500)],
          ),
          bodySmall: type.bodySmall?.copyWith(
            fontVariations: const [FontVariation.weight(500)],
          ),
          labelLarge: type.labelLarge?.copyWith(
            fontVariations: const [FontVariation.weight(700)],
          ),
        ),
        progressIndicatorTheme: ProgressIndicatorThemeData(
          color: colors.primary,
          linearTrackColor: colors.secondaryContainer,
          circularTrackColor: colors.secondaryContainer,
          linearMinHeight: 8,
          trackGap: 4,
          stopIndicatorColor: colors.primary,
          stopIndicatorRadius: 2,
          borderRadius: BorderRadius.circular(8),
        ),
        appBarTheme: AppBarTheme(
          titleTextStyle: type.titleLarge?.copyWith(
            color: colors.onSurface,
            fontVariations: const [FontVariation.weight(800)],
          ),
        ),
        popupMenuTheme: PopupMenuThemeData(
          color: colors.surfaceContainerHigh,
          surfaceTintColor: Colors.transparent,
          elevation: 3,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(20),
            side: BorderSide(color: colors.outlineVariant),
          ),
        ),
        dialogTheme: DialogThemeData(
          backgroundColor: colors.surfaceContainerHigh,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(32),
          ),
        ),
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: colors.surfaceContainerHighest,
          border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(20),
            borderSide: BorderSide.none,
          ),
          focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(20),
            borderSide: BorderSide(color: colors.primary, width: 2),
          ),
        ),
        cardTheme: CardThemeData(
          color: colors.surfaceContainerHigh,
          elevation: 0,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(32),
          ),
        ),
        filledButtonTheme: FilledButtonThemeData(
          style:
              FilledButton.styleFrom(
                minimumSize: const Size(64, 56),
                padding: const EdgeInsets.symmetric(
                  horizontal: 22,
                  vertical: 12,
                ),
                textStyle: type.labelLarge?.copyWith(
                  fontVariations: const [FontVariation.weight(750)],
                ),
              ).copyWith(
                shape: WidgetStateProperty.resolveWith(
                  (states) => RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(
                      states.contains(WidgetState.pressed) ? 16 : 28,
                    ),
                  ),
                ),
              ),
        ),
        textSelectionTheme: TextSelectionThemeData(
          selectionColor: colors.primary.withValues(alpha: 0.30),
          selectionHandleColor: colors.primary,
        ),
      ),
      home:
          const {
            TargetPlatform.linux,
            TargetPlatform.macOS,
            TargetPlatform.windows,
          }.contains(defaultTargetPlatform)
          ? DesktopConsole(
              startOnLaunch: widget.startDesktop,
              onThemeChanged: updateTheme,
              onMotionChanged: updateMotion,
              onLanguageChanged: (code) {
                final locale = switch (code) {
                  '' => null,
                  'zh' => const Locale.fromSubtags(
                    languageCode: 'zh',
                    scriptCode: 'Hans',
                  ),
                  _ => Locale(code),
                };
                if (_desktopLocale != locale)
                  setState(() => _desktopLocale = locale);
              },
            )
          : _Console(
              onThemeChanged: updateTheme,
              onMotionChanged: updateMotion,
            ),
    );
  }
}

class _Console extends StatefulWidget {
  const _Console({required this.onThemeChanged, required this.onMotionChanged});

  final ValueChanged<bool> onThemeChanged;
  final ValueChanged<bool> onMotionChanged;

  @override
  State<_Console> createState() => _ConsoleState();
}

class _ConsoleState extends State<_Console> {
  late final StreamSubscription<dynamic> _subscription;
  Map<Object?, Object?>? _status;
  String? _error;
  final _liveDisplayKey = GlobalKey(debugLabel: 'live iOS display');
  bool _fullscreen = false;
  bool _leftLandscape = false;
  bool _manualFullscreen = false;
  bool _pageOpen = false;
  final _preparationProgress =
      ValueNotifier<(bool, int, int, String?, Uint8List?)>((
        false,
        0,
        -1,
        null,
        null,
      ));
  DialogRoute<void>? _preparationDialog;

  void _updatePreparation() {
    final status = _status;
    final step = status?['step'] as int? ?? 0;
    final installingFiles = status?['installingFiles'] == true;
    final preparing = status?['busy'] == true && step >= 1 && step <= 4;
    if (!installingFiles && !preparing) {
      final dialog = _preparationDialog;
      _preparationDialog = null;
      if (dialog != null && dialog.isActive) {
        dialog.navigator!.removeRoute(dialog);
        if (status?['installError'] case final String error) {
          unawaited(
            _showInstallError(error, status?['installKeyChanged'] == true),
          );
        }
      }
      return;
    }

    _preparationProgress.value = (
      installingFiles && !preparing,
      step,
      preparing ? (status?['percent'] as int? ?? -1) : -1,
      preparing ? (status?['message'] as String?) : null,
      status?['installIcon'] as Uint8List?,
    );
    if (_preparationDialog != null) return;
    final about = preparing
        ? _commands.invokeMapMethod<String, Object>('about')
        : null;
    final dialog = brightonDialogRoute<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => PopScope(
        canPop: false,
        child: ValueListenableBuilder(
          valueListenable: _preparationProgress,
          builder: (context, progress, _) {
            final (installingFiles, step, percent, message, appIcon) = progress;
            final strings = context.strings;
            final theme = Theme.of(context);
            final colors = theme.colorScheme;
            final stage = switch (step) {
              1 => strings.downloadFirmware,
              2 => strings.verifyArchive,
              3 => strings.extractFiles,
              _ => strings.prepareDisk,
            };
            return AlertDialog(
              scrollable: true,
              title: Row(
                children: [
                  SizedBox.square(
                    dimension: 48,
                    child: FutureBuilder(
                      future: about,
                      builder: (context, snapshot) {
                        final icon = installingFiles
                            ? appIcon
                            : snapshot.data?['icon'] as Uint8List?;
                        return icon == null
                            ? Icon(
                                installingFiles
                                    ? Icons.inventory_2_outlined
                                    : Icons.system_update_alt_rounded,
                                size: 32,
                                color: colors.primary,
                              )
                            : ClipRRect(
                                borderRadius: BorderRadius.circular(10),
                                child: Image.memory(
                                  icon,
                                  fit: BoxFit.contain,
                                  excludeFromSemantics: true,
                                ),
                              );
                      },
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Text(
                      installingFiles
                          ? strings.installingFiles
                          : strings.iosInstallation,
                    ),
                  ),
                ],
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (!installingFiles)
                    Semantics(
                      liveRegion: true,
                      child: Text(
                        strings.preparationStep(step, stage),
                        textAlign: TextAlign.center,
                        style: theme.textTheme.titleSmall,
                      ),
                    ),
                  if (!installingFiles) const SizedBox(height: 16),
                  ProgressIndicatorTheme(
                    data: theme.progressIndicatorTheme.copyWith(
                      // flutter 3.35 still defaults to the old progress track
                      // ignore: deprecated_member_use
                      year2023: false,
                      linearMinHeight: 12,
                      borderRadius: BorderRadius.circular(12),
                      stopIndicatorRadius: 3,
                    ),
                    child: _LoadProgress(percent: percent),
                  ),
                  if (message != null && message.isNotEmpty && message != stage)
                    Padding(
                      padding: const EdgeInsets.only(top: 12),
                      child: Text(
                        message,
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                ],
              ),
              actions: [
                if (!installingFiles)
                  FilledButton.tonal(
                    onPressed: () => _command('stop'),
                    child: Text(strings.cancelPreparation),
                  ),
              ],
            );
          },
        ),
      ),
    );
    _preparationDialog = dialog;
    unawaited(Navigator.of(context, rootNavigator: true).push(dialog));
  }

  Future<void> _showInstallError(String error, bool keyChanged) async {
    final retry = await showBrightonDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Text(
          keyChanged
              ? context.strings.sshKeyChanged
              : context.strings.installingFiles,
        ),
        content: Text(keyChanged ? context.strings.sshKeyResetHint : error),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text(context.strings.cancel),
          ),
          if (keyChanged)
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(context.strings.resetKey),
            ),
        ],
      ),
    );
    if (mounted && retry == true) await _command('retryInstallWithNewKey');
  }

  void _immersive(bool enabled) {
    unawaited(_command('immersive', enabled));
  }

  void _exitFullscreen() {
    setState(() {
      _fullscreen = false;
      _manualFullscreen = false;
      _leftLandscape = true;
    });
    _immersive(false);
  }

  @override
  void initState() {
    super.initState();
    _subscription = _guestEvents.listen(
      (event) {
        setState(() {
          final previous = _status;
          _status = event as Map<Object?, Object?>;
          widget.onThemeChanged(_status?['light'] == true);
          widget.onMotionChanged(_status?['reduceMotion'] == true);
          final running = _status?['running'] == true;
          final supportsFullscreen = _status?['supportsFullscreen'] != false;
          final landscape = ((_status?['turns'] as int?) ?? 0).isOdd;
          if (!running || !landscape) _leftLandscape = false;
          if (!running || !supportsFullscreen) _manualFullscreen = false;
          final autoLandscape = landscape && !_leftLandscape;
          if (supportsFullscreen &&
              !_pageOpen &&
              running &&
              previous?['running'] != true) {
            _manualFullscreen = _status?['fullscreen'] == true;
          }
          final fullscreen =
              supportsFullscreen &&
              !_pageOpen &&
              running &&
              (_manualFullscreen || autoLandscape);
          if (fullscreen != _fullscreen) {
            _fullscreen = fullscreen;
            _immersive(fullscreen);
          }
          _error = null;
        });
        _updatePreparation();
      },
      onError: (Object error) =>
          setState(() => _error = context.strings.statusError),
    );
  }

  @override
  void dispose() {
    unawaited(_subscription.cancel());
    _preparationProgress.dispose();
    super.dispose();
  }

  Future<void> _command(String name, [Object? arguments]) async {
    try {
      await _commands.invokeMethod<void>(name, arguments);
    } on PlatformException catch (error) {
      if (mounted) setState(() => _error = error.message);
    }
  }

  Future<void> _prepare(bool hasFiles) async {
    if (hasFiles) {
      final replace = await showBrightonDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          scrollable: true,
          title: Text(context.strings.prepareDiskAgain),
          content: Text(context.strings.replaceIos),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(context.strings.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(context.strings.replace),
            ),
          ],
        ),
      );
      if (!mounted || replace != true || _status?['busy'] == true) return;
    }
    try {
      final settings = await _commands.invokeMapMethod<String, Object?>(
        'settings',
      );
      if (!mounted || settings == null) return;
      final options = await chooseBrightonPreparation(context, settings);
      if (!mounted || options == null || _status?['busy'] == true) return;
      await _command('prepareOptions', {...options, 'replace': hasFiles});
    } on PlatformException catch (error) {
      if (mounted) setState(() => _error = error.message);
    }
  }

  Future<void> _open(String name, Widget page) async {
    _pageOpen = true;
    try {
      await Navigator.of(context).push(brightonRoute<void>(name, page));
    } finally {
      _pageOpen = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final status = _status;
    final running = status?['running'] == true;
    final supportsFullscreen = status?['supportsFullscreen'] != false;
    final busy = status?['busy'] == true;
    final preparing = status?['preparing'] == true;
    final terminal = status?['terminal'] == true;
    final hasSession = status?['hasSession'] == true;
    final fileMask = status?['fileMask'] as int? ?? 0;
    final percent = status?['percent'] as int? ?? -1;
    final frameAspect = status?['frameAspect'] as double?;
    final scale = (status?['deviceScale'] as int? ?? 100).clamp(60, 100) / 100;
    final display = AndroidView(
      key: running
          ? _liveDisplayKey
          : ValueKey((status?['light'], status?['profile'], 'preview')),
      creationParams: running ? null : 'preview',
      creationParamsCodec: const StandardMessageCodec(),
      viewType: '$_channel/display',
      gestureRecognizers: const {
        Factory<EagerGestureRecognizer>(EagerGestureRecognizer.new),
      },
    );
    if (running && _fullscreen) {
      final panel = status?['panelAspect'] as double? ?? 2 / 3;
      final landscape = (status?['turns'] as int? ?? 0).isOdd;
      return BrightonImmersive(
        commands: _commands,
        display: display,
        aspect: landscape ? 1 / panel : panel,
        mips: status?['mips'] as double?,
        targetMips: status?['targetMips'] as double?,
        guestInfo: status?['guestInfo'] as String?,
        onExit: _exitFullscreen,
        onSettings: () {
          _exitFullscreen();
          _open(
            '/settings',
            BrightonTools(commands: _commands, events: _guestEvents),
          );
        },
        volumeKeys: status?['volumeKeys'] == true,
      );
    }
    final colors = Theme.of(context).colorScheme;
    final message = _error ?? status?['message'] as String?;
    final ready = fileMask == 7;
    final canConfigure = status != null && !busy && !ready && !hasSession;
    final showPreparation = preparing || !ready && !hasSession;
    final label = switch ((running, busy, hasSession, fileMask)) {
      (_, true, _, _) => context.strings.busy,
      (true, _, _, _) => context.strings.iosRunning,
      (_, _, true, _) => context.strings.diskOpen,
      (_, _, _, 7) => null,
      _ =>
        status == null
            ? context.strings.connecting
            : context.strings.iosPreparation,
    };
    final statusDetail =
        message != null &&
            message.isNotEmpty &&
            message != label &&
            (!running ||
                (message != context.strings.deviceStarted &&
                    message != context.strings.deviceRunning))
        ? message
        : null;

    final window = MediaQuery.sizeOf(context);
    final safeInsets = MediaQuery.viewPaddingOf(context);
    final toolbarHeight = (window.shortestSide * .16).clamp(56.0, 76.0);
    final gutter = (window.width * .045).clamp(12.0, 32.0);
    final contentTop = safeInsets.top + toolbarHeight + gutter;
    final showFrame = frameAspect != null && (running || ready);
    final tabletFrame = showFrame && status?['panelAspect'] == 3 / 4;
    final horizontal = window.width >= 600 && window.width > window.height;
    final contentWidth = horizontal
        ? 1280.0
        : tabletFrame
        ? 720.0
        : (window.width * .64).clamp(520.0, 720.0);
    final contentBottom = safeInsets.bottom > gutter
        ? safeInsets.bottom
        : gutter;
    final contentHeight = (window.height - contentTop - contentBottom).clamp(
      0.0,
      double.infinity,
    );
    final cardHeight = showFrame && !horizontal
        ? contentHeight * (contentHeight < 320 ? .75 : .55)
        : contentHeight;

    final startButton = FilledButton.icon(
      onPressed: ready && !hasSession && !busy ? () => _command('start') : null,
      icon: const Icon(Icons.play_arrow_rounded),
      label: Text(context.strings.start),
    );
    final stopButton = FilledButton.tonalIcon(
      onPressed: hasSession && !busy ? () => _command('stop') : null,
      icon: const Icon(Icons.stop_rounded),
      label: Text(context.strings.stop),
    );

    return Scaffold(
      extendBodyBehindAppBar: true,
      appBar: brightonAppBar(
        context,
        horizontal
            ? const SizedBox.shrink()
            : BrightonWordmark(height: toolbarHeight - 8),
        toolbarHeight: toolbarHeight,
        blurBackdrop: false,
        actions: [
          if (running && supportsFullscreen)
            IconButton(
              tooltip: context.strings.fullscreen,
              onPressed: () {
                setState(() {
                  _manualFullscreen = true;
                  _fullscreen = true;
                });
                _immersive(true);
              },
              icon: const Icon(Icons.fullscreen_rounded),
            ),
          if (terminal)
            IconButton(
              tooltip: context.strings.terminal,
              onPressed: () => _open(
                '/terminal',
                BrightonTerminal(
                  commands: _commands,
                  fontSize: (status?['terminalFont'] as int? ?? 14).toDouble(),
                ),
              ),
              icon: const Icon(Icons.terminal_rounded),
            ),
          IconButton(
            tooltip: context.strings.settings,
            onPressed: () => _open(
              '/settings',
              BrightonTools(commands: _commands, events: _guestEvents),
            ),
            icon: const Icon(Icons.settings_outlined),
          ),
          BrightonConsoleMenu(
            onAbout: () =>
                _open('/about', const BrightonAbout(commands: _commands)),
            onJournal: status == null
                ? null
                : () => _open('/journal', const _Journal()),
          ),
        ],
      ),
      body: BrightonBackdrop(
        child: SafeArea(
          top: false,
          bottom: false,
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              gutter,
              contentTop,
              gutter,
              contentBottom,
            ),
            child: Align(
              alignment: !showFrame || tabletFrame || horizontal
                  ? Alignment.center
                  : Alignment.topCenter,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: contentWidth),
                child: Flex(
                  direction: horizontal ? Axis.horizontal : Axis.vertical,
                  mainAxisSize: tabletFrame && !horizontal
                      ? MainAxisSize.min
                      : MainAxisSize.max,
                  mainAxisAlignment: horizontal
                      ? MainAxisAlignment.center
                      : MainAxisAlignment.start,
                  crossAxisAlignment: horizontal
                      ? CrossAxisAlignment.center
                      : CrossAxisAlignment.stretch,
                  children: [
                    if (showFrame)
                      Flexible(
                        child: Padding(
                          padding: horizontal
                              ? const EdgeInsetsDirectional.only(end: 24)
                              : const EdgeInsets.only(bottom: 8),
                          child: LayoutBuilder(
                            builder: (context, bounds) => Align(
                              alignment: horizontal
                                  ? Alignment.center
                                  : Alignment.topCenter,
                              heightFactor: tabletFrame && !horizontal
                                  ? 1
                                  : null,
                              child: SizedBox(
                                width:
                                    (bounds.maxHeight * frameAspect).clamp(
                                      0.0,
                                      bounds.maxWidth,
                                    ) *
                                    scale *
                                    (tabletFrame ? 1 : .94),
                                child: AspectRatio(
                                  aspectRatio: frameAspect,
                                  child: Semantics(
                                    label: context.strings.iosScreen,
                                    customSemanticsActions: {
                                      CustomSemanticsAction(
                                        label: context.strings.homeButton,
                                      ): () =>
                                          _command('home'),
                                      CustomSemanticsAction(
                                        label: context.strings.sleepButton,
                                      ): () =>
                                          _command('power'),
                                      if (status?['volumeKeys'] == true) ...{
                                        CustomSemanticsAction(
                                          label: context.strings.volumeUp,
                                        ): () =>
                                            _command('volumeUp'),
                                        CustomSemanticsAction(
                                          label: context.strings.volumeDown,
                                        ): () =>
                                            _command('volumeDown'),
                                      },
                                    },
                                    child: display,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight: cardHeight,
                        maxWidth: horizontal
                            ? (window.width * .43).clamp(260.0, 420.0)
                            : double.infinity,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          if (horizontal) ...[
                            Align(
                              alignment: AlignmentDirectional.centerStart,
                              child: BrightonWordmark(
                                height: toolbarHeight - 8,
                              ),
                            ),
                            const SizedBox(height: 12),
                          ],
                          Flexible(
                            child: showPreparation
                                ? BrightonConsoleCard(
                                    padding: 20,
                                    details: [
                                      BrightonConsoleHeading(
                                        icon: Icons.system_update_alt_rounded,
                                        title: context.strings.iosInstallation,
                                      ),
                                      const SizedBox(height: 12),
                                      if (!preparing && _error == null)
                                        Text(
                                          context.strings.installationHint,
                                          style: TextStyle(
                                            color: colors.onSurfaceVariant,
                                          ),
                                        ),
                                      if ((busy && !preparing) ||
                                          (status == null &&
                                              _error == null)) ...[
                                        const SizedBox(height: 16),
                                        _LoadProgress(percent: percent),
                                      ],
                                    ],
                                    action: busy && preparing
                                        ? FilledButton.tonalIcon(
                                            onPressed: () => _command('stop'),
                                            icon: const Icon(
                                              Icons.close_rounded,
                                            ),
                                            label: Text(
                                              context.strings.cancelPreparation,
                                            ),
                                          )
                                        : canConfigure
                                        ? FilledButton.icon(
                                            onPressed: () =>
                                                _prepare(fileMask != 0),
                                            icon: const Icon(
                                              Icons.download_rounded,
                                            ),
                                            label: Text(
                                              context.strings.prepareIos,
                                            ),
                                          )
                                        : null,
                                  )
                                : BrightonConsoleCard(
                                    padding: showFrame ? 8 : 16,
                                    details: [
                                      if (busy) _LoadProgress(percent: percent),
                                    ],
                                    action: Row(
                                      children: [
                                        hasSession ? stopButton : startButton,
                                        const SizedBox(width: 12),
                                        Expanded(
                                          child: _ConsolePerformance(
                                            mips: running
                                                ? (status?['mips'] as double?)
                                                : null,
                                            target:
                                                status?['targetMips']
                                                    as double?,
                                            release: running
                                                ? null
                                                : (status?['guestRelease']
                                                      as String?),
                                            resolution:
                                                status?['panelResolution']
                                                    as String?,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                          ),
                          if (label != null || statusDetail != null) ...[
                            const SizedBox(height: 8),
                            BrightonConsoleStatus(
                              label: label,
                              detail: statusDetail,
                              error: _error != null,
                            ),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ConsolePerformance extends StatelessWidget {
  const _ConsolePerformance({
    this.mips,
    this.target,
    this.release,
    this.resolution,
  });

  final double? mips;
  final double? target;
  final String? release;
  final String? resolution;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final reference = target;
    return BrightonMipsTransition(
      mips: mips,
      builder: (displayed) {
        final rate = displayed?.round();
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (rate != null)
              Text(
                '$rate MIPS',
                textAlign: TextAlign.end,
                style: theme.textTheme.labelLarge?.copyWith(
                  color: theme.colorScheme.primary,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            if (rate != null && reference != null && reference > 0) ...[
              const SizedBox(height: 3),
              LinearProgressIndicator(
                minHeight: 5,
                value: (displayed! / reference).clamp(0, 1),
                semanticsLabel: context.strings.guestCpuSpeed,
                semanticsValue: context.strings.cpuSpeedValue(
                  mips!.round(),
                  reference.round(),
                ),
              ),
            ],
            if (release != null)
              Text(
                release!,
                textAlign: TextAlign.end,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelLarge,
              ),
            if (resolution != null)
              Text(
                resolution!,
                textAlign: TextAlign.end,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall,
              ),
          ],
        );
      },
    );
  }
}

class _LoadProgress extends StatelessWidget {
  const _LoadProgress({required this.percent});
  final int percent;

  @override
  Widget build(BuildContext context) {
    final known = percent >= 0 && percent <= 100;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (known && !MediaQuery.disableAnimationsOf(context))
          TweenAnimationBuilder<double>(
            tween: Tween(end: percent / 100),
            duration: const Duration(milliseconds: 220),
            curve: Curves.easeOutCubic,
            builder: (context, value, _) => LinearProgressIndicator(
              value: value,
              semanticsLabel: context.strings.operationProgress,
              semanticsValue: '$percent %',
            ),
          )
        else
          LinearProgressIndicator(
            value: known
                ? percent / 100
                : MediaQuery.disableAnimationsOf(context)
                ? 0
                : null,
            semanticsLabel: context.strings.operationProgress,
            semanticsValue: known ? '$percent %' : context.strings.inProgress,
          ),
        if (known)
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: Text(
              '$percent %',
              style: const TextStyle(
                fontFeatures: [FontFeature.tabularFigures()],
                fontVariations: const [FontVariation.weight(700)],
              ),
            ),
          ),
      ],
    );
  }
}

class _Journal extends StatefulWidget {
  const _Journal();

  @override
  State<_Journal> createState() => _JournalState();
}

class _JournalState extends State<_Journal> {
  late Future<String?> _log = _commands.invokeMethod<String>('log');

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: brightonAppBar(
        context,
        Text(context.strings.journal),
        actions: [
          IconButton(
            tooltip: context.strings.refreshJournal,
            onPressed: () =>
                setState(() => _log = _commands.invokeMethod<String>('log')),
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: FutureBuilder<String?>(
        future: _log,
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) {
            return const Center(child: CircularProgressIndicator());
          }
          final log = snapshot.data?.trim();
          return SafeArea(
            top: false,
            bottom: false,
            child: Scrollbar(
              child: SingleChildScrollView(
                primary: true,
                padding: _pagePadding(context),
                child: SelectableText(
                  snapshot.hasError
                      ? context.strings.journalReadError
                      : log == null || log.isEmpty || log == 'null'
                      ? context.strings.journalEmpty
                      : log,
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

EdgeInsets _pagePadding(BuildContext context) {
  final bottom = MediaQuery.viewPaddingOf(context).bottom;
  return EdgeInsets.fromLTRB(16, 12, 16, bottom > 16 ? bottom : 16);
}
