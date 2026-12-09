import 'dart:io';

import 'package:brighton/desktop.dart';
import 'package:brighton/desktop_guest.dart';
import 'package:brighton/desktop_preferences.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('desktop preferences load old files and save reduced motion', () async {
    final directory = Directory.systemTemp.createTempSync('brighton-settings-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}/brighton/console.json');
    expect(await readDesktopPreferences(file), desktopDefaults);
    await file.parent.create(recursive: true);
    await file.writeAsString('{"light":false,"scale":100}');
    expect(await readDesktopPreferences(file), desktopDefaults);
    const changed = (
      light: true,
      reduceMotion: true,
      scale: 75,
      performance: false,
      profile: DesktopGuest.ios5,
      language: 'ru',
    );
    await writeDesktopPreferences(file, changed);
    expect(await readDesktopPreferences(file), changed);
  });

  testWidgets('desktop exposes the Android settings groups and About', (
    tester,
  ) async {
    final directory = Directory.systemTemp.createTempSync('brighton-settings-');
    addTearDown(() => directory.deleteSync(recursive: true));
    await tester.pumpWidget(
      MaterialApp(
        home: DesktopConsole(
          preferencesFile: File('${directory.path}/console.json'),
        ),
      ),
    );
    await tester.tap(find.byTooltip('Settings'));
    await tester.pumpAndSettle();
    expect(find.text('Settings'), findsOneWidget);
    expect(find.widgetWithText(SwitchListTile, 'Light theme'), findsOneWidget);
    final scale = find.widgetWithText(ListTile, 'Frame scale');
    await tester.ensureVisible(scale);
    await tester.pumpAndSettle();
    await tester.tap(scale);
    await tester.pumpAndSettle();
    expect(find.byType(Slider), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    final console = find.widgetWithText(ListTile, 'Brighton');
    await tester.drag(find.byType(ListView), const Offset(0, -450));
    await tester.pumpAndSettle();
    await tester.tap(console);
    await tester.pumpAndSettle();
    expect(find.text('ARMv7'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('settings reflow on resize and the motion switch applies', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(400, 900);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);

    final directory = Directory.systemTemp.createTempSync('brighton-settings-');
    addTearDown(() => directory.deleteSync(recursive: true));
    bool? reducedMotion;
    await tester.pumpWidget(
      MaterialApp(
        home: DesktopConsole(
          preferencesFile: File('${directory.path}/console.json'),
          onMotionChanged: (value) => reducedMotion = value,
        ),
      ),
    );
    await tester.tap(find.byTooltip('Settings'));
    await tester.pumpAndSettle();
    final display = find.text('Display');
    final path = find.byType(TextField).first;
    expect(
      tester.getTopLeft(display).dy,
      greaterThan(tester.getBottomLeft(path).dy),
    );

    tester.view.physicalSize = const Size(1120, 900);
    await tester.pumpAndSettle();
    expect(
      tester.getTopLeft(display).dx,
      greaterThan(tester.getTopRight(path).dx),
    );
    final motion = find.widgetWithText(SwitchListTile, 'Reduce motion');
    expect(tester.widget<SwitchListTile>(motion).value, isFalse);
    await tester.tap(motion);
    await tester.pumpAndSettle();
    expect(reducedMotion, isTrue);
    expect(tester.widget<SwitchListTile>(motion).value, isTrue);
    expect(tester.takeException(), isNull);
  });
}
