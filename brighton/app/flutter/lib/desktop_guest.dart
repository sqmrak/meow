import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

enum DesktopGuest {
  ios6('iOS 6.1.6', '10B500', 'iPod4,1', 640, 960),
  // both panel sizes share the same disk and device tree
  ios6tall('iOS 6.1.6 · 4″', '10B500', 'iPod4,1', 640, 1136),
  ios5('iOS 5.1.1', '9B206', 'iPad1,1', 768, 1024),
  ios3('iPhone OS 3.1.1', '7C145', 'iPod3,1', 320, 480);

  const DesktopGuest(
    this.release,
    this.build,
    this.device,
    this.width,
    this.height,
  );

  final String release, build, device;
  final int width, height;

  /// a 4-inch panel: the runtime is told its height
  bool get tall => height * 5 > width * 8;

  static Future<DesktopGuest> fromTree(
    File tree, {
    DesktopGuest? preferred,
  }) async {
    final input = await tree.open();
    try {
      final length = await input.length();
      if (length < 8 || length > 4 * 1024 * 1024) {
        throw const FormatException('invalid device tree size');
      }
      final bytes = await input.read(length);
      if (bytes.length != length)
        throw const FormatException('truncated device tree');
      final data = ByteData.sublistView(bytes);
      final count = data.getUint32(0, Endian.little);
      if (count > 1024 || count > (length - 8) ~/ 36) {
        throw const FormatException('invalid device tree property count');
      }
      String? model;
      var offset = 8;
      for (var index = 0; index < count; index++) {
        if (offset + 36 > length)
          throw const FormatException('truncated device tree property');
        final name = _string(bytes, offset, offset + 32);
        final size = data.getUint32(offset + 32, Endian.little) & 0x7fffffff;
        final start = offset + 36;
        offset = start + ((size + 3) & ~3);
        if (offset > length)
          throw const FormatException('truncated device tree value');
        if (name == 'model') {
          if (model != null || size == 0 || size > 64) {
            throw const FormatException('invalid device tree model');
          }
          model = _string(bytes, start, start + size);
        }
      }
      if (preferred != null && preferred.device == model) return preferred;
      for (final guest in values) {
        if (guest.device == model) return guest;
      }
      throw const FormatException('unsupported device tree model');
    } finally {
      await input.close();
    }
  }

  static String _string(Uint8List bytes, int start, int end) {
    var stop = start;
    while (stop < end && bytes[stop] != 0) {
      stop++;
    }
    return latin1.decode(Uint8List.sublistView(bytes, start, stop));
  }
}

String get desktopExecutableSuffix => Platform.isWindows ? '.exe' : '';

Directory? _checkoutFrom(Directory start) {
  var directory = start;
  while (true) {
    if (File('${directory.path}/scripts/prepare_ios.py').existsSync() &&
        File('${directory.path}/Package.swift').existsSync())
      return directory;
    final parent = directory.parent;
    if (parent.path == directory.path) return null;
    directory = parent;
  }
}

Directory? get _checkout =>
    _checkoutFrom(Directory.current.absolute) ??
    _checkoutFrom(File(Platform.resolvedExecutable).parent);

String defaultDesktopRuntime() {
  final bundled = '${File(Platform.resolvedExecutable).parent.path}/runtime';
  final checkout = _checkout;
  final candidates = [
    bundled,
    if (checkout != null) ...[
      '${checkout.path}/build/${Platform.operatingSystem}/bin',
      '${checkout.path}/.build/release',
    ],
  ];
  return candidates.firstWhere(
    (path) =>
        File('$path/brighton-desktop$desktopExecutableSuffix').existsSync(),
    orElse: () => bundled,
  );
}

Directory? desktopGuestData() {
  final env = Platform.environment;
  final override = env['BRIGHTON_DATA_DIR'];
  if (override != null && override.isNotEmpty)
    return Directory(override).absolute;
  final home = env['HOME'];
  final root = switch (Platform.operatingSystem) {
    'windows' => env['LOCALAPPDATA'] ?? env['APPDATA'],
    'macos' => home == null ? null : '$home/Library/Application Support',
    _ => env['XDG_DATA_HOME'] ?? (home == null ? null : '$home/.local/share'),
  };
  return root == null || root.isEmpty
      ? null
      : Directory('$root/brighton/guests').absolute;
}

const desktopGuestFiles = ['kernel.macho', 'tree.bin', 'disk.hfs'];

String? managedDesktopGuestPath(DesktopGuest profile, Directory? data) =>
    data == null ? null : '${data.path}/${profile.build}';

bool hasDesktopGuestFiles(String? path) =>
    path != null &&
    desktopGuestFiles.every((name) => File('$path/$name').existsSync());

Future<String> prepareDesktopGuest({
  required DesktopGuest profile,
  required String runtime,
  required void Function(String) log,
  required void Function(bool downloading) onPreparation,
  Directory? dataDirectory,
}) async {
  final data = dataDirectory ?? desktopGuestData();
  if (data == null)
    throw const FileSystemException('no Brighton guest data directory');
  final executable = File(
    '$runtime/brighton-desktop$desktopExecutableSuffix',
  ).absolute;
  if (!await executable.exists())
    throw FileSystemException('missing Brighton runtime', executable.path);
  await data.create(recursive: true);
  final path = managedDesktopGuestPath(profile, data)!;
  final lock = await File(
    '${data.path}/.prepare.lock',
  ).open(mode: FileMode.append);
  try {
    await lock.lock(FileLock.exclusive);
    if (await Directory(path).exists()) {
      if ((await DesktopGuest.fromTree(File('$path/tree.bin'))).device != profile.device) {
        throw FileSystemException(
          'guest profile does not match the saved disk',
          path,
        );
      }
      return path;
    }
    final prep = File(
      '$runtime/BrightonIOSPrep$desktopExecutableSuffix',
    ).absolute;
    if (!await prep.exists())
      throw FileSystemException('missing BrightonIOSPrep', prep.path);
    final bundled = File('$runtime/scripts/prepare_ios.py').absolute;
    final source = await bundled.exists()
        ? Directory(runtime).absolute
        : _checkout;
    if (source == null)
      throw FileSystemException(
        'missing runtime preparation scripts',
        bundled.path,
      );
    final python = Platform.environment['BRIGHTON_PYTHON'];
    final process = await Process.start(
      python ?? (Platform.isWindows ? 'py' : 'python3'),
      [
        if (python == null && Platform.isWindows) '-3',
        '-B',
        '${source.path}/scripts/prepare_ios.py',
        '--download',
        profile.build,
        '--cache',
        '${data.path}/firmware',
        '--executable',
        prep.path,
        '--resources',
        '${source.path}/ios-tools/prebuilt',
        path,
      ],
      environment: {
        'BRIGHTON_CYDIA_CACHE':
            Platform.environment['BRIGHTON_CYDIA_CACHE'] ??
            '${data.path}/cydia',
        'PYTHONUTF8': '1',
      },
    );
    final result = await Future.wait<Object?>([
      process.exitCode,
      process.stdout
          .transform(const Utf8Decoder(allowMalformed: true))
          .transform(const LineSplitter())
          .forEach((line) {
            switch (line) {
              case 'brighton-prepare download':
                onPreparation(true);
              case 'brighton-prepare disk':
                onPreparation(false);
              default:
                log('$line\n');
            }
          }),
      process.stderr
          .transform(const Utf8Decoder(allowMalformed: true))
          .forEach(log),
    ]);
    if (result.first != 0)
      throw StateError('BrightonIOSPrep exited with code ${result.first}');
    return path;
  } finally {
    await lock.close();
  }
}
