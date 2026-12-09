import 'package:brighton/desktop_session.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('parses live performance and preserves unrelated diagnostics', () {
    final sample = DesktopPerformanceSample.parse(
      'brighton-performance 542.125 103.500',
    );
    expect(sample?.mips, 542.125);
    expect(sample?.cpu, 103.5);
    expect(DesktopPerformanceSample.parse('Brighton: booting'), isNull);
    expect(
      DesktopPerformanceSample.parse('brighton-performance 22.100 NaN'),
      isNull,
    );
  });

  test(
    'reads a split endpoint and frames across arbitrary pipe boundaries',
    () {
      final ports = <int>[];
      final frames = <DesktopFrame>[];
      final reader = DesktopFrames(onEndpoint: ports.add, onFrame: frames.add);

      reader.add([0x34, 0x12, 0x42]);
      expect(ports, isEmpty);
      reader.add([0x57, 2, 0, 2]);
      expect(ports, [0x1234]);
      reader.add([0, 1, 0, 0x7f]);
      expect(frames, isEmpty);
      reader.add([1, 2, 3, 4, 5, 6, 0xff, 1, 0, 1, 0, 0x80, 0, 0, 0]);
      reader.finish();

      expect(frames.map((frame) => (frame.width, frame.height)), [
        (2, 1),
        (1, 1),
      ]);
      expect(frames[0].pixels, [0x7f, 1, 2, 3, 4, 5, 6, 0xff]);
      expect(frames[1].pixels, [0x80, 0, 0, 0]);
    },
  );

  test('rejects invalid and truncated frame metadata', () {
    final reader = DesktopFrames(onEndpoint: (_) {}, onFrame: (_) {});
    reader.add([0x34, 0x12, 0x42, 0x57, 2, 0]);
    expect(() => reader.add([0, 0, 1, 0]), throwsFormatException);

    final truncated = DesktopFrames(onEndpoint: (_) {}, onFrame: (_) {});
    truncated.add([0x34, 0x12, 0x42, 0x57, 2, 0, 1, 0, 1, 0, 1]);
    expect(truncated.finish, throwsFormatException);
  });
}
