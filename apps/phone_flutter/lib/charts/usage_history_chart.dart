import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../dashboard/dashboard_models.dart';

class UsageHistoryChart extends StatelessWidget {
  const UsageHistoryChart({
    super.key,
    required this.buckets,
    this.title = 'Usage history',
    this.accent,
  });

  final List<UsageBucket> buckets;
  final String title;

  /// Provider family tint when the series belongs to one account; else theme primary.
  final Color? accent;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final totalCost = _totalCost(buckets);
    final totalTokens = _totalTokens(buckets);
    final totalRequests = _totalRequests(buckets);
    // Prefer complete money, tokens or requests before partial counts.
    final useTokens =
        totalTokens != null ||
        (totalRequests == null &&
            buckets.any((bucket) => bucket.totalTokens != null));
    final values = <int?>[
      for (final bucket in buckets)
        if (totalCost != null)
          bucket.cost!.minorUnits
        else if (useTokens)
          bucket.totalTokens
        else
          bucket.requests,
    ];
    final totalLabel =
        totalCost?.label ??
        (totalTokens != null
            ? '${formatCount(totalTokens)} tokens'
            : totalRequests != null
            ? '${formatCount(totalRequests)} ${totalRequests == 1 ? 'request' : 'requests'}'
            : 'No totals');

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    title,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                ),
                const SizedBox(width: 8),
                Text(_bucketCountLabel(buckets.length)),
              ],
            ),
            const SizedBox(height: 14),
            if (buckets.isEmpty)
              const Text('No usage history')
            else ...[
              SizedBox(
                height: 112,
                width: double.infinity,
                child: CustomPaint(
                  key: const ValueKey('usage-history-bars'),
                  painter: _UsageHistoryPainter(
                    values: values,
                    color: accent ?? colors.primary,
                    baselineColor: colors.outlineVariant,
                  ),
                ),
              ),
              const SizedBox(height: 10),
              _UsageHistoryFooter(
                startAt: buckets.first.startAt,
                endAt: buckets.last.endAt,
                totalLabel: totalLabel,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _UsageHistoryFooter extends StatelessWidget {
  const _UsageHistoryFooter({
    required this.startAt,
    required this.endAt,
    required this.totalLabel,
  });

  final DateTime startAt;
  final DateTime endAt;
  final String totalLabel;

  @override
  Widget build(BuildContext context) {
    final startUtc = startAt.toUtc();
    final endUtc = endAt.toUtc();
    final duration = endUtc.difference(startUtc);
    // Date labels describe the covered interval, whose endpoint is exclusive.
    final lastIncluded =
        duration > Duration.zero
            ? endUtc.subtract(const Duration(microseconds: 1))
            : endUtc;
    final showDates =
        duration >= const Duration(days: 1) ||
        !DateUtils.isSameDay(startUtc, lastIncluded);
    final startLabel = _rangeLabel(startUtc, showDates);
    final endLabel = _rangeLabel(showDates ? lastIncluded : endUtc, showDates);

    return LayoutBuilder(
      builder: (context, constraints) {
        const gap = 8.0;
        final style = DefaultTextStyle.of(context).style.copyWith(
          fontWeight: MediaQuery.boldTextOf(context) ? FontWeight.bold : null,
          letterSpacing: MediaQuery.maybeLetterSpacingOverrideOf(context),
          wordSpacing: MediaQuery.maybeWordSpacingOverrideOf(context),
        );
        final painter = TextPainter(
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
          locale: Localizations.maybeLocaleOf(context),
        );
        double widthOf(String label) {
          painter
            ..text = TextSpan(text: label, style: style)
            ..layout();
          return painter.width;
        }

        final datesWidth = widthOf(startLabel) + gap + widthOf(endLabel);
        final allWidth = datesWidth + gap + widthOf(totalLabel);
        painter.dispose();

        final start = Text(startLabel, textAlign: TextAlign.start);
        final end = Text(endLabel, textAlign: TextAlign.end);
        final total = Text(totalLabel, textAlign: TextAlign.center);
        if (allWidth <= constraints.maxWidth) {
          return Row(
            children: [
              start,
              const SizedBox(width: gap),
              Expanded(child: total),
              const SizedBox(width: gap),
              end,
            ],
          );
        }

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (datesWidth <= constraints.maxWidth)
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [start, end],
              )
            else ...[
              start,
              end,
            ],
            const SizedBox(height: 4),
            total,
          ],
        );
      },
    );
  }
}

class _UsageHistoryPainter extends CustomPainter {
  const _UsageHistoryPainter({
    required this.values,
    required this.color,
    required this.baselineColor,
  });

  final List<int?> values;
  final Color color;
  final Color baselineColor;

  @override
  void paint(Canvas canvas, Size size) {
    if (values.isEmpty) {
      return;
    }

    final baselinePaint =
        Paint()
          ..color = baselineColor
          ..strokeWidth = 1;
    final barPaint = Paint()..color = color;
    final maxValue = values.fold<int>(
      0,
      (current, value) => value != null && value > current ? value : current,
    );
    final barGap =
        values.length > 1
            ? (size.width / values.length / 4).clamp(2.0, 8.0).toDouble()
            : 0.0;
    final availableWidth =
        (size.width - barGap * (values.length - 1))
            .clamp(0.0, size.width)
            .toDouble();
    final barWidth = availableWidth / values.length;
    final radius = Radius.circular(barWidth < 6 ? 2 : 4);

    canvas.drawLine(
      Offset(0, size.height),
      Offset(size.width, size.height),
      baselinePaint,
    );

    if (barWidth <= 0 || maxValue <= 0) {
      return;
    }

    for (var index = 0; index < values.length; index += 1) {
      final value = values[index];
      if (value == null || value <= 0) {
        continue;
      }
      final fraction = value / maxValue;
      final height =
          (size.height * fraction).clamp(2.0, size.height).toDouble();
      final left = index * (barWidth + barGap);
      final rect = Rect.fromLTWH(left, size.height - height, barWidth, height);

      canvas.drawRRect(RRect.fromRectAndRadius(rect, radius), barPaint);
    }
  }

  @override
  bool shouldRepaint(_UsageHistoryPainter oldDelegate) {
    return !listEquals(oldDelegate.values, values) ||
        oldDelegate.color != color ||
        oldDelegate.baselineColor != baselineColor;
  }
}

String _bucketCountLabel(int count) {
  return count == 1 ? '1 bucket' : '$count buckets';
}

Money? _totalCost(List<UsageBucket> buckets) {
  if (buckets.isEmpty) {
    return null;
  }

  final currency = buckets.first.cost?.currency;
  if (currency == null ||
      buckets.any((bucket) => bucket.cost?.currency != currency)) {
    return null;
  }

  return Money(
    minorUnits: buckets.fold(
      0,
      (total, bucket) => total + bucket.cost!.minorUnits,
    ),
    currency: currency,
  );
}

int? _totalTokens(List<UsageBucket> buckets) {
  if (buckets.isEmpty || buckets.any((bucket) => bucket.totalTokens == null)) {
    return null;
  }

  return buckets.fold<int>(0, (total, bucket) => total + bucket.totalTokens!);
}

int? _totalRequests(List<UsageBucket> buckets) {
  if (buckets.isEmpty || buckets.any((bucket) => bucket.requests == null)) {
    return null;
  }

  return buckets.fold<int>(0, (total, bucket) => total + bucket.requests!);
}

String _rangeLabel(DateTime utc, bool showDate) {
  if (showDate) {
    final month = utc.month.toString().padLeft(2, '0');
    final day = utc.day.toString().padLeft(2, '0');
    return '${utc.year}-$month-$day';
  }

  final hour = utc.hour.toString().padLeft(2, '0');
  final minute = utc.minute.toString().padLeft(2, '0');

  return '$hour:$minute';
}
