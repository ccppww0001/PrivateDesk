import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_hbb/mobile/widgets/android_direct_touch.dart';
import 'package:flutter_test/flutter_test.dart';

Widget touchSurface(
  List<Object> events, {
  Future<bool> Function(Offset)? moveCursor,
  bool enabled = true,
}) =>
    AndroidDirectTouch(
      enabled: enabled,
      moveCursor: moveCursor ??
          (position) async {
            events.add(position);
            return true;
          },
      press: (button) async => events.add('down ${button.name}'),
      release: (button) async => events.add('up ${button.name}'),
      scroll: (steps) async => events.add('scroll'),
      pan: (delta) => events.add('pan'),
      zoom: (factor, focalPoint) => events.add('zoom'),
      child: const SizedBox.expand(),
    );

void main() {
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
    expect(events.whereType<String>(), ['scroll']);
    await second.moveBy(const Offset(20, 20));
    await tester.pump();
    expect(events.whereType<String>(), ['scroll', 'scroll']);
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
