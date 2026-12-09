import 'package:brighton/desktop_frame.dart';
import 'package:brighton/desktop_guest.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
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
