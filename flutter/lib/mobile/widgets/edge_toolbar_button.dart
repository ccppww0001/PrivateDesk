import 'package:flutter/material.dart';
import '../../common/widgets/panel_entrance.dart';

class AndroidSessionToolbar extends StatelessWidget {
  const AndroidSessionToolbar({
    super.key,
    required this.right,
    required this.color,
    required this.child,
  });

  final bool right;
  final Color color;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    // 异步按钮尚未就绪时，空占位会占满交叉轴。限制工具栏厚度，避免遮住整张远程画面。
    // 只移动工具栏，不缩放远端视频画布或改变触控坐标。
    return PanelEntrance(
        offset: right ? const Offset(12, 0) : const Offset(0, 12),
        child: Material(
          color: color,
          child: SafeArea(
            top: right,
            left: !right,
            child: SizedBox(
              width: right ? kMinInteractiveDimension : null,
              height: right ? null : kMinInteractiveDimension,
              child: LayoutBuilder(builder: (_, bounds) {
                return SingleChildScrollView(
                  scrollDirection: right ? Axis.vertical : Axis.horizontal,
                  child: ConstrainedBox(
                    constraints: right
                        ? BoxConstraints(minHeight: bounds.maxHeight)
                        : BoxConstraints(minWidth: bounds.maxWidth),
                    child: child,
                  ),
                );
              }),
            ),
          ),
        ));
  }
}

class EdgeToolbarButton extends StatefulWidget {
  const EdgeToolbarButton({
    super.key,
    required this.initialEdge,
    required this.onDock,
    required this.onPressed,
  });

  final Alignment initialEdge;
  final ValueChanged<Alignment> onDock;
  final VoidCallback onPressed;

  @override
  State<EdgeToolbarButton> createState() => _EdgeToolbarButtonState();
}

class _EdgeToolbarButtonState extends State<EdgeToolbarButton> {
  // 用相对位置记录停靠点，旋转或改变可用区域后仍贴在原边缘。
  late Alignment position = widget.initialEdge;
  bool dragging = false;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (_, bounds) {
      final width = bounds.maxWidth - 48;
      final height = bounds.maxHeight - 48;
      void dock() {
        final x = position.x;
        final y = position.y;
        final horizontal = (1 - x.abs()) * width < (1 - y.abs()) * height;
        setState(() {
          dragging = false;
          position =
              horizontal ? Alignment(x < 0 ? -1 : 1, y) : Alignment(x, y < 0 ? -1 : 1);
        });
        widget.onDock(position);
      }

      return AnimatedAlign(
        alignment: position,
        duration: dragging || MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onPanUpdate: (details) {
            if (width <= 0 || height <= 0) return;
            setState(() {
              dragging = true;
              position = Alignment(
                (position.x + 2 * details.delta.dx / width).clamp(-1.0, 1.0).toDouble(),
                (position.y + 2 * details.delta.dy / height)
                    .clamp(-1.0, 1.0)
                    .toDouble(),
              );
            });
          },
          onPanEnd: (_) => dock(),
          onPanCancel: dock,
          child: SizedBox.square(
            dimension: 48,
            child: Center(
              child: Material(
                color: Colors.black54,
                shape: const CircleBorder(),
                clipBehavior: Clip.antiAlias,
                child: IconButton(
                  color: Colors.white,
                  splashColor: Colors.transparent,
                  highlightColor: Colors.transparent,
                  icon: const Icon(Icons.expand_less),
                  onPressed: widget.onPressed,
                ),
              ),
            ),
          ),
        ),
      );
    });
  }
}
