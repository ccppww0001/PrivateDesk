import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/common.dart' show isAndroid;
import 'package:flutter_hbb/common/shared_state.dart';
import 'package:flutter_hbb/common/widgets/panel_entrance.dart';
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
    trailing: const Icon(Icons.chevron_right),
    onTap: () {
      closeMenu();
      showWirelessDisplay(ffi, select);
    },
  );
}

void showWirelessDisplay(FFI ffi, Future<void> Function(int) select) {
  ffi.dialogManager.show(
      (_, close, context) => PanelEntrance(
              child: WirelessDisplayDialog(
            ffi: ffi,
            onDismiss: close,
            onSelectDisplay: select,
          )),
      backDismiss: true);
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
  bool _switching = false;
  bool get _busy => _pending != null || _switching;
  Duration get _motion => MediaQuery.disableAnimationsOf(context)
      ? Duration.zero
      : const Duration(milliseconds: 160);
  String? _expanded;
  final _width = TextEditingController();
  final _height = TextEditingController();
  final _hz = TextEditingController();
  bool _custom = false;

  WirelessDisplayMode? get _customMode {
    final w = int.tryParse(_width.text);
    final h = int.tryParse(_height.text);
    final hz = int.tryParse(_hz.text);
    if (w == null ||
        h == null ||
        hz == null ||
        w < 640 ||
        w > 7680 ||
        h < 640 ||
        h > 7680 ||
        w * h > 33177600 ||
        hz < 24 ||
        hz > 240) return null;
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
  Map<String, dynamic> _screen = const {};
  String _modeValue = '';
  int? _dpi;

  bool get _chinese => androidSessionChinese;
  Map<String, dynamic> get _latest {
    final value = widget.ffi.ffiModel.pi.platformAdditions['pd_screen'];
    return value is Map<String, dynamic> ? value : const {};
  }

  @override
  void initState() {
    super.initState();
    _screen = _latest;
    _dpi = int.tryParse('${_screen['dpi'] ?? ''}');
    widget.ffi.ffiModel.addListener(_onScreenUpdate);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      // 父菜单关闭后会恢复远程键盘模式，在新面板就绪时再允许本机输入。
      if (isAndroid) widget.ffi.invokeMethod('enable_soft_keyboard', true);
      unawaited(_send('status'));
    });
  }

  @override
  void dispose() {
    if (isAndroid) widget.ffi.invokeMethod('enable_soft_keyboard', false);
    _width.dispose();
    _height.dispose();
    _hz.dispose();
    _requestTimeout?.cancel();
    widget.ffi.ffiModel.removeListener(_onScreenUpdate);
    super.dispose();
  }

  void _useLocal() {
    final local = _local;
    _width.text = '${local.width}';
    _height.text = '${local.height}';
    _hz.text = '${local.hz > 0 ? local.hz : 60}';
  }

  Future<void> _select(int index, {bool dismiss = false}) async {
    if (_busy || index < 0) return;
    setState(() => _switching = true);
    try {
      await widget.onSelectDisplay(index);
      if (mounted && dismiss) widget.onDismiss();
    } catch (e) {
      if (mounted) setState(() => _requestError = e.toString());
    } finally {
      if (mounted) setState(() => _switching = false);
    }
  }

  void _onScreenUpdate() {
    final screen = _latest;
    if (!mounted || identical(screen, _screen)) return;
    // 不让其他操作的迟到回执覆盖正在编辑的参数。
    final action = _pending;
    if (action != null && screen['action'] != action) return;
    _screen = screen;
    final active = screen['active'] == true;
    final index = screen['index'];
    final error = screen['error']?.toString();
    _requestTimeout?.cancel();
    setState(() {
      _pending = null;
      _timedOut = false;
      _requestError = error;
      if (error != null) return;
      _dpi = int.tryParse('${screen['dpi'] ?? ''}');
      if (action == 'scale') return;
      _modeValue = "${screen['width']}x${screen['height']}@${screen['hz']}";
      if (screen['custom'] != true || action == 'close') _custom = false;
      if (!_custom && !active && screen['custom'] == true) {
        _useLocal();
      } else if (active && (!_custom || action == 'configure' || action == 'open')) {
        _width.text = '${screen['width']}';
        _height.text = '${screen['height']}';
        _hz.text = '${screen['hz']}';
      }
    });
    // 重建设备后，按本次回执重新绑定显示器。
    if ((action == 'open' || (action == 'configure' && screen['custom'] == true)) &&
        active &&
        error == null &&
        index is int &&
        index >= 0) {
      unawaited(_select(index));
    }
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

  Future<void> _send(String action, {WirelessDisplayMode? mode, int? dpi}) async {
    if (_busy) return;
    if ((action == 'open' || action == 'configure' || action == 'scale') && !_canCreate) return;
    FocusScope.of(context).unfocus();
    final payload = <String, dynamic>{'action': action};
    if (action == 'open' && (_screen['fit'] == true || _screen['custom'] == true)) {
      final local = _screen['custom'] == true && _custom ? _customMode : _local;
      if (local == null) return;
      payload.addAll({'width': local.width, 'height': local.height, 'hz': local.hz});
    }
    if (action == 'scale' && dpi != null) payload['dpi'] = dpi;
    if (action == 'configure' && mode != null && dpi != null) {
      payload.addAll(
          {'width': mode.width, 'height': mode.height, 'hz': mode.hz, 'dpi': dpi});
    }
    setState(() {
      _pending = action;
      _expanded = null;
      _timedOut = false;
      _requestError = null;
    });
    _requestTimeout?.cancel();
    _requestTimeout = Timer(_timeout, () {
      if (!mounted || _pending != action) return;
      setState(() {
        _pending = null;
        _timedOut = true;
      });
    });
    try {
      if (action == 'close' && _screen['primary'] is int) {
        try {
          await widget.onSelectDisplay(_screen['primary'] as int);
        } catch (e) {
          // 主屏编号已变化时仍需通知主机释放本会话的副屏。
          debugPrint('Primary display switch failed: $e');
        }
      }
      await bind.sessionSetCommon(
        sessionId: widget.ffi.sessionId,
        key: 'pd-wireless',
        value: jsonEncode(payload),
      );
    } catch (e) {
      if (!mounted || _pending != action) return;
      _requestTimeout?.cancel();
      setState(() {
        _pending = null;
        _requestError = e.toString();
      });
    }
  }

  // 会话弹窗由 OverlayEntry 承载，导航器的下拉路由会落在遮罩后面。
  // 将参数列表直接展开到当前弹窗，沿用同一滚动区域和命中测试。
  Widget _choice(String label, String value, Map<String, String> items, bool enabled,
      ValueChanged<String> select) {
    final open = _expanded == label;
    return Column(mainAxisSize: MainAxisSize.min, children: [
      Builder(
          builder: (tileContext) => ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(label),
              subtitle: Text(items[value] ?? value),
              enabled: enabled,
              trailing: AnimatedRotation(
                turns: open ? .5 : 0,
                duration: _motion,
                child: const Icon(Icons.expand_more),
              ),
              onTap: !enabled
                  ? null
                  : () {
                      setState(() => _expanded = open ? null : label);
                      if (open) return;
                      // 先排出完整列表再滚动。横屏时若按动画中间高度计算，下方选项会被操作栏挡住。
                      WidgetsBinding.instance.addPostFrameCallback((_) {
                        if (!tileContext.mounted || _expanded != label) return;
                        Scrollable.ensureVisible(tileContext,
                            duration: _motion, curve: Curves.easeOutCubic);
                      });
                    })),
      if (open)
        PanelEntrance(
          offset: Offset.zero,
          child: Column(children: [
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
          ]),
        ),
    ]);
  }

  Widget _scaleControls(List<int> scales, bool enabled) {
    final current = int.tryParse('${_screen['dpi']}');
    final index = current == null ? -1 : scales.indexOf(current);
    final label = _chinese ? 'Windows 缩放' : 'Windows scaling';
    if (index < 0) {
      return ListTile(
        contentPadding: EdgeInsets.zero,
        title: Text(label),
        subtitle: Text(_chinese ? 'Windows 暂未返回可用档位，请刷新。' : 'No scale available. Refresh to retry.'),
      );
    }
    return Wrap(alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center, children: [
      Text(label, style: Theme.of(context).textTheme.bodyLarge),
      Row(mainAxisSize: MainAxisSize.min, children: [
        IconButton(
          tooltip: _chinese ? '减小 Windows 缩放' : 'Decrease Windows scaling',
          icon: const Icon(Icons.remove_circle_outline),
          onPressed: enabled && index > 0
              ? () => _send('scale', dpi: scales[index - 1]) : null,
        ),
        Text('$current%', style: Theme.of(context).textTheme.titleMedium),
        IconButton(
          tooltip: _chinese ? '增大 Windows 缩放' : 'Increase Windows scaling',
          icon: const Icon(Icons.add_circle_outline),
          onPressed: enabled && index + 1 < scales.length
              ? () => _send('scale', dpi: scales[index + 1]) : null,
        ),
      ]),
    ]);
  }

  String get _progress => switch (_switching ? 'select' : _pending) {
        'open' => _chinese ? '正在创建副屏…' : 'Creating display…',
        'configure' => _chinese ? '正在应用显示参数…' : 'Applying settings…',
        'scale' => _chinese ? '正在调整 Windows 缩放…' : 'Changing Windows scaling…',
        'close' => _chinese ? '正在恢复主屏…' : 'Restoring desktop…',
        'select' => _chinese ? '正在切换画面…' : 'Switching displays…',
        _ => _chinese ? '正在读取显示状态…' : 'Checking displays…',
      };

  Widget _displayInfo(IconData icon, String label, String details) {
    final theme = Theme.of(context);
    return Row(children: [
      Icon(icon, color: theme.colorScheme.primary, size: 23),
      const SizedBox(width: 12),
      Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(label, style: theme.textTheme.labelLarge),
        Text(details, style: theme.textTheme.bodyLarge),
      ])),
    ]);
  }

  Widget _editor(bool enabled) {
    final fields = [
      (_width, _chinese ? '宽度' : 'Width'),
      (_height, _chinese ? '高度' : 'Height'),
      (_hz, _chinese ? '刷新率' : 'Refresh rate'),
    ];
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: enabled ? () => setState(_useLocal) : null,
            icon: const Icon(Icons.screen_rotation_outlined, size: 18),
            label: Text(_chinese ? '使用本机屏幕参数' : 'Use local display settings'),
          )),
      const SizedBox(height: 8),
      LayoutBuilder(builder: (context, bounds) {
        final narrow =
            bounds.maxWidth < 315 || MediaQuery.textScalerOf(context).scale(14) > 17;
        return Wrap(spacing: 8, runSpacing: 12, children: [
          for (final field in fields)
            SizedBox(
              width: narrow ? bounds.maxWidth : (bounds.maxWidth - 16) / 3,
              child: TextField(
                controller: field.$1,
                enabled: enabled,
                keyboardType: TextInputType.number,
                textInputAction:
                    field.$1 == _hz ? TextInputAction.done : TextInputAction.next,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                decoration: InputDecoration(
                  isDense: true,
                  border: const OutlineInputBorder(),
                  labelText: field.$2,
                  suffixText: field.$1 == _hz ? 'Hz' : 'px',
                  contentPadding:
                      const EdgeInsets.symmetric(vertical: 15, horizontal: 9),
                ),
                onChanged: (_) => setState(() {}),
              ),
            ),
        ]);
      }),
      if (_customMode == null)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(
              _chinese
                  ? '宽高范围 640–7680，总像素不超过 33177600，刷新率范围 24–240 Hz。'
                  : 'Width and height 640–7680, up to 33177600 pixels, refresh rate 24–240 Hz.',
              style: TextStyle(color: Theme.of(context).colorScheme.error)),
        ),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final local = _local;
    final screen = _screen;
    final viewport = MediaQuery.sizeOf(context);
    final wide = viewport.width >= 720 && viewport.width > viewport.height;
    // 新建的临时模式可能先于预设列表返回。仅修改缩放时必须保留实际分辨率。
    final modes = WirelessDisplayMode.parse([
      [screen['width'], screen['height'], screen['hz']],
      if (screen['modes'] is List) ...screen['modes'] as List,
    ]);
    final scales = wirelessDisplayScales(screen['scales']);
    final selectedMode = modes.where((mode) => mode.value == _modeValue).firstOrNull ??
        modes.firstOrNull;
    final selectedDpi = scales.contains(_dpi) ? _dpi : scales.firstOrNull;
    final active = screen['active'] == true;
    final custom = screen['custom'] == true;
    final appEnabled = _canCreate && !_busy;
    final index = int.tryParse('${screen['index']}') ?? -1;
    final primary = int.tryParse('${screen['primary']}') ?? -1;
    final localMode =
        '${local.width} × ${local.height}${local.hz > 0 ? ' · ${local.hz} Hz' : ''}';

    final header = Row(children: [
      Expanded(
          child: Text(_chinese ? '无线副屏' : 'Wireless display',
              style: theme.textTheme.titleLarge,
              maxLines: 1,
              overflow: TextOverflow.ellipsis)),
      IconButton(
          tooltip: _chinese ? '刷新' : 'Refresh',
          icon: const Icon(Icons.refresh_rounded),
          onPressed: _busy ? null : () => _send('status')),
      TextButton(
          onPressed: _busy && _pending != 'status' ? null : widget.onDismiss,
          child: Text(_chinese ? '关闭' : 'Done')),
    ]);

    final actions =
        Wrap(alignment: WrapAlignment.end, spacing: 10, runSpacing: 6, children: [
      if (!active)
        ElevatedButton(
          onPressed: appEnabled &&
                  screen['custom'] != false &&
                  (!_custom || _customMode != null)
              ? () => _send('open')
              : null,
          child: Text(_chinese ? '创建副屏' : 'Extend desktop'),
        )
      else ...[
        TextButton(
          style: TextButton.styleFrom(foregroundColor: colors.error),
          onPressed: _busy ? null : () => _send('close'),
          child: Text(_chinese ? '结束副屏' : 'Close display'),
        ),
        ElevatedButton(
          onPressed:
              appEnabled && (_custom ? _customMode != null : selectedMode != null)
                  ? () => _send('configure',
                      mode: _custom ? _customMode : selectedMode, dpi: selectedDpi ?? 0)
                  : null,
          child: Text(_chinese ? '应用' : 'Apply'),
        ),
      ],
    ]);

    final message = _timedOut
        ? (_chinese ? '等待超时，可以重试。' : 'Timed out. You can retry.')
        : _requestError != null
            ? '${_chinese ? '操作失败' : 'Operation failed'}: $_requestError'
            : !active && screen['custom'] == false
                ? (_chinese
                    ? '高级驱动未就绪，请在被控端重新安装并勾选驱动。'
                    : 'The advanced driver is unavailable. Reinstall on the host and select the driver.')
                : !_canCreate
                    ? (PrivacyModeState.find(widget.ffi.id).value.isNotEmpty
                        ? (_chinese ? '请先退出隐私模式。' : 'Exit privacy mode first.')
                        : (_chinese
                            ? '需要被控端允许键鼠操作。'
                            : 'Keyboard and mouse control is required.'))
                    : null;

    final summary = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
              color: colors.primary.withOpacity(.07),
              borderRadius: BorderRadius.circular(12)),
          child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(children: [
                _displayInfo(Icons.devices_rounded, _chinese ? '本机屏幕' : 'Local display',
                    localMode),
                if (active && index >= 0 && screen['width'] != null) ...[
                  const Divider(height: 22),
                  _displayInfo(
                      Icons.desktop_windows_outlined,
                      '${_chinese ? '副屏' : 'Display'} ${index + 1}',
                      "${screen['width']} × ${screen['height']} · ${screen['hz']} Hz"),
                ],
              ])),
        ),
        if (active)
          Wrap(spacing: 6, alignment: WrapAlignment.spaceBetween, children: [
            if (primary >= 0)
              TextButton(
                  onPressed: _busy ? null : () => _select(primary, dismiss: true),
                  child: Text(_chinese ? '切回主屏' : 'Switch to primary')),
            if (index >= 0)
              TextButton(
                  onPressed: _busy ? null : () => _select(index, dismiss: true),
                  child: Text(_chinese ? '切到副屏' : 'Show display')),
          ]),
      ],
    );
    final settings = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!wide) summary,
        if (!_busy && !active && !custom && screen['custom'] == null)
          Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(screen['fit'] == true
                  ? (_chinese
                      ? '旧版被控端将选择最接近的显示模式。'
                      : 'The older host selects the closest available mode.')
                  : (_chinese
                      ? '请更新被控端以自动匹配屏幕。'
                      : 'Update the host for automatic matching.'))),
        if (custom)
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: Text(_chinese ? '自定义显示参数' : 'Custom display mode'),
            value: _custom,
            onChanged: !appEnabled
                ? null
                : (v) {
                    FocusScope.of(context).unfocus();
                    setState(() {
                      _custom = v;
                      _expanded = null;
                    });
                  },
          ),
        if (custom && _custom)
          PanelEntrance(child: _editor(appEnabled))
        else if (active && selectedMode != null)
          _choice(
              _chinese ? '分辨率与刷新率' : 'Resolution and refresh rate',
              selectedMode.value,
              {
                for (final mode in modes)
                  mode.value: '${mode.width} × ${mode.height} · ${mode.hz} Hz'
              },
              appEnabled,
              (value) => _modeValue = value),
        if (active && screen['scaleOnly'] == true)
          _scaleControls(scales, appEnabled)
        else if (active && selectedDpi != null)
          _choice(
              _chinese ? 'Windows 缩放' : 'Windows scaling',
              '$selectedDpi',
              {for (final scale in scales) '$scale': '$scale%'},
              appEnabled,
              (value) => _dpi = int.parse(value)),
      ],
    );

    // 常规尺寸保持操作栏可见。横屏键盘挤压可用高度时，标题和按钮也可随内容滚动。
    return SafeArea(
        child: CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () {
          if (!_busy) widget.onDismiss();
        },
      },
      child: FocusScope(
          autofocus: true,
          child: Dialog(
            insetPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            clipBehavior: Clip.antiAlias,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
            child: SizedBox(
                width: wide ? 788 : 438,
                child: LayoutBuilder(builder: (context, bounds) {
                  final compact = bounds.maxHeight < 270 ||
                      bounds.maxWidth < 300 ||
                      message != null ||
                      MediaQuery.textScalerOf(context).scale(14) > 19;
                  final footer = Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const Divider(height: 16),
                        if (_busy || message != null)
                          Semantics(
                              liveRegion: true,
                              child: Padding(
                                padding: const EdgeInsets.only(bottom: 8),
                                child: _busy
                                    ? Row(children: [
                                        const SizedBox.square(
                                            dimension: 16,
                                            child: CircularProgressIndicator(
                                                strokeWidth: 2)),
                                        const SizedBox(width: 10),
                                        Expanded(child: Text(_progress)),
                                      ])
                                    : Text(message!,
                                        style: TextStyle(color: colors.error)),
                              )),
                        actions,
                      ]);
                  return Padding(
                    padding: const EdgeInsets.fromLTRB(18, 8, 18, 12),
                    child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (!compact) header,
                          Flexible(
                            key: const ValueKey('display-settings'),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                if (wide) ...[
                                  Flexible(
                                      flex: 4,
                                      child: SingleChildScrollView(
                                        primary: false,
                                        padding: const EdgeInsets.only(top: 8),
                                        child: summary,
                                      )),
                                  const SizedBox(width: 24),
                                ],
                                Expanded(
                                    flex: 6,
                                    child: SingleChildScrollView(
                                      primary: false,
                                      keyboardDismissBehavior:
                                          ScrollViewKeyboardDismissBehavior.onDrag,
                                      child: Column(
                                          crossAxisAlignment:
                                              CrossAxisAlignment.stretch,
                                          children: [
                                            if (compact) header,
                                            Padding(
                                                key: const ValueKey('parameters'),
                                                padding: const EdgeInsets.only(top: 8),
                                                child: settings),
                                            if (compact) footer,
                                          ]),
                                    )),
                              ],
                            ),
                          ),
                          if (!compact) footer,
                        ]),
                  );
                })),
          )),
    ));
  }
}
