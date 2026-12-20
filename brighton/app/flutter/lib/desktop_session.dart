import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'desktop_guest.dart';

typedef DesktopFrame = ({int width, int height, Uint8List pixels});

class DesktopFrames {
  DesktopFrames({required this.onEndpoint, required this.onFrame, this.onClipboard, this.onInstall});

  final void Function(int) onEndpoint;
  final void Function(DesktopFrame) onFrame;

  /// text copied in the ios: the runtime sends it as a "frame" 0xFFFF wide whose height is its UTF-8 length
  final void Function(String)? onClipboard;

  /// how an install in the running ios went: a "frame" 0xFFFE wide, a status ('0' installed, '1' failed, '2' the
  /// ios helper can't be reached) then a UTF-8 message
  final void Function(int status, String message)? onInstall;
  var _textIsInstall = false;
  Uint8List? _text;
  var _textLength = 0;
  final _header = Uint8List(6);
  var _headerLength = 0;
  var _endpointRead = false;
  Uint8List? _pixels;
  var _frameLength = 0;
  var _width = 0;
  var _height = 0;

  void add(List<int> chunk) {
    var offset = 0;
    while (offset < chunk.length) {
      final text = _text;
      if (text != null) {
        final count = (text.length - _textLength).clamp(0, chunk.length - offset);
        text.setRange(_textLength, _textLength + count, chunk, offset);
        _textLength += count;
        offset += count;
        if (_textLength == text.length) {
          _text = null;
          _textLength = 0;
          if (_textIsInstall) {
            onInstall?.call(text[0], utf8.decode(text.sublist(1), allowMalformed: true));
          } else {
            onClipboard?.call(utf8.decode(text, allowMalformed: true));
          }
        }
        continue;
      }
      final pixels = _pixels;
      if (pixels != null) {
        final count = (pixels.length - _frameLength).clamp(
          0,
          chunk.length - offset,
        );
        pixels.setRange(_frameLength, _frameLength + count, chunk, offset);
        _frameLength += count;
        offset += count;
        if (_frameLength == pixels.length) {
          _pixels = null;
          _frameLength = 0;
          onFrame((width: _width, height: _height, pixels: pixels));
        }
        continue;
      }

      final headerSize = _endpointRead ? 4 : 6;
      final count = (headerSize - _headerLength).clamp(
        0,
        chunk.length - offset,
      );
      _header.setRange(_headerLength, _headerLength + count, chunk, offset);
      _headerLength += count;
      offset += count;
      if (_headerLength != headerSize) continue;
      _headerLength = 0;
      final header = ByteData.sublistView(_header);
      if (!_endpointRead) {
        if (header.getUint32(2, Endian.little) != 0x00025742) {
          throw const FormatException(
            'Brighton runtime does not support dimensioned frames',
          );
        }
        _endpointRead = true;
        onEndpoint(header.getUint16(0, Endian.little));
      } else {
        _width = header.getUint16(0, Endian.little);
        _height = header.getUint16(2, Endian.little);
        if (_width == 0xFFFF || _width == 0xFFFE) {
          _textIsInstall = _width == 0xFFFE;
          if (_height == 0) {
            if (_textIsInstall) continue;
            onClipboard?.call('');
          } else {
            _text = Uint8List(_height);
          }
          continue;
        }
        if (_width == 0 || _width > 4096 || _height == 0 || _height > 4096) {
          throw const FormatException('invalid Brighton frame dimensions');
        }
        _pixels = Uint8List(_width * _height * 4);
      }
    }
  }

  void finish() {
    if (_headerLength != 0 || _pixels != null || _text != null) {
      throw const FormatException('truncated Brighton frame stream');
    }
  }
}

class DesktopPerformanceSample {
  const DesktopPerformanceSample(this.mips, this.cpu);

  final double mips;
  final double cpu;

  static final _pattern = RegExp(
    r'^brighton-performance ([0-9]+\.[0-9]{3}) ([0-9]+\.[0-9]{3})$',
  );

  static DesktopPerformanceSample? parse(String line) {
    final match = _pattern.firstMatch(line);
    if (match == null) return null;
    final mips = double.parse(match[1]!);
    final cpu = double.parse(match[2]!);
    if (!mips.isFinite || !cpu.isFinite) return null;
    return DesktopPerformanceSample(mips, cpu);
  }
}

class DesktopSession {
  DesktopSession._(
    this._process,
    this._lock,
    DesktopFrames frames,
    void Function(DesktopPerformanceSample) performance,
    this.log,
  ) {
    final display = _process.stdout
        .forEach(frames.add)
        .then((_) => frames.finish())
        .catchError((Object error) {
          _process.kill();
          throw error;
        });
    final diagnostics = _process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .forEach((line) {
          final sample = DesktopPerformanceSample.parse(line);
          if (sample == null) {
            log('$line\n');
          } else {
            performance(sample);
          }
        });
    _process.stdin.done.then<void>(
      (_) {},
      onError: (Object error) {
        log('$error\n');
      },
    );
    done = _wait(display, diagnostics);
  }

  final Process _process;
  final RandomAccessFile _lock;
  final void Function(String) log;
  late final Future<int> done;
  var _stopping = false;

  static Future<DesktopSession> start(
    String runtime,
    String guest,
    DesktopGuest profile,
    DesktopFrames frames,
    void Function(DesktopPerformanceSample) performance,
    void Function(String) log,
  ) async {
    final suffix = Platform.isWindows ? '.exe' : '';
    final executable = File('$runtime/brighton-desktop$suffix').absolute;
    if (!await executable.exists()) {
      throw FileSystemException('brighton-desktop', executable.path);
    }
    final inputs = [
      for (final name in desktopGuestFiles) File('$guest/$name').absolute,
    ];
    for (final input in inputs) {
      if (!await input.exists()) throw FileSystemException('iOS', input.path);
    }
    final lock = await File(
      '$guest/.brighton.lock',
    ).open(mode: FileMode.append);
    try {
      await lock.lock(FileLock.exclusive);
      File? netd;
      if (profile == DesktopGuest.ios6 || profile == DesktopGuest.ios6tall) {
        for (final name in [
          'brighton_netd_desktop.bin',
          'ios-tools/prebuilt/brighton_netd_desktop.bin',
        ]) {
          final candidate = File('$runtime/$name').absolute;
          if (await candidate.exists()) {
            netd = candidate;
            break;
          }
        }
      }
      final process = await Process.start(
        executable.path,
        [for (final input in inputs) input.path, if (netd != null) netd.path],
        environment: {
          'BRIGHTON_DESKTOP_PERFORMANCE': '1',
          'BRIGHTON_DESKTOP_FRAMES': '1',
          if (profile.tall) 'BRIGHTON_PANEL_HEIGHT': '${profile.height}',
        },
      );
      return DesktopSession._(process, lock, frames, performance, log);
    } catch (_) {
      await lock.close();
      rethrow;
    }
  }

  Future<int> _wait(Future<void> display, Future<void> diagnostics) async {
    try {
      final result = await Future.wait<Object?>([
        _process.exitCode,
        display,
        diagnostics,
      ]);
      return result.first! as int;
    } finally {
      _stopping = true;
      await _lock.close();
    }
  }

  void input(int kind, int x, int y) {
    if (_stopping) return;
    final packet = ByteData(5)
      ..setUint8(0, kind)
      ..setUint16(1, x, Endian.little)
      ..setUint16(3, y, Endian.little);
    _process.stdin.add(packet.buffer.asUint8List());
  }

  Future<int> stop() async {
    if (!_stopping) {
      _stopping = true;
      unawaited(
        _process.stdin.close().catchError((Object error) {
          log('$error\n');
        }),
      );
    }
    return done;
  }
}
