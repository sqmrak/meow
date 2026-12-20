import 'dart:io';

import 'package:brighton/desktop.dart';
import 'package:brighton/desktop_guest.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'a saved profile is ready while a profile missing files needs setup',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync(
        'brighton-disk-status-',
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      final guest = Directory('${directory.path}/10B500')..createSync();
      for (final name in desktopGuestFiles) {
        File('${guest.path}/$name').writeAsStringSync('test');
      }
      final preferences = File('${directory.path}/console.json');
      await tester.pumpWidget(
        MaterialApp(
          home: DesktopConsole(
            guestDataDirectory: directory,
            preferencesFile: preferences,
          ),
        ),
      );
      expect(find.text('Disk ready to start'), findsOneWidget);
      expect(find.text('640 × 960 · armv7'), findsOneWidget);
      expect(find.text('Disk has not been prepared'), findsNothing);
      expect(find.text('iOS setup'), findsNothing);

      File('${guest.path}/disk.hfs').deleteSync();
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(
        MaterialApp(
          home: DesktopConsole(
            guestDataDirectory: directory,
            preferencesFile: preferences,
          ),
        ),
      );
      expect(find.text('iOS setup'), findsOneWidget);
      expect(find.text('Disk ready to start'), findsNothing);
      expect(find.text('Disk has not been prepared'), findsOneWidget);
    },
  );
}
