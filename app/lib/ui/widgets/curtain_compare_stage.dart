import 'dart:io';

import 'package:material_ui/material_ui.dart';

/// 可左右拖动分割线的 A/B 双图拉帘对比器（详情页与织机双卡对照共用）
class CurtainCompareStage extends StatelessWidget {
  const CurtainCompareStage({
    super.key,
    required this.leftFile,
    required this.rightFile,
    required this.leftLabel,
    required this.rightLabel,
    required this.fraction,
    required this.onFractionChanged,
  });

  final File leftFile;
  final File rightFile;
  final String leftLabel;
  final String rightLabel;
  final double fraction;
  final ValueChanged<double> onFractionChanged;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (_, box) {
        final width = box.maxWidth <= 0 ? 1.0 : box.maxWidth;
        final clamped = fraction.clamp(0.05, 0.95);
        final dividerX = width * clamped;
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onHorizontalDragUpdate: (details) {
            final next = (details.localPosition.dx / width).clamp(0.05, 0.95);
            onFractionChanged(next);
          },
          onTapDown: (details) {
            final next = (details.localPosition.dx / width).clamp(0.05, 0.95);
            onFractionChanged(next);
          },
          child: ClipRRect(
            borderRadius: BorderRadius.circular(14),
            child: Stack(
              fit: StackFit.expand,
              children: [
                if (rightFile.existsSync())
                  Image.file(rightFile, fit: BoxFit.contain)
                else
                  const ColoredBox(color: Color(0xFF1A1815)),
                ClipRect(
                  clipper: _LeftCurtainClipper(clamped),
                  child: leftFile.existsSync()
                      ? Image.file(leftFile, fit: BoxFit.contain)
                      : const ColoredBox(color: Color(0xFF24211D)),
                ),
                Positioned(
                  left: dividerX - 1,
                  top: 0,
                  bottom: 0,
                  child: Container(
                    width: 2,
                    color: const Color(0xEBFFFEFA),
                  ),
                ),
                Positioned(
                  left: dividerX - 17,
                  top: (box.maxHeight / 2) - 17,
                  child: Container(
                    width: 34,
                    height: 34,
                    decoration: BoxDecoration(
                      color: const Color(0xFFFFFEFA),
                      shape: BoxShape.circle,
                      boxShadow: [
                        BoxShadow(
                          color: Colors.black.withValues(alpha: 0.45),
                          blurRadius: 12,
                        ),
                      ],
                    ),
                    alignment: Alignment.center,
                    child: const Icon(
                      Icons.compare_arrows_rounded,
                      size: 18,
                      color: Color(0xFF1C1A17),
                    ),
                  ),
                ),
                Positioned(
                  left: 10,
                  top: 10,
                  child: _CurtainBadge(label: leftLabel),
                ),
                Positioned(
                  right: 10,
                  top: 10,
                  child: _CurtainBadge(label: rightLabel),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _CurtainBadge extends StatelessWidget {
  const _CurtainBadge({required this.label});
  final String label;

  @override
  Widget build(BuildContext context) {
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 160),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
        decoration: BoxDecoration(
          color: const Color(0xBF14120F),
          borderRadius: BorderRadius.circular(999),
        ),
        child: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            color: Color(0xFFF3EFE7),
          ),
        ),
      ),
    );
  }
}

class _LeftCurtainClipper extends CustomClipper<Rect> {
  const _LeftCurtainClipper(this.fraction);
  final double fraction;

  @override
  Rect getClip(Size size) {
    return Rect.fromLTWH(
      0,
      0,
      size.width * fraction.clamp(0.05, 0.95),
      size.height,
    );
  }

  @override
  bool shouldReclip(covariant _LeftCurtainClipper oldClipper) {
    return oldClipper.fraction != fraction;
  }
}
