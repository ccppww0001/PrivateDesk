import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import '../../consts.dart' show kCommConfKeyLang;
import '../../models/model.dart';
import '../../models/platform_model.dart';

const _option = 'privatedesk-android-quality-fields';

const androidQualityFields = <String, String>{
  'received': '网络接收',
  'input': '解码输入',
  'output': '硬解输出',
  'texture': '纹理取用',
  'delay': '延迟',
  'decode': '解码耗时',
  'speed': '速度',
  'fps': '帧率',
  'bitrate': '码率',
  'codec': '编码格式',
  'chroma': '色度',
  'refresh': '刷新率',
  'decoder': '解码器',
  'hdr': '高动态范围',
  'lowLatency': '低延迟',
  'waits': '队列等待',
  'resyncs': '重新同步',
  'first': '首帧复用',
};

const _englishFields = {
  'received': 'Network receive', 'input': 'Decoder input',
  'output': 'Decoder output', 'texture': 'Texture', 'delay': 'Latency',
  'decode': 'Decode time', 'speed': 'Speed', 'fps': 'Frame rate',
  'bitrate': 'Bitrate', 'codec': 'Codec', 'chroma': 'Chroma',
  'refresh': 'Refresh rate', 'decoder': 'Decoder', 'hdr': 'HDR',
  'lowLatency': 'Low latency', 'waits': 'Queue waits',
  'resyncs': 'Resyncs', 'first': 'First frame',
};

bool androidUsesChinese(String language, String systemLocale) {
  final effective = language.isEmpty || language == 'default' ? systemLocale : language;
  return effective.toLowerCase().startsWith('zh');
}

bool get androidSessionChinese =>
    androidUsesChinese(bind.mainGetLocalOption(key: kCommConfKeyLang), localeName);

const _layout = 'privatedesk-monitor-layout';
final _vertical = ValueNotifier(bind.mainGetLocalOption(key: _layout) == 'vertical');
final _preferences = Listenable.merge([_selected, _vertical]);

const _defaults = {'received', 'input', 'output', 'texture', 'delay', 'decode'};

Iterable<String> androidQualityVisibleFields(bool showTenBit) =>
    androidQualityFields.keys.where((key) => showTenBit || key != 'hdr');

Set<String> androidQualityParseFields(String value) {
  final saved = value.split(',').where(androidQualityFields.containsKey).toSet();
  return saved.isEmpty ? {..._defaults} : saved;
}

final ValueNotifier<Set<String>> _selected = ValueNotifier(
    androidQualityParseFields(bind.mainGetLocalOption(key: _option)));

String _value(Object? value) => value == null ? '-' : '$value';

/// 仅硬件解码有效时显示其专属统计，软件回退时保留原有帧率和延迟。
List<String> androidQualityLines(
    QualityMonitorData data, Map<String, dynamic> video, Set<String> fields,
    {bool english = false, bool showTenBit = true}) {
  final hardware = (video['textureId'] as int? ?? -1) >= 0;
  final hdr = hardware && video['hdrSurface'] == true;
  final hdrStatus = video['sdr10Selected'] == true
      ? video['hdrOffered'] == true
          ? (english ? 'SDR · Main 10 requested' : '标准动态范围 · 已请求十位')
          : (english ? 'SDR · Main 10 unavailable' : '标准动态范围 · 十位未就绪')
      : video['hdrAllowed'] == false
      ? (english ? 'SDR · HDR10 disabled' : '标准动态范围 · 已手动关闭 HDR10')
      : video['hdrOffered'] == true
          ? (english ? 'SDR · HDR10 requested' : '标准动态范围 · 已请求 HDR10')
          : (english ? 'SDR' : '标准动态范围');
  final values = <String, String>{};
  if (hardware) {
    final frames = video['submittedFrames'];
    final ms = video['statsMs'];
    final input = frames is num && ms is num && ms >= 1000
        ? (frames * 1000 ~/ ms).toString()
        : '-';
    // MediaCodec 接受配置并不证实驱动已启用低延迟。
    final low = video['lowLatencyRequested'] == true
        ? video['lowLatencyAdvertised'] == true
            ? (english ? 'Requested' : '已请求')
            : (english ? 'Requested (unconfirmed)' : '已请求（未确认）')
        : (english ? 'Not requested' : '未请求');
    final decode = video['decodeMs'] is num
        ? (video['decodeMs'] as num).toStringAsFixed(2) : '-';
    values.addAll(english ? {
      'input': 'In $input fps',
      'output': 'Out ${_value(video['fps'])} fps',
      'texture': hdr ? 'SurfaceView' : 'Texture ${_value(video['textureFps'])} fps',
      'decode': 'Decode $decode ms',
      'refresh': 'Refresh ${_value(video['refreshHz'])} Hz',
      'decoder': 'Decoder ${_value(video['decoder'])}',
      'lowLatency': 'Low latency $low',
      'waits': 'Waits ${_value(video['queueWaits'])}',
      'resyncs': 'Resyncs ${_value(video['resyncs'])}',
      'first': video['reused'] == true ? 'First frame reused' : 'First frame reloaded',
    } : {
      'input': '输入 $input 帧/秒',
      'output': '输出 ${_value(video['fps'])} 帧/秒',
      'texture': hdr ? '原生显示表面' : '纹理 ${_value(video['textureFps'])} 帧/秒',
      'decode': '解码 $decode 毫秒',
      'refresh': '刷新 ${_value(video['refreshHz'])} 赫兹',
      'decoder': '解码器 ${_value(video['decoder'])}',
      'lowLatency': '低延迟 $low',
      'waits': '等待 ${_value(video['queueWaits'])} 次',
      'resyncs': '重同步 ${_value(video['resyncs'])} 次',
      'first': video['reused'] == true ? '首帧已复用' : '首帧已重取',
    });
  }
  if (showTenBit && fields.contains('hdr') && english) {
    String support(String key) => video[key] == true ? 'yes' : '?';
    final capability = 'HDR10 display ${support("displayHdr10")} · decoder ${support("decoderHdr10")}';
    final format = (video['hdrOutputFormat'] as String? ?? '')
        .replaceAll('格式 ', 'Format ').replaceAll('，', ', ')
        .replaceAll('位深未报告', 'bit depth unknown');
    values['hdr'] = hdr
        ? '$capability\nHEVC Main 10 · 10-bit 4:2:0 · mastering verified'
            '\nBT.2020 · PQ · limited · ${format.isEmpty ? "bit depth unknown" : format}'
            '\nMetadata ${support("hdrMetadata")} · ${video["hdrRendered"] == true ? "Rendered" : "Awaiting render"}'
        : '$capability\n${video["hdrPending"] == true ? "Preparing SurfaceView" : hdrStatus}'
            '${video["reason"] == null ? "" : " · Hardware fallback"}';
  } else if (showTenBit && fields.contains('hdr')) {
    final capability = '屏幕${video['displayHdr10'] == true ? '支持' : '未确认'} HDR10，'
        '解码器${video['decoderHdr10'] == true ? '支持' : '未确认'} HDR10';
    values['hdr'] = hdr
        ? '$capability\n码流 HEVC Main 10 · 10 位 4:2:0 · 主显示器元数据已验证'
            '\n解码输出 BT.2020 · PQ · 有限范围 · ${video['hdrOutputFormat'] ?? '位深未报告'}'
            '\n静态元数据${video['hdrMetadata'] == true ? '已报告' : '未报告'} · SurfaceView ${video['hdrRendered'] == true ? '已收到渲染回调' : '等待渲染回调'}'
        : '$capability\n${video['hdrPending'] == true ? '正在准备原生显示表面' : hdrStatus}'
            '${video['reason'] == null ? '' : ' · ${video['reason']}'}';
  }
  if (showTenBit && hdr && fields.contains('hdr') && video['surfaceSize'] != null) {
    final ratio = video['displayRatio'];
    final label = ratio is num ? ' · HDR/SDR ${ratio.toStringAsFixed(2)}×' : '';
    values['hdr'] = "${values['hdr']}\n${video['surfaceSize']}$label";
  }
  if (showTenBit && hardware && !hdr && fields.contains('hdr') && video['reason'] == null &&
      video['hdrPending'] != true) {
    final color = video['outputColor'] as String? ?? '';
    if (color.isNotEmpty) {
      final output = english ? color : color.replaceAll('limited', '有限范围').replaceAll('full', '全范围');
      final stream = video['sdr10'] == true
          ? (english ? 'HEVC Main 10 · 10-bit SDR · BT.709 · 4:2:0' : 'HEVC Main 10 · 10 位标准动态范围 · BT.709 · 4:2:0')
          : hdrStatus;
      final capability = values['hdr']!.split('\n').first;
      values['hdr'] = '$capability\n$stream\n${english ? "Decoder" : "解码输出"} $output';
    }
  }
  values.addAll(english ? {
    'received': 'Received ${_value(data.receivedFps)} fps',
    'delay': 'Latency ${_value(data.delay)} ms',
    'speed': 'Speed ${_value(data.speed)}',
    'fps': 'Frame rate ${_value(data.fps)}',
    'bitrate': 'Target ${_value(data.targetBitrate)} kbps',
    'codec': 'Codec ${_value(data.codecFormat)}',
    'chroma': hdr ? 'Chroma 4:2:0' : 'Chroma ${_value(data.chroma)}',
  } : {
    'received': '接收 ${_value(data.receivedFps)} 帧/秒',
    'delay': '延迟 ${_value(data.delay)} 毫秒',
    'speed': '速度 ${_value(data.speed)}',
    'fps': '帧率 ${_value(data.fps)}',
    'bitrate': '目标码率 ${_value(data.targetBitrate)} 千比特/秒',
    'codec': '编码 ${_value(data.codecFormat)}',
    'chroma': hdr ? '色度 4:2:0' : '色度 ${_value(data.chroma)}',
  });
  final result = androidQualityFields.keys
      .where((key) => fields.contains(key) && values.containsKey(key))
      .map((key) => values[key]!)
      .toList();
  if (!hardware && fields.contains('input') && !fields.contains('fps')) {
    result.insert(0, values['fps']!);
  }
  if (!hardware && result.isEmpty) result.add(english ? 'Software decoding' : '软件解码');
  return result;
}

class AndroidQualityMonitor extends StatelessWidget {
  const AndroidQualityMonitor({
    super.key,
    required this.model,
    required this.video,
    required this.showTenBit,
  });

  final bool showTenBit;
  final QualityMonitorModel model;
  final ValueListenable<Map<String, dynamic>> video;

  @override
  Widget build(BuildContext context) {
    // 在会话界面构建时读取语言，避免每次解码统计刷新都跨端查询。
    final english = !androidSessionChinese;
    return ListenableBuilder(
        listenable: model,
        builder: (context, _) => !model.show
            ? const SizedBox.shrink()
            : ValueListenableBuilder<Map<String, dynamic>>(
                valueListenable: video,
                builder: (context, info, _) => ListenableBuilder(
                  listenable: _preferences,
                  builder: (context, _) => AndroidQualityMonitorContent(
                    vertical: _vertical.value,
                    lines: androidQualityLines(model.data, info, _selected.value,
                        english: english, showTenBit: showTenBit),
                  ),
                ),
              ),
      );
  }
}

class AndroidQualityMonitorContent extends StatelessWidget {
  const AndroidQualityMonitorContent({super.key, required this.lines, this.vertical = false});

  final bool vertical;

  final List<String> lines;

  @override
  Widget build(BuildContext context) {
    if (lines.isEmpty) return const SizedBox.shrink();
    final items = lines.map((line) => Text(line,
        style: const TextStyle(color: Colors.white, fontSize: 12, height: 1.35))).toList();
    return IgnorePointer(
      child: Container(
        constraints: BoxConstraints(
          maxWidth: MediaQuery.sizeOf(context).width - 24,
          maxHeight: MediaQuery.sizeOf(context).height - 24,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
        color: Colors.black.withAlpha(160),
        child: vertical
            ? Wrap(direction: Axis.vertical, runSpacing: 8, children: items)
            : Wrap(spacing: 8, children: items),
      ),
    );
  }
}

// 弹窗按内容测量宽度。固定这一栏的首选宽度，窄屏由父级约束收紧。
class AndroidQualitySection extends StatelessWidget {
  const AndroidQualitySection({super.key, required this.title, required this.children});

  final String title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => SizedBox(
        width: 360,
        child: ExpansionTile(
          tilePadding: EdgeInsets.zero,
          title: Text(title),
          children: children,
        ),
      );
}

class AndroidQualityMonitorSettings extends StatelessWidget {
  const AndroidQualityMonitorSettings({super.key, required this.showTenBit});

  final bool showTenBit;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _preferences,
    builder: (context, _) {
      final en = !androidSessionChinese;
      final selected = _selected.value;
      final visibleFields = androidQualityVisibleFields(showTenBit).toSet();
      final visibleSelected = selected.intersection(visibleFields);
      return AndroidQualitySection(
        title: en ? 'Quality monitor' : '质量监测显示项',
        children: [
          Wrap(spacing: 6, children: [
            for (final vertical in [false, true])
              ChoiceChip(
                label: Text(vertical ? (en ? 'Vertical' : '纵向') : (en ? 'Horizontal' : '横向')),
                selected: _vertical.value == vertical,
                onSelected: (_) {
                  _vertical.value = vertical;
                  bind.mainSetLocalOption(key: _layout, value: vertical ? 'vertical' : 'horizontal');
                },
              ),
          ]),
          Wrap(
            spacing: 6,
            children: (en ? _englishFields : androidQualityFields).entries
                .where((entry) => visibleFields.contains(entry.key)).map((entry) {
                return FilterChip(
                  label: Text(entry.value),
                  selected: selected.contains(entry.key),
                  onSelected: visibleSelected.length == 1 && visibleSelected.contains(entry.key)
                      ? null : (enabled) {
                    final next = {...selected};
                    if (enabled) {
                      next.add(entry.key);
                    } else {
                      next.remove(entry.key);
                    }
                    _selected.value = next;
                    bind.mainSetLocalOption(key: _option, value: next.join(','));
                  },
                );
              }).toList(),
          ),
        ],
      );
    },
  );
}
