import 'package:flutter/material.dart';
import 'package:flutter_hbb/mobile/widgets/android_quality_monitor.dart';
import 'package:flutter_hbb/mobile/widgets/edge_toolbar_button.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('关闭十位显示时隐藏专属字段并保留已保存选择', () {
    final saved = androidQualityParseFields('hdr,delay');
    expect(androidQualityVisibleFields(false), isNot(contains('hdr')));
    expect(androidQualityVisibleFields(true), contains('hdr'));
    final data = QualityMonitorData()..delay = '18';
    final video = <String, dynamic>{
      'textureId': 1, 'hdrSurface': true, 'surfaceSize': '1080p',
      'displayRatio': 2.0,
    };
    expect(androidQualityLines(data, video, saved, showTenBit: false),
        ['延迟 18 毫秒']);
    expect(androidQualityLines(data, video, saved, showTenBit: true).last,
        contains('HDR/SDR 2.00×'));
    expect(saved, contains('hdr'));
  });

  test('会话语言优先采用应用设置，默认跟随系统', () {
    expect(androidUsesChinese('en', 'zh_CN'), isFalse);
    expect(androidUsesChinese('zh-cn', 'en_US'), isTrue);
    expect(androidUsesChinese('', 'zh_CN'), isTrue);
    expect(androidUsesChinese('default', 'en_US'), isFalse);
  });

  testWidgets('质量监测展开和收起时弹窗保持同宽，高度逐步变化', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: AlertDialog(
        scrollable: true,
        content: AndroidQualitySection(
          title: '质量监测显示项',
          children: [Wrap(children: [
            for (final label in androidQualityFields.values) Chip(label: Text(label)),
          ])],
        ),
      )),
    ));
    final section = find.byType(AndroidQualitySection);
    final closed = tester.getSize(section);
    for (final opening in [true, false]) {
      await tester.tap(find.text('质量监测显示项'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      final middle = tester.getSize(section);
      expect(middle.width, closed.width);
      await tester.pumpAndSettle();
      final end = tester.getSize(section);
      expect(end.width, closed.width);
      expect(middle.height, greaterThan(closed.height));
      expect(end.height, opening ? greaterThan(middle.height) : equals(closed.height));
    }
  });

  test('切屏重新通告与手动关闭都不冒充十位输出', () {
    final info = <String, dynamic>{
      'textureId': 2, 'displayHdr10': true, 'decoderHdr10': true,
      'hdrAllowed': false, 'hdrOffered': false,
    };
    String status() => androidQualityLines(QualityMonitorData(), info, {'hdr'}).single;
    expect(status(), contains('已手动关闭'));
    info.addAll({'hdrAllowed': true, 'hdrOffered': true});
    expect(status(), contains('已请求 HDR10'));
    expect(status(), isNot(contains('10 位')));
  });

  test('十位普通请求、解码输出与高动态范围分开显示', () {
    final info = <String, dynamic>{
      'textureId': 2, 'sdr10Selected': true, 'hdrOffered': true,
      'outputColor': 'BT.601 · limited · SDR',
    };
    String status() => androidQualityLines(QualityMonitorData(), info, {'hdr'}).single;
    expect(status(), contains('已请求十位'));
    expect(status(), isNot(contains('已请求 HDR10')));
    expect(status(), contains('BT.601'));
    info.addAll({'sdr10': true, 'outputColor': 'BT.709 · limited · SDR'});
    expect(status(), contains('10 位标准动态范围'));
    expect(status(), contains('解码输出 BT.709 · 有限范围'));
    expect(status(), isNot(contains('PQ')));
  });

  test('英文与中文均区分低延迟请求和实际启用', () {
    final info = <String, dynamic>{
      'textureId': 1, 'lowLatencyRequested': true, 'lowLatencyAdvertised': false,
    };
    final data = QualityMonitorData()..receivedFps = '90';
    expect(androidQualityLines(data, info, {'lowLatency'}),
        ['低延迟 已请求（未确认）']);
    expect(androidQualityLines(data, info, {'received', 'lowLatency'}, english: true),
        ['Received 90 fps', 'Low latency Requested (unconfirmed)']);
    expect(androidQualityLines(data, {}, {'output'}, english: true),
        ['Software decoding']);
  });

  testWidgets('横向并排显示，纵向每行一个指标', (tester) async {
    for (final vertical in [false, true]) {
      await tester.pumpWidget(MaterialApp(home: Center(
        child: AndroidQualityMonitorContent(
          vertical: vertical, lines: const ['Received 120 fps', 'In 90 fps']),
      )));
      final a = tester.getTopLeft(find.text('Received 120 fps'));
      final b = tester.getTopLeft(find.text('In 90 fps'));
      expect(vertical ? b.dy > a.dy : b.dx > a.dx, isTrue);
      expect(tester.takeException(), isNull);
    }
  });

  test('硬件数据按所选字段显示，软件回退保留基础数据', () {
    final data = QualityMonitorData()
      ..fps = '30'
      ..delay = '18';
    final selected = androidQualityParseFields('');
    final hardware = androidQualityLines(data, {
      'textureId': 1,
      'submittedFrames': 60,
      'statsMs': 2000,
      'fps': 29,
      'textureFps': 28,
      'decodeMs': 2.5,
    }, selected);
    expect(hardware, containsAll(['输入 30 帧/秒', '输出 29 帧/秒',
      '纹理 28 帧/秒', '延迟 18 毫秒', '解码 2.50 毫秒']));
    final software = androidQualityLines(data, {}, selected);
    expect(software, containsAll(['帧率 30', '延迟 18 毫秒']));
    expect(software.any((line) => line.startsWith('输出')), isFalse);
  });

  test('网络接收独立于解码输入和软件回退，保留原有选择', () {
    final data = QualityMonitorData()..receivedFps = '120';
    final video = <String, dynamic>{
      'textureId': 1, 'submittedFrames': 88, 'statsMs': 1000,
    };
    expect(androidQualityLines(data, video, androidQualityParseFields('')),
        containsAll(['接收 120 帧/秒', '输入 88 帧/秒']));
    expect(androidQualityLines(data, {}, {'received'}), ['接收 120 帧/秒']);
    expect(androidQualityLines(data, video, androidQualityParseFields('input')),
        ['输入 88 帧/秒']);
  });

  test('保存的显示项会过滤未选择的字段', () {
    final data = QualityMonitorData()..speed = '1 MB/s';
    expect(androidQualityLines(data, {}, androidQualityParseFields('speed')),
        ['速度 1 MB/s']);
    expect(androidQualityLines(data, {}, androidQualityParseFields('delay')),
        ['延迟 - 毫秒']);
    expect(androidQualityLines(data, {}, androidQualityParseFields('output')),
        ['软件解码']);
  });

  test('高动态范围显示表面不显示纹理取用帧率', () {
    final lines = androidQualityLines(QualityMonitorData(), {
      'textureId': 1,
      'hdrSurface': true,
      'textureFps': 0,
    }, {'texture', 'hdr'});
    expect(lines.first, '原生显示表面');
    expect(lines.last, contains('10 位 4:2:0'));
    expect(lines.last, contains('位深未报告'));
    expect(lines.last, contains('等待渲染回调'));
    final ordinary = androidQualityLines(QualityMonitorData(), {
      'textureId': 1, 'displayHdr10': true, 'decoderHdr10': true,
    }, {'hdr'});
    expect(ordinary.single, contains('标准动态范围'));
    expect(ordinary.single, isNot(contains('10 位')));
  });

  testWidgets('浮层在窄屏显示且触摸穿透', (tester) async {
    var taps = 0;
    await tester.pumpWidget(MaterialApp(
      home: Center(
        child: SizedBox(
          width: 180,
          child: Stack(children: [
            Positioned.fill(child: GestureDetector(onTap: () => taps++)),
            const AndroidQualityMonitorContent(lines: [
              '输入 30 帧/秒', '输出 29 帧/秒', '延迟 18 毫秒',
            ]),
          ]),
        ),
      ),
    ));
    expect(tester.takeException(), isNull);
    await tester.tapAt(tester.getCenter(find.text('延迟 18 毫秒')));
    expect(taps, 1);
  });

  testWidgets('展开工具栏时等待中的按钮不会把背景撑满画布', (tester) async {
    for (final right in [false, true]) {
      final expanded = ValueNotifier(false);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: ValueListenableBuilder<bool>(
            valueListenable: expanded,
            builder: (context, open, _) => Align(
              alignment: Alignment.bottomRight,
              child: open
                  ? AndroidSessionToolbar(
                      right: right,
                      color: Colors.blue,
                      child: Flex(
                        direction: right ? Axis.vertical : Axis.horizontal,
                        children: [Container(), const Icon(Icons.close)],
                      ),
                    )
                  : EdgeToolbarButton(
                      initialEdge: Alignment.bottomRight,
                      onDock: (_) {},
                      onPressed: () => expanded.value = true,
                    ),
            ),
          ),
        ),
      ));
      await tester.tap(find.byIcon(Icons.expand_less));
      await tester.pump();
      final size = tester.getSize(find.byType(AndroidSessionToolbar));
      expect(right ? size.width : size.height, kMinInteractiveDimension);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      expanded.dispose();
    }
  });
  testWidgets('悬浮按钮松手后吸边，减少动画时直接停靠', (tester) async {
    for (final reduced in [false, true]) {
      Alignment? docked;
      await tester.pumpWidget(MaterialApp(home: MediaQuery(
        data: MediaQueryData(disableAnimations: reduced),
        child: Scaffold(body: EdgeToolbarButton(
          key: ValueKey(reduced),
          initialEdge: Alignment.bottomRight,
          onDock: (edge) => docked = edge,
          onPressed: () {},
        )),
      )));
      final button = find.byIcon(Icons.expand_less);
      final start = tester.getCenter(button);
      final drag = await tester.startGesture(start);
      await drag.moveBy(const Offset(-25, -25));
      await tester.pump();
      await drag.moveBy(const Offset(-180, -60));
      await tester.pump();
      final released = tester.getCenter(button);
      expect(released.dy, lessThan(start.dy));
      await drag.up();
      await tester.pump();
      expect(docked?.y, 1);
      await tester.pump(const Duration(milliseconds: 60));
      final mid = tester.getCenter(button);
      if (reduced) {
        expect(mid.dy, closeTo(start.dy, .5));
      } else {
        expect(mid.dy, greaterThan(released.dy));
        expect(mid.dy, lessThan(start.dy));
      }
      await tester.pumpAndSettle();
      expect(tester.getCenter(button).dy, closeTo(start.dy, .5));
    }
  });
}
