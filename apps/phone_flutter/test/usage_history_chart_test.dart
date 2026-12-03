import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ward_pulse_phone/charts/usage_history_chart.dart';
import 'package:ward_pulse_phone/dashboard/dashboard_models.dart';

void main() {
  testWidgets(
    'covered chart combines model rows and keeps gaps distinct from zero',
    (tester) async {
      final first = DateTime.utc(2026, 7, 18);
      final middle = DateTime.utc(2026, 7, 19);
      final last = DateTime.utc(2026, 7, 20);
      final coverage = UsageCoverage(
        startAt: first,
        endExclusive: DateTime.utc(2026, 7, 21),
      );
      final rows = [
        _tokenBucket(first, 7),
        _tokenBucket(first, 2),
        _tokenBucket(last, 0),
      ];
      final painter = await _pumpChart(tester, rows, coverage: coverage);
      expect(_painterValues(painter), [9, null, 0]);
      expect(find.text('No totals'), findsOneWidget);
      expect(find.text('Coverage 2026-07-18 – 2026-07-20 UTC'), findsOneWidget);
      await _pumpChart(tester, [
        ...rows,
        _tokenBucket(middle, 4),
      ], coverage: coverage);
      expect(find.text('13 tokens'), findsOneWidget);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: UsageHistoryChart(buckets: const [], coverage: coverage),
          ),
        ),
      );
      expect(find.text('No reported activity'), findsOneWidget);
      expect(find.text('0 tokens'), findsNothing);
      expect(find.byKey(const ValueKey('usage-history-bars')), findsNothing);
    },
  );

  testWidgets('shows the total and dates for daily buckets', (tester) async {
    final buckets = [
      _bucket(DateTime.utc(2026, 7, 12), 120),
      _bucket(DateTime.utc(2026, 7, 13), 230),
    ];

    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: UsageHistoryChart(buckets: buckets))),
    );

    expect(find.text('USD 3.50'), findsOneWidget);
    expect(find.text('2026-07-12'), findsOneWidget);
    expect(find.text('2026-07-14'), findsOneWidget);
    final totalTop = tester.getTopLeft(find.text('USD 3.50')).dy;
    expect(tester.getTopLeft(find.text('2026-07-12')).dy, totalTop);
    expect(tester.getTopLeft(find.text('2026-07-14')).dy, totalTop);
  });

  testWidgets('keeps dates and a long total readable at large bold text', (
    tester,
  ) async {
    const start = '2026-07-12';
    const end = '2026-07-14';
    const total = '19,213,690,951 tokens';
    final buckets = [
      _tokenBucket(DateTime.utc(2026, 7, 12), 19_000_000_000),
      _tokenBucket(DateTime.utc(2026, 7, 13), 213_690_951),
    ];

    for (final (width, datesShareRow) in [(520.0, true), (411.0, false)]) {
      await tester.pumpWidget(
        MaterialApp(
          builder:
              (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: const TextScaler.linear(1.6),
                  boldText: true,
                ),
                child: child!,
              ),
          home: Scaffold(
            body: Align(
              alignment: Alignment.topCenter,
              child: SizedBox(
                width: width,
                child: UsageHistoryChart(buckets: buckets),
              ),
            ),
          ),
        ),
      );

      final startRect = tester.getRect(find.text(start));
      final endRect = tester.getRect(find.text(end));
      final totalRect = tester.getRect(find.text(total));
      if (datesShareRow) {
        expect(startRect.top, endRect.top);
      } else {
        expect(endRect.top, greaterThanOrEqualTo(startRect.bottom));
      }
      expect(totalRect.top, greaterThan(endRect.bottom));

      final plot = tester.getRect(
        find.byKey(const ValueKey('usage-history-bars')),
      );
      final footer = Rect.fromLTRB(
        plot.left,
        plot.bottom,
        plot.right,
        tester.getRect(find.byType(Card)).bottom,
      );
      for (final label in [start, end, total]) {
        final finder = find.text(label);
        final paragraph = tester.renderObject<RenderParagraph>(finder);
        expect(paragraph.textScaler.scale(10), closeTo(16, 0.001));
        expect(paragraph.text.style?.fontWeight, FontWeight.bold);
        expect(paragraph.didExceedMaxLines, isFalse);
        final boxes = paragraph.getBoxesForSelection(
          TextSelection(baseOffset: 0, extentOffset: label.length),
        );
        if (label == total) {
          expect(boxes, isNotEmpty);
        } else {
          expect(boxes, hasLength(1));
        }
        final rect = tester.getRect(finder);
        for (final box in boxes) {
          final glyphs = box.toRect().shift(rect.topLeft);
          expect(glyphs.isEmpty, isFalse);
          expect(
            rect.intersect(glyphs),
            rectMoreOrLessEquals(glyphs, epsilon: 0.5),
          );
          expect(
            footer.intersect(glyphs),
            rectMoreOrLessEquals(glyphs, epsilon: 0.5),
          );
        }
      }
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('separates a wrapped history title from its bucket count', (
    tester,
  ) async {
    const size = Size(411, 900);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    const title = 'Anthropic · Organization reporting · Usage history';
    final buckets = List.generate(
      5,
      (index) => _bucket(DateTime.utc(2026, 7, 12 + index), 1),
    );

    await tester.pumpWidget(
      MaterialApp(
        builder:
            (context, child) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(textScaler: const TextScaler.linear(1.6)),
              child: child!,
            ),
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(16),
            child: UsageHistoryChart(buckets: buckets, title: title),
          ),
        ),
      ),
    );

    final titleFinder = find.text(title);
    final countFinder = find.text('5 buckets');
    expect(titleFinder, findsOneWidget);
    expect(countFinder, findsOneWidget);
    expect(
      tester.getRect(countFinder).left - tester.getRect(titleFinder).right,
      greaterThanOrEqualTo(8),
    );

    for (final text in [title, '5 buckets']) {
      final finder = find.text(text);
      final paragraph = tester.renderObject<RenderParagraph>(finder);
      final bounds = Offset.zero & paragraph.size;
      final boxes = paragraph.getBoxesForSelection(
        TextSelection(baseOffset: 0, extentOffset: text.length),
      );
      expect(paragraph.didExceedMaxLines, isFalse);
      expect(paragraph.textScaler.scale(10), closeTo(16, 0.001));
      expect(boxes, isNotEmpty);
      if (text == title) {
        expect(boxes.last.bottom, greaterThan(boxes.first.bottom));
      }
      for (var offset = 0; offset < text.length; offset++) {
        if (text[offset] == ' ') continue;
        final glyphs = paragraph.getBoxesForSelection(
          TextSelection(baseOffset: offset, extentOffset: offset + 1),
        );
        expect(glyphs, hasLength(1));
        final glyphBounds = glyphs.single.toRect();
        expect(glyphBounds.isEmpty, isFalse);
        expect(
          bounds.intersect(glyphBounds),
          rectMoreOrLessEquals(glyphBounds, epsilon: 0.5),
        );
      }
      final rect = tester.getRect(finder);
      expect((Offset.zero & size).intersect(rect), rect);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('plots Cursor-style request buckets without inventing cost', (
    tester,
  ) async {
    final buckets = [
      _requestBucket(DateTime.utc(2026, 7, 18), 77),
      _requestBucket(DateTime.utc(2026, 7, 19), 110),
    ];

    final painter = await _pumpChart(tester, buckets);

    expect(find.text('187 requests'), findsOneWidget);
    expect(find.text('No totals'), findsNothing);
    expect(find.text('2026-07-18'), findsOneWidget);
    expect(find.text('2026-07-20'), findsOneWidget);
    expect(
      await tester.runAsync(() => _primaryPixelCount(painter)),
      greaterThan(0),
    );
  });

  testWidgets('keeps known request bars without claiming a partial total', (
    tester,
  ) async {
    final painter = await _pumpChart(tester, [
      _requestBucket(DateTime.utc(2026, 7, 18), 7),
      _requestBucket(DateTime.utc(2026, 7, 19), null),
    ]);

    expect(find.text('No totals'), findsOneWidget);
    expect(find.text('7 requests'), findsNothing);
    expect(find.text('0 requests'), findsNothing);
    expect(
      await tester.runAsync(() => _primaryPixelCount(painter)),
      greaterThan(0),
    );
  });

  testWidgets(
    'keeps partial token history without claiming a complete total',
    (tester) async {
      final painter = await _pumpChart(tester, [
        _tokenBucket(
          DateTime.utc(2026, 7, 18),
          null,
          inputTokens: 100,
          outputTokens: 50,
        ),
        _bucket(DateTime.utc(2026, 7, 19), 100),
      ]);

      expect(find.text('2 buckets'), findsOneWidget);
      expect(find.text('2026-07-18'), findsOneWidget);
      expect(find.text('2026-07-20'), findsOneWidget);
      final values = _painterValues(painter);
      expect(values, hasLength(2));
      expect(values.first, 150);
      final pixels = await tester.runAsync(
        () => _primaryPixelCounts(painter, slots: 2),
      );
      expect(pixels, hasLength(2));
      expect(pixels![0], greaterThan(0));
      expect(pixels[1], 0);

      expect(find.text('No totals'), findsOneWidget);
      expect(find.text('150 tokens'), findsNothing);
      expect(values[1], isNull);
    },
    timeout: const Timeout(Duration(seconds: 30)),
  );

  for (final scenario in [
    (
      name: 'prefers complete comparable cost over tokens and requests',
      buckets: [
        _tokenBucket(
          DateTime.utc(2026, 7, 18),
          1000,
          cost: const Money(minorUnits: 120, currency: 'USD'),
          requests: 2,
        ),
        _tokenBucket(
          DateTime.utc(2026, 7, 19),
          2000,
          cost: const Money(minorUnits: 230, currency: 'USD'),
          requests: 3,
        ),
      ],
      values: <int?>[120, 230],
      total: 'USD 3.50',
    ),
    (
      name: 'prefers complete tokens over complete requests',
      buckets: [
        _tokenBucket(DateTime.utc(2026, 7, 18), 9, requests: 2),
        _tokenBucket(DateTime.utc(2026, 7, 19), 11, requests: 3),
      ],
      values: <int?>[9, 11],
      total: '20 tokens',
    ),
    (
      name: 'prefers complete requests over partial tokens',
      buckets: [
        _tokenBucket(DateTime.utc(2026, 7, 18), 150, requests: 3),
        _tokenBucket(DateTime.utc(2026, 7, 19), null, requests: 4),
      ],
      values: <int?>[3, 4],
      total: '7 requests',
    ),
    (
      name: 'falls back to tokens when cost currencies are incomparable',
      buckets: [
        _tokenBucket(
          DateTime.utc(2026, 7, 18),
          7,
          cost: const Money(minorUnits: 100, currency: 'USD'),
        ),
        _tokenBucket(
          DateTime.utc(2026, 7, 19),
          11,
          cost: const Money(minorUnits: 200, currency: 'EUR'),
        ),
      ],
      values: <int?>[7, 11],
      total: '18 tokens',
    ),
    (
      name: 'uses reported token totals including zero over components',
      buckets: [
        _tokenBucket(
          DateTime.utc(2026, 7, 18),
          175,
          inputTokens: 100,
          outputTokens: 50,
          cachedTokens: 25,
        ),
        _tokenBucket(
          DateTime.utc(2026, 7, 19),
          0,
          inputTokens: 20,
          outputTokens: 30,
          cachedTokens: 90,
        ),
      ],
      values: <int?>[175, 0],
      total: '175 tokens',
    ),
    (
      name: 'retains partial component sums without adding cached tokens',
      buckets: [
        _tokenBucket(
          DateTime.utc(2026, 7, 18),
          null,
          inputTokens: 7,
          cachedTokens: 9,
        ),
        _tokenBucket(
          DateTime.utc(2026, 7, 19),
          null,
          outputTokens: 5,
          cachedTokens: 7,
        ),
      ],
      values: <int?>[7, 5],
      total: '12 tokens',
    ),
    (
      name: 'keeps absent and cached-only token counts unknown',
      buckets: [
        _tokenBucket(DateTime.utc(2026, 7, 18), null),
        _tokenBucket(DateTime.utc(2026, 7, 19), null, cachedTokens: 13),
      ],
      values: <int?>[null, null],
      total: 'No totals',
    ),
  ]) {
    testWidgets(scenario.name, (tester) async {
      final painter = await _pumpChart(tester, scenario.buckets);

      expect(_painterValues(painter), scenario.values);
      expect(find.text(scenario.total), findsOneWidget);
    });
  }

  testWidgets('shows empty history without a total or plot', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: UsageHistoryChart(buckets: []))),
    );

    expect(find.text('0 buckets'), findsOneWidget);
    expect(find.text('No usage history'), findsOneWidget);
    expect(find.text('No totals'), findsNothing);
    expect(find.byKey(const ValueKey('usage-history-bars')), findsNothing);
  });

  for (final scenario in [
    (requests: 0, label: '0 requests'),
    (requests: 1, label: '1 request'),
    (requests: null, label: 'No totals'),
  ]) {
    testWidgets('shows ${scenario.label} for request-only history', (
      tester,
    ) async {
      final painter = await _pumpChart(tester, [
        _requestBucket(DateTime.utc(2026, 7, 18), scenario.requests),
      ]);

      expect(find.text(scenario.label), findsOneWidget);
      expect(find.text('1 requests'), findsNothing);
      if (scenario.requests == null) {
        expect(find.text('0 requests'), findsNothing);
      }
      expect(
        await tester.runAsync(() => _primaryPixelCount(painter)),
        scenario.requests == 1 ? greaterThan(0) : 0,
      );
    });
  }

  testWidgets('renders dense token history without inventing zero usage', (
    tester,
  ) async {
    final denseBuckets = List.generate(
      31,
      (index) => _tokenBucket(DateTime.utc(2026, 6, index + 1), index + 1),
    );
    final densePainter = await _pumpChart(tester, denseBuckets);

    expect(
      await tester.runAsync(() => _primaryPixelCount(densePainter)),
      greaterThan(0),
    );

    final zeroPainter = await _pumpChart(tester, [
      _tokenBucket(DateTime.utc(2026, 7), 0),
    ]);

    expect(await tester.runAsync(() => _primaryPixelCount(zeroPainter)), 0);
  });

  testWidgets('does not repaint unchanged values', (tester) async {
    final oldPainter = await _pumpChart(tester, [
      _tokenBucket(DateTime.utc(2026, 7), 42),
    ]);
    final newPainter = await _pumpChart(tester, [
      _tokenBucket(DateTime.utc(2026, 7), 42),
    ]);

    expect(newPainter.shouldRepaint(oldPainter), isFalse);
  });
}

Future<CustomPainter> _pumpChart(
  WidgetTester tester,
  List<UsageBucket> buckets, {
  UsageCoverage? coverage,
}) async {
  final colors = ColorScheme.fromSeed(seedColor: Colors.red).copyWith(
    primary: const Color(0xFFFF0000),
    outlineVariant: const Color(0xFF0000FF),
  );
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(colorScheme: colors),
      home: Scaffold(
        body: UsageHistoryChart(buckets: buckets, coverage: coverage),
      ),
    ),
  );
  return tester
      .widget<CustomPaint>(find.byKey(const ValueKey('usage-history-bars')))
      .painter!;
}

Future<int> _primaryPixelCount(CustomPainter painter) async {
  return (await _primaryPixelCounts(painter)).single;
}

List<int?> _painterValues(CustomPainter painter) {
  return (painter as dynamic).values as List<int?>;
}

Future<List<int>> _primaryPixelCounts(
  CustomPainter painter, {
  int slots = 1,
}) async {
  const size = Size(240, 112);
  final recorder = ui.PictureRecorder();
  ui.Picture? picture;
  ui.Image? image;
  try {
    painter.paint(Canvas(recorder), size);
    picture = recorder.endRecording();
    image = await picture.toImage(size.width.toInt(), size.height.toInt());
    final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    final bytes = data!.buffer.asUint8List();
    final counts = List.filled(slots, 0);
    for (var offset = 0; offset < bytes.length; offset += 4) {
      if (bytes[offset] > 200 &&
          bytes[offset + 1] < 50 &&
          bytes[offset + 2] < 50 &&
          bytes[offset + 3] > 0) {
        final x = (offset ~/ 4) % size.width.toInt();
        counts[x * slots ~/ size.width.toInt()] += 1;
      }
    }
    return counts;
  } finally {
    image?.dispose();
    picture?.dispose();
    if (recorder.isRecording) {
      recorder.endRecording().dispose();
    }
  }
}

UsageBucket _bucket(DateTime start, int minorUnits) {
  return UsageBucket(
    startAt: start,
    endAt: start.add(const Duration(days: 1)),
    cost: Money(minorUnits: minorUnits, currency: 'USD'),
    inputTokens: null,
    outputTokens: null,
    cachedTokens: null,
    requests: null,
    model: null,
  );
}

UsageBucket _tokenBucket(
  DateTime start,
  int? tokens, {
  Money? cost,
  int? inputTokens,
  int? outputTokens,
  int? cachedTokens,
  int? requests,
}) {
  return UsageBucket(
    startAt: start,
    endAt: start.add(const Duration(days: 1)),
    cost: cost,
    inputTokens: inputTokens,
    outputTokens: outputTokens,
    cachedTokens: cachedTokens,
    reportedTotalTokens: tokens,
    requests: requests,
    model: null,
  );
}

UsageBucket _requestBucket(DateTime start, int? requests) {
  return UsageBucket(
    startAt: start,
    endAt: start.add(const Duration(days: 1)),
    cost: null,
    inputTokens: null,
    outputTokens: null,
    cachedTokens: null,
    requests: requests,
    model: null,
  );
}
