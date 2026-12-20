import 'dart:convert';
import 'dart:io';

import 'desktop_guest.dart';

typedef DesktopPreferences = ({
  bool light,
  bool reduceMotion,
  int scale,
  bool performance,
  DesktopGuest profile,
  String language,
});

const desktopDefaults = (
  light: false,
  reduceMotion: false,
  scale: 100,
  performance: true,
  profile: DesktopGuest.ios6,
  language: '',
);

File? desktopPreferencesFile() {
  final env = Platform.environment;
  final home = env['HOME'];
  final root = switch (Platform.operatingSystem) {
    'windows' => env['APPDATA'],
    'macos' => home == null ? null : '$home/Library/Application Support',
    _ => env['XDG_CONFIG_HOME'] ?? (home == null ? null : '$home/.config'),
  };
  return root == null || root.isEmpty
      ? null
      : File('$root/brighton/console.json');
}

Future<DesktopPreferences> readDesktopPreferences(File? file) async {
  if (file == null || !await file.exists()) return desktopDefaults;
  final data = jsonDecode(await file.readAsString());
  if (data is! Map<String, dynamic>) {
    throw const FormatException('invalid Brighton preferences');
  }
  return (
    light: data['light'] == true,
    reduceMotion: data['reduceMotion'] == true,
    scale: (data['scale'] as int? ?? desktopDefaults.scale).clamp(60, 100),
    language: switch (data['language']) {
      'en' => 'en',
      'ru' => 'ru',
      'zh' => 'zh',
      _ => '',
    },
    performance: data['performance'] as bool? ?? desktopDefaults.performance,
    profile: DesktopGuest.values.firstWhere(
      (guest) => guest.name == data['profile'],
      orElse: () => DesktopGuest.values.firstWhere(
        (guest) => guest.build == data['profile'],
        orElse: () => desktopDefaults.profile,
      ),
    ),
  );
}

Future<void> writeDesktopPreferences(
  File? file,
  DesktopPreferences value,
) async {
  if (file == null) {
    throw const FileSystemException('no configuration directory');
  }
  await file.parent.create(recursive: true);
  final staging = await file.parent.createTemp('.console-');
  try {
    final pending = File('${staging.path}/console.json');
    await pending.writeAsString(
      jsonEncode({
        'light': value.light,
        'reduceMotion': value.reduceMotion,
        'scale': value.scale,
        'performance': value.performance,
        'profile': value.profile.name,
        'language': value.language,
      }),
      flush: true,
    );
    await pending.rename(file.path);
  } finally {
    await staging.delete(recursive: true);
  }
}
