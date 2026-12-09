import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'chrome.dart';
import 'localization.dart';

class BrightonTerminal extends StatefulWidget {
  const BrightonTerminal({
    super.key,
    required this.commands,
    required this.fontSize,
  });
  final MethodChannel commands;
  final double fontSize;

  @override
  State<BrightonTerminal> createState() => _BrightonTerminalState();
}

class _BrightonTerminalState extends State<BrightonTerminal> {
  late final StreamSubscription<dynamic> _events;
  final _input = TextEditingController();
  final _scroll = ScrollController();
  String _output = '';
  String _message = '';
  String _state = 'IDLE';
  bool _authentication = false;
  bool _hostKeyChanged = false;
  (int, int)? _grid;

  @override
  void initState() {
    super.initState();
    _events = const EventChannel('dev.brighton.app/terminal')
        .receiveBroadcastStream()
        .listen(
          (data) {
            final event = data as Map<Object?, Object?>;
            final follow =
                !_scroll.hasClients || _scroll.position.extentAfter < 48;
            setState(() {
              _state = event['state'] as String;
              if (_state != 'CONNECTED') _grid = null;
              _message = event['message'] as String;
              _output = event['text'] as String;
              _authentication = event['authentication'] == true;
              _hostKeyChanged = event['hostKeyChanged'] == true;
            });
            if (follow) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (mounted && _scroll.hasClients)
                  _scroll.jumpTo(_scroll.position.maxScrollExtent);
              });
            }
          },
          onError: (Object _) =>
              setState(() => _message = context.strings.terminalUnavailable),
        );
    unawaited(_call('terminalConnect'));
  }

  @override
  void dispose() {
    unawaited(_events.cancel());
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _call(String command, [Object? value]) async {
    try {
      await widget.commands.invokeMethod<void>(command, value);
    } on PlatformException catch (error) {
      if (mounted)
        setState(
          () => _message = error.message ?? context.strings.terminalError,
        );
    }
  }

  Future<void> _credentials() async {
    FocusManager.instance.primaryFocus?.unfocus();
    if (_hostKeyChanged) {
      final reset = await showBrightonDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          scrollable: true,
          title: Text(context.strings.sshKeyChanged),
          content: Text(context.strings.sshKeyResetHint),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(context.strings.cancel),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: Text(context.strings.resetKey),
            ),
          ],
        ),
      );
      if (!mounted || reset != true) return;
      await _call('terminalForget');
      await _call('terminalConnect');
      return;
    }
    String password = '';
    final entered = await showBrightonDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        scrollable: true,
        title: Text(context.strings.rootPassword),
        content: TextField(
          autofocus: true,
          obscureText: true,
          autofillHints: const [AutofillHints.password],
          keyboardType: TextInputType.visiblePassword,
          autocorrect: false,
          textInputAction: TextInputAction.done,
          onChanged: (value) => password = value,
          onSubmitted: (value) => Navigator.pop(context, value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(context.strings.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, password),
            child: Text(context.strings.connect),
          ),
        ],
      ),
    );
    if (mounted && entered != null) await _call('terminalConnect', entered);
  }

  void _send() {
    if (_state != 'CONNECTED') return;
    final value = _input.text;
    _input.clear();
    unawaited(_call('terminalWrite', '$value\r'));
  }

  Widget _screen(BuildContext context, BoxConstraints size) {
    final style = TextStyle(
      fontFamily: 'JetBrainsMono',
      fontSize: widget.fontSize,
      color: const Color(0xfff2e7db),
    );
    const padding = EdgeInsets.all(14);
    final metrics = TextPainter(
      text: TextSpan(text: 'M', style: style),
      textDirection: TextDirection.ltr,
      textScaler: MediaQuery.textScalerOf(context),
    )..layout();
    final grid = (
      ((size.maxWidth - padding.horizontal) / metrics.width).floor().clamp(
        16,
        200,
      ),
      ((size.maxHeight - padding.vertical) / metrics.preferredLineHeight)
          .floor()
          .clamp(4, 100),
    );
    metrics.dispose();
    if (_state == 'CONNECTED' && grid != _grid) {
      _grid = grid;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _state == 'CONNECTED' && grid == _grid) {
          unawaited(_call('terminalResize', [grid.$1, grid.$2]));
        }
      });
    }
    return Scrollbar(
      controller: _scroll,
      child: SingleChildScrollView(
        controller: _scroll,
        padding: padding,
        child: SelectableText(_output, style: style),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final connected = _state == 'CONNECTED';
    final connecting = _state == 'CONNECTING';
    final bottom = MediaQuery.viewPaddingOf(context).bottom;
    return PrimaryScrollController(
      controller: _scroll,
      child: Scaffold(
        appBar: brightonAppBar(
          context,
          Text(context.strings.iosTerminal),
          actions: [
            IconButton(
              tooltip: connected
                  ? context.strings.disconnect
                  : context.strings.connect,
              icon: Icon(connected ? Icons.link_off : Icons.link),
              onPressed: _state == 'CONNECTING'
                  ? null
                  : () {
                      if (_authentication || _hostKeyChanged) {
                        _credentials();
                      } else {
                        _call(
                          connected ? 'terminalDisconnect' : 'terminalConnect',
                        );
                      }
                    },
            ),
          ],
        ),
        body: BrightonBackdrop(
          child: SafeArea(
            top: false,
            bottom: false,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
                  child: BrightonGlass(
                    radius: BorderRadius.circular(20),
                    child: ListTile(
                      leading: Icon(
                        connected ? Icons.link_rounded : Icons.terminal_rounded,
                        color: colors.primary,
                      ),
                      title: Text(
                        _message.isNotEmpty
                            ? _message
                            : connected
                            ? context.strings.sshConnected
                            : connecting
                            ? context.strings.sshConnecting
                            : context.strings.sshDisconnected,
                        style: Theme.of(context).textTheme.titleSmall,
                      ),
                    ),
                  ),
                ),
                if (connecting)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                    child: LinearProgressIndicator(
                      value: MediaQuery.disableAnimationsOf(context) ? 0 : null,
                      semanticsLabel: context.strings.iosConnection,
                    ),
                  ),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Material(
                      color: const Color(0xff161313),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(24),
                        side: BorderSide(color: colors.outlineVariant),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: LayoutBuilder(builder: _screen),
                    ),
                  ),
                ),
                if (connected)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        spacing: 6,
                        children: [
                          for (final (label, key) in [
                            ('Esc', '\x1b'),
                            ('Tab', '\t'),
                            ('Ctrl+D', '\x04'),
                            ('↑', '\x1b[A'),
                            ('↓', '\x1b[B'),
                            ('←', '\x1b[D'),
                            ('→', '\x1b[C'),
                          ])
                            FilledButton.tonal(
                              style: FilledButton.styleFrom(
                                minimumSize: const Size(48, 48),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                ),
                                textStyle: const TextStyle(
                                  fontFamily: 'JetBrainsMono',
                                ),
                              ),
                              onPressed: () => _call('terminalWrite', key),
                              child: Text(label),
                            ),
                        ],
                      ),
                    ),
                  ),
                if (connected)
                  Padding(
                    padding: EdgeInsets.fromLTRB(
                      12,
                      8,
                      12,
                      bottom > 12 ? bottom : 12,
                    ),
                    child: Row(
                      children: [
                        IconButton(
                          onPressed: () => _call('terminalWrite', '\x03'),
                          tooltip: 'Ctrl+C',
                          icon: const Icon(Icons.cancel_outlined),
                        ),
                        Expanded(
                          child: TextField(
                            controller: _input,
                            style: TextStyle(
                              fontFamily: 'JetBrainsMono',
                              fontSize: widget.fontSize,
                            ),
                            decoration: InputDecoration(
                              labelText: context.strings.terminalInput,
                            ),
                            keyboardType: TextInputType.text,
                            autocorrect: false,
                            textInputAction: TextInputAction.send,
                            onSubmitted: (_) => _send(),
                          ),
                        ),
                        IconButton.filled(
                          onPressed: _send,
                          tooltip: context.strings.send,
                          icon: const Icon(Icons.send_outlined),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
