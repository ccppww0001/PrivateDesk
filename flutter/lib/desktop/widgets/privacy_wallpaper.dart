import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

class PrivacyWallpaper extends StatefulWidget {
  const PrivacyWallpaper(
      {super.key, required this.language, required this.systemLocale});
  final String language;
  final String systemLocale;

  @override
  State<PrivacyWallpaper> createState() => _PrivacyWallpaperState();
}

class _PrivacyWallpaperState extends State<PrivacyWallpaper> {
  ui.Image? preview;
  bool busy = true;
  bool failed = false;
  bool saved = false;
  File get file => File(
      Platform.environment["LOCALAPPDATA"]! + r"\PrivateDesk\privacy.rgba");

  @override
  void initState() {
    super.initState();
    load();
  }

  @override
  void dispose() {
    preview?.dispose();
    super.dispose();
  }

  void replace(ui.Image? image) {
    if (!mounted) {
      image?.dispose();
      return;
    }
    preview?.dispose();
    preview = image;
  }

  Future<void> load() async {
    try {
      if (!await file.exists()) return;
      saved = true;
      if (await file.length() > 8 + 3840 * 3840 * 4)
        throw const FormatException();
      final data = await file.readAsBytes();
      final header = ByteData.sublistView(data, 0, 8);
      final w = header.getUint32(0, Endian.little);
      final h = header.getUint32(4, Endian.little);
      if (w < 1 ||
          h < 1 ||
          w > 3840 ||
          h > 3840 ||
          data.length != 8 + w * h * 4) {
        throw const FormatException();
      }
      final decoded = Completer<ui.Image>();
      ui.decodeImageFromPixels(Uint8List.sublistView(data, 8), w, h,
          ui.PixelFormat.rgba8888, decoded.complete);
      replace(await decoded.future);
    } catch (_) {
      failed = true;
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> change({bool reset = false}) async {
    setState(() {
      busy = true;
      failed = false;
    });
    ui.Image? image;
    try {
      if (reset) {
        if (await file.exists()) await file.delete();
        saved = false;
        replace(null);
        return;
      }
      final result = await FilePicker.platform.pickFiles(
          type: FileType.custom,
          allowedExtensions: ['png', 'jpg', 'jpeg', 'webp']);
      if (result == null) return;
      final source = File(result.files.single.path!);
      if (await source.length() > 32 * 1024 * 1024)
        throw const FormatException();
      final codec = await ui.instantiateImageCodecWithSize(
          await ui.ImmutableBuffer.fromFilePath(source.path),
          getTargetSize: (w, h) {
        if (w <= 3840 && h <= 3840) return ui.TargetImageSize();
        return w >= h
            ? ui.TargetImageSize(width: 3840)
            : ui.TargetImageSize(height: 3840);
      });
      try {
        image = (await codec.getNextFrame()).image;
      } finally {
        codec.dispose();
      }
      // 小端宽高后接预乘透明度的像素，与 Windows 遮罩的黑色背景一致。
      final pixels =
          (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
      final header = ByteData(8)
        ..setUint32(0, image.width, Endian.little)
        ..setUint32(4, image.height, Endian.little);
      final dest = file;
      await dest.parent.create(recursive: true);
      final temp = File('${dest.path}.$pid.tmp');
      try {
        final sink = temp.openWrite();
        sink.add(header.buffer.asUint8List());
        sink.add(Uint8List.sublistView(pixels));
        await sink.close();
        await temp.rename(dest.path);
      } finally {
        if (await temp.exists()) await temp.delete();
      }
      saved = true;
      replace(image);
      image = null;
    } catch (_) {
      failed = true;
    } finally {
      image?.dispose();
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final lang = widget.language;
    final zh = (lang.isEmpty || lang == 'default' ? widget.systemLocale : lang)
        .toLowerCase()
        .startsWith('zh');
    final motion = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero : const Duration(milliseconds: 160);
    return Padding(
      padding: const EdgeInsets.only(left: 15, top: 6, bottom: 4),
      child: Row(children: [
        SizedBox(
            width: 128,
            height: 72,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: ColoredBox(
                color: Colors.black,
                child: Stack(fit: StackFit.expand, children: [
                  AnimatedOpacity(
                    opacity: busy ? .5 : 1,
                    duration: motion,
                    child: RawImage(image: preview, fit: BoxFit.contain),
                  ),
                  if (busy) const Center(child: SizedBox.square(
                    dimension: 20,
                    child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                  )),
                ]),
              ),
            )),
        const SizedBox(width: 16),
        Expanded(
            child:
                Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(zh ? '远程屏幕隐私壁纸' : 'Remote screen privacy wallpaper'),
          Wrap(spacing: 8, children: [
            OutlinedButton(
                onPressed: busy ? null : () => change(),
                child: Text(zh ? '选择图片' : 'Choose image')),
            TextButton(
                onPressed: busy || !saved ? null : () => change(reset: true),
                child: Text(zh ? '恢复纯黑' : 'Reset to black')),
          ]),
          if (failed)
            Text(
                zh
                    ? '壁纸读写失败，请检查图片和目录权限。'
                    : 'Check the image and folder permissions.',
                style: TextStyle(color: Theme.of(context).colorScheme.error)),
        ])),
      ]),
    );
  }
}
