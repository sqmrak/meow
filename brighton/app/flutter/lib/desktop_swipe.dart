import 'dart:async';
import 'dart:ui';

class DesktopSwipe {
  DesktopSwipe(this.send);

  final void Function(int kind, Offset point) send;
  Timer? _timer;
  Offset? _point;
  Offset _origin = Offset.zero;
  Offset _remaining = Offset.zero;
  Size? _size;
  int _idleTicks = 0;

  static const _frame = Duration(milliseconds: 16);

  void add(Offset origin, Offset delta, Size size) {
    if (size.isEmpty || !delta.isFinite || delta == Offset.zero) return;
    if (_size != size) finish();
    _size = size;
    _origin = origin;
    _remaining = Offset(
      (_remaining.dx + delta.dx).clamp(-size.width, size.width),
      (_remaining.dy + delta.dy).clamp(-size.height, size.height),
    );
    _idleTicks = 0;
    if (_timer == null) {
      _begin(size);
      _timer = Timer.periodic(_frame, (_) => _advance(size));
    }
  }

  void _begin(Size size) {
    final point = Offset(
      _origin.dx.clamp(size.width * .2, size.width * .8),
      _origin.dy.clamp(size.height * .2, size.height * .8),
    );
    _point = point;
    send(0, point);
  }

  void _advance(Size size) {
    if (_remaining == Offset.zero) {
      if (++_idleTicks >= 4) finish();
      return;
    }
    final point = _point;
    if (point == null) {
      _begin(size);
      return;
    }
    final delta = _remaining.distance <= 1 ? _remaining : _remaining * .25;
    final target = point + delta;
    final next = Offset(
      target.dx.clamp(0, size.width),
      target.dy.clamp(0, size.height),
    );
    if (next != point) {
      _point = next;
      send(1, next);
    }
    if (next == target) {
      _remaining -= delta;
    } else {
      _remaining -= next - point;
      // start a new contact on the next tick if scrolling continues past the edge
      _endContact();
    }
  }

  void _endContact() {
    final point = _point;
    _point = null;
    if (point != null) send(2, point);
  }

  void finish() {
    _timer?.cancel();
    _timer = null;
    _remaining = Offset.zero;
    _size = null;
    _endContact();
  }
}
