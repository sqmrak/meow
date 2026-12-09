import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'desktop_session.dart';
import 'localization.dart';

const desktopPerformanceHistory = 40;

class DesktopPerformance extends StatelessWidget {
  const DesktopPerformance({super.key, required this.samples});

  final List<DesktopPerformanceSample> samples;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final strings = context.strings;
    return LayoutBuilder(
      builder: (context, bounds) {
        final charts = [
          _Metric(
            title: 'MIPS',
            values: [for (final sample in samples) sample.mips],
            color: colors.primary,
            surface: colors.primaryContainer.withValues(alpha: .38),
            minimumScale: 1,
          ),
          Tooltip(
            message: strings.desktopCpuHint,
            child: _Metric(
              title: 'CPU',
              suffix: '%',
              values: [for (final sample in samples) sample.cpu],
              color: colors.tertiary,
              surface: colors.tertiaryContainer.withValues(alpha: .38),
              minimumScale: 100,
            ),
          ),
        ];
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (bounds.maxWidth >= 280)
              Row(
                children: [
                  Expanded(child: charts[0]),
                  const SizedBox(width: 8),
                  Expanded(child: charts[1]),
                ],
              )
            else ...[
              charts[0],
              const SizedBox(height: 8),
              charts[1],
            ],
            if (samples.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  strings.desktopPerformanceWindow,
                  textAlign: TextAlign.end,
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

class _Metric extends StatelessWidget {
  const _Metric({
    required this.title,
    required this.values,
    required this.color,
    required this.surface,
    required this.minimumScale,
    this.suffix = '',
  });

  final String title;
  final List<double> values;
  final double minimumScale;
  final String suffix;
  final Color color;
  final Color surface;

  @override
  Widget build(BuildContext context) {
    final type = Theme.of(context).textTheme;
    final value = values.isEmpty
        ? '…'
        : '${values.last.toStringAsFixed(suffix.isEmpty ? 1 : 0)}$suffix';
    return DecoratedBox(
      decoration: BoxDecoration(
        color: surface,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(title, style: type.labelLarge),
            Text(
              value,
              style: type.headlineSmall?.copyWith(
                color: color,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              height: 36,
              child: CustomPaint(
                painter: _Trend(
                  values: values,
                  color: color,
                  limit: values.fold<double>(minimumScale, math.max) * 1.08,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Trend extends CustomPainter {
  const _Trend({
    required this.values,
    required this.limit,
    required this.color,
  });

  final List<double> values;
  final double limit;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final grid = Paint()..color = color.withValues(alpha: .2);
    for (final fraction in [.25, .6, 1.0]) {
      final y = (size.height - 2) * fraction;
      canvas.drawLine(Offset(0, y), Offset(size.width, y), grid);
    }
    if (values.isEmpty) return;
    final step = (size.width - 4) / (desktopPerformanceHistory - 1);
    final points = [
      for (var i = 0; i < values.length; i++)
        Offset(
          size.width - 2 - step * (values.length - 1 - i),
          2 + (size.height - 4) * (1 - values[i] / limit),
        ),
    ];
    final path = Path()..moveTo(points.first.dx, points.first.dy);
    for (var i = 1; i < points.length; i++) {
      final left = points[i - 1];
      final right = points[i];
      final middle = (left.dx + right.dx) * .5;
      path.cubicTo(middle, left.dy, middle, right.dy, right.dx, right.dy);
    }
    if (points.length > 1) {
      final area = Path.from(path)
        ..lineTo(points.last.dx, size.height)
        ..lineTo(points.first.dx, size.height)
        ..close();
      canvas.drawPath(
        area,
        Paint()
          ..shader = LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [color.withValues(alpha: .3), color.withValues(alpha: 0)],
          ).createShader(Offset.zero & size),
      );
      canvas.drawPath(
        path,
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2,
      );
    }
    canvas.drawCircle(points.last, 2, Paint()..color = color);
  }

  @override
  bool shouldRepaint(_Trend oldDelegate) =>
      values != oldDelegate.values ||
      limit != oldDelegate.limit ||
      color != oldDelegate.color;
}
