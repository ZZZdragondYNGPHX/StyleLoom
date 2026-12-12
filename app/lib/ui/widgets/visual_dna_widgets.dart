import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../models/lab_models.dart';
import '../../theme/app_theme.dart';

Color parseHexColor(String hex, {Color fallback = const Color(0xFF8C857A)}) {
  final cleaned = hex.trim().replaceFirst('#', '');
  if (cleaned.length == 6) {
    final val = int.tryParse(cleaned, radix: 16);
    if (val != null) return Color(0xFF000000 | val);
  }
  return fallback;
}

/// 5 色主色谱带（支持紧凑卡片条与带 Hex 色值展开模式）
class PaletteStripBar extends StatelessWidget {
  const PaletteStripBar({
    super.key,
    required this.palette,
    this.height = 10,
    this.showLabels = false,
    this.onTapColor,
  });

  final List<PaletteColor> palette;
  final double height;
  final bool showLabels;
  final ValueChanged<PaletteColor>? onTapColor;

  @override
  Widget build(BuildContext context) {
    final c = EditorialColors.of(context);
    if (palette.isEmpty) return const SizedBox.shrink();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(999),
          child: SizedBox(
            height: height,
            child: Row(
              children: palette.map((p) {
                final flex = (p.share * 1000).round().clamp(1, 1000);
                return Expanded(
                  flex: flex,
                  child: GestureDetector(
                    onTap: onTapColor == null ? null : () => onTapColor!(p),
                    child: Tooltip(
                      message: '${p.hex} · ${(p.share * 100).toStringAsFixed(0)}%',
                      child: ColoredBox(color: parseHexColor(p.hex)),
                    ),
                  ),
                );
              }).toList(),
            ),
          ),
        ),
        if (showLabels) ...[
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: palette.map((p) {
              return InkWell(
                borderRadius: BorderRadius.circular(999),
                onTap: onTapColor == null ? null : () => onTapColor!(p),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: c.surface,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: c.hairline),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: 10,
                        height: 10,
                        decoration: BoxDecoration(
                          color: parseHexColor(p.hex),
                          shape: BoxShape.circle,
                          border: Border.all(color: c.hairline, width: 0.6),
                        ),
                      ),
                      const SizedBox(width: 5),
                      Text(
                        '${p.hex} ${(p.share * 100).toStringAsFixed(0)}%',
                        style: StyleLoomTheme.monoStyle(
                          fontSize: 10.5,
                          color: c.ink,
                        ),
                      ),
                    ],
                  ),
                ),
              );
            }).toList(),
          ),
        ],
      ],
    );
  }
}

/// 6 维视觉画风 DNA 雷达图（纯 CustomPainter，零第三方依赖）
class VisualDnaRadarChart extends StatelessWidget {
  const VisualDnaRadarChart({
    super.key,
    required this.radar,
    this.size = 188,
  });

  final VisualRadar radar;
  final double size;

  @override
  Widget build(BuildContext context) {
    final c = EditorialColors.of(context);
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(
        painter: _VisualRadarPainter(
          radar: radar,
          accent: c.accent,
          celadon: c.celadon,
          gridColor: c.hairline,
          labelColor: c.muted,
          surfaceColor: c.surface,
        ),
      ),
    );
  }
}

class _VisualRadarPainter extends CustomPainter {
  const _VisualRadarPainter({
    required this.radar,
    required this.accent,
    required this.celadon,
    required this.gridColor,
    required this.labelColor,
    required this.surfaceColor,
  });

  final VisualRadar radar;
  final Color accent;
  final Color celadon;
  final Color gridColor;
  final Color labelColor;
  final Color surfaceColor;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = (math.min(size.width, size.height) / 2) - 26;
    if (radius <= 8) return;

    final values = <double>[
      radar.lightness.clamp(0.0, 1.0),
      radar.contrast.clamp(0.0, 1.0),
      radar.chroma.clamp(0.0, 1.0),
      ((radar.warmth.clamp(-1.0, 1.0) + 1.0) / 2.0),
      radar.edgeDensity.clamp(0.0, 1.0),
      radar.textureEnergy.clamp(0.0, 1.0),
    ];
    const labels = ['明度', '对比', '彩度', '冷暖', '线条', '纹理'];
    const count = 6;

    Offset pointAt(int index, double scale) {
      final angle = -math.pi / 2 + (2 * math.pi * index / count);
      return Offset(
        center.dx + radius * scale * math.cos(angle),
        center.dy + radius * scale * math.sin(angle),
      );
    }

    final ringPaint = Paint()
      ..color = gridColor.withValues(alpha: 0.9)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;

    // 3 层同心六边形网线
    for (final level in [0.33, 0.66, 1.0]) {
      final path = Path();
      for (var i = 0; i < count; i++) {
        final pt = pointAt(i, level);
        if (i == 0) {
          path.moveTo(pt.dx, pt.dy);
        } else {
          path.lineTo(pt.dx, pt.dy);
        }
      }
      path.close();
      canvas.drawPath(path, ringPaint);
    }

    // 6 条轴线与标签
    for (var i = 0; i < count; i++) {
      final outer = pointAt(i, 1.0);
      canvas.drawLine(center, outer, ringPaint);

      final labelPt = pointAt(i, 1.24);
      final tp = TextPainter(
        text: TextSpan(
          text: labels[i],
          style: TextStyle(
            fontSize: 10.5,
            color: labelColor,
            fontWeight: FontWeight.w600,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(
        canvas,
        Offset(labelPt.dx - tp.width / 2, labelPt.dy - tp.height / 2),
      );
    }

    // 数据多边形
    final dataPath = Path();
    for (var i = 0; i < count; i++) {
      final pt = pointAt(i, values[i].clamp(0.06, 1.0));
      if (i == 0) {
        dataPath.moveTo(pt.dx, pt.dy);
      } else {
        dataPath.lineTo(pt.dx, pt.dy);
      }
    }
    dataPath.close();

    final fillPaint = Paint()
      ..color = accent.withValues(alpha: 0.22)
      ..style = PaintingStyle.fill;
    final strokePaint = Paint()
      ..color = accent
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.8;

    canvas.drawPath(dataPath, fillPaint);
    canvas.drawPath(dataPath, strokePaint);

    // 顶点圆点
    final dotFill = Paint()..color = accent;
    final dotBorder = Paint()
      ..color = surfaceColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.4;
    for (var i = 0; i < count; i++) {
      final pt = pointAt(i, values[i].clamp(0.06, 1.0));
      canvas.drawCircle(pt, 3.2, dotFill);
      canvas.drawCircle(pt, 3.2, dotBorder);
    }
  }

  @override
  bool shouldRepaint(covariant _VisualRadarPainter oldDelegate) {
    return oldDelegate.radar.lightness != radar.lightness ||
        oldDelegate.radar.contrast != radar.contrast ||
        oldDelegate.radar.chroma != radar.chroma ||
        oldDelegate.radar.warmth != radar.warmth ||
        oldDelegate.radar.edgeDensity != radar.edgeDensity ||
        oldDelegate.radar.textureEnergy != radar.textureEnergy ||
        oldDelegate.accent != accent;
  }
}

/// 6 维视觉变化 ΔDNA 条（用于批量原图考古对照样本）
class VisualDeltaBars extends StatelessWidget {
  const VisualDeltaBars({super.key, required this.delta});

  final VisualDelta delta;

  @override
  Widget build(BuildContext context) {
    final c = EditorialColors.of(context);
    final entries = <(String, double)>[
      ('明度 ΔL', delta.deltaLightness),
      ('对比 ΔC', delta.deltaContrast),
      ('彩度 ΔS', delta.deltaChroma),
      ('冷暖 ΔW', delta.deltaWarmth),
      ('线条 ΔE', delta.deltaEdgeDensity),
      ('纹理 ΔT', delta.deltaTextureEnergy),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: entries.map((e) {
        final val = e.$2;
        final mag = val.abs().clamp(0.0, 1.0);
        final positive = val >= 0;
        final barColor = positive ? c.accent : c.celadon;
        final sign = positive ? '+' : '';
        return Padding(
          padding: const EdgeInsets.only(bottom: 6),
          child: Row(
            children: [
              SizedBox(
                width: 56,
                child: Text(
                  e.$1,
                  style: TextStyle(fontSize: 11, color: c.muted),
                ),
              ),
              Expanded(
                child: Container(
                  height: 7,
                  decoration: BoxDecoration(
                    color: c.troughDeep,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: LayoutBuilder(
                    builder: (_, box) {
                      final half = box.maxWidth / 2;
                      final barW = (half * mag).clamp(2.0, half);
                      return Stack(
                        children: [
                          Positioned(
                            left: half - 0.5,
                            top: 0,
                            bottom: 0,
                            child: Container(width: 1, color: c.hairline),
                          ),
                          Positioned(
                            left: positive ? half : half - barW,
                            top: 0,
                            bottom: 0,
                            width: barW,
                            child: Container(
                              decoration: BoxDecoration(
                                color: barColor,
                                borderRadius: BorderRadius.circular(999),
                              ),
                            ),
                          ),
                        ],
                      );
                    },
                  ),
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                width: 44,
                child: Text(
                  '$sign${val.toStringAsFixed(2)}',
                  textAlign: TextAlign.right,
                  style: StyleLoomTheme.monoStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: mag < 0.02 ? c.muted : barColor,
                  ),
                ),
              ),
            ],
          ),
        );
      }).toList(),
    );
  }
}
