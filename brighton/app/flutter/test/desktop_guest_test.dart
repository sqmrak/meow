import 'dart:io';
import 'dart:typed_data';

import 'package:brighton/desktop_guest.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('reads the prepared device tree for each desktop profile', () async {
    final directory = Directory.systemTemp.createTempSync('brighton-profile-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final tree = File('${directory.path}/tree.bin');
    for (final profile in DesktopGuest.values) {
      final bytes = Uint8List(52)
        ..setAll(8, 'model'.codeUnits)
        ..setAll(44, profile.device.codeUnits);
      ByteData.sublistView(bytes)
        ..setUint32(0, 1, Endian.little)
        ..setUint32(36 + 4, profile.device.length + 1, Endian.little);
      await tree.writeAsBytes(bytes);
      expect(await DesktopGuest.fromTree(tree, preferred: profile), profile);
      final disk = profile.tall ? DesktopGuest.ios6 : profile;
      expect(await DesktopGuest.fromTree(tree), disk);
      expect(
        await DesktopGuest.fromTree(tree, preferred: DesktopGuest.ios6tall),
        profile.device == DesktopGuest.ios6.device ? DesktopGuest.ios6tall : disk,
      );
    }
    await tree.writeAsBytes([1, 0, 0, 0]);
    await expectLater(DesktopGuest.fromTree(tree), throwsFormatException);
  });
}
