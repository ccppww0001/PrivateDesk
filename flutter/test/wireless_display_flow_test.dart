import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart';
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/common/widgets/toolbar.dart' show TToggleMenu;
import 'package:flutter_hbb/mobile/widgets/dialog.dart' show setPrivacyModeDialog;
import 'package:flutter_hbb/generated_bridge.dart';
import 'package:flutter_hbb/mobile/widgets/wireless_display.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:uuid/uuid.dart';

final _id = UuidValue('00000000-0000-4000-8000-000000000001');

class _Binding extends Fake implements RustdeskImpl {
  final requests = <Map<String, dynamic>>[];
  @override
  String translate({required String name, required String locale, dynamic hint}) =>
      name;
  @override
  String mainGetLocalOption({required String key, dynamic hint}) => 'en';
  @override
  Future<void> sessionSetCommon(
      {required UuidValue sessionId,
      required String key,
      required String value,
      dynamic hint}) async {
    expect(key, 'pd-wireless');
    requests.add(jsonDecode(value) as Map<String, dynamic>);
  }
}

class _Session extends Fake implements FFI {
  @override
  final id = 'wireless-flow';
  @override
  UuidValue get sessionId => _id;
  @override
  late final ffiModel = FfiModel(WeakReference(this));
  @override
  final dialogManager = OverlayDialogManager();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('隐私模式按主机状态更新，选择后仅关闭当前面板', (tester) async {
    platformFFI.setBindingForTesting(_Binding());
    final overlay = OverlayKeyState();
    final manager = OverlayDialogManager()..setOverlayState(overlay);
    await tester
        .pumpWidget(MaterialApp(home: Scaffold(body: Overlay(key: overlay.key))));
    PrivacyModeState.init('privacy-ui');
    addTearDown(() => PrivacyModeState.delete('privacy-ui'));
    final state = PrivacyModeState.find('privacy-ui');
    final submitted = <bool?>[];
    manager.show((_, close, context) => const Center(child: Text('Session notice')));
    setPrivacyModeDialog(
        manager,
        () => [
              TToggleMenu(
                  child: const Text('Screen cover'),
                  value: state.value == 'cover',
                  onChanged: submitted.add),
              TToggleMenu(
                  child: const Text('Virtual screen'),
                  value: state.value == 'virtual',
                  onChanged: null),
            ]);
    await tester.pumpAndSettle();
    state.value = 'cover';
    await tester.pumpAndSettle();
    expect(
        tester
            .widget<SwitchListTile>(find.widgetWithText(SwitchListTile, 'Screen cover'))
            .value,
        isTrue);
    await tester.tap(find.text('Virtual screen'));
    await tester.pumpAndSettle();
    expect(submitted, isEmpty);
    await tester.tap(find.text('Screen cover'));
    await tester.pumpAndSettle();
    expect(submitted, [false]);
    expect(find.text('Screen cover'), findsNothing);
    expect(find.text('Session notice'), findsOneWidget);
    manager.dismissAll();
    await tester.pump();
  });

  for (final size in [const Size(430, 900), const Size(900, 430)]) {
    testWidgets('wireless display flow on $size', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final panel =
          size.width < size.height ? const Size(1600, 2560) : const Size(2560, 1600);
      tester.view.display.size = panel;
      tester.view.display.refreshRate = 120;
      addTearDown(tester.view.display.reset);
      final binding = _Binding();
      platformFFI.setBindingForTesting(binding);
      final session = _Session();
      PrivacyModeState.init(session.id);
      addTearDown(() {
        PrivacyModeState.delete(session.id);
        session.ffiModel.dispose();
      });
      final peer = session.ffiModel.pi;
      peer.platform = 'Windows';
      peer.version = '1.5.5';
      peer.platformAdditions['pd_wireless'] = true;
      final overlay = OverlayKeyState();
      session.dialogManager.setOverlayState(overlay);
      final selected = <int>[];
      var menuClosed = false;
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: Overlay(
        key: overlay.key,
        initialEntries: [
          OverlayEntry(
              builder: (_) => Material(
                  child: wirelessDisplayEntry(session, () => menuClosed = true,
                      (index) async => selected.add(index))))
        ],
      ))));
      Future<void> click(String text) async {
        final finder = find.text(text).last;
        await tester.ensureVisible(finder);
        await tester.pump(const Duration(milliseconds: 200));
        expect(finder.hitTestable(), findsOneWidget, reason: text);
        await tester.tap(finder);
        await tester.pump(const Duration(milliseconds: 200));
      }

      void ack(Map<String, dynamic> value) {
        peer.platformAdditions['pd_screen'] = value;
        session.ffiModel.notifyListeners();
      }

      final inactive = <String, dynamic>{
        'action': 'status',
        'active': false,
        'fit': true
      };
      final active = <String, dynamic>{
        'action': 'open',
        'active': true,
        'index': 1,
        'primary': 0,
        'width': 1920,
        'height': 1080,
        'hz': 60,
        'custom': true,
        'dpi': 100,
        'modes': [
          [1920, 1080, 60],
          [1280, 720, 120]
        ],
        'scales': [100, 125, 150]
      };
      await click('Wireless display');
      expect(menuClosed, isTrue);
      expect(binding.requests.last['action'], 'status');
      ack({...inactive, 'custom': false});
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.textContaining('advanced driver is unavailable'), findsOneWidget);
      expect(
          tester
              .widget<ElevatedButton>(
                  find.widgetWithText(ElevatedButton, 'Extend desktop'))
              .onPressed,
          isNull);
      ack({...inactive, 'custom': true});
      await tester.pump(const Duration(milliseconds: 200));
      await click('Custom display mode');
      await click('Use local display settings');
      // 横屏键盘出现后仍可编辑，收起键盘时不丢失焦点对应的内容。
      tester.view.viewInsets = const FakeViewPadding(bottom: 220);
      addTearDown(tester.view.resetViewInsets);
      await tester.pumpAndSettle();
      await tester.enterText(find.widgetWithText(TextField, 'Width'), '2222');
      await tester.enterText(find.widgetWithText(TextField, 'Height'), '1334');
      await tester.enterText(find.widgetWithText(TextField, 'Refresh rate'), '100');
      tester.view.resetViewInsets();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await click('Extend desktop');
      expect(binding.requests.last,
          {'action': 'open', 'width': 2222, 'height': 1334, 'hz': 100});
      // 等待中禁止重复创建，失败时保留自定义输入供重试。
      expect(find.text('Creating display…'), findsOneWidget);
      expect(
          tester
              .widget<ElevatedButton>(
                  find.widgetWithText(ElevatedButton, 'Extend desktop'))
              .onPressed,
          isNull);
      ack({...inactive, 'custom': true, 'action': 'open', 'error': 'Disconnected'});
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('2222'), findsOneWidget);
      expect(find.textContaining('Disconnected'), findsOneWidget);
      await click('Extend desktop');
      expect(binding.requests.last['width'], 2222);
      ack(active);
      await tester.pump(const Duration(milliseconds: 200));
      expect(selected, [1]);
      await click('Use local display settings');
      await click('Apply');
      expect(binding.requests.last, {
        'action': 'configure',
        'width': panel.width.toInt(),
        'height': panel.height.toInt(),
        'hz': 120,
        'dpi': 100
      });
      ack({...active, 'action': 'configure'});
      await tester.pump(const Duration(milliseconds: 200));
      await tester.enterText(find.widgetWithText(TextField, 'Width'), '100');
      await tester.pump();
      expect(find.textContaining('Width and height 640'), findsOneWidget);
      final apply =
          tester.widget<ElevatedButton>(find.widgetWithText(ElevatedButton, 'Apply'));
      expect(apply.onPressed, isNull);
      await tester.enterText(find.widgetWithText(TextField, 'Width'), '2222');
      await tester.enterText(find.widgetWithText(TextField, 'Height'), '1334');
      await tester.enterText(find.widgetWithText(TextField, 'Refresh rate'), '100');
      await tester.pump();
      await click('Apply');
      expect(binding.requests.last, {
        'action': 'configure',
        'width': 2222,
        'height': 1334,
        'hz': 100,
        'dpi': 100
      });
      ack({
        ...active,
        'action': 'configure',
        'index': 2,
        'width': 2222,
        'height': 1334,
        'hz': 100
      });
      await tester.pump(const Duration(milliseconds: 200));
      expect(selected.last, 2);
      if (size.width > size.height) {
        expect(find.text('Windows scaling').hitTestable(), findsOneWidget);
      }
      await click('Custom display mode');
      await tester.pumpAndSettle();
      expect(find.text('2222 × 1334 · 100 Hz'), findsNWidgets(2));
      await click('Resolution and refresh rate');
      await tester.pumpAndSettle();
      expect(find.text('Close display').hitTestable(), findsOneWidget);
      await click('1280 × 720 · 120 Hz');
      await click('Windows scaling');
      await click('150%');
      await click('Apply');
      expect(binding.requests.last,
          {'action': 'configure', 'width': 1280, 'height': 720, 'hz': 120, 'dpi': 150});
      ack({
        ...active,
        'action': 'configure',
        'width': 1280,
        'height': 720,
        'hz': 120,
        'dpi': 150
      });
      await tester.pump(const Duration(milliseconds: 200));
      await click('Close display');
      expect(selected.last, 0);
      expect(binding.requests.last['action'], 'close');
      ack({...inactive, 'action': 'close'});
      await tester.pump(const Duration(milliseconds: 200));
      await click('Done');
      await click('Wireless display');
      expect(binding.requests.last['action'], 'status');
      ack(inactive);
      await tester.pump(const Duration(milliseconds: 200));
      await click('Extend desktop');
      ack({...active, 'scaleOnly': true});
      await tester.pumpAndSettle();
      expect(selected.last, 1);
      final switches = selected.length;
      final plus = find.byTooltip('Increase Windows scaling');
      await tester.ensureVisible(plus);
      await tester.tap(plus);
      await tester.pump();
      expect(binding.requests.last, {'action': 'scale', 'dpi': 125});
      ack({...active, 'scaleOnly': true, 'action': 'scale', 'dpi': 125});
      await tester.pumpAndSettle();
      expect(find.text('125%'), findsOneWidget);
      expect(selected.length, switches);
      await click('Close display');
      ack({...inactive, 'action': 'close'});
      await tester.pump(const Duration(milliseconds: 200));
      await click('Extend desktop');
      await tester.pump(const Duration(seconds: 36));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.text('Timed out. You can retry.'), findsOneWidget);
      await click('Done');
    });
  }
}
