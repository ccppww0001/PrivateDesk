import 'package:flutter/material.dart';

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
          position = horizontal
              ? Alignment(x < 0 ? -1 : 1, y)
              : Alignment(x, y < 0 ? -1 : 1);
        });
        widget.onDock(position);
      }

      return Align(
        alignment: position,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onPanUpdate: (details) {
            if (width <= 0 || height <= 0) return;
            setState(() {
              position = Alignment(
                (position.x + 2 * details.delta.dx / width)
                    .clamp(-1.0, 1.0)
                    .toDouble(),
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
                child: IconButton(
                  color: Colors.white,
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
