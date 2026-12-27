import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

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

const _defaults = {'received', 'input', 'output', 'texture', 'delay', 'decode'};

Set<String> androidQualityParseFields(String value) {
  final saved = value.split(',').where(androidQualityFields.containsKey).toSet();
  return saved.isEmpty ? {..._defaults} : saved;
}

final ValueNotifier<Set<String>> _selected = ValueNotifier(
    androidQualityParseFields(bind.mainGetLocalOption(key: _option)));

String _value(Object? value) => value == null ? '-' : '$value';

/// 仅硬件解码有效时显示其专属统计，软件回退时保留原有帧率和延迟。
List<String> androidQualityLines(
    QualityMonitorData data, Map<String, dynamic> video, Set<String> fields) {
  final hardware = (video['textureId'] as int? ?? -1) >= 0;
  final hdr = hardware && video['hdrSurface'] == true;
  final values = <String, String>{};
  if (hardware) {
    final frames = video['submittedFrames'];
    final ms = video['statsMs'];
    final input = frames is num && ms is num && ms >= 1000
        ? (frames * 1000 ~/ ms).toString()
        : '-';
    values.addAll({
      'input': '输入 $input 帧/秒',
      'output': '输出 ${_value(video['fps'])} 帧/秒',
      'texture': hdr ? '原生显示表面' : '纹理 ${_value(video['textureFps'])} 帧/秒',
      'decode': '解码 ${video['decodeMs'] is num ? (video['decodeMs'] as num).toStringAsFixed(2) : '-'} 毫秒',
      'refresh': '刷新 ${_value(video['refreshHz'])} 赫兹',
      'decoder': '解码器 ${_value(video['decoder'])}',
      'lowLatency': '低延迟 ${video['lowLatencyRequested'] == true ? (video['lowLatencyAdvertised'] == true ? '已请求' : '试探请求') : '未启用'}',
      'waits': '等待 ${_value(video['queueWaits'])} 次',
      'resyncs': '重同步 ${_value(video['resyncs'])} 次',
      'first': video['reused'] == true ? '首帧已复用' : '首帧已重取',
    });
  }
  if (fields.contains('hdr')) {
    final capability = '屏幕${video['displayHdr10'] == true ? '支持' : '未确认'} HDR10，'
        '解码器${video['decoderHdr10'] == true ? '支持' : '未确认'} HDR10';
    values['hdr'] = hdr
        ? '$capability\n码流 HEVC Main 10 · 10 位 4:2:0 · 主显示器元数据已验证'
            '\n解码输出 BT.2020 · PQ · 有限范围 · ${video['hdrOutputFormat'] ?? '位深未报告'}'
            '\n静态元数据${video['hdrMetadata'] == true ? '已报告' : '未报告'} · SurfaceView ${video['hdrRendered'] == true ? '已收到渲染回调' : '等待渲染回调'}'
        : '$capability\n${video['hdrPending'] == true ? '正在准备原生显示表面' : '标准动态范围'}'
            '${video['reason'] == null ? '' : ' · ${video['reason']}'}';
  }
  values.addAll({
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
    result.insert(0, '帧率 ${_value(data.fps)}');
  }
  if (!hardware && result.isEmpty) result.add('软件解码');
  return result;
}

class AndroidQualityMonitor extends StatelessWidget {
  const AndroidQualityMonitor({
    super.key,
    required this.model,
    required this.video,
  });

  final QualityMonitorModel model;
  final ValueListenable<Map<String, dynamic>> video;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: model,
        builder: (context, _) => !model.show
            ? const SizedBox.shrink()
            : ValueListenableBuilder<Map<String, dynamic>>(
                valueListenable: video,
                builder: (context, info, _) => ValueListenableBuilder<Set<String>>(
                  valueListenable: _selected,
                  builder: (context, fields, _) => AndroidQualityMonitorContent(
                    lines: androidQualityLines(model.data, info, fields),
                  ),
                ),
              ),
      );
}

class AndroidQualityMonitorContent extends StatelessWidget {
  const AndroidQualityMonitorContent({super.key, required this.lines});

  final List<String> lines;

  @override
  Widget build(BuildContext context) {
    if (lines.isEmpty) return const SizedBox.shrink();
    return IgnorePointer(
      child: Container(
        constraints: const BoxConstraints(maxWidth: 300),
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 4),
        color: Colors.black.withAlpha(160),
        child: Wrap(
          spacing: 8,
          children: lines
              .map((line) => Text(line,
                  style: const TextStyle(color: Colors.white, fontSize: 12, height: 1.35)))
              .toList(),
        ),
      ),
    );
  }
}

class AndroidQualityMonitorSettings extends StatelessWidget {
  const AndroidQualityMonitorSettings({super.key});

  @override
  Widget build(BuildContext context) => ExpansionTile(
        tilePadding: EdgeInsets.zero,
        title: const Text('质量监测显示项'),
        children: [
          ValueListenableBuilder<Set<String>>(
            valueListenable: _selected,
            builder: (context, selected, _) => Wrap(
              spacing: 6,
              children: androidQualityFields.entries.map((entry) {
                return FilterChip(
                  label: Text(entry.value),
                  selected: selected.contains(entry.key),
                  onSelected: selected.length == 1 && selected.contains(entry.key)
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
          ),
        ],
      );
}
