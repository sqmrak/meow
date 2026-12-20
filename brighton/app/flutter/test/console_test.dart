import 'dart:convert';

import 'package:brighton/chrome.dart';
import 'package:brighton/localization.dart';
import 'package:brighton/main.dart';
import 'package:brighton/motion.dart';
import 'package:brighton/terminal.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

final _appIcon = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGNgAAIA'
  'AAUAAXpeqz8AAAAASUVORK5CYII=',
);

void main() {
  final dispatcher =
      TestWidgetsFlutterBinding.ensureInitialized().platformDispatcher;
  setUp(() => dispatcher.localesTestValue = const [Locale('ru')]);
  tearDown(dispatcher.clearLocalesTestValue);

  for (final (locale, setup, settings) in [
    (const Locale('en', 'GB'), 'Set up iOS', 'Settings'),
    (const Locale('zh', 'CN'), '设置 iOS', '设置'),
    (const Locale('ru', 'RU'), 'Подготовить iOS', 'Настройки'),
    (const Locale('de', 'DE'), 'Set up iOS', 'Settings'),
  ]) {
    testWidgets('console selects the language for $locale', (tester) async {
      dispatcher.localesTestValue = [locale];
      const status = 'dev.brighton.app/status';
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        const MethodChannel(status),
        (_) async => null,
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          const MethodChannel(status),
          null,
        ),
      );

      await tester.pumpWidget(const BrightonApp());
      await messenger.handlePlatformMessage(
        status,
        const StandardMethodCodec().encodeSuccessEnvelope({'fileMask': 0}),
        (_) {},
      );
      await tester.pumpAndSettle();

      expect(find.text(setup), findsOneWidget);
      expect(find.byTooltip(settings), findsOneWidget);
      if (locale.languageCode == 'zh') {
        final title = tester.element(find.text(setup));
        final style = Theme.of(title).textTheme.titleLarge!;
        expect(style.fontFamily, 'Rubik');
        expect(style.fontFamilyFallback, contains('Brighton Sans SC'));
      }
    });
  }

  testWidgets('Android applies the saved motion preference to its routes', (
    tester,
  ) async {
    const status = 'dev.brighton.app/status';
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel(status),
      (_) async => null,
    );
    addTearDown(
      () =>
          messenger.setMockMethodCallHandler(const MethodChannel(status), null),
    );

    await tester.pumpWidget(const BrightonApp());
    final scaffold = find.byType(Scaffold);
    for (final reduced in [true, false]) {
      await messenger.handlePlatformMessage(
        status,
        const StandardMethodCodec().encodeSuccessEnvelope({
          'fileMask': 0,
          'reduceMotion': reduced,
        }),
        (_) {},
      );
      await tester.pumpAndSettle();
      expect(MediaQuery.disableAnimationsOf(tester.element(scaffold)), reduced);
    }
  });

  testWidgets('MIPS transitions smoothly and respects reduced motion', (
    tester,
  ) async {
    double? displayed;
    Widget sample(double mips, {bool reduced = false}) => MediaQuery(
      data: MediaQueryData(disableAnimations: reduced),
      child: BrightonMipsTransition(
        mips: mips,
        builder: (value) {
          displayed = value;
          return const SizedBox.shrink();
        },
      ),
    );
    await tester.pumpWidget(sample(100));
    expect(displayed, 100);
    await tester.pumpWidget(sample(300));
    await tester.pump(const Duration(milliseconds: 100));
    expect(displayed, allOf(greaterThan(100), lessThan(300)));
    await tester.pump(const Duration(milliseconds: 300));
    expect(displayed, 300);
    await tester.pumpWidget(sample(150, reduced: true));
    expect(displayed, 150);
  });

  testWidgets('the tablet frame sits next to launch controls', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.viewPadding = const FakeViewPadding(top: 24, bottom: 24);
    tester.view.physicalSize = const Size(390, 844);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetViewPadding);
    addTearDown(tester.view.resetPhysicalSize);

    const status = 'dev.brighton.app/status';
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel(status),
      (_) async => null,
    );
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
      call,
    ) async {
      if (call.method == 'create') return 123;
      if (call.method == 'resize') return call.arguments;
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(const MethodChannel(status), null);
      messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
    });

    await tester.pumpWidget(const BrightonApp());
    const frameAspect = 197.7 / 244.2;
    await messenger.handlePlatformMessage(
      status,
      const StandardMethodCodec().encodeSuccessEnvelope({
        'fileMask': 7,
        'frameAspect': frameAspect,
        'panelAspect': 3 / 4,
        'panelResolution': '768 × 1024',
        'guestRelease': 'iOS 5.1.1',
      }),
      (_) {},
    );

    for (final size in [const Size(390, 844), const Size(800, 1120)]) {
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      final frame = tester.getRect(find.byType(AndroidView));
      final card = tester.getRect(find.byType(BrightonConsoleCard));
      expect(find.byType(BrightonConsoleStatus), findsNothing);
      final launch = tester.getRect(find.text('Запуск').hitTestable());
      expect(card.top - frame.bottom, inInclusiveRange(8, 24));
      expect(frame.width / frame.height, closeTo(frameAspect, .001));
      expect(frame.width, greaterThan(size.width * .8));
      expect(launch.bottom, lessThan(size.height - 24));
    }
  });

  testWidgets('guest status controls the action on a narrow screen', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 560);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    tester.view.viewPadding = const FakeViewPadding(bottom: 24);
    addTearDown(tester.view.resetViewPadding);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    const status = 'dev.brighton.app/status';
    const commands = MethodChannel('dev.brighton.app/commands');
    const codec = StandardMethodCodec();
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(
      const MethodChannel(status),
      (_) async => null,
    );
    messenger.setMockMethodCallHandler(commands, (call) async {
      calls.add(call);
      if (call.method == 'settings') {
        return {
          'guest': 0,
          'capacity': 2,
          'flags': 63,
          'profiles': [
            {'label': 'iOS 6.1.6', 'flags': 63},
          ],
        };
      }
      return null;
    });

    await tester.pumpWidget(const BrightonApp());

    Future<void> sendStatus({
      required int fileMask,
      bool busy = false,
      String? message = 'Состояние диска',
    }) async {
      await messenger.handlePlatformMessage(
        status,
        codec.encodeSuccessEnvelope({
          'message': message,
          'fileMask': fileMask,
          'panelResolution': '640 × 960',
          'guestRelease': 'iOS 6.1.6 (10B500)',
          'busy': busy,
          'percent': busy ? 50 : -1,
        }),
        (_) {},
      );
      await tester.pump();
    }

    Future<void> selectPreparation() async {
      await tester.pumpAndSettle();
      final button = find.text('Подготовить iOS');
      await tester.tap(button);
      await tester.pumpAndSettle();
    }

    await sendStatus(fileMask: 0);
    final setupInfo = find.byType(BrightonConsoleInfo);
    expect(
      find.descendant(of: setupInfo, matching: find.text('iOS 6.1.6 (10B500)')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: setupInfo, matching: find.text('640 × 960')),
      findsOneWidget,
    );
    expect(find.byType(ListView), findsNothing);
    expect(find.byType(BackdropFilter), findsNothing);
    final prepareButton = find.text('Подготовить iOS');
    final preparePosition = tester.getCenter(prepareButton);
    await tester.drag(
      find.byType(SingleChildScrollView),
      const Offset(0, -180),
    );
    await tester.pumpAndSettle();
    expect(tester.getCenter(prepareButton), preparePosition);
    final title = find.text('brighton');
    final toolbar = find.byType(AppBar);
    expect(find.descendant(of: toolbar, matching: title), findsOneWidget);
    expect(
      find.ancestor(of: title, matching: find.byType(ShaderMask)),
      findsOneWidget,
    );
    expect(tester.getRect(toolbar).contains(tester.getCenter(title)), isTrue);
    expect(find.text('by sqmrak :3'), findsOneWidget);
    await tester.pumpAndSettle();
    await tester.tap(prepareButton);
    await selectPreparation();
    expect(calls.last.method, 'prepareOptions');
    expect((calls.last.arguments as Map)['replace'], false);

    await sendStatus(fileMask: 0, busy: true);
    expect(find.text('Выполняется операция'), findsOneWidget);
    expect(
      tester
          .widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
          .value,
      0.5,
    );
    expect(find.text('Запуск'), findsNothing);

    await sendStatus(fileMask: 7, message: null);
    final launch = tester.getCenter(find.text('Запуск'));
    expect(launch.dx, lessThan(tester.getCenter(find.text('640 × 960')).dx));
    final appBar = tester.widget<AppBar>(find.byType(AppBar));
    expect(appBar.backgroundColor?.a, 0);
    expect(appBar.forceMaterialTransparency, isTrue);
    expect(
      launch.dx,
      lessThan(tester.getCenter(find.text('iOS 6.1.6 (10B500)')).dx),
    );
    expect(appBar.flexibleSpace, isNull);
    final settingsButton = appBar.actions!.whereType<IconButton>().single;
    expect(settingsButton.style?.backgroundColor, isNull);
    for (final status in [
      'Готово к запуску',
      'Устройство остановлено, диск сохранён',
    ]) {
      expect(find.text(status), findsNothing);
    }
    await tester.pumpAndSettle();
    await tester.tap(find.text('Запуск'));
    expect(calls.last.method, 'start');

    await sendStatus(fileMask: 1);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Подготовить iOS'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Заменить'));
    await tester.pumpAndSettle();
    await selectPreparation();
    expect(calls.last.method, 'prepareOptions');
    expect((calls.last.arguments as Map)['replace'], true);
    tester.view.physicalSize = const Size(1200, 800);
    await tester.pumpAndSettle();
    expect(tester.getRect(toolbar).contains(tester.getCenter(title)), isFalse);
    expect(
      tester.getRect(title).bottom,
      lessThan(tester.getRect(find.byType(BrightonConsoleCard)).top),
    );
    expect(tester.getRect(toolbar).height, greaterThan(56));
    expect(tester.takeException(), isNull);
  });

  testWidgets('status follows both themes without recreating the live view', (
    tester,
  ) async {
    const status = 'dev.brighton.app/status';
    const statusChannel = MethodChannel(status);
    final messenger = tester.binding.defaultBinaryMessenger;
    var displayCreations = 0;
    messenger.setMockMethodCallHandler(statusChannel, (_) async => null);
    messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
      call,
    ) async {
      if (call.method == 'create') {
        displayCreations++;
        return 123;
      }
      if (call.method == 'resize') return call.arguments;
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(statusChannel, null);
      messenger.setMockMethodCallHandler(SystemChannels.platform_views, null);
    });

    await tester.pumpWidget(const BrightonApp());
    for (final (running, light) in [
      (false, true),
      (true, true),
      (true, false),
      (true, true),
    ]) {
      await messenger.handlePlatformMessage(
        status,
        const StandardMethodCodec().encodeSuccessEnvelope({
          'fileMask': 7,
          'frameAspect': .60,
          'running': running,
          'hasSession': running,
          'light': light,
          'message': 'Сообщение',
        }),
        (_) {},
      );
      await tester.pumpAndSettle();
      final label = find.text('Сообщение');
      final colors = Theme.of(tester.element(label)).colorScheme;
      expect(colors.brightness, light ? Brightness.light : Brightness.dark);
      final box = tester.widget<DecoratedBox>(
        find.ancestor(of: label, matching: find.byType(DecoratedBox)).first,
      );
      final fill = (box.decoration as BoxDecoration).color;
      expect(fill, colors.surfaceContainerHigh);
      expect(
        tester.widget<Text>(find.text('Сообщение')).style?.color,
        colors.onSurfaceVariant,
      );
      expect(displayCreations, running ? 2 : 1);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('iOS setup keeps one progress dialog until preparation ends', (
    tester,
  ) async {
    const status = 'dev.brighton.app/status';
    const commands = MethodChannel('dev.brighton.app/commands');
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <String>[];
    messenger.setMockMethodCallHandler(
      const MethodChannel(status),
      (_) async => null,
    );
    messenger.setMockMethodCallHandler(commands, (call) async {
      calls.add(call.method);
      return call.method == 'about' ? {'icon': _appIcon} : null;
    });

    await tester.pumpWidget(const BrightonApp());
    Future<void> send(
      int step,
      int percent, {
      bool installing = false,
      bool keyChanged = false,
    }) async {
      await messenger.handlePlatformMessage(
        status,
        const StandardMethodCodec().encodeSuccessEnvelope({
          'busy': step != 0,
          'preparing': step != 0,
          'step': step,
          'installingFiles': installing,
          if (installing) 'installIcon': _appIcon,
          if (keyChanged) 'installError': 'SSH error',
          'installKeyChanged': keyChanged,
          'percent': percent,
          'message': 'Сообщение',
        }),
        (_) {},
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
    }

    final dialog = find.byType(AlertDialog);
    await send(1, 25);
    expect(dialog, findsOneWidget);
    expect(find.byType(BackdropFilter), findsOneWidget);
    expect(
      find.descendant(of: dialog, matching: find.byType(Image)),
      findsOneWidget,
    );
    expect(find.text('25 %'), findsOneWidget);
    await send(1, 72);
    expect(find.text('72 %'), findsOneWidget);
    expect(calls, ['about']);
    await tester.tap(find.text('Отменить подготовку').last);
    expect(calls, ['about', 'stop']);
    await send(2, -1);
    expect(dialog, findsOneWidget);
    expect(find.text('2 из 4 · Проверка архива'), findsOneWidget);
    expect(find.text('72 %'), findsNothing);
    await send(3, -1);
    expect(find.text('3 из 4 · Извлечение файлов'), findsOneWidget);
    await send(4, -1);
    expect(find.text('4 из 4 · Подготовка диска'), findsOneWidget);
    expect(calls, ['about', 'stop']);
    await send(0, -1);
    expect(dialog, findsNothing);
    await send(0, -1, installing: true);
    expect(dialog, findsOneWidget);
    final installTitle = find.text('Установка приложений и пакетов');
    final installIcon = find.descendant(
      of: dialog,
      matching: find.byType(Image),
    );
    expect(
      tester.getCenter(installIcon).dx,
      lessThan(tester.getCenter(installTitle).dx),
    );
    expect(find.text('Отменить подготовку'), findsNothing);
    await send(0, -1, keyChanged: true);
    expect(calls, ['about', 'stop']);
    await tester.tap(find.text('Сбросить ключ'));
    await tester.pumpAndSettle();
    expect(calls, ['about', 'stop', 'retryInstallWithNewKey']);
    expect(dialog, findsNothing);
  });

  for (final live in [false, true]) {
    testWidgets('installed apps show icons and a fallback (running: $live)', (
      tester,
    ) async {
      const commands = MethodChannel('dev.brighton.app/commands');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        const MethodChannel('dev.brighton.app/status'),
        (_) async => null,
      );
      messenger.setMockMethodCallHandler(commands, (call) async {
        return switch (call.method) {
          'settings' => {
            'files': 7,
            'busy': false,
            'hasSession': live,
            'terminal': live,
          },
          'deviceProfiles' => [
            {
              'id': 'default',
              'name': '',
              'release': live ? 'iPhone OS 3.1.1' : 'iOS 6.1.6',
              'bytes': 16 << 30,
              'selected': true,
              'ready': true,
            },
          ],
          'diskReport' => [
            {
              'name': 'Example',
              'id': 'dev.example',
              'version': '2.0',
              'folder': 'Example.app',
              'canRemove': !live,
              'icon': _appIcon,
            },
            {'name': 'Protected', 'id': 'dev.protected', 'protected': true},
            for (var index = 1; index <= 16; index++)
              {'name': 'App $index', 'id': 'dev.app$index', 'protected': true},
          ],
          _ => null,
        };
      });

      await tester.pumpWidget(const BrightonApp());
      await tester.tap(find.byTooltip('Настройки'));
      await tester.pumpAndSettle();
      final developer = find.text('Настройки разработчика');
      await tester.scrollUntilVisible(developer, 240);
      expect(developer, findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('Профили устройств').hitTestable(),
        -240,
      );
      expect(find.text('Установить Cydia'), findsNothing);
      expect(find.text('Часовой пояс Android'), findsNothing);
      final row = find.text('Установленные приложения');
      expect(row, findsNothing);
      await tester.tap(find.text('Профили устройств'));
      await tester.pumpAndSettle();
      expect(
        find.text(live ? 'iPhone OS 3.1.1 · 16 ГиБ' : 'iOS 6.1.6 · 16 ГиБ'),
        findsOneWidget,
      );
      await tester.tap(find.text('Приложения и файлы'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(row.hitTestable(), 240);
      await tester.tap(row);
      await tester.pumpAndSettle();
      final example = find.widgetWithText(ListTile, 'Example');
      final protected = find.widgetWithText(ListTile, 'Protected');
      expect(find.text('dev.example · 2.0'), findsOneWidget);
      final dialog = find.byType(AlertDialog);
      expect(dialog, findsOneWidget);
      final title = find.descendant(
        of: dialog,
        matching: find.text('Установленные приложения'),
      );
      expect(
        tester.getTopLeft(example).dy,
        greaterThan(tester.getBottomLeft(title).dy),
      );
      expect(
        find.descendant(of: example, matching: find.byType(Image)),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: example,
          matching: find.byIcon(Icons.delete_outline),
        ),
        live ? findsNothing : findsOneWidget,
      );
      expect(
        find.descendant(
          of: protected,
          matching: find.byIcon(Icons.apps_rounded),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(of: protected, matching: find.byType(IconButton)),
        findsNothing,
      );
      await tester.scrollUntilVisible(
        find.text('App 16'),
        180,
        scrollable: find.descendant(
          of: dialog,
          matching: find.byType(Scrollable),
        ),
      );
      expect(title.hitTestable(), findsOneWidget);
      expect(find.text('App 16').hitTestable(), findsOneWidget);
      await tester.tap(
        find.descendant(of: dialog, matching: find.byIcon(Icons.close_rounded)),
      );
      await tester.pumpAndSettle();
      expect(dialog, findsNothing);
      expect(find.text('Профили устройств'), findsOneWidget);
    });
  }
  testWidgets(
    'terminal uses JetBrains Mono and sends input on a narrow screen',
    (tester) async {
      tester.view.physicalSize = const Size(320, 560);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      const terminal = 'dev.brighton.app/terminal';
      const commands = MethodChannel('dev.brighton.app/commands');
      final messenger = tester.binding.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(
        const MethodChannel(terminal),
        (_) async => null,
      );
      messenger.setMockMethodCallHandler(commands, (call) async {
        calls.add(call);
        return null;
      });
      await tester.pumpWidget(
        const MaterialApp(
          localizationsDelegates: BrightonStrings.localizationsDelegates,
          supportedLocales: BrightonStrings.supportedLocales,
          home: BrightonTerminal(commands: commands, fontSize: 14),
        ),
      );
      await messenger.handlePlatformMessage(
        terminal,
        const StandardMethodCodec().encodeSuccessEnvelope({
          'state': 'CONNECTED',
          'message': '',
          'text': 'root#',
        }),
        (_) {},
      );
      await tester.pumpAndSettle();
      final output = tester.widget<SelectableText>(find.byType(SelectableText));
      expect(output.style?.fontFamily, 'JetBrainsMono');
      expect(calls.any((call) => call.method == 'terminalResize'), isTrue);
      await tester.enterText(find.byType(TextField), 'pwd');
      await tester.tap(find.byTooltip('Отправить'));
      expect(calls.last.method, 'terminalWrite');
      expect(calls.last.arguments, 'pwd\r');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('device profiles can be created, renamed and selected', (
    tester,
  ) async {
    const commands = MethodChannel('dev.brighton.app/commands');
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    final profiles = <Map<String, Object>>[
      {
        'id': 'default',
        'name': '',
        'release': 'iOS 6.1.6',
        'bytes': (1536 << 20),
        'selected': true,
      },
    ];
    messenger.setMockMethodCallHandler(
      const MethodChannel('dev.brighton.app/status'),
      (_) async => null,
    );
    messenger.setMockMethodCallHandler(commands, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'settings':
          return {
            'files': 7,
            'diskSize': (1536 << 20),
            'busy': false,
            'hasSession': false,
            'guest': 0,
            'capacity': 2,
            'profiles': [
              {'label': 'iOS 6.1.6'},
              {'label': 'iOS 5.1.1'},
            ],
          };
        case 'deviceProfiles':
          return profiles;
        case 'createProfile':
          profiles[0]['selected'] = false;
          profiles.add({
            'id': 'tablet',
            'name': call.arguments['name'] as String,
            'release': 'iOS 5.1.1',
            'bytes': (4 << 30),
            'selected': true,
          });
        case 'renameProfile':
          profiles[1]['name'] = call.arguments['name'] as String;
        case 'selectProfile':
          profiles[0]['selected'] = true;
          profiles[1]['selected'] = false;
      }
      return null;
    });

    await tester.pumpWidget(const BrightonApp());
    await tester.tap(find.byTooltip('Настройки'));
    await tester.pumpAndSettle();
    expect(find.text('1,5 ГиБ'), findsOneWidget);
    await tester.tap(find.text('Профили устройств'));
    await tester.pumpAndSettle();
    expect(find.text('iOS 6.1.6 · 1,5 ГиБ'), findsOneWidget);
    await tester.tap(find.byTooltip('Новый профиль'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Сохранить'));
    await tester.pumpAndSettle();
    expect(find.text('Введите название профиля'), findsOneWidget);
    await tester.enterText(find.byType(TextFormField), 'Планшет');
    await tester.tap(find.byType(DropdownButton<int>).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('iOS 5.1.1').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Сохранить'));
    await tester.pumpAndSettle();
    expect(
      calls.singleWhere((call) => call.method == 'createProfile').arguments,
      {'name': 'Планшет', 'guest': 1, 'capacity': 2},
    );
    expect(find.text('iOS 5.1.1 · 4 ГиБ'), findsOneWidget);
    final tablet = find.widgetWithText(ListTile, 'Планшет');
    expect(tester.widget<ListTile>(tablet).selected, isTrue);
    await tester.tap(
      find.descendant(
        of: tablet,
        matching: find.byTooltip('Переименовать профиль'),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), 'Старые игры');
    await tester.tap(find.text('Сохранить'));
    await tester.pumpAndSettle();
    expect(find.text('Старые игры'), findsOneWidget);
    await tester.tap(find.text('Основной профиль'));
    await tester.pumpAndSettle();
    expect(
      calls.lastWhere((call) => call.method == 'selectProfile').arguments,
      'default',
    );
    expect(
      tester
          .widget<ListTile>(find.widgetWithText(ListTile, 'Основной профиль'))
          .selected,
      isTrue,
    );
  });

  testWidgets('journal copies the current log and disables copy when empty', (
    tester,
  ) async {
    const commands = MethodChannel('dev.brighton.app/commands');
    const status = MethodChannel('dev.brighton.app/status');
    final messenger = tester.binding.defaultBinaryMessenger;
    const rawLog = 'boot: first line\nlast line\n';
    var log = rawLog;
    String? copied;
    messenger.setMockMethodCallHandler(status, (_) async => null);
    messenger.setMockMethodCallHandler(commands, (call) async {
      return call.method == 'log' ? log : null;
    });
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(() {
      messenger.setMockMethodCallHandler(status, null);
      messenger.setMockMethodCallHandler(commands, null);
      messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    });

    await tester.pumpWidget(const BrightonApp());
    await messenger.handlePlatformMessage(
      status.name,
      const StandardMethodCodec().encodeSuccessEnvelope({'fileMask': 0}),
      (_) {},
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Дополнительно'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Логи'));
    await tester.pumpAndSettle();

    final copy = find.widgetWithIcon(IconButton, Icons.copy_rounded);
    await tester.tap(copy);
    await tester.pumpAndSettle();
    expect(copied, rawLog);
    expect(find.text('Логи скопированы'), findsOneWidget);

    log = '';
    await tester.tap(find.widgetWithIcon(IconButton, Icons.refresh_rounded));
    await tester.pumpAndSettle();
    expect(tester.widget<IconButton>(copy).onPressed, isNull);
  });

  testWidgets('about shows the installed version and opens developer links', (
    tester,
  ) async {
    const commands = MethodChannel('dev.brighton.app/commands');
    final messenger = tester.binding.defaultBinaryMessenger;
    final calls = <String>[];
    messenger.setMockMethodCallHandler(
      const MethodChannel('dev.brighton.app/status'),
      (_) async => null,
    );
    messenger.setMockMethodCallHandler(commands, (call) async {
      calls.add(call.method);
      return call.method == 'about'
          ? {'name': 'v2.0.0-stable', 'build': 2}
          : null;
    });

    await tester.pumpWidget(const BrightonApp());
    await tester.tap(find.byTooltip('Дополнительно'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('Логи'), findsOneWidget);
    await tester.tap(find.text('О приложении'));
    await tester.pumpAndSettle();
    expect(find.text('v2.0.0-stable'), findsOneWidget);
    expect(find.text('v2.0.0-stable (2)'), findsNothing);
    final telegram = find.text('t.me/sqmrakdev');
    await tester.scrollUntilVisible(telegram, 220);
    expect(find.text('sqmrak'), findsOneWidget);
    await tester.pumpAndSettle();
    await tester.tap(telegram);
    final github = find.text('github.com/sqmrak');
    await tester.ensureVisible(github);
    await tester.tap(github);
    expect(calls, ['about', 'telegram', 'github']);
  });
  testWidgets(
    'settings submit the selected preparation profile and supported options',
    (tester) async {
      tester.view.viewPadding = const FakeViewPadding(top: 32);
      tester.view.padding = const FakeViewPadding(top: 32);
      addTearDown(tester.view.resetViewPadding);
      addTearDown(tester.view.resetPadding);

      const commands = MethodChannel('dev.brighton.app/commands');
      final messenger = tester.binding.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(
        const MethodChannel('dev.brighton.app/status'),
        (_) async => null,
      );
      messenger.setMockMethodCallHandler(commands, (call) async {
        calls.add(call);
        if (call.method != 'settings') return null;
        return {
          'busy': false,
          'hasSession': false,
          'files': 0,
          'message': 'Устройство запущено',
          'guest': 0,
          'capacity': 2,
          'flags': 63,
          'deviceScale': 100,
          'terminalFont': 14,
          'profiles': [
            {'label': 'iOS 6.1.6', 'flags': 63},
            {'label': 'iOS 5.1.1', 'build': '9B206', 'flags': 63},
            {'label': 'iPhone OS 3.1.1', 'build': '7C145', 'flags': 63},
          ],
        };
      });

      await tester.pumpWidget(const BrightonApp());
      expect(find.text('brighton'), findsOneWidget);
      await tester.tap(find.byTooltip('Настройки'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.text('Настройки'), findsOneWidget);
      expect(find.text('Устройство запущено'), findsNothing);
      expect(find.byType(BackButton), findsOneWidget);
      final settingsBar = find.byType(AppBar);
      expect(tester.widget<AppBar>(settingsBar).toolbarHeight, 64);
      expect(
        tester.getTopLeft(find.byType(ListView)).dy,
        tester.getBottomLeft(settingsBar).dy,
      );
      final filter = find.descendant(
        of: settingsBar,
        matching: find.byType(BackdropFilter),
      );
      expect(filter, findsNothing);
      expect(tester.widget<AppBar>(settingsBar).backgroundColor?.a, 1);
      expect(find.text('Журнал вместо заставки iOS'), findsNothing);
      await tester.tap(find.text('Подготовить iOS'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(find.text('iOS 5.1.1'), findsOneWidget);
      expect(
        tester.getTopLeft(find.byType(ListView)).dy,
        tester.getBottomLeft(find.byType(AppBar)).dy,
      );
      expect(find.text('7C145'), findsOneWidget);
      expect(find.textContaining('Экспериментально'), findsNothing);
      await tester.tap(find.text('iPhone OS 3.1.1'));
      await tester.pump();
      await tester.tap(find.text('Дополнения и патчи'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      final listsOption = find.widgetWithText(SwitchListTile, 'Списки iOS');
      await tester.ensureVisible(listsOption);
      expect(tester.widget<SwitchListTile>(listsOption).value, isTrue);
      await tester.tap(listsOption);
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(listsOption).value, isFalse);
      await tester.tap(listsOption);
      await tester.pumpAndSettle();
      expect(tester.widget<SwitchListTile>(listsOption).value, isTrue);
      expect(find.text('Имя в строке состояния'), findsNothing);
      expect(find.byType(TextFormField), findsNothing);
      await tester.tap(find.text('Сохранить'));
      await tester.pumpAndSettle();
      final prepare = find.text('Подготовить iOS');
      await tester.tap(prepare);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(
        calls.singleWhere((call) => call.method == 'prepareOptions').arguments,
        {'guest': 2, 'capacity': 2, 'flags': 31, 'replace': false},
      );
    },
  );
  testWidgets(
    'landscape enters immersive mode and exit restores Android bars',
    (tester) async {
      const status = 'dev.brighton.app/status';
      const commands = MethodChannel('dev.brighton.app/commands');
      const codec = StandardMethodCodec();
      final messenger = tester.binding.defaultBinaryMessenger;
      final immersive = <bool>[];
      final keys = <String>[];
      var displayCreations = 0;
      messenger.setMockMethodCallHandler(
        const MethodChannel(status),
        (_) async => null,
      );
      messenger.setMockMethodCallHandler(commands, (call) async {
        if (call.method == 'immersive') immersive.add(call.arguments as bool);
        if (call.method == 'hostMetrics') return {'appCpu': 12.0, 'gpu': 24.0};
        if (['home', 'volumeUp', 'volumeDown', 'power'].contains(call.method)) {
          keys.add(call.method);
        }
        return null;
      });
      messenger.setMockMethodCallHandler(SystemChannels.platform_views, (
        call,
      ) async {
        if (call.method == 'create') {
          displayCreations++;
          return 123;
        }
        if (call.method == 'resize') return call.arguments;
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          SystemChannels.platform_views,
          null,
        ),
      );

      await tester.pumpWidget(const BrightonApp());
      await messenger.handlePlatformMessage(
        status,
        codec.encodeSuccessEnvelope({
          'message': 'iOS работает',
          'running': true,
          'hasSession': true,
          'turns': 1,
          'frameAspect': .60,
          'panelAspect': 2 / 3,
          'bootLog': 'old boot log',
          'mips': 375.0,
          'targetMips': 384.0,
          'panelResolution': '640 × 960',
          'guestInfo': 'iOS 6.1.6 (10B500) · 640 × 960 · armv7',
          'volumeKeys': true,
        }),
        (_) {},
      );
      await tester.pump();
      expect(immersive, [true]);
      expect(find.byType(AndroidView), findsOneWidget);
      final fullPanel = find.byType(AndroidView);
      final blackPanel = find.ancestor(
        of: fullPanel,
        matching: find.byWidgetPredicate(
          (widget) => widget is ColoredBox && widget.color == Colors.black,
        ),
      );
      expect(tester.getRect(blackPanel), tester.getRect(fullPanel));
      final width =
          tester.view.physicalSize.width / tester.view.devicePixelRatio;
      expect(tester.getCenter(fullPanel).dx, closeTo(width / 2, .5));
      expect(find.text('old boot log'), findsNothing);
      await tester.pumpAndSettle();
      expect(find.textContaining('375 MIPS'), findsOneWidget);
      expect(find.textContaining('CPU Brighton 12 %'), findsOneWidget);
      expect(find.textContaining('GPU хоста'), findsNothing);
      final home = tester.widget<IconButton>(
        find.byWidgetPredicate(
          (widget) => widget is IconButton && widget.tooltip == 'Домой',
        ),
      );
      expect(home.icon, isA<DecoratedBox>());
      final homeRect = tester.getRect(find.byTooltip('Домой'));
      expect(homeRect.width, greaterThan(52));
      expect(
        tester.getCenter(find.text('CPU Brighton 12 %')).dx,
        lessThan(homeRect.center.dx),
      );
      expect(
        tester.getCenter(find.text('375 MIPS')).dx,
        greaterThan(homeRect.center.dx),
      );
      expect(find.text('Цель 384 MIPS'), findsOneWidget);
      await tester.tap(find.byTooltip('Домой'));
      await tester.tap(find.byTooltip('Громче'));
      await tester.tap(find.byTooltip('Тише'));
      await tester.tap(find.byTooltip('Сон'));
      expect(keys, ['home', 'volumeUp', 'volumeDown', 'power']);
      await tester.tap(find.byTooltip('Выйти из полного экрана'));
      await tester.pump();
      expect(immersive, [true, false]);
      final preview = tester.getRect(find.byType(AndroidView));
      final viewportHeight =
          tester.view.physicalSize.height / tester.view.devicePixelRatio;
      expect(preview.height, greaterThan(viewportHeight * .45));
      expect(
        preview.right,
        lessThan(tester.getRect(find.byType(BrightonConsoleCard)).left),
      );
      expect(find.text('brighton'), findsOneWidget);
      expect(find.text('iOS работает'), findsNothing);
      expect(find.byType(BrightonConsoleStatus), findsNothing);
      final stop = tester.getCenter(find.text('Стоп'));
      final mips = tester.getCenter(find.text('375 MIPS'));
      expect(stop.dx, lessThan(mips.dx));
      expect(find.text('640 × 960'), findsOneWidget);
      await tester.tap(find.byTooltip('Полный экран'));
      await tester.pumpAndSettle();
      expect(immersive, [true, false, true]);
      expect(displayCreations, 1);
      await messenger.handlePlatformMessage(
        status,
        codec.encodeSuccessEnvelope({
          'running': true,
          'hasSession': true,
          'turns': 1,
          'panelAspect': 2 / 3,
          'light': true,
          'volumeKeys': true,
        }),
        (_) {},
      );
      await tester.pumpAndSettle();
      expect(
        tester.widget<Scaffold>(find.byType(Scaffold)).backgroundColor,
        Colors.white,
      );
      final volume = tester.widget<IconButton>(
        find.widgetWithIcon(IconButton, Icons.add_rounded),
      );
      expect(
        volume.color,
        Theme.of(tester.element(fullPanel)).colorScheme.onSurface,
      );
      expect(immersive, [true, false, true]);
      expect(displayCreations, 1);
      await messenger.handlePlatformMessage(
        status,
        codec.encodeSuccessEnvelope({
          'running': true,
          'hasSession': true,
          'turns': 1,
          'frameAspect': 0.6,
          'supportsFullscreen': false,
          'fullscreen': true,
        }),
        (_) {},
      );
      await tester.pumpAndSettle();
      expect(immersive, [true, false, true, false]);
      expect(find.byTooltip('Полный экран'), findsNothing);
      expect(find.byTooltip('Выйти из полного экрана'), findsNothing);
      expect(find.byType(AndroidView), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
