import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'localization.dart';
import 'motion.dart';

class BrightonImmersive extends StatefulWidget {
  const BrightonImmersive({
    super.key,
    required this.commands,
    required this.display,
    required this.aspect,
    required this.mips,
    required this.targetMips,
    required this.guestInfo,
    required this.onExit,
    required this.onSettings,
    required this.volumeKeys,
  });

  final MethodChannel commands;
  final Widget display;
  final double aspect;
  final double? mips;
  final double? targetMips;
  final String? guestInfo;
  final VoidCallback onExit;
  final VoidCallback onSettings;
  final bool volumeKeys;

  @override
  State<BrightonImmersive> createState() => _BrightonImmersiveState();
}

class _BrightonImmersiveState extends State<BrightonImmersive> {
  late final Timer _timer;
  Map<String, double> _metrics = const {};
  bool _sampling = false;

  @override
  void initState() {
    super.initState();
    unawaited(_sample());
    _timer = Timer.periodic(const Duration(seconds: 1), (_) => _sample());
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  Future<void> _sample() async {
    if (_sampling) return;
    _sampling = true;
    try {
      final values = await widget.commands.invokeMapMethod<String, double>(
        'hostMetrics',
      );
      if (mounted) setState(() => _metrics = values ?? const {});
    } on PlatformException {
      if (mounted) setState(() => _metrics = const {});
    } finally {
      _sampling = false;
    }
  }

  Future<void> _press(String button) async {
    try {
      await widget.commands.invokeMethod<void>(button);
    } on PlatformException catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(error.message ?? context.strings.buttonUnavailable),
          ),
        );
      }
    }
  }

  String _percent(double? value) => value == null ? '—' : '${value.round()} %';

  @override
  Widget build(BuildContext context) {
    final cpu = _metrics['cpu'];
    final appCpu = _metrics['appCpu'];
    final cpuLabel = cpu != null || appCpu == null
        ? context.strings.hostCpu
        : 'CPU Brighton';
    final target = widget.targetMips;
    final colors = Theme.of(context).colorScheme;
    final light = colors.brightness == Brightness.light;
    final captionColor = light
        ? colors.onSurfaceVariant
        : const Color(0xffc7bdb5);
    final foreground = light ? colors.onSurface : Colors.white;
    final caption = TextStyle(
      color: captionColor,
      fontSize: 12,
      fontFeatures: [FontFeature.tabularFigures()],
    );
    final accent = light ? colors.primary : const Color(0xffffb77e);
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) widget.onExit();
      },
      child: Scaffold(
        backgroundColor: light ? Colors.white : const Color(0xff100e0d),
        body: SafeArea(
          minimum: const EdgeInsets.symmetric(horizontal: 8),
          child: Column(
            children: [
              Row(
                children: [
                  IconButton.filledTonal(
                    tooltip: context.strings.exitFullscreen,
                    onPressed: widget.onExit,
                    icon: const Icon(Icons.fullscreen_exit_rounded),
                  ),
                  const Spacer(),
                  if (widget.volumeKeys) ...[
                    IconButton(
                      color: foreground,
                      tooltip: context.strings.volumeUp,
                      onPressed: () => _press('volumeUp'),
                      icon: const Icon(Icons.add_rounded),
                    ),
                    IconButton(
                      color: foreground,
                      tooltip: context.strings.volumeDown,
                      onPressed: () => _press('volumeDown'),
                      icon: const Icon(Icons.remove_rounded),
                    ),
                  ],
                  IconButton(
                    color: foreground,
                    tooltip: context.strings.sleepButton,
                    onPressed: () => _press('power'),
                    icon: const Icon(Icons.power_settings_new_rounded),
                  ),
                  IconButton(
                    color: foreground,
                    tooltip: context.strings.settings,
                    onPressed: widget.onSettings,
                    icon: const Icon(Icons.settings_outlined),
                  ),
                ],
              ),
              Expanded(
                child: Center(
                  child: AspectRatio(
                    aspectRatio: widget.aspect,
                    child: ColoredBox(
                      color: Colors.black,
                      child: ClipRect(child: widget.display),
                    ),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 10, 4, 6),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 560),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.end,
                      spacing: 12,
                      children: [
                        Expanded(
                          child: Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (widget.guestInfo case final info?)
                                  Text(
                                    info,
                                    maxLines: 3,
                                    overflow: TextOverflow.ellipsis,
                                    style: caption,
                                  ),
                                const SizedBox(height: 4),
                                Text(
                                  '$cpuLabel ${_percent(cpu ?? appCpu)}',
                                  style: caption.copyWith(
                                    color: foreground,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: context.strings.homeButton,
                          onPressed: () => _press('home'),
                          style: IconButton.styleFrom(
                            fixedSize: const Size.square(68),
                            backgroundColor: light
                                ? colors.surfaceContainerHigh
                                : const Color(0xff171717),
                            side: BorderSide(
                              color: light
                                  ? colors.outline
                                  : const Color(0xff6a6867),
                            ),
                          ),
                          icon: DecoratedBox(
                            decoration: BoxDecoration(
                              border: Border.all(
                                color: captionColor,
                                width: 1.75,
                              ),
                              borderRadius: BorderRadius.circular(5),
                            ),
                            child: const SizedBox.square(dimension: 21),
                          ),
                        ),
                        Expanded(
                          child: Padding(
                            padding: const EdgeInsets.only(bottom: 8),
                            child: BrightonMipsTransition(
                              mips: widget.mips,
                              builder: (value) => Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Text(
                                    '${value?.round() ?? '—'} MIPS',
                                    textAlign: TextAlign.end,
                                    style: caption.copyWith(
                                      color: accent,
                                      fontSize: 17,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  if (value != null &&
                                      target != null &&
                                      target > 0) ...[
                                    const SizedBox(height: 5),
                                    LinearProgressIndicator(
                                      minHeight: 5,
                                      value: (value / target).clamp(0, 1),
                                      color: accent,
                                      backgroundColor: light
                                          ? colors.secondaryContainer
                                          : const Color(0xff3a2b20),
                                      semanticsLabel:
                                          context.strings.guestCpuSpeed,
                                      semanticsValue: context.strings
                                          .cpuSpeedValue(
                                            widget.mips!.round(),
                                            target.round(),
                                          ),
                                    ),
                                    const SizedBox(height: 5),
                                    Text(
                                      context.strings.cpuSpeedTarget(
                                        target.round(),
                                      ),
                                      textAlign: TextAlign.end,
                                      style: caption,
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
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
