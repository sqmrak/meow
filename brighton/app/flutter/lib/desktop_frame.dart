import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import 'desktop_guest.dart';
import 'localization.dart';

/// width / height of the drawn device, for a window sized to it
double desktopDeviceAspect(DesktopGuest profile, {bool landscape = false}) {
  final geometry = _FrameGeometry(profile);
  final aspect = geometry.width / geometry.height;
  return landscape ? 1 / aspect : aspect;
}

class DesktopDisplay extends ValueNotifier<ui.Image?> {
  DesktopDisplay() : super(null);

  // only the first frame and rotations change the console layout
  bool present(ui.Image? image) {
    final previous = value;
    if (identical(previous, image)) return false;
    final layoutChanged = previous == null ||
        image == null ||
        (previous.width > previous.height) != (image.width > image.height);
    value = image;
    previous?.dispose();
    return layoutChanged;
  }

  @override
  void dispose() {
    value?.dispose();
    super.dispose();
  }
}

class DesktopPanel extends StatelessWidget {
  const DesktopPanel({super.key, required this.display});

  final DesktopDisplay display;

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: ColoredBox(
      color: Colors.black,
      child: ValueListenableBuilder<ui.Image?>(
        valueListenable: display,
        builder: (_, image, _) => RawImage(image: image, fit: BoxFit.fill),
      ),
    ),
  );
}

class DesktopDeviceFrame extends StatelessWidget {
  const DesktopDeviceFrame({
    super.key,
    required this.profile,
    required this.screen,
    required this.onButton,
    this.onMove,
    this.landscape = false,
  });

  final DesktopGuest profile;
  final Widget screen;
  final VoidCallback? onMove;
  final void Function(int, bool)? onButton;
  final bool landscape;

  @override
  Widget build(BuildContext context) {
    final geometry = _FrameGeometry(profile);
    final strings = context.strings;
    return Center(
      child: RotatedBox(
        quarterTurns: landscape ? 1 : 0,
        child: AspectRatio(
          aspectRatio: geometry.width / geometry.height,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final scale = constraints.maxWidth / geometry.width;

              Widget part(Rect rect, Widget child) => Positioned.fromRect(
                rect: Rect.fromLTWH(
                  (rect.left + 4) * scale,
                  (rect.top + 1.4) * scale,
                  rect.width * scale,
                  rect.height * scale,
                ),
                child: child,
              );

              Widget button(Rect rect, String label, int kind) => part(
                rect,
                _FrameButton(label: label, kind: kind, onButton: onButton),
              );

              return CustomPaint(
                painter: _DeviceBody(
                  geometry: geometry,
                  light: Theme.of(context).brightness == Brightness.light,
                  active: onButton != null,
                ),
                child: Stack(
                  children: [
                    if (onMove != null)
                      Positioned.fill(
                        child: Listener(
                          behavior: HitTestBehavior.opaque,
                          onPointerDown: (event) {
                            if (event.buttons == 1) onMove!();
                          },
                        ),
                      ),
                    part(
                      geometry.panel,
                      RotatedBox(
                        quarterTurns: landscape ? -1 : 0,
                        child: screen,
                      ),
                    ),
                    button(
                      Rect.fromCircle(center: geometry.home, radius: 6.9),
                      strings.homeButton,
                      3,
                    ),
                    button(
                      Rect.fromLTWH(geometry.sleep - 2, -1.4, 14, 7.4),
                      strings.sleepButton,
                      4,
                    ),
                    if (profile != DesktopGuest.ios3) ...[
                      button(geometry.volumeTarget(false), strings.volumeUp, 5),
                      button(
                        geometry.volumeTarget(true),
                        strings.volumeDown,
                        6,
                      ),
                    ],
                  ],
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

class _FrameGeometry {
  const _FrameGeometry(this.profile);

  final DesktopGuest profile;

  bool get tablet => profile == DesktopGuest.ios5;
  bool get older => profile == DesktopGuest.ios3;
  double get bodyWidth => tablet
      ? 189.7
      : older
      ? 61.8
      : 58.9;
  double get bodyHeight => tablet
      ? 242.8
      : older
      ? 110
      : profile.tall
      ? 111 + 49.4 * (profile.height - 960) / profile.width
      : 111;
  double get width => bodyWidth + 8;
  double get height => bodyHeight + 1.4;
  double get corner => tablet
      ? 10
      : older
      ? 9.6
      : 8.6;
  double get sleep => tablet
      ? bodyWidth - 26
      : older
      ? 11.5
      : 37;
  Rect get body => Rect.fromLTWH(0, 0, bodyWidth, bodyHeight);

  Rect get panel {
    final width = tablet ? 147.8 : 49.4;
    final height = width * profile.height / profile.width;
    final top = tablet
        ? (bodyHeight - height) / 2
        : older
        ? 16.4
        : 18.4;
    return Rect.fromLTWH((bodyWidth - width) / 2, top, width, height);
  }

  Offset get home => Offset(bodyWidth / 2, (panel.bottom + bodyHeight) / 2);

  Rect volumeTarget(bool lower) => tablet
      ? Rect.fromLTWH(bodyWidth - 3.8, lower ? 50 : 37, 7.8, 13)
      : Rect.fromLTWH(-4, lower ? 38.5 : 27.5, 7.8, 9);
}

class _FrameButton extends StatelessWidget {
  const _FrameButton({
    required this.label,
    required this.kind,
    required this.onButton,
  });

  final String label;
  final int kind;
  final void Function(int, bool)? onButton;

  @override
  Widget build(BuildContext context) {
    final send = onButton;
    if (send == null) return const SizedBox.shrink();
    return Semantics(
      label: label,
      button: true,
      onTap: () {
        send(kind, true);
        send(kind, false);
      },
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          excludeFromSemantics: true,
          onTapDown: (_) => send(kind, true),
          onTapUp: (_) => send(kind, false),
          onTapCancel: () => send(kind, false),
        ),
      ),
    );
  }
}

class _DeviceBody extends CustomPainter {
  const _DeviceBody({
    required this.geometry,
    required this.light,
    required this.active,
  });

  final _FrameGeometry geometry;

  final bool light;
  final bool active;

  @override
  void paint(Canvas canvas, Size size) {
    final scale = size.width / geometry.width;
    canvas.save();
    canvas.scale(scale);
    canvas.translate(4, 1.4);
    final paint = Paint();

    void rounded(Rect rect, double radius, Color color) {
      paint.color = color;
      canvas.drawRRect(
        RRect.fromRectAndRadius(rect, Radius.circular(radius)),
        paint,
      );
    }

    void metal(
      Rect rect,
      double radius,
      List<Color> colors, {
      bool horizontal = false,
    }) {
      paint.shader = uiGradient(rect, colors, horizontal: horizontal);
      rounded(rect, radius, Colors.white);
      paint.shader = null;
    }

    metal(Rect.fromLTWH(geometry.sleep, -1.4, 10, 2.4), .6, const [
      Color(0xff73777c),
      Color(0xffe6e9ed),
      Color(0xff565b62),
    ], horizontal: true);
    if (!geometry.older) {
      for (final lower in [false, true]) {
        final key = geometry.tablet
            ? Rect.fromLTWH(geometry.bodyWidth - 1, lower ? 51 : 38, 2.3, 11)
            : Rect.fromLTWH(-1.3, lower ? 40 : 29, 2.8, 6);
        metal(key, 1, const [
          Color(0xffe6e9ed),
          Color(0xff9ba2ac),
          Color(0xff4a4f57),
        ]);
      }
    }

    final body = geometry.body;
    final corner = geometry.corner;
    final lightHandheld = light && !geometry.tablet;
    paint.shader = LinearGradient(
      begin: Alignment.topLeft,
      end: Alignment.bottomRight,
      colors: lightHandheld
          ? const [Color(0xfffdfdfe), Color(0xffe5e7eb), Color(0xffc9cdd4)]
          : const [
              Color(0xfff4f5f7),
              Color(0xff757c85),
              Color(0xffe1e4e8),
              Color(0xff4d535c),
              Color(0xffd7dade),
            ],
    ).createShader(body);
    rounded(body, corner, Colors.white);
    paint.shader = null;
    if (!lightHandheld) {
      rounded(
        body.deflate(.8),
        corner - .8,
        light ? const Color(0xffb4b8bf) : const Color(0xff050608),
      );
    }
    final front = lightHandheld ? .65 : 1.4;
    metal(
      body.deflate(front),
      corner - front,
      light
          ? const [Color(0xffffffff), Color(0xfff6f6f4), Color(0xffeaebee)]
          : const [Color(0xff24262a), Color(0xff090a0c), Color(0xff010203)],
    );

    if (geometry.older || geometry.tablet) {
      final wideWindow = light && geometry.tablet;
      final window = geometry.panel.inflate(wideWindow ? 2.6 : .5);
      rounded(
        window,
        wideWindow ? 1.8 : .5,
        lightHandheld ? const Color(0xffb6bac1) : const Color(0xff2e3136),
      );
      rounded(window.deflate(.2), wideWindow ? 1.6 : .3, Colors.black);
    } else {
      final camera = Offset(geometry.bodyWidth / 2, 9);
      canvas.drawCircle(camera, 1.15, paint..color = const Color(0xff3b3f47));
      canvas.drawCircle(camera, .8, paint..color = const Color(0xff050810));
      canvas.drawCircle(
        camera.translate(-.25, -.2),
        .25,
        paint..color = const Color(0xff253e60),
      );
    }

    final home = geometry.home;
    canvas.drawCircle(
      home,
      5.3,
      paint..color = light ? const Color(0xffc4c8cf) : const Color(0xff42464d),
    );
    metal(
      Rect.fromCircle(center: home, radius: 4.95),
      4.95,
      light
          ? const [Color(0xffffffff), Color(0xfff0f1f4)]
          : const [Color(0xff08090b), Color(0xff22252b)],
    );
    paint
      ..color = light
          ? (active ? const Color(0xff7c828c) : const Color(0xffa9adb5))
          : (active ? const Color(0xff9da1a8) : const Color(0xff62666d))
      ..style = PaintingStyle.stroke
      ..strokeWidth = .35;
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromCenter(center: home, width: 3.6, height: 3.6),
        const Radius.circular(.65),
      ),
      paint,
    );
    canvas.restore();
  }

  Shader uiGradient(
    Rect rect,
    List<Color> colors, {
    required bool horizontal,
  }) => LinearGradient(
    begin: horizontal ? Alignment.centerLeft : Alignment.topCenter,
    end: horizontal ? Alignment.centerRight : Alignment.bottomCenter,
    colors: colors,
  ).createShader(rect);

  @override
  bool shouldRepaint(_DeviceBody oldDelegate) =>
      geometry.profile != oldDelegate.geometry.profile ||
      light != oldDelegate.light ||
      active != oldDelegate.active;
}
