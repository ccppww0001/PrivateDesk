import 'package:flutter_hbb/mobile/widgets/wireless_display.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('parses only positive supported display modes', () {
    final modes = WirelessDisplayMode.parse([
      [1920, 1080, 60],
      [2560, 1440, 120],
      [0, 1080, 60],
      ['bad', 900, 60],
    ]);

    expect(modes.map((mode) => mode.value), ['1920x1080@60', '2560x1440@120']);
  });

  test('parses unique positive Windows scaling values in order', () {
    expect(wirelessDisplayScales([125, 100, 125, 0, '150', 'bad']),
        [100, 125, 150]);
  });
}
