import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_hbb/common/widgets/gestures.dart';
import 'package:flutter_hbb/mobile/widgets/android_direct_touch.dart';
import 'package:flutter_test/flutter_test.dart';

Widget touchSurface(
  List<Object> events, {
  Future<bool> Function(Offset)? moveCursor,
  bool enabled = true,
  bool handleSingleTouch = true,
}) =>
    AndroidDirectTouch(
      enabled: enabled,
      handleSingleTouch: handleSingleTouch,
      moveCursor: moveCursor ??
          (position) async {
            events.add(position);
            return true;
          },
      press: (button) async => events.add('down ${button.name}'),
      release: (button) async => events.add('up ${button.name}'),
      scroll: (steps) async => events.add('scroll $steps'),
      zoom: (factor, focalPoint) => events.add('zoom'),
      child: const SizedBox.expand(),
    );

void main() {
  testWidgets('鼠标模式小幅移动保留起步位移', (tester) async {
    final deltas = <Offset>[];
    await tester.pumpWidget(RawGestureDetector(
      behavior: HitTestBehavior.opaque,
      gestures: {
        TapGestureRecognizer:
            GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
          TapGestureRecognizer.new,
          (instance) => instance.onTap = () {},
        ),
        CustomTouchGestureRecognizer: GestureRecognizerFactoryWithHandlers<
            CustomTouchGestureRecognizer>(
          CustomTouchGestureRecognizer.new,
          (instance) => instance
            ..fineMousePan = true
            ..onOneFingerPanUpdate = (details) => deltas.add(details.delta),
        ),
      },
      child: const SizedBox.expand(),
    ));

    final finger = await tester.startGesture(const Offset(100, 100));
    await finger.moveBy(const Offset(3, 0));
    expect(deltas, isEmpty);
    await finger.moveBy(const Offset(2, 0));
    expect(deltas, [const Offset(5, 0)]);
    await finger.up();

    final next = await tester.startGesture(const Offset(130, 100));
    await next.moveBy(const Offset(0, 5));
    expect(deltas.last, const Offset(0, 5));
    await next.up();
  });

  testWidgets('单击和左键拖动成对发送，长按可右键拖动', (tester) async {
    final events = <Object>[];
    await tester.pumpWidget(touchSurface(events));

    await tester.tapAt(const Offset(100, 100));
    await tester.pump();
    expect(events.whereType<String>(), ['down left', 'up left']);

    events.clear();
    final left = await tester.startGesture(const Offset(100, 100));
    await left.moveTo(const Offset(140, 100));
    await left.up();
    await tester.pump();
    expect(events, [
      const Offset(100, 100),
      'down left',
      const Offset(140, 100),
      'up left',
    ]);

    events.clear();
    final right = await tester.startGesture(const Offset(100, 100));
    await tester.pump(kLongPressTimeout);
    expect(events, [const Offset(100, 100), 'down right']);
    await right.moveTo(const Offset(140, 130));
    await tester.pump();
    await right.cancel();
    await tester.pump();
    expect(events.last, 'up right');
    expect(events.whereType<String>(), ['down right', 'up right']);
  });

  testWidgets('双指滚动与缩放分别锁定，第三指加入后保持静默', (tester) async {
    final events = <Object>[];
    await tester.pumpWidget(touchSurface(events));
    var first = await tester.startGesture(const Offset(100, 100));
    var second = await tester.startGesture(const Offset(160, 100));
    await first.moveBy(const Offset(0, 24));
    await second.moveBy(const Offset(0, 26));
    await tester.pump();
    expect(events.whereType<String>(), ['scroll 5']);
    await second.moveBy(const Offset(20, 20));
    await tester.pump();
    expect(events.whereType<String>(), ['scroll 5', 'scroll 2']);
    final third = await tester.startGesture(const Offset(210, 120));
    events.clear();
    await first.moveBy(const Offset(0, 40));
    await third.up();
    await second.up();
    await first.up();
    await tester.pump(kLongPressTimeout);
    expect(events, isEmpty);

    first = await tester.startGesture(const Offset(100, 100));
    second = await tester.startGesture(const Offset(160, 100));
    await first.moveBy(const Offset(-8, 0));
    await second.moveBy(const Offset(9, 0));
    await first.moveBy(const Offset(0, 30));
    await second.moveBy(const Offset(0, 30));
    await second.up();
    await first.up();
    await tester.pump();
    expect(events, isNotEmpty);
    expect(events, everyElement('zoom'));
  });

  testWidgets('横向同向双指移动无动作，斜向移动只发送滚轮', (tester) async {
    final events = <Object>[];
    await tester.pumpWidget(touchSurface(events));

    final first = await tester.startGesture(const Offset(100, 100));
    final second = await tester.startGesture(const Offset(160, 100));
    // 模拟一根手指先收到较大的位移事件，第二根手指随后跟上。
    await second.moveBy(const Offset(45, 0));
    await tester.pump();
    expect(events, isEmpty);
    await first.moveBy(const Offset(45, 0));
    await tester.pump();
    expect(events, isEmpty);

    await second.moveBy(const Offset(30, 25));
    await first.moveBy(const Offset(30, 25));
    await tester.pump();
    expect(events.whereType<String>(), ['scroll 5']);
    await first.up();
    await second.up();
  });

  testWidgets('鼠标模式下画布手势监听不重复处理单指', (tester) async {
    final events = <Object>[];
    await tester.pumpWidget(
      touchSurface(events, handleSingleTouch: false),
    );
    final finger = await tester.startGesture(const Offset(100, 100));
    await tester.pump(kLongPressTimeout);
    await finger.up();
    await tester.pump();
    expect(events, isEmpty);
  });

  testWidgets('取消待定位的长按，权限撤销时释放已按下的键', (tester) async {
    final events = <Object>[];
    final move = Completer<bool>();
    await tester.pumpWidget(
      touchSurface(events, moveCursor: (_) => move.future),
    );
    var finger = await tester.startGesture(const Offset(100, 100));
    await tester.pump(kLongPressTimeout);
    await finger.cancel();
    move.complete(true);
    await tester.pump();
    expect(events, isEmpty);

    await tester.pumpWidget(touchSurface(events));
    finger = await tester.startGesture(const Offset(100, 100));
    await tester.pump(kLongPressTimeout);
    await tester.pumpWidget(touchSurface(events, enabled: false));
    await finger.up();
    await tester.pump();
    expect(events.whereType<String>(), ['down right', 'up right']);
  });
}
