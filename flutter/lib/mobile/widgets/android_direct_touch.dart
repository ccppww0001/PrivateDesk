import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

enum DirectTouchButton { left, right }

enum _PairGesture { scroll, pan, zoom }

class _Drag {
  _Drag(this.button, this.origin, this.generation) : lastPosition = origin;

  final DirectTouchButton button;
  final Offset origin;
  final int generation;
  Offset lastPosition;
  Offset? pendingPosition;
  bool sendingPosition = false;
}

class AndroidDirectTouch extends StatefulWidget {
  const AndroidDirectTouch({
    super.key,
    required this.child,
    required this.enabled,
    required this.moveCursor,
    required this.press,
    required this.release,
    required this.scroll,
    required this.pan,
    required this.zoom,
  });

  final Widget child;
  final bool enabled;
  final Future<bool> Function(Offset) moveCursor;
  final Future<void> Function(DirectTouchButton) press;
  final Future<void> Function(DirectTouchButton) release;
  final Future<void> Function(int) scroll;
  final ValueChanged<Offset> pan;
  final void Function(double, Offset) zoom;

  @override
  State<AndroidDirectTouch> createState() => AndroidDirectTouchState();
}

class AndroidDirectTouchState extends State<AndroidDirectTouch>
    with WidgetsBindingObserver {
  static const _scrollStep = 4.0;
  static const _minimumPinch = 8.0;
  static const _pinchRatio = 0.04;

  final _contacts = <int, Offset>{};
  final _pairStart = <int, Offset>{};
  Timer? _longPress;
  Offset? _origin;
  _Drag? _drag;
  DirectTouchButton? _heldButton;
  _PairGesture? _pairGesture;
  Offset? _pairCenter;
  double _pairSpan = 0;
  double _scrollRemainder = 0;
  bool _waitForLift = false;
  int _generation = 0;
  Future<void> _input = Future<void>.value();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didUpdateWidget(covariant AndroidDirectTouch oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.enabled != oldWidget.enabled) cancel();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      _contacts.clear();
      cancel();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    cancel();
    super.dispose();
  }

  void _reportInputError(Object error, StackTrace stack) {
    FlutterError.reportError(FlutterErrorDetails(
        exception: error, stack: stack, library: 'Android direct touch'));
  }

  void _enqueue(Future<void> Function() action) {
    _input = _input.then((_) => action()).catchError(_reportInputError);
  }

  bool _isCurrent(int generation) =>
      mounted && widget.enabled && generation == _generation;

  Future<void> _release() async {
    final button = _heldButton;
    if (button == null) return;
    _heldButton = null;
    await widget.release(button);
  }

  void _interrupt() {
    _generation++;
    _longPress?.cancel();
    _origin = null;
    _drag = null;
    // 取消时立即发出释放，并让尚在等待定位的按下操作失效。
    unawaited(_release().catchError(_reportInputError));
  }

  void cancel() {
    _interrupt();
    _resetPair();
    _waitForLift = _contacts.isNotEmpty;
  }

  bool _isFinger(PointerDownEvent event) {
    // AccessibilityListener 的替代事件使用默认设备编号及固定触点面积。
    return event.kind == PointerDeviceKind.touch &&
        !event.synthesized &&
        !(event.device == 0 && event.size == 0.1);
  }

  void _onDown(PointerDownEvent event) {
    if (!_isFinger(event)) return;
    _contacts[event.pointer] = event.localPosition;
    if (_waitForLift) {
      _waitForLift = true;
      return;
    }
    switch (_contacts.length) {
      case 1:
        _origin = event.localPosition;
        _longPress = Timer(kLongPressTimeout, () {
          _startDrag(DirectTouchButton.right);
        });
        break;
      case 2:
        _interrupt();
        _pairStart.addAll(_contacts);
        final points = _contacts.values.toList(growable: false);
        _pairCenter = (points[0] + points[1]) / 2;
        _pairSpan = (points[1] - points[0]).distance;
        break;
      default:
        cancel();
    }
  }

  void _onMove(PointerMoveEvent event) {
    if (!_contacts.containsKey(event.pointer)) return;
    _contacts[event.pointer] = event.localPosition;
    if (_waitForLift) return;
    if (_contacts.length == 2) {
      _updatePair(event.position - event.localPosition);
      return;
    }
    final origin = _origin;
    if (origin != null &&
        (event.localPosition - origin).distance > kTouchSlop) {
      _startDrag(DirectTouchButton.left);
    }
    final drag = _drag;
    if (drag != null) {
      drag.pendingPosition = event.localPosition;
      _flushDrag(drag);
    }
  }

  void _startDrag(DirectTouchButton button) {
    final origin = _origin;
    if (origin == null || !widget.enabled) return;
    _longPress?.cancel();
    _origin = null;
    final drag = _Drag(button, origin, _generation);
    _drag = drag;
    _enqueue(() async {
      if (!_isCurrent(drag.generation) ||
          !await widget.moveCursor(drag.origin) ||
          !_isCurrent(drag.generation)) {
        return;
      }
      _heldButton = drag.button;
      await widget.press(drag.button);
    });
  }

  void _flushDrag(_Drag drag) {
    if (drag.sendingPosition) return;
    drag.sendingPosition = true;
    _enqueue(() async {
      try {
        // 只保留尚未发送的最新位置，避免快速拖动时积压过时坐标。
        while (_isCurrent(drag.generation) && _heldButton == drag.button) {
          final position = drag.pendingPosition;
          if (position == null) break;
          drag.pendingPosition = null;
          if (position == drag.lastPosition) break;
          drag.lastPosition = position;
          await widget.moveCursor(position);
        }
      } finally {
        drag.sendingPosition = false;
      }
    });
  }

  void _onUp(PointerUpEvent event) {
    if (_contacts.remove(event.pointer) == null) return;
    if (_waitForLift || _contacts.isNotEmpty) {
      cancel();
      return;
    }
    _longPress?.cancel();
    if (_drag != null) {
      final drag = _drag!;
      drag.pendingPosition = event.localPosition;
      _flushDrag(drag);
      _drag = null;
      _enqueue(() async {
        if (_isCurrent(drag.generation)) await _release();
      });
    } else if (_origin != null) {
      final generation = _generation;
      _enqueue(() async {
        if (!_isCurrent(generation) ||
            !await widget.moveCursor(event.localPosition) ||
            !_isCurrent(generation)) {
          return;
        }
        _heldButton = DirectTouchButton.left;
        try {
          await widget.press(DirectTouchButton.left);
        } finally {
          await _release();
        }
      });
    }
    _origin = null;
  }

  void _onCancel(PointerCancelEvent event) {
    if (_contacts.remove(event.pointer) != null) cancel();
  }

  void _updatePair(Offset globalOffset) {
    final pointers = _contacts.keys.toList(growable: false);
    final first = _contacts[pointers[0]]!;
    final second = _contacts[pointers[1]]!;
    final center = (first + second) / 2;
    final span = (second - first).distance;
    final previousCenter = _pairCenter!;
    final centerDelta = center - previousCenter;
    final spanDelta = (span - _pairSpan).abs();
    if (_pairGesture == null) {
      final firstDelta = first - _pairStart[pointers[0]]!;
      final secondDelta = second - _pairStart[pointers[1]]!;
      final sameDirection =
          firstDelta.dx * secondDelta.dx + firstDelta.dy * secondDelta.dy > 0;
      final translation = math.max(centerDelta.dx.abs(), centerDelta.dy.abs());
      final pinch = math.max(_minimumPinch, _pairSpan * _pinchRatio);
      if (spanDelta >= pinch && spanDelta >= translation * 2) {
        // 单个触点先收到事件时，预留余量给另一根手指跟上。
        if (firstDelta.distance < 2 || secondDelta.distance < 2) {
          if (spanDelta < pinch * 2) return;
        }
        _pairGesture = _PairGesture.zoom;
      } else if (sameDirection &&
          translation >= kTouchSlop &&
          spanDelta < translation) {
        _pairGesture = centerDelta.dy.abs() >= centerDelta.dx.abs()
            ? _PairGesture.scroll
            : _PairGesture.pan;
        if (_pairGesture == _PairGesture.scroll) {
          final generation = _generation;
          _enqueue(() async {
            if (_isCurrent(generation)) await widget.moveCursor(previousCenter);
          });
        }
      } else {
        return;
      }
    }
    switch (_pairGesture!) {
      case _PairGesture.scroll:
        _scrollRemainder += centerDelta.dy;
        final steps = (_scrollRemainder / _scrollStep).truncate();
        if (steps != 0) {
          _scrollRemainder -= steps * _scrollStep;
          final generation = _generation;
          _enqueue(() async {
            if (_isCurrent(generation)) await widget.scroll(steps);
          });
        }
        break;
      case _PairGesture.pan:
        widget.pan(centerDelta);
        break;
      case _PairGesture.zoom:
        if (_pairSpan > 0 && span > 0) {
          widget.zoom(span / _pairSpan, center + globalOffset);
        }
        break;
    }
    _pairCenter = center;
    _pairSpan = span;
  }

  void _resetPair() {
    _pairStart.clear();
    _pairGesture = null;
    _pairCenter = null;
    _pairSpan = 0;
    _scrollRemainder = 0;
  }

  @override
  Widget build(BuildContext context) => Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: _onDown,
        onPointerMove: _onMove,
        onPointerUp: _onUp,
        onPointerCancel: _onCancel,
        child: widget.child,
      );
}
