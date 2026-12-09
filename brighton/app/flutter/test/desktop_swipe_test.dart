import 'dart:ui';

import 'package:brighton/desktop_swipe.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('scroll deltas create a continuous eased drag and release', (
    tester,
  ) async {
    final events = <(int, Offset)>[];
    final swipe = DesktopSwipe((kind, point) => events.add((kind, point)));
    addTearDown(swipe.finish);
    const panel = Size(320, 480);
    swipe.add(const Offset(150, 200), const Offset(0, -40), panel);
    swipe.add(const Offset(152, 205), const Offset(0, -20), panel);
    expect(events, [(0, const Offset(150, 200))]);
    await tester.pump(const Duration(milliseconds: 16));
    expect(events.last, (1, const Offset(150, 185)));
    await tester.pump(const Duration(milliseconds: 16));
    expect(events.last, (1, const Offset(150, 173.75)));
    await tester.pump(const Duration(milliseconds: 400));
    expect(events.last.$1, 2);
    expect(events.last.$2.dy, closeTo(140, .001));
    expect(events.where((event) => event.$1 == 0), hasLength(1));
  });

  testWidgets(
    'a swipe recovers from the panel edge without dropping scroll distance',
    (tester) async {
      final events = <(int, Offset)>[];
      final swipe = DesktopSwipe((kind, point) => events.add((kind, point)));
      addTearDown(swipe.finish);
      swipe.add(
        const Offset(20, 200),
        const Offset(-105, 0),
        const Size(320, 480),
      );
      await tester.pump(const Duration(milliseconds: 600));
      expect(events.where((event) => event.$1 == 0), hasLength(2));
      expect(events.last.$1, 2);
      expect(events.last.$2.dx, closeTo(23, .001));
      expect(events.every((event) => event.$2.dx >= 0), isTrue);
    },
  );
}
