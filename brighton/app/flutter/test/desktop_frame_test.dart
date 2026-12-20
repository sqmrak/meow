import 'dart:ui' as ui;

import 'package:brighton/desktop_frame.dart';
import 'package:brighton/desktop_guest.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('only the panel rebuilds between rotations', (tester) async {
    final display = DesktopDisplay();
    addTearDown(display.dispose);
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder);
    final picture = recorder.endRecording();
    addTearDown(picture.dispose);
    var layouts = 0;
    for (var i = 0; i < 120; i++) {
      final image = i < 60
          ? picture.toImageSync(2, 3)
          : picture.toImageSync(3, 2);
      if (display.present(image)) {
        layouts++;
        await tester.pumpWidget(DesktopPanel(display: display));
      } else {
        await tester.pump();
      }
      expect(tester.widget<RawImage>(find.byType(RawImage)).image, same(image));
    }
    expect(layouts, 2);
    expect(display.present(null), isTrue);
    await tester.pump();
    expect(tester.widget<RawImage>(find.byType(RawImage)).image, isNull);
  });

  testWidgets(
    'desktop frames keep each panel ratio in both themes and rotations',
    (tester) async {
      const panelKey = ValueKey('panel');
      for (final profile in DesktopGuest.values) {
        for (final brightness in Brightness.values) {
          for (final landscape in [false, true]) {
            await tester.pumpWidget(
              MaterialApp(
                theme: ThemeData(brightness: brightness),
                home: Scaffold(
                  body: DesktopDeviceFrame(
                    profile: profile,
                    landscape: landscape,
                    screen: const SizedBox.expand(key: panelKey),
                    onButton: (_, _) {},
                  ),
                ),
              ),
            );
            final panel = tester.getRect(find.byKey(panelKey));
            final ratio = landscape
                ? profile.height / profile.width
                : profile.width / profile.height;
            expect(panel.width / panel.height, closeTo(ratio, .001));
            expect(find.bySemanticsLabel('Home'), findsOneWidget);
            expect(
              find.bySemanticsLabel('Volume up'),
              profile == DesktopGuest.ios3 ? findsNothing : findsOneWidget,
            );
            expect(tester.takeException(), isNull);
          }
        }
      }
    },
  );
}
