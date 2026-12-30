import 'package:flutter_hbb/consts.dart';

// 只对原生移动端接管桌面手势，未知对端和手机继续使用原有输入流程。
class MobileSessionFeatures {
  const MobileSessionFeatures({
    required this.android,
    required this.ios,
    required this.peer,
    required this.wireless,
  });

  final bool android;
  final bool ios;
  final String peer;
  final bool wireless;

  static bool desktopPeer(String platform) =>
      const {kPeerPlatformWindows, kPeerPlatformLinux, kPeerPlatformMacOS}
          .contains(platform);

  bool get desktopGestures => (android || ios) && desktopPeer(peer);

  // 十位解码使用安卓原生显示层，发送端目前只在 Windows 实现。
  bool get tenBit => android && peer == kPeerPlatformWindows;

  bool get wirelessDisplay =>
      (android || ios) && peer == kPeerPlatformWindows && wireless;
}
