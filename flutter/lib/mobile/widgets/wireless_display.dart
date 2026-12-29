import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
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
  bool _busy = false;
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
    _requestTimeout?.cancel();
    widget.ffi.ffiModel.removeListener(_onScreenUpdate);
    super.dispose();
  }

  void _onScreenUpdate() {
    final screen = _screen;
    // 每份回执都独立解析，忽略其他通知，同时允许相同的刷新结果。
    if (identical(screen, _lastScreen)) return;
    _lastScreen = screen;
    final index = screen['index'];
    if (screen['action'] == 'open' &&
        screen['active'] == true &&
        screen['error'] == null &&
        index is int &&
        index >= 0) {
      unawaited(widget.onSelectDisplay(index));
    }
    _modeValue = "${screen['width']}x${screen['height']}@${screen['hz']}";
    if (!mounted) return;
    setState(() {
      _busy = false;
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
    if (action == 'configure' && mode != null && dpi != null) {
      payload.addAll({
        'width': mode.width,
        'height': mode.height,
        'hz': mode.hz,
        'dpi': dpi
      });
    }
    setState(() {
      _busy = true;
      _timedOut = false;
      _requestError = null;
    });
    _requestTimeout?.cancel();
    _requestTimeout = Timer(_timeout, () {
      if (!mounted || !_busy) return;
      setState(() {
        _busy = false;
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
          _busy = false;
          _requestError = e.toString();
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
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
        child: SingleChildScrollView(
            child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
              if (_busy) const LinearProgressIndicator(),
              if (!active)
                Text(_chinese
                    ? '在 Windows 桌面旁新增一块屏幕，将窗口拖到副屏即可在本机查看。'
                    : 'Extend the Windows desktop and drag windows onto this device.'),
              if (active && index >= 0)
                Text(_chinese
                    ? '已连接显示器 ${index + 1}'
                    : 'Connected to display ${index + 1}'),
              if (modes.isNotEmpty)
                DropdownButtonFormField<String>(
                  isExpanded: true,
                  value: selectedMode?.value,
                  decoration: InputDecoration(
                      labelText:
                          _chinese ? '分辨率与刷新率' : 'Resolution and refresh rate'),
                  items: modes
                      .map((mode) => DropdownMenuItem(
                            value: mode.value,
                            child: Text(
                                '${mode.width} × ${mode.height} · ${mode.hz} Hz'),
                          ))
                      .toList(),
                  onChanged: appEnabled
                      ? (value) => setState(() => _modeValue = value ?? '')
                      : null,
                ),
              if (scales.isNotEmpty)
                DropdownButtonFormField<int>(
                  value: selectedDpi,
                  decoration: InputDecoration(
                      labelText: _chinese ? 'Windows 缩放' : 'Windows scaling'),
                  items: scales
                      .map((scale) => DropdownMenuItem(
                            value: scale,
                            child: Text('$scale%'),
                          ))
                      .toList(),
                  onChanged: appEnabled
                      ? (value) => setState(() => _dpi = value)
                      : null,
                ),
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
                    onPressed: appEnabled ? () => _send('open') : null,
                    child: Text(_chinese ? '创建副屏' : 'Extend desktop'),
                  )
                else ...[
                  TextButton(
                    onPressed: appEnabled && selectedMode != null
                        ? () => _send('configure',
                            mode: selectedMode, dpi: selectedDpi ?? 0)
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
                      onPressed: () {
                        final primary = int.tryParse('${screen['primary']}');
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
                  onPressed: widget.onDismiss,
                  child: Text(_chinese ? '关闭' : 'Done'),
                ),
              ]),
            ])));
  }
}
