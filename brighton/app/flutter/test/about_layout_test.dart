import 'package:brighton/about.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'About uses two columns on wide windows and stacks on narrow ones',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1200, 900);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      await tester.pumpWidget(const MaterialApp(home: BrightonAbout()));

      final brand = find.text('Brighton');
      final graphics = find.text('OpenGL ES');
      expect(
        tester.getCenter(brand).dx,
        lessThan(tester.getCenter(graphics).dx),
      );
      final bar = tester.widget<AppBar>(find.byType(AppBar));
      expect(bar.backgroundColor?.a, 1);
      expect(find.byType(CircleAvatar), findsOneWidget);

      tester.view.physicalSize = const Size(400, 900);
      await tester.pumpAndSettle();
      expect(
        tester.getRect(brand).bottom,
        lessThan(tester.getRect(graphics).top),
      );
      expect(tester.takeException(), isNull);
    },
  );
}
