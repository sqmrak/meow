import 'package:brighton/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'desktop logs open a page with copy disabled when empty',
    (tester) async {
      await tester.pumpWidget(const BrightonApp());
      await tester.tap(find.byTooltip('More options'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Logs'));
      await tester.pumpAndSettle();

      expect(find.text('No logs yet.'), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);
      final copy = find.widgetWithIcon(IconButton, Icons.copy_rounded);
      expect(tester.widget<IconButton>(copy).onPressed, isNull);
    },
    variant: const TargetPlatformVariant({TargetPlatform.linux}),
  );

  testWidgets(
    'desktop places the screen beside setup on wide windows',
    (tester) async {
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.view.devicePixelRatio = 1;

      tester.view.physicalSize = const Size(1400, 780);
      await tester.pumpWidget(const BrightonApp());

      final screen = find.bySemanticsLabel('iOS screen');
      final panel = find.descendant(
        of: screen,
        matching: find.byWidgetPredicate(
          (widget) => widget is ColoredBox && widget.color == Colors.black,
        ),
      );
      expect(panel, findsOneWidget);
      expect(
        find.descendant(of: panel, matching: find.byType(Text)),
        findsNothing,
      );
      final setup = find.text('iOS 6.1.6 · 10B500');
      expect(
        tester.getRect(screen).right,
        lessThan(tester.getRect(setup).left),
      );
      final title = find.text('brighton');
      expect(
        tester.getRect(title).left,
        greaterThan(tester.getRect(screen).right),
      );
      expect(tester.getRect(title).bottom, lessThan(tester.getRect(setup).top));
      final start = find.text('Start');
      expect(start, findsOneWidget);
      expect(
        tester.getRect(find.text('iOS setup')).bottom,
        lessThan(tester.getRect(start).top),
      );

      tester.view.physicalSize = const Size(600, 780);
      await tester.pump();
      expect(
        tester.getRect(screen).bottom,
        lessThan(tester.getRect(setup).top),
      );
      expect(
        tester.getRect(find.byType(AppBar)).contains(tester.getCenter(title)),
        isTrue,
      );
      tester.view.physicalSize = const Size(610, 404);
      await tester.pumpAndSettle();
      expect(screen, findsNothing);
      expect(start.hitTestable(), findsOneWidget);

      tester.view.physicalSize = const Size(400, 360);
      await tester.pumpAndSettle();
      expect(screen, findsNothing);
      await tester.ensureVisible(start);
      await tester.pumpAndSettle();
      expect(start.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.linux,
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );
}
