import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_hbb/common.dart' show CustomAlertDialog;
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/consts.dart';
import 'package:flutter_hbb/mobile/widgets/android_quality_monitor.dart';
import 'package:flutter_hbb/models/model.dart';
import 'package:flutter_hbb/models/platform_model.dart';

class WirelessDisplayMode {
  const WirelessDisplayMode(this.width, this.height, this.hz);

  final int width;
  final int height;
  final int hz;

  String get value => '${width}x$height@$hz';

  static List<WirelessDisplayMode> parse(Object? value) {
    if (value is! List) return const [];
    return value
        .whereType<List>()
        .where((entry) => entry.length >= 3)
        .map((entry) {
          final width = int.tryParse('${entry[0]}');
          final height = int.tryParse('${entry[1]}');
          final hz = int.tryParse('${entry[2]}');
          if (width == null ||
              height == null ||
              hz == null ||
              width <= 0 ||
              height <= 0 ||
              hz <= 0) {
            return null;
          }
          return WirelessDisplayMode(width, height, hz);
        })
        .whereType<WirelessDisplayMode>()
        .toList();
  }
}

List<int> wirelessDisplayScales(Object? value) {
  if (value is! List) return const [];
  return value
      .map((entry) => int.tryParse('$entry'))
      .whereType<int>()
      .where((scale) => scale > 0)
      .toSet()
      .toList()
    ..sort();
}

Widget wirelessDisplayEntry(
    FFI ffi, VoidCallback closeMenu, Future<void> Function(int) select) {
  final title = androidSessionChinese ? '无线副屏' : 'Wireless display';
  return ListTile(
    contentPadding: EdgeInsets.zero,
    visualDensity: VisualDensity.compact,
    title: Text(title),
    onTap: () {
      closeMenu();
      ffi.dialogManager.show((_, close, context) => CustomAlertDialog(
            title: Text(title),
            content: WirelessDisplayDialog(
                ffi: ffi, onDismiss: close, onSelectDisplay: select),
          ));
    },
  );
}

class WirelessDisplayDialog extends StatefulWidget {
  const WirelessDisplayDialog({
    super.key,
    required this.ffi,
    required this.onSelectDisplay,
    required this.onDismiss,
  });

  final FFI ffi;
  final Future<void> Function(int index) onSelectDisplay;
  final VoidCallback onDismiss;

  @override
  State<WirelessDisplayDialog> createState() => _WirelessDisplayDialogState();
}

class _WirelessDisplayDialogState extends State<WirelessDisplayDialog> {
  static const _timeout = Duration(seconds: 35);
  Timer? _requestTimeout;
  String? _pending;
  bool get _busy => _pending != null;
  String? _expanded;
  final _width = TextEditingController();
  final _height = TextEditingController();
  final _hz = TextEditingController();
  bool _custom = false;

  WirelessDisplayMode? get _customMode {
    final w = int.tryParse(_width.text);
    final h = int.tryParse(_height.text);
    final hz = int.tryParse(_hz.text);
    if (w == null || h == null || hz == null ||
        w < 640 || w > 7680 || h < 640 || h > 7680 ||
        w * h > 33177600 || hz < 24 || hz > 240) return null;
    return WirelessDisplayMode(w, h, hz);
  }

  WirelessDisplayMode get _local {
    final view = View.of(context);
    final size = view.display.size;
    final hz = view.display.refreshRate;
    return WirelessDisplayMode(size.width.round(), size.height.round(),
        hz.isFinite && hz > 0 ? hz.round() : 0);
  }

  bool _timedOut = false;
  String? _requestError;
  Object? _lastScreen;
  String _modeValue = '';
  int? _dpi;

  bool get _chinese => androidSessionChinese;
  Map<String, dynamic> get _screen {
    final value = widget.ffi.ffiModel.pi.platformAdditions['pd_screen'];
    return value is Map<String, dynamic> ? value : const {};
  }

  @override
  void initState() {
    super.initState();
    final screen = _screen;
    _lastScreen = screen;
    _dpi = int.tryParse('${screen['dpi'] ?? ''}');
    widget.ffi.ffiModel.addListener(_onScreenUpdate);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_send('status'));
    });
  }

  @override
  void dispose() {
    _width.dispose();
    _height.dispose();
    _hz.dispose();
    _requestTimeout?.cancel();
    widget.ffi.ffiModel.removeListener(_onScreenUpdate);
    super.dispose();
  }

  void _onScreenUpdate() {
    final screen = _screen;
    // 每份回执都独立解析，忽略其他通知，同时允许相同的刷新结果。
    if (identical(screen, _lastScreen)) return;
    _lastScreen = screen;
    if (_busy && screen['action'] != _pending) return;
    final index = screen['index'];
    // 自定义模式可能重建设备，重新选择主机本次返回的显示器。
    if ((_pending == 'open' || (_pending == 'configure' && screen['custom'] == true)) &&
        screen['action'] == _pending &&
        screen['active'] == true &&
        screen['error'] == null &&
        index is int &&
        index >= 0) {
      unawaited(widget.onSelectDisplay(index));
    }
    _modeValue = "${screen['width']}x${screen['height']}@${screen['hz']}";
    if (screen['active'] != true || screen['custom'] != true) _custom = false;
    if (screen['active'] != true && screen['custom'] == true) {
      final local = _local;
      _width.text = '${local.width}';
      _height.text = '${local.height}';
      _hz.text = '${local.hz > 0 ? local.hz : 60}';
    } else if (!_custom) {
      _width.text = '${screen['width'] ?? ''}';
      _height.text = '${screen['height'] ?? ''}';
      _hz.text = '${screen['hz'] ?? ''}';
    }
    if (!mounted) return;
    setState(() {
      _pending = null;
      _timedOut = false;
      _requestTimeout?.cancel();
      _requestError = screen['error']?.toString();
      _dpi = int.tryParse('${screen['dpi'] ?? ''}') ?? _dpi;
    });
  }

  bool get _canCreate {
    final ffi = widget.ffi.ffiModel;
    return ffi.pi.platform == kPeerPlatformWindows &&
        ffi.pi.platformAdditions['pd_wireless'] == true &&
        ffi.pi.version.isNotEmpty &&
        ffi.keyboard &&
        !ffi.viewOnly &&
        PrivacyModeState.find(widget.ffi.id).value.isEmpty;
  }

  Future<void> _send(String action,
      {WirelessDisplayMode? mode, int? dpi}) async {
    if (_busy) return;
    if ((action == 'open' || action == 'configure') && !_canCreate) return;
    final payload = <String, dynamic>{'action': action};
    if (action == 'open' &&
        (_screen['fit'] == true || _screen['custom'] == true)) {
      final local = _screen['custom'] == true && _custom ? _customMode : _local;
      if (local == null) return;
      payload.addAll(
          {'width': local.width, 'height': local.height, 'hz': local.hz});
    }
    if (action == 'configure' && mode != null && dpi != null) {
      payload.addAll({
        'width': mode.width,
        'height': mode.height,
        'hz': mode.hz,
        'dpi': dpi
      });
    }
    setState(() {
      _pending = action;
      _expanded = null;
      _timedOut = false;
      _requestError = null;
    });
    _requestTimeout?.cancel();
    _requestTimeout = Timer(_timeout, () {
      if (!mounted || !_busy) return;
      setState(() {
        _pending = null;
        _timedOut = true;
      });
    });
    try {
      if (action == 'close' && _screen['primary'] is int) {
        await widget.onSelectDisplay(_screen['primary'] as int);
      }
      await bind.sessionSetCommon(
        sessionId: widget.ffi.sessionId,
        key: 'pd-wireless',
        value: jsonEncode(payload),
      );
    } catch (e) {
      _requestTimeout?.cancel();
      if (mounted) {
        setState(() {
          _pending = null;
          _requestError = e.toString();
        });
      }
    }
  }

  // 会话弹窗由 OverlayEntry 承载，导航器的下拉路由会落在遮罩后面。
  // 将参数列表直接展开到当前弹窗，沿用同一滚动区域和命中测试。
  Widget _choice(String label, String value, Map<String, String> items,
      bool enabled, ValueChanged<String> select) {
    final open = _expanded == label;
    return Column(mainAxisSize: MainAxisSize.min, children: [
      ListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(label),
          subtitle: Text(items[value] ?? value),
          trailing: Icon(open ? Icons.expand_less : Icons.expand_more),
          onTap: enabled
              ? () => setState(() => _expanded = open ? null : label)
              : null),
      if (open)
        for (final item in items.entries)
          RadioListTile<String>(
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: Text(item.value),
              value: item.key,
              groupValue: value,
              onChanged: enabled
                  ? (next) => setState(() {
                        if (next != null) select(next);
                        _expanded = null;
                      })
                  : null),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final local = _local;
    final screen = _screen;
    final modes = WirelessDisplayMode.parse(screen['modes']);
    final scales = wirelessDisplayScales(screen['scales']);
    WirelessDisplayMode? selectedMode;
    for (final mode in modes) {
      if (mode.value == _modeValue) selectedMode = mode;
    }
    selectedMode ??= modes.isEmpty ? null : modes.first;
    final selectedDpi =
        scales.contains(_dpi) ? _dpi : (scales.isEmpty ? null : scales.first);
    final active = screen['active'] == true;
    final appEnabled = _canCreate && !_busy;
    final index = screen['index'] is int ? screen['index'] as int : -1;
    return SizedBox(
        width: 380,
        child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_busy) const LinearProgressIndicator(),
              Text(
                  "${_chinese ? '本机屏幕' : 'Local display'}  ${local.width} × ${local.height}${local.hz > 0 ? ' · ${local.hz} Hz' : ''}"),
              if (!active && !_busy && screen['custom'] != false)
                Text(screen['custom'] == true
                    ? (_chinese
                        ? '默认使用本机屏幕参数，也可以自定义分辨率和刷新率。'
                        : 'Use this display or choose a custom resolution and refresh rate.')
                    : screen['fit'] == true
                    ? (_chinese
                        ? '优先匹配本机屏幕，驱动不支持时选用最接近的可用模式。'
                        : 'Use the closest mode the driver supports.')
                    : (_chinese
                        ? '旧版被控端按默认分辨率创建，请更新两端以自动匹配。'
                        : 'Update the host for automatic matching.')),
              if (active && index >= 0)
                Text(
                    "${_chinese ? '副屏' : 'Display'} ${index + 1}  ${screen['width']} × ${screen['height']} · ${screen['hz']} Hz"),
              if (!active && screen['custom'] == false)
                Text(_chinese
                    ? '高级驱动未就绪，请在被控端重新安装并勾选驱动。'
                    : 'The advanced driver is unavailable. Reinstall on the host and select the driver.'),
              if (screen['custom'] == true) ...[
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(_chinese ? '自定义显示参数' : 'Custom display mode'),
                  value: _custom,
                  onChanged: appEnabled ? (v) => setState(() => _custom = v) : null,
                ),
                if (_custom) ...[
                  TextButton(
                    onPressed: appEnabled ? () => setState(() {
                      _width.text = '${local.width}';
                      _height.text = '${local.height}';
                      _hz.text = '${local.hz}';
                    }) : null,
                    child: Text(_chinese ? '使用本机屏幕参数' : 'Use local display settings'),
                  ),
                  Row(children: [
                    for (final field in [
                      (_width, _chinese ? '宽度' : 'Width'),
                      (_height, _chinese ? '高度' : 'Height'),
                      (_hz, _chinese ? '刷新率' : 'Refresh rate'),
                    ])
                      Expanded(child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 3),
                        child: TextField(
                          controller: field.$1,
                          enabled: appEnabled,
                          keyboardType: TextInputType.number,
                          decoration: InputDecoration(labelText: field.$2),
                          onChanged: (_) => setState(() {}),
                        ),
                      )),
                  ]),
                  if (_customMode == null)
                    Text(_chinese
                        ? '宽高范围 640–7680，总像素不超过 33177600，刷新率范围 24–240 Hz。'
                        : 'Width and height 640–7680, up to 33177600 pixels, refresh rate 24–240 Hz.'),
                ],
              ],
              if (active && selectedMode != null && !_custom) ...[
                _choice(
                    _chinese ? '分辨率与刷新率' : 'Resolution and refresh rate',
                    selectedMode.value,
                    {
                      for (final mode in modes)
                        mode.value:
                            '${mode.width} × ${mode.height} · ${mode.hz} Hz'
                    },
                    appEnabled,
                    (value) => _modeValue = value),
                if (local.hz > 0 && modes.every((m) => m.hz < local.hz))
                  Text(_chinese
                      ? '虚拟显示驱动最高提供 ${modes.map((m) => m.hz).reduce((a, b) => a > b ? a : b)} Hz。'
                      : 'The virtual driver limits the refresh rate.'),
              ],
              if (selectedDpi != null)
                _choice(
                    _chinese ? 'Windows 缩放' : 'Windows scaling',
                    '$selectedDpi',
                    {for (final scale in scales) '$scale': '$scale%'},
                    appEnabled,
                    (value) => _dpi = int.parse(value)),
              if (_requestError != null || screen['error'] != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                      '${_chinese ? '操作失败' : 'Operation failed'}: ${_requestError ?? screen['error']}'),
                ),
              if (_timedOut)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                      _chinese ? '等待超时，可以重试。' : 'Timed out. You can retry.'),
                ),
              if (!_canCreate)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(_chinese
                      ? '当前会话不满足创建条件。'
                      : 'This session cannot create a display now.'),
                ),
              const SizedBox(height: 12),
              Wrap(alignment: WrapAlignment.end, spacing: 8, children: [
                TextButton(
                  onPressed: _busy ? null : () => _send('status'),
                  child: Text(_chinese ? '刷新' : 'Refresh'),
                ),
                if (!active)
                  ElevatedButton(
                    onPressed: appEnabled && screen['custom'] != false &&
                            (!_custom || _customMode != null)
                        ? () => _send('open')
                        : null,
                    child: Text(_chinese ? '创建副屏' : 'Extend desktop'),
                  )
                else ...[
                  TextButton(
                    onPressed: appEnabled && (_custom ? _customMode != null : selectedMode != null)
                        ? () => _send('configure',
                            mode: _custom ? _customMode : selectedMode, dpi: selectedDpi ?? 0)
                        : null,
                    child: Text(_chinese ? '应用' : 'Apply'),
                  ),
                  if (index >= 0)
                    OutlinedButton(
                        onPressed: _busy
                            ? null
                            : () async {
                                await widget.onSelectDisplay(index);
                                if (mounted) widget.onDismiss();
                              },
                        child: Text(_chinese ? '切到副屏' : 'Show display')),
                  if (screen['primary'] != null)
                    TextButton(
                      onPressed: _busy
                          ? null
                          : () {
                              final primary =
                                  int.tryParse('${screen['primary']}');
                              if (primary != null)
                                unawaited(widget.onSelectDisplay(primary));
                            },
                      child: Text(_chinese ? '切回主屏' : 'Switch to primary'),
                    ),
                  TextButton(
                    onPressed: _busy ? null : () => _send('close'),
                    child: Text(_chinese ? '结束副屏' : 'Close display'),
                  ),
                ],
                TextButton(
                  onPressed: _busy ? null : widget.onDismiss,
                  child: Text(_chinese ? '关闭' : 'Done'),
                ),
              ]),
            ]));
  }
}
