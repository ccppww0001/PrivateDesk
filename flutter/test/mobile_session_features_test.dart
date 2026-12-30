import 'package:flutter_hbb/mobile/session_features.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final controller in ['Android', 'iOS', 'Web']) {
    for (final peer in ['Windows', 'Linux', 'Mac OS', 'Android', '']) {
      test('$controller → $peer 手势和显示选项', () {
        for (final wireless in [false, true]) {
          final session = MobileSessionFeatures(
            android: controller == 'Android',
            ios: controller == 'iOS',
            peer: peer,
            wireless: wireless,
          );
          expect(session.desktopGestures, controller != 'Web' &&
              peer.isNotEmpty && peer != 'Android');
          expect(session.tenBit, controller == 'Android' && peer == 'Windows');
          expect(session.wirelessDisplay,
              controller != 'Web' && peer == 'Windows' && wireless);
        }
      });
    }
  }
}
