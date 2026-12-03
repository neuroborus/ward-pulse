import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import '../dashboard/dashboard_models.dart';

class UsageHistoryChart extends StatelessWidget {
  const UsageHistoryChart({
    super.key,
    required this.buckets,
    this.coverage,
    this.title = 'Usage history',
    this.accent,
    this.showCost = true,
    this.showTokens = true,
    this.showRequests = true,
  });

  final List<UsageBucket> buckets;
  final UsageCoverage? coverage;
  final String title;

  /// Provider family tint when the series belongs to one account; else theme primary.
  final Color? accent;
  final bool showCost;
  final bool showTokens;
  final bool showRequests;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final coverage = this.coverage;
    final series = coverage == null ? buckets : _dailySeries(coverage, buckets);
    final totalCost = showCost ? _totalCost(series) : null;
    final totalTokens =
        showTokens
            ? _sumReportedCounts(series.map((day) => day.totalTokens))
            : null;
    final totalRequests =
        showRequests
            ? _sumReportedCounts(series.map((day) => day.requests))
            : null;
    // Prefer complete money, tokens or requests before partial counts.
    final useTokens =
        showTokens &&
        (!showRequests ||
            totalTokens != null ||
            (totalRequests == null &&
                series.any((bucket) => bucket.totalTokens != null)));
    final values = <int?>[
      for (final bucket in series)
        if (totalCost != null)
          bucket.cost!.minorUnits
        else if (useTokens)
          bucket.totalTokens
        else
          showRequests ? bucket.requests : null,
    ];
    final totalLabel =
        totalCost?.label ??
        (totalTokens != null
            ? '${formatCount(totalTokens)} tokens'
            : totalRequests != null
            ? '${formatCount(totalRequests)} ${totalRequests == 1 ? 'request' : 'requests'}'
            : 'No totals');
    final showDates = _spansMultipleUtcDays(buckets);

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
                if (coverage == null) ...[
                  const SizedBox(width: 8),
                  Text(_bucketCountLabel(buckets.length)),
                ],
              ],
            ),
            if (coverage != null && series.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(
                'Coverage ${formatUtcDay(series.first.startAt)} – '
                '${formatUtcDay(series.last.startAt)} UTC',
              ),
            ],
            const SizedBox(height: 14),
            if (buckets.isEmpty)
              Text(
                coverage == null ? 'No usage history' : 'No reported activity',
              )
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
                    showReportedZero: coverage != null,
                  ),
                ),
              ),
              const SizedBox(height: 10),
              if (coverage == null)
                _UsageHistoryFooter(
                  startLabel: _rangeLabel(buckets.first.startAt, showDates),
                  endLabel: _rangeLabel(buckets.last.endAt, showDates),
                  totalLabel: totalLabel,
                )
              else ...[
                Text(totalLabel),
                if (values.any((value) => value == null))
                  Text(
                    '${useTokens ? 'Tokens' : 'Requests'} by UTC day · '
                    'Gaps indicate unavailable data.',
                  ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

class _UsageHistoryFooter extends StatelessWidget {
  const _UsageHistoryFooter({
    required this.startLabel,
    required this.endLabel,
    required this.totalLabel,
  });

  final String startLabel;
  final String endLabel;
  final String totalLabel;

  @override
  Widget build(BuildContext context) {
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
    required this.showReportedZero,
  });

  final List<int?> values;
  final Color color;
  final Color baselineColor;
  final bool showReportedZero;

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

    if (barWidth <= 0) {
      return;
    }

    for (var index = 0; index < values.length; index += 1) {
      final value = values[index];
      if (value == null || value < 0 || (value == 0 && !showReportedZero)) {
        continue;
      }
      final height =
          value == 0
              ? 2.0
              : (size.height * value / maxValue)
                  .clamp(2.0, size.height)
                  .toDouble();
      final left = index * (barWidth + barGap);
      final rect = Rect.fromLTWH(left, size.height - height, barWidth, height);

      canvas.drawRRect(RRect.fromRectAndRadius(rect, radius), barPaint);
    }
  }

  @override
  bool shouldRepaint(_UsageHistoryPainter oldDelegate) {
    return !listEquals(oldDelegate.values, values) ||
        oldDelegate.color != color ||
        oldDelegate.baselineColor != baselineColor ||
        oldDelegate.showReportedZero != showReportedZero;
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

List<UsageBucket> _dailySeries(
  UsageCoverage coverage,
  List<UsageBucket> buckets,
) {
  const dayLength = Duration(days: 1);
  final byDay = <DateTime, List<UsageBucket>>{};
  for (final bucket in buckets) {
    byDay.putIfAbsent(bucket.startAt.toUtc(), () => []).add(bucket);
  }
  return [
    for (final day in coverage.utcDays)
      _aggregateDay(day, day.add(dayLength), byDay[day] ?? const []),
  ];
}

UsageBucket _aggregateDay(
  DateTime start,
  DateTime end,
  List<UsageBucket> rows,
) => UsageBucket(
  startAt: start,
  endAt: end,
  cost: _totalCost(rows),
  inputTokens: null,
  outputTokens: null,
  cachedTokens: null,
  reportedTotalTokens: _sumReportedCounts(rows.map((row) => row.totalTokens)),
  requests: _sumReportedCounts(rows.map((row) => row.requests)),
  model: null,
);

int? _sumReportedCounts(Iterable<int?> counts) {
  if (counts.isEmpty) return null;
  var total = 0;
  for (final count in counts) {
    if (count == null || count > 0x7fffffffffffffff - total) return null;
    total += count;
  }
  return total;
}

bool _spansMultipleUtcDays(List<UsageBucket> buckets) {
  if (buckets.isEmpty) {
    return false;
  }

  final start = buckets.first.startAt.toUtc();
  final end = buckets.last.endAt.toUtc();
  return start.year != end.year ||
      start.month != end.month ||
      start.day != end.day;
}

String _rangeLabel(DateTime value, bool showDate) {
  final utc = value.toUtc();
  if (showDate) {
    final month = utc.month.toString().padLeft(2, '0');
    final day = utc.day.toString().padLeft(2, '0');
    return '${utc.year}-$month-$day';
  }

  final hour = utc.hour.toString().padLeft(2, '0');
  final minute = utc.minute.toString().padLeft(2, '0');

  return '$hour:$minute';
}
