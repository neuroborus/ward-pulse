import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ward_pulse_bindings/ward_pulse_bindings.dart'
    show
        normalizeDeepSeekPlatformReportJson,
        normalizeGeminiApiPlatformReportJson;
import 'package:ward_pulse_phone/app/surface_order.dart';
import 'package:ward_pulse_phone/app/ward_pulse_theme.dart';
import 'package:ward_pulse_phone/charts/usage_history_chart.dart';
import 'package:ward_pulse_phone/dashboard/dashboard_models.dart';
import 'package:ward_pulse_phone/dashboard/dashboard_screen.dart';
import 'package:ward_pulse_phone/dashboard/status_pill.dart';
import 'package:ward_pulse_phone/providers/budget_declarations.dart';
import 'package:ward_pulse_phone/providers/provider_connection.dart';
import 'package:ward_pulse_phone/providers/connection_lifecycle.dart';
import 'package:ward_pulse_phone/providers/connection_rejection_notice.dart';

import 'budget_declarations_test_support.dart';
import 'selected_data_freshness_test_support.dart';

void main() {
  setUp(injectBudgetDeclarations);

  testWidgets('Google Plan cards take the owning source accent', (
    tester,
  ) async {
    final snapshot = freshnessSnapshot([
      for (final (source, usedPercent) in [
        (ProviderConnectionId.googleGeminiAppsPlan, 25.0),
        (ProviderConnectionId.googleAntigravityPlan, 40.0),
      ])
        freshnessAccount(
          'google',
          source.storageKey,
          allowances: [
            AllowanceState.fromJson({
              ...freshnessAllowance(
                'weekly',
                usedPercent: usedPercent,
              ).toJson(),
              'label': 'Weekly',
            }),
          ],
        ),
    ]);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DashboardScreen(snapshot: snapshot, onRefresh: _noRefresh),
        ),
      ),
    );
    expect(find.text('Google'), findsOneWidget);
    for (final (title, color, remaining) in const [
      ('Gemini Apps · Weekly', Color(0xFF4086EF), 0.75),
      ('Antigravity · Weekly', Color(0xFF9F79D9), 0.60),
    ]) {
      final progress = tester.widget<LinearProgressIndicator>(
        find.descendant(
          of: find.widgetWithText(AllowanceSummaryCard, title),
          matching: find.byType(LinearProgressIndicator),
        ),
      );
      expect(progress.color, color);
      expect(progress.value, remaining);
    }
  });

  test('wallet amounts group digits at either precision', () {
    for (final (remaining, exact, label) in [
      ({'currency': 'CNY', 'minorUnits': -123456}, null, 'CNY -1,234.56'),
      (null, '-1234.5670', 'CNY -1,234.5670'),
    ]) {
      final credit = CreditState.fromJson({
        'walletCurrency': 'CNY',
        'remaining': remaining,
        'remainingExact': exact,
        'source': 'provider',
      });
      expect(credit.walletBalanceLabel, label);
    }
  });

  testWidgets('prepaid wallet shows each currency and exact reported amount', (
    tester,
  ) async {
    final at = DateTime.utc(2024, 3);
    for (final (fixture, label) in [
      ('balance_zero', 'CNY 0.00'),
      ('balance_subcent', 'CNY 0.000123450'),
    ]) {
      final snapshot = DashboardSnapshot.fromJsonString(
        normalizeDeepSeekPlatformReportJson(
          jsonEncode({
            'accountId': 'deepseek-local',
            'retrievedAtMicros': at.microsecondsSinceEpoch,
            'balanceJson':
                File(
                  '../../fixtures/providers/deepseek/$fixture.json',
                ).readAsStringSync(),
          }),
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DashboardScreen(snapshot: snapshot, onRefresh: () async {}),
          ),
        ),
      );
      expect(find.text('Prepaid wallet'), findsOneWidget);
      expect(find.text('USD · Balance unavailable'), findsOneWidget);
      expect(find.text(label), findsOneWidget);
      expect(find.text('Insufficient funds for API calls'), findsOneWidget);
      expect(find.byType(UsageHistoryChart), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsNothing);
    }
  });

  testWidgets('Gemini requests require a complete UTC range for a total', (
    tester,
  ) async {
    const fixtures = '../../fixtures/providers/google';
    final firstPage =
        File('$fixtures/gemini_monitoring_page_1.json').readAsStringSync();
    final secondPage =
        File('$fixtures/gemini_monitoring_page_2.json').readAsStringSync();
    final refreshedAt = DateTime.utc(2024, 3, 1, 0, 3);

    Future<UsageHistoryChart> showReport(String page) async {
      final snapshot = DashboardSnapshot.fromJsonString(
        normalizeGeminiApiPlatformReportJson(
          jsonEncode({
            'accountId': 'google-project-local',
            'projectId': 'project-example',
            'requestedAtMicros': refreshedAt.microsecondsSinceEpoch,
            'retrievedAtMicros': refreshedAt.microsecondsSinceEpoch,
            'pages': [
              {'responseJson': firstPage},
              {'pageToken': 'synthetic-page-2', 'responseJson': page},
            ],
          }),
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DashboardScreen(snapshot: snapshot, onRefresh: () async {}),
          ),
        ),
      );
      return tester.widget<UsageHistoryChart>(find.byType(UsageHistoryChart));
    }

    final chart = await showReport(secondPage);
    expect(chart.buckets, hasLength(30));
    expect(chart.buckets.first.requests, 11);
    expect(chart.buckets[1].requests, isNull);
    expect(chart.buckets.last.requests, 0);
    expect(chart.showRequests, isTrue);
    expect(chart.showTokens, isFalse);
    expect(chart.showCost, isFalse);
    expect(find.text('No totals'), findsOneWidget);
    final gapLabel = find.text(
      'Requests by UTC day · Gaps indicate unavailable data.',
    );
    expect(gapLabel, findsOneWidget);
    expect(find.text('Coverage 2024-01-31 – 2024-02-29 UTC'), findsOneWidget);
    expect(find.byKey(const ValueKey('model-usage-day')), findsNothing);

    final complete = jsonDecode(secondPage) as Map<String, dynamic>;
    final series =
        (complete['timeSeries'] as List<dynamic>).first as Map<String, dynamic>;
    final points = series['points'] as List<dynamic>;
    for (final bucket in chart.buckets.where((day) => day.requests == null)) {
      points.add({
        'interval': {
          'startTime': '${formatUtcDay(bucket.startAt)}T00:00:00Z',
          'endTime': '${formatUtcDay(bucket.endAt)}T00:00:00Z',
        },
        'value': {'int64Value': '1'},
      });
    }
    final completeChart = await showReport(jsonEncode(complete));
    expect(completeChart.buckets.last.requests, 0);
    expect(find.text('42 requests'), findsOneWidget);
    expect(find.text('No totals'), findsNothing);
    expect(gapLabel, findsNothing);
  });

  testWidgets(
    'workspace model history preserves unknown counts and shows missing UTC days',
    (tester) async {
      final json =
          jsonDecode(
                File(
                  '../../fixtures/snapshots/dashboard_openrouter.json',
                ).readAsStringSync(),
              )
              as Map<String, dynamic>;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DashboardScreen(
              snapshot: DashboardSnapshot.fromJson(json),
              onRefresh: () async {},
            ),
          ),
        ),
      );
      final selector = find.byKey(const ValueKey('model-usage-day'));
      await tester.scrollUntilVisible(selector, 200);
      await tester.pumpAndSettle();
      final dropdown = tester.widget<DropdownButton<DateTime>>(selector);
      expect(dropdown.value, DateTime.utc(2024, 2, 29));
      expect(find.text('Unknown requests'), findsOneWidget);
      expect(find.text('Unknown tokens'), findsOneWidget);
      expect(find.text('0 requests'), findsOneWidget);
      expect(find.text('0 tokens'), findsOneWidget);
      expect(find.text('12 tokens'), findsNothing);

      dropdown.onChanged!(DateTime.utc(2024, 2, 28));
      await tester.pumpAndSettle();
      expect(
        tester.widget<DropdownButton<DateTime>>(selector).value,
        DateTime.utc(2024, 2, 28),
      );
      expect(find.text('Model data unavailable for this day'), findsOneWidget);
      expect(find.text('example/model-a'), findsNothing);
    },
  );

  for (final independent in [false, true]) {
    testWidgets(
      'dismissed key rejection ${independent ? 'retains independent sync failure' : 'suppresses matching generic feedback'}',
      (tester) async {
        const notice = ConnectionRejectionNotice(
          connection: ProviderConnections.openAiPlatform,
          eventId: 'synthetic-event',
          dismissed: true,
        );
        final issue =
            independent
                ? DashboardSyncIssue.providerUnavailable
                : DashboardSyncIssue.authentication;
        final snapshot = DashboardSnapshot.empty()
            .withReportingOutcomes([
              ConnectionReportingOutcome(
                connection: notice.connection,
                category: ReportingOutcomeCategory.authenticationRejected,
                source: ReportingOutcomeSource.live,
                credentialVersion: CredentialVersion({
                  'committedConnection': notice.eventId,
                }),
              ),
            ])
            .withSyncIssue(
              issue,
              rejection:
                  independent
                      ? null
                      : (
                        connection: notice.connection.storageKey,
                        eventId: notice.eventId,
                      ),
            );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: DashboardScreen(
                snapshot: snapshot,
                rejectionNotices: const [notice],
                onRefresh: () async {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.text(issue.message),
          independent ? findsOneWidget : findsNothing,
        );
        expect(
          find.textContaining('OpenAI · Platform reporting: Key rejected'),
          findsNothing,
        );
      },
    );
  }

  testWidgets(
    'nonempty Dashboard preserves unmatched safe diagnostic details',
    (tester) async {
      const issue = DashboardSyncIssue.providerUnavailable;
      const details = 'Usage · HTTP 503 · service_unavailable';
      final snapshot = DashboardSnapshot.fromJsonString(
        File(
          '../../fixtures/snapshots/dashboard_today.json',
        ).readAsStringSync(),
      ).withSyncIssue(issue, details: details);
      expect(snapshot.accounts, isNotEmpty);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DashboardScreen(snapshot: snapshot, onRefresh: () async {}),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final message = '${issue.message}\n$details';
      final diagnostic = find.byTooltip(message);
      expect(find.text(issue.message), findsOneWidget);
      expect(diagnostic, findsOneWidget);
      expect(find.byTooltip(issue.message), findsNothing);
      await tester.longPress(diagnostic);
      await tester.pumpAndSettle();
      expect(find.text(message), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);
    },
  );

  for (final brightness in Brightness.values) {
    testWidgets(
      'historical feedback preserves status and independent actions at large text in $brightness',
      (tester) async {
        const notice = ConnectionRejectionNotice(
          connection: ProviderConnections.claudePlan,
          eventId: 'synthetic-event',
          dismissed: false,
        );
        const keyNotice = ConnectionRejectionNotice(
          connection: ProviderConnections.openAiPlatform,
          eventId: 'synthetic-key-event',
          dismissed: true,
        );
        final snapshot = DashboardSnapshot.empty()
            .withReportingOutcomes([
              ConnectionReportingOutcome(
                connection: ProviderConnections.openAiPlatform,
                category: ReportingOutcomeCategory.authenticationRejected,
                source: ReportingOutcomeSource.live,
                credentialVersion: CredentialVersion({
                  'committedConnection': keyNotice.eventId,
                }),
              ),
              const ConnectionReportingOutcome(
                connection: ProviderConnections.cursorPlatform,
                category: ReportingOutcomeCategory.accessDenied,
                source: ReportingOutcomeSource.live,
              ),
            ])
            .withSyncIssue(
              DashboardSyncIssue.claudeAuthentication,
              rejection: (
                connection: notice.connection.storageKey,
                eventId: notice.eventId,
              ),
            );
        final before = dashboardProblems(snapshot);
        ProviderConnectionId? revealed;
        ConnectionRejectionNotice? dismissed;
        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData(brightness: brightness),
            home: Scaffold(
              body: MediaQuery(
                data: const MediaQueryData(textScaler: TextScaler.linear(2)),
                child: DashboardScreen(
                  snapshot: snapshot,
                  onRefresh: () async {},
                  rejectionNotices: const [notice, keyNotice],
                  onRevealConnection: (id) => revealed = id,
                  onDismissRejection: (event) => dismissed = event,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        const bodyLabel =
            'Anthropic · Claude plan: a saved connection was rejected. '
            'Open Providers to review this connection.';
        const closeLabel = 'Dismiss Anthropic · Claude plan rejection warning';
        final body = find.widgetWithText(TextButton, bodyLabel);
        final close = find.byTooltip(closeLabel);
        await tester.ensureVisible(body);
        await tester.pumpAndSettle();
        final bodySemantics = find.semantics.byLabel(bodyLabel);
        // IconButton exposes its accessible name through its internal Tooltip.
        final closeSemantics = find.semantics.byPredicate(
          (node) => node.getSemanticsData().tooltip == closeLabel,
        );
        expect(bodySemantics, findsOneWidget);
        expect(closeSemantics, findsOneWidget);
        final bodyNode = bodySemantics.evaluate().single;
        final closeNode = closeSemantics.evaluate().single;
        expect(
          bodyNode,
          isSemantics(
            label: bodyLabel,
            isButton: true,
            hasEnabledState: true,
            isEnabled: true,
            hasTapAction: true,
          ),
        );
        expect(
          closeNode,
          isSemantics(
            tooltip: closeLabel,
            isButton: true,
            hasEnabledState: true,
            isEnabled: true,
            hasTapAction: true,
          ),
        );
        expect(bodyNode.id, isNot(closeNode.id));
        tester.semantics.tap(bodySemantics);
        await tester.pump();
        expect(revealed, ProviderConnections.claudePlan);
        expect(dismissed, isNull);
        revealed = null;
        dismissed = null;
        tester.semantics.tap(closeSemantics);
        await tester.pump();
        expect(dismissed, same(notice));
        expect(revealed, isNull);
        revealed = null;
        dismissed = null;
        await tester.tap(body);
        expect(revealed, ProviderConnections.claudePlan);
        expect(dismissed, isNull);
        revealed = null;
        dismissed = null;
        await tester.ensureVisible(close);
        await tester.tap(close);
        expect(dismissed, same(notice));
        expect(revealed, isNull);
        expect(
          find.text(DashboardSyncIssue.claudeAuthentication.message),
          findsNothing,
        );
        expect(
          find.textContaining('OpenAI · Platform reporting: Key rejected'),
          findsNothing,
        );
        expect(
          find.textContaining('Cursor · Team Admin API: Access denied'),
          findsOneWidget,
        );
        expect(dashboardProblems(snapshot), before);
        expect(snapshot.overallStatus, ProviderStatus.ok);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'empty configured feedback names every failure and repairs the exact connection',
    (tester) async {
      const outcomes = [
        ConnectionReportingOutcome(
          connection: ProviderConnections.openAiPlatform,
          category: ReportingOutcomeCategory.authenticationRejected,
          source: ReportingOutcomeSource.live,
        ),
        ConnectionReportingOutcome(
          connection: ProviderConnections.cursorPlatform,
          category: ReportingOutcomeCategory.accessDenied,
          source: ReportingOutcomeSource.live,
        ),
      ];
      ProviderConnectionId? repaired;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: MediaQuery(
              data: const MediaQueryData(textScaler: TextScaler.linear(1.7)),
              child: DashboardScreen(
                snapshot: DashboardSnapshot.empty().withReportingOutcomes(
                  outcomes,
                ),
                onRefresh: () async {},
                onEditReportingKey: (id) => repaired = id,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Connect a provider'), findsNothing);
      for (final outcome in outcomes) {
        final text = find.textContaining(
          '${outcome.connectionLabel}: ${outcome.label}',
        );
        await tester.scrollUntilVisible(
          text,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        expect(text, findsOneWidget);
      }
      expect(find.text('Edit key'), findsNWidgets(2));
      await tester.ensureVisible(find.text('Edit key').at(1));
      await tester.tap(find.text('Edit key').at(1));
      expect(repaired, ProviderConnections.cursorPlatform);
      expect(tester.takeException(), isNull);
    },
  );

  test('shows a balance in full, grouped, to at most one decimal place', () {
    // The Dashboard does not compact: `62.5K` is what a glance shows
    // (`PHONE_DASHBOARD_DESIGN.md`, Balances).
    expect(
      const Quantity(value: '62479.294375', unit: 'credits').label,
      '62,479.3 credits',
    );
    expect(
      const Quantity(value: '500.0000000000', unit: 'credits').label,
      '500 credits',
    );
    expect(
      const Quantity(value: '12.50', unit: 'credits').label,
      '12.5 credits',
    );
    expect(formatQuantityValue('62479.294375'), '62,479.3');
    expect(formatQuantityValue('1000'), '1,000');
    expect(formatQuantityValue('320'), '320');
    expect(formatQuantityValue('0'), '0');
    expect(formatQuantityValue('12.50'), '12.5');
    expect(formatQuantityValue('12.5'), '12.5');
    expect(formatQuantityValue('100'), '100');
    // A balance that rounds away its own decimal loses it rather than
    // carrying a `.0`.
    expect(formatQuantityValue('0.04'), '0');
    expect(formatQuantityValue('999.96'), '1,000');
    // Text that is not a number keeps itself, and keeps it ungrouped.
    expect(formatQuantityValue('n/a.'), 'n/a.');
    expect(formatQuantityValue('unknown'), 'unknown');
    // A whole balance is separated, never reshaped: every digit of a value no
    // double could hold survives.
    expect(
      formatQuantityValue('123456789012345678901'),
      '123,456,789,012,345,678,901',
    );
  });

  test('a balance and a count are grouped by one rule', () {
    // The card above the Usage history reads a balance, the card below reads a
    // count; one screen, one way of writing a long number
    // (`PHONE_DASHBOARD_DESIGN.md`, Balances, grouping correction 2026-10-11).
    expect(formatCount(19213690951), '19,213,690,951');
    expect(formatCount(0), '0');
    expect(formatCount(7), '7');
    expect(formatCount(100), '100');
    expect(formatCount(1000), '1,000');
    expect(formatCount(999999), '999,999');
    expect(formatCount(1000000), '1,000,000');
    expect(formatCount(null), 'Unknown');
    // The sign is carried, not counted: grouping a negative once wrote a
    // separator straight after the minus.
    expect(formatCount(-1234), '-1,234');
    expect(formatCount(-123456), '-123,456');
    expect(formatQuantityValue('-1234.56'), '-1,234.6');
    // The two formatters agree on the same digits.
    expect(formatCount(62479), formatQuantityValue('62479'));
  });

  test('the app bar counts sections, not the problems inside them', () {
    final source = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );
    Map<String, dynamic> account(String provider, List<String> statuses) {
      return source.primaryAccount!.toJson()
        ..['accountId'] = '$provider-local'
        ..['provider'] = provider
        ..['status'] = 'ok'
        ..['allowances'] = [
          for (final (index, status) in statuses.indexed)
            {
              'id': '$provider-$index',
              'source': 'plan',
              'label': '$provider $index',
              'usedPercent': 50.0,
              'used': null,
              'limit': null,
              'remaining': null,
              'unlimited': false,
              'windowMinutes': null,
              'resetsAt': null,
              'status': status,
            },
        ]
        ..['buckets'] = <Object>[]
        ..['modelBreakdown'] = <Object>[];
    }

    final snapshot = DashboardSnapshot.fromJson(
      source.toJson()
        ..['accounts'] = [
          account('cursor', ['warning', 'rateLimited']),
          account('claude', ['ok']),
          account('codex', ['error']),
        ],
    );

    final problems = dashboardProblems(snapshot);

    // Three unhealthy cards live in two families, and a tap can only take the
    // reader to a family (PHONE_DASHBOARD_DESIGN.md).
    expect(problems.sections, 2);
    // The worst family, not the one that happened to arrive first: Codex is in
    // error while Cursor is only rate limited.
    expect(problems.first, 'openai');
    expect(problems.status, ProviderStatus.error);
  });

  testWidgets('shows allowances from every connected provider', (tester) async {
    final source = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );
    final openAi =
        source.primaryAccount!.toJson()
          ..['accountId'] = 'openai-local'
          ..['provider'] = 'openai'
          ..remove('connection')
          ..['allowances'] = <Object>[];
    final codex =
        source.primaryAccount!.toJson()
          ..['accountId'] = 'codex-local'
          ..['provider'] = 'codex'
          ..['allowances'] = [
            {
              'id': 'codex-purchased-credits',
              'source': 'purchased',
              'label': 'Purchased credits',
              'usedPercent': null,
              'used': null,
              'limit': null,
              'remaining': null,
              'unlimited': true,
              'windowMinutes': null,
              'resetsAt': null,
              'status': 'ok',
            },
          ]
          ..['buckets'] = <Object>[]
          ..['modelBreakdown'] = <Object>[];
    final dashboard = source.toJson()..['accounts'] = [openAi, codex];

    await tester.pumpWidget(
      MaterialApp(
        theme: wardPulseLightTheme,
        home: Scaffold(
          body: DashboardScreen(
            onRefresh: _noRefresh,
            snapshot: DashboardSnapshot.fromJson(dashboard),
          ),
        ),
      ),
    );

    expect(find.text('Codex'), findsOneWidget);
    expect(find.text('Codex · Purchased credits'), findsOneWidget);
    expect(find.text('Unlimited'), findsOneWidget);
    expect(find.text('Unknown'), findsNothing);
    // Healthy families say nothing at all.
    expect(find.byType(Badge), findsNothing);

    expect(find.text('OpenAI'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('OpenAI · Source 2 · Usage history'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('OpenAI · Source 2 · Usage history'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('OpenAI · Source 2 · Model usage'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('OpenAI · Source 2 · Model usage'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.text('Today'),
      -300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Today'), findsOneWidget);
  });

  testWidgets('shows Cursor Models and Other Models plan pools', (
    tester,
  ) async {
    final source = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );
    final cursor =
        source.primaryAccount!.toJson()
          ..['accountId'] = 'cursor-local'
          ..['provider'] = 'cursor'
          ..['allowances'] = [
            {
              'id': 'cursor-plan-models',
              'source': 'plan',
              'label': 'Cursor Models',
              'usedPercent': 47.0,
              'used': null,
              'limit': null,
              'remaining': null,
              'unlimited': false,
              'windowMinutes': null,
              'resetsAt': null,
              'status': 'ok',
            },
            {
              'id': 'cursor-plan-other',
              'source': 'plan',
              'label': 'Other Models',
              'usedPercent': 100.0,
              'used': null,
              'limit': null,
              'remaining': null,
              'unlimited': false,
              'windowMinutes': null,
              'resetsAt': null,
              'status': 'rateLimited',
            },
          ]
          ..['buckets'] = <Object>[]
          ..['modelBreakdown'] = <Object>[];
    final dashboard = source.toJson()..['accounts'] = [cursor];

    await tester.pumpWidget(
      MaterialApp(
        theme: wardPulseLightTheme,
        home: Scaffold(
          body: DashboardScreen(
            onRefresh: _noRefresh,
            snapshot: DashboardSnapshot.fromJson(dashboard),
          ),
        ),
      ),
    );

    expect(find.text('Cursor · Cursor Models'), findsOneWidget);
    expect(find.text('Cursor · Other Models'), findsOneWidget);
    expect(find.text('53% left'), findsOneWidget);
    expect(find.text('0% left'), findsOneWidget);
    for (final (label, color, value) in const [
      ('Cursor Models', Color(0xFF7E93B8), 0.53),
      ('Other Models', Color(0xFF67E8D4), 0.0),
    ]) {
      final progress = tester.widget<LinearProgressIndicator>(
        find.descendant(
          of: find.byWidgetPredicate(
            (widget) =>
                widget is AllowanceSummaryCard &&
                widget.allowance.label == label,
          ),
          matching: find.byType(LinearProgressIndicator),
        ),
      );
      expect(progress.color, color, reason: label);
      expect(progress.value, value, reason: label);
    }
    expect(find.byIcon(Icons.speed), findsOneWidget);
    // A card marks a deviation, never health, and the header says how many
    // deviate below it (PHONE_DASHBOARD_DESIGN.md).
    expect(_pillsInCardOf(find.text('Cursor · Cursor Models')), findsNothing);
    expect(_pillsInCardOf(find.text('Cursor · Other Models')), findsOneWidget);
    expect(find.widgetWithText(Badge, '1'), findsOneWidget);
  });

  testWidgets('Cursor pool colors follow provider, source and stable ID', (
    tester,
  ) async {
    final source = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );
    final ownPool = {
      'id': 'cursor-plan-models',
      'source': 'plan',
      'label': 'Renamed pool',
      'usedPercent': 25.0,
      'used': null,
      'limit': null,
      'remaining': null,
      'unlimited': false,
      'windowMinutes': null,
      'resetsAt': null,
      'status': 'warning',
    };
    final cursor =
        source.primaryAccount!.toJson()
          ..['accountId'] = 'cursor-local'
          ..['provider'] = 'cursor'
          ..['allowances'] = [
            {...ownPool, 'id': 'cursor-plan-unknown', 'label': 'Cursor Models'},
            {...ownPool, 'source': 'purchased', 'label': 'Purchased credits'},
            ownPool,
          ]
          ..['buckets'] = <Object>[]
          ..['modelBreakdown'] = <Object>[];
    final nonCursor = {
      ...cursor,
      'accountId': 'codex-local',
      'provider': 'codex',
      'allowances': [
        {...ownPool, 'label': 'Non-Cursor pool'},
      ],
    };
    final dashboard = source.toJson()..['accounts'] = [cursor, nonCursor];

    await tester.pumpWidget(
      MaterialApp(
        theme: wardPulseLightTheme,
        home: Scaffold(
          body: DashboardScreen(
            onRefresh: _noRefresh,
            snapshot: DashboardSnapshot.fromJson(dashboard),
          ),
        ),
      ),
    );

    for (final (label, color, value) in const [
      ('Cursor Models', Color(0xFF67E8D4), 0.75),
      ('Purchased credits', Color(0xFF67E8D4), 0.25),
      ('Renamed pool', Color(0xFF7E93B8), 0.75),
      ('Non-Cursor pool', Color(0xFF65D78A), 0.75),
    ]) {
      final progress = tester.widget<LinearProgressIndicator>(
        find.descendant(
          of: find.byWidgetPredicate(
            (widget) =>
                widget is AllowanceSummaryCard &&
                widget.allowance.label == label,
          ),
          matching: find.byType(LinearProgressIndicator),
        ),
      );
      expect(progress.color, color, reason: label);
      expect(progress.value, value, reason: label);
    }
  });

  testWidgets('Fable accent follows exact provider, Plan source and identity', (
    tester,
  ) async {
    final source = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );
    for (final (provider, allowanceSource, id, used, color) in const [
      ('claude', 'plan', 'claude-seven-day-fable', 25.0, Color(0xFFFF603D)),
      ('claude', 'plan', 'claude-seven-day-fable', 100.0, Color(0xFFFF603D)),
      ('claude', 'plan', 'claude-seven-day-fable', null, Color(0xFFFF603D)),
      ('claude', 'plan', 'claude-seven-day', 25.0, Color(0xFFE8915A)),
      (
        'claude',
        'plan',
        'claude-seven-day-fable-other',
        25.0,
        Color(0xFFE8915A),
      ),
      (
        'claude',
        'purchased',
        'claude-seven-day-fable',
        25.0,
        Color(0xFFE8915A),
      ),
      ('codex', 'plan', 'claude-seven-day-fable', 25.0, Color(0xFF65D78A)),
    ]) {
      final account =
          source.primaryAccount!.toJson()
            ..['accountId'] = '$provider-local'
            ..['provider'] = provider
            ..['allowances'] = [
              {
                'id': id,
                'source': allowanceSource,
                'label': 'Fable weekly',
                'usedPercent': used,
                'used': null,
                'limit': null,
                'remaining': null,
                'windowMinutes': 10080,
                'resetsAt': null,
                'status':
                    used == null
                        ? 'unknown'
                        : used >= 100
                        ? 'rateLimited'
                        : 'ok',
              },
            ]
            ..['buckets'] = <Object>[]
            ..['modelBreakdown'] = <Object>[];
      await tester.pumpWidget(
        MaterialApp(
          theme: wardPulseLightTheme,
          home: Scaffold(
            body: DashboardScreen(
              onRefresh: _noRefresh,
              snapshot: DashboardSnapshot.fromJson({
                ...source.toJson(),
                'accounts': [account],
              }),
            ),
          ),
        ),
      );
      final card = find.byType(AllowanceSummaryCard);
      final progress = find.descendant(
        of: card,
        matching: find.byType(LinearProgressIndicator),
      );
      if (used == null) {
        expect(progress, findsNothing);
        expect(find.text('Unknown left'), findsOneWidget);
        expect(
          find.descendant(of: card, matching: find.byType(StatusPill)),
          findsOneWidget,
        );
      } else {
        final bar = tester.widget<LinearProgressIndicator>(progress);
        expect(bar.color, color, reason: '$provider/$allowanceSource/$id');
        expect(
          bar.value,
          allowanceSource == 'plan' ? (100 - used) / 100 : used / 100,
        );
      }
    }
  });

  testWidgets(
    'Claude Extra usage shows independent monthly Credits and reported percent',
    (tester) async {
      final base = DashboardSnapshot.fromJsonString(
        File(
          '../../fixtures/snapshots/dashboard_today.json',
        ).readAsStringSync(),
      );
      for (final (used, cap, percent, legacy)
          in <(String?, String?, double?, bool)>[
            ('1250.25', '5000', 25, false),
            ('0', '5000', 0, false),
            ('1250.25', null, 25, false),
            ('1250.25', '0', null, false),
            (null, '5000', 25, false),
            ('1250.25', '5000', null, false),
            (null, null, null, false),
            ('1250.25', '5000', 25, true),
          ]) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: DashboardScreen(
                onRefresh: _noRefresh,
                snapshot: DashboardSnapshot.fromJson({
                  ...base.toJson(),
                  'accounts': [
                    {
                      ...base.primaryAccount!.toJson(),
                      'provider': 'claude',
                      'connection':
                          legacy ? 'historical.claude' : 'anthropic.plan',
                      'allowances': [
                        {
                          'id': 'claude-extra-usage',
                          'source': 'purchased',
                          'label': 'Extra usage',
                          'used':
                              used == null
                                  ? null
                                  : {'value': used, 'unit': 'credits'},
                          'limit':
                              cap == null
                                  ? null
                                  : {'value': cap, 'unit': 'credits'},
                          'remaining': {'value': '9999', 'unit': 'credits'},
                          'usedPercent': percent,
                          'status': percent == null ? 'unknown' : 'ok',
                        },
                      ],
                      'buckets': [
                        if (legacy)
                          {
                            'startAt': '2026-10-12T00:00:00Z',
                            'endAt': '2026-10-13T00:00:00Z',
                            'requests': 7,
                          },
                      ],
                      'modelBreakdown': <Object>[],
                    },
                  ],
                }),
              ),
            ),
          ),
        );
        final card = find.widgetWithText(
          AllowanceSummaryCard,
          legacy ? 'Claude · Extra usage' : 'Claude plan · Extra usage',
        );
        Finder text(String value) =>
            find.descendant(of: card, matching: find.text(value));
        expect(
          text(
            used == null
                ? 'Monthly usage unavailable'
                : '${formatQuantityValue(used)} credits used this month',
          ),
          findsOneWidget,
        );
        expect(
          text(
            'Monthly cap: ${cap == null ? 'Unavailable' : '${formatQuantityValue(cap)} credits'}',
          ),
          findsOneWidget,
        );
        final bar = find.descendant(
          of: card,
          matching: find.byType(LinearProgressIndicator),
        );
        if (percent == null) {
          expect(bar, findsNothing);
          expect(
            find.descendant(of: card, matching: find.textContaining('% used')),
            findsNothing,
          );
        } else {
          expect(text('${percent.toInt()}% used'), findsOneWidget);
          expect(
            tester.widget<LinearProgressIndicator>(bar).value,
            percent / 100,
          );
        }
        if (legacy) {
          expect(find.text('Claude plan · Extra usage'), findsNothing);
          expect(find.text('historical.claude'), findsNothing);
          final chart = tester.widget<UsageHistoryChart>(
            find.byType(UsageHistoryChart),
          );
          expect(chart.buckets.single.requests, 7);
        }
        expect(text('Available balance'), findsNothing);
        expect(text('9,999 credits'), findsNothing);
        expect(text('Unlimited'), findsNothing);
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets(
    'Claude missing monthly data stays honest alongside another purchased source',
    (tester) async {
      final base = DashboardSnapshot.fromJsonString(
        File(
          '../../fixtures/snapshots/dashboard_today.json',
        ).readAsStringSync(),
      );
      for (final siblingSource in [null, 'plan', 'purchased']) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: DashboardScreen(
                onRefresh: _noRefresh,
                snapshot: DashboardSnapshot.fromJson({
                  ...base.toJson(),
                  'accounts': [
                    {
                      ...base.primaryAccount!.toJson(),
                      'provider': 'claude',
                      'connection': 'anthropic.plan',
                      'allowances': <Object>[],
                      'credits': <Object>[],
                      'buckets': <Object>[],
                      'modelBreakdown': <Object>[],
                    },
                    if (siblingSource != null)
                      {
                        ...base.primaryAccount!.toJson(),
                        'provider': 'codex',
                        'connection': 'openai.plan',
                        'allowances': [
                          {
                            'id':
                                siblingSource == 'purchased'
                                    ? 'codex-purchased-credits'
                                    : 'codex-primary',
                            'label': 'Sibling balance',
                            'source': siblingSource,
                            'usedPercent': 20,
                            'remaining':
                                siblingSource == 'purchased'
                                    ? {'value': '320', 'unit': 'credits'}
                                    : null,
                            'status': 'ok',
                          },
                        ],
                        'buckets': <Object>[],
                        'modelBreakdown': <Object>[],
                      },
                  ],
                }),
              ),
            ),
          ),
        );
        expect(
          find.text('Claude plan · Extra usage: monthly data unavailable.'),
          findsOneWidget,
        );
        expect(
          find.textContaining('This account has no purchased credits'),
          findsNothing,
        );
        if (siblingSource == 'plan') {
          expect(
            find.text('Codex plan · Purchased balance unavailable.'),
            findsOneWidget,
          );
        }
        if (siblingSource == 'purchased') {
          expect(find.text('320 credits'), findsOneWidget);
          expect(find.text('Available balance'), findsOneWidget);
        }
      }
    },
  );

  testWidgets('keeps legacy OpenAI expenses inside its source', (tester) async {
    final source = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );
    final openAi =
        (source.toJson()['accounts'] as List).first as Map<String, dynamic>;
    openAi['provider'] = 'openai';
    openAi.remove('connection');
    final dashboard = source.toJson()..['accounts'] = [openAi];

    await tester.pumpWidget(
      MaterialApp(
        theme: wardPulseLightTheme,
        home: Scaffold(
          body: DashboardScreen(
            onRefresh: _noRefresh,
            snapshot: DashboardSnapshot.fromJson(dashboard),
          ),
        ),
      ),
    );

    await tester.scrollUntilVisible(
      find.text('Today'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Platform spend'), findsNothing);
    expect(find.text('OpenAI · Expenses'), findsOneWidget);
    expect(find.text('Today'), findsOneWidget);
  });

  testWidgets('hides plan Unknowns for OpenAI-only and offers Providers help', (
    tester,
  ) async {
    final source = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );
    final openAi =
        source.primaryAccount!.toJson()
          ..['provider'] = 'openai'
          ..remove('connection')
          ..['allowances'] = <Object>[];
    final dashboard = source.toJson()..['accounts'] = [openAi];
    var openedProviders = false;

    await tester.pumpWidget(
      MaterialApp(
        theme: wardPulseLightTheme,
        home: Scaffold(
          body: DashboardScreen(
            onRefresh: _noRefresh,
            snapshot: DashboardSnapshot.fromJson(dashboard),
            onOpenProviders: () => openedProviders = true,
          ),
        ),
      ),
    );

    final planUsage = find.text('Plan usage');
    await tester.scrollUntilVisible(
      planUsage,
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(planUsage, findsOneWidget);
    expect(find.text('Unknown'), findsNothing);

    final help = find.descendant(
      of: find.ancestor(of: planUsage, matching: find.byType(ListTile)),
      matching: find.byTooltip('Why is this hidden?'),
    );
    await tester.ensureVisible(help);
    await tester.pumpAndSettle();
    expect(help.hitTestable(), findsOneWidget);
    await tester.tap(help);
    await tester.pumpAndSettle();
    expect(
      find.text(
        'Connect a Codex plan on the Providers tab to see plan limits.',
      ),
      findsOneWidget,
    );
    await tester.tap(find.text('Open Providers'));
    await tester.pumpAndSettle();
    expect(openedProviders, isTrue);

    await tester.scrollUntilVisible(
      find.text('Today'),
      -300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Today'), findsOneWidget);
  });

  testWidgets('hides spend Unknowns for Codex-only and offers Settings help', (
    tester,
  ) async {
    final source = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );
    final codex =
        source.primaryAccount!.toJson()
          ..['provider'] = 'codex'
          ..['allowances'] = [
            {
              'id': 'codex-weekly',
              'source': 'plan',
              'label': 'Weekly plan',
              'usedPercent': 40,
              'used': null,
              'limit': null,
              'remaining': null,
              'unlimited': false,
              'windowMinutes': 10080,
              'resetsAt': '2026-07-29T07:14:22Z',
              'status': 'ok',
            },
          ]
          ..['modelBreakdown'] = <Object>[];
    final dashboard = source.toJson()..['accounts'] = [codex];

    await tester.pumpWidget(
      MaterialApp(
        theme: wardPulseLightTheme,
        home: Scaffold(
          body: DashboardScreen(
            onRefresh: _noRefresh,
            snapshot: DashboardSnapshot.fromJson(dashboard),
          ),
        ),
      ),
    );

    expect(find.text('Codex'), findsOneWidget);
    expect(find.text('Codex · Weekly plan'), findsOneWidget);
    expect(find.text('60% left'), findsOneWidget);
    expect(find.textContaining('Model usage'), findsNothing);
    expect(find.text('Unknown'), findsNothing);

    await tester.scrollUntilVisible(
      find.text('Spend'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Spend'), findsOneWidget);
  });

  testWidgets('groups plan cards under each provider without summing', (
    tester,
  ) async {
    final source = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );
    Map<String, dynamic> planAccount(String provider, int usedPercent) {
      return source.primaryAccount!.toJson()
        ..['accountId'] = '$provider-local'
        ..['provider'] = provider
        ..['allowances'] = [
          {
            'id': '$provider-weekly',
            'source': 'plan',
            'label': 'Weekly plan',
            'usedPercent': usedPercent,
            'used': null,
            'limit': null,
            'remaining': null,
            'unlimited': false,
            'windowMinutes': 10080,
            'resetsAt': null,
            'status': 'ok',
          },
        ]
        ..['buckets'] = <Object>[]
        ..['modelBreakdown'] = <Object>[];
    }

    final dashboard =
        source.toJson()
          ..['accounts'] = [
            planAccount('codex', 40),
            planAccount('claude', 70),
          ];

    await tester.pumpWidget(
      MaterialApp(
        theme: wardPulseLightTheme,
        home: Scaffold(
          body: DashboardScreen(
            onRefresh: _noRefresh,
            snapshot: DashboardSnapshot.fromJson(dashboard),
          ),
        ),
      ),
    );

    expect(find.text('Codex'), findsOneWidget);
    expect(find.text('Claude'), findsOneWidget);
    expect(find.text('Codex · Weekly plan'), findsOneWidget);
    expect(find.text('Claude · Weekly plan'), findsOneWidget);
    for (final (title, balance) in const [
      ('Codex · Weekly plan', '60% left'),
      ('Claude · Weekly plan', '30% left'),
    ]) {
      expect(
        find.descendant(
          of: find.widgetWithText(AllowanceSummaryCard, title),
          matching: find.text(balance),
        ),
        findsOneWidget,
      );
    }
  });

  testWidgets('nests usage history under the owning provider plaque', (
    tester,
  ) async {
    final source = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );
    final claude =
        source.primaryAccount!.toJson()
          ..['accountId'] = 'claude-local'
          ..['provider'] = 'claude'
          ..['allowances'] = [
            {
              'id': 'claude-five-hour',
              'source': 'plan',
              'label': '5-hour session',
              'usedPercent': 0,
              'used': null,
              'limit': null,
              'remaining': null,
              'unlimited': false,
              'windowMinutes': 300,
              'resetsAt': null,
              'status': 'ok',
            },
          ]
          ..['buckets'] = <Object>[]
          ..['modelBreakdown'] = <Object>[];
    final codex =
        source.primaryAccount!.toJson()
          ..['accountId'] = 'codex-local'
          ..['provider'] = 'codex'
          ..['allowances'] = <Object>[]
          ..['modelBreakdown'] = <Object>[];
    // Keep fixture buckets on Codex only.
    final dashboard = source.toJson()..['accounts'] = [claude, codex];

    await tester.pumpWidget(
      MaterialApp(
        theme: wardPulseLightTheme,
        home: Scaffold(
          body: DashboardScreen(
            onRefresh: _noRefresh,
            snapshot: DashboardSnapshot.fromJson(dashboard),
          ),
        ),
      ),
    );

    expect(find.text('Claude'), findsOneWidget);
    expect(find.text('Codex'), findsOneWidget);
    expect(find.text('Codex · Usage history'), findsOneWidget);
    expect(find.text('Usage history'), findsNothing);
    expect(find.text('Claude · Usage history'), findsNothing);

    final claudeHeader = tester.getTopLeft(find.text('Claude'));
    final codexHeader = tester.getTopLeft(find.text('Codex'));
    final historyTitle = tester.getTopLeft(find.text('Codex · Usage history'));
    expect(claudeHeader.dy, lessThan(codexHeader.dy));
    expect(codexHeader.dy, lessThan(historyTitle.dy));
  });

  testWidgets('keeps Cursor plan and platform under one provider plaque', (
    tester,
  ) async {
    final source = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );
    final plan =
        source.primaryAccount!.toJson()
          ..['accountId'] = 'cursor-plan'
          ..['connection'] = ProviderConnections.cursorPlan.storageKey
          ..['provider'] = 'cursor'
          ..['status'] = 'ok'
          ..['allowances'] = [
            {
              'id': 'cursor-plan-models',
              'source': 'plan',
              'label': 'Cursor Models',
              'usedPercent': 47,
              'used': null,
              'limit': null,
              'remaining': null,
              'unlimited': false,
              'windowMinutes': null,
              'resetsAt': null,
              'status': 'ok',
            },
          ]
          ..['buckets'] = <Object>[]
          ..['modelBreakdown'] = <Object>[];
    final platform =
        source.primaryAccount!.toJson()
          ..['accountId'] = 'cursor-platform'
          ..['connection'] = ProviderConnections.cursorPlatform.storageKey
          ..['provider'] = 'cursor'
          ..['status'] = 'warning'
          ..['allowances'] = <Object>[]
          ..['modelBreakdown'] = <Object>[];
    final dashboard = source.toJson()..['accounts'] = [plan, platform];

    await tester.pumpWidget(
      MaterialApp(
        theme: wardPulseLightTheme,
        home: Scaffold(
          body: DashboardScreen(
            onRefresh: _noRefresh,
            snapshot: DashboardSnapshot.fromJson(dashboard),
          ),
        ),
      ),
    );

    expect(find.text('Cursor'), findsOneWidget);
    expect(find.text('Cursor plan · Cursor Models'), findsOneWidget);
    expect(
      find.text('Cursor · Team Admin API · Usage history'),
      findsOneWidget,
    );
    expect(find.widgetWithText(Badge, '1'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('source-expenses.cursor-platform')),
        matching: find.byTooltip('Warning'),
      ),
      findsOneWidget,
    );

    final cursorHeader = tester.getTopLeft(find.text('Cursor'));
    final historyTitle = tester.getTopLeft(
      find.text('Cursor · Team Admin API · Usage history'),
    );
    expect(cursorHeader.dy, lessThan(historyTitle.dy));
  });

  testWidgets('explains missing purchased usage when enabled', (tester) async {
    final source = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );
    final codex =
        source.primaryAccount!.toJson()
          ..['provider'] = 'codex'
          ..['allowances'] = [
            {
              'id': 'codex-weekly',
              'source': 'plan',
              'label': 'Weekly plan',
              'usedPercent': 100,
              'used': null,
              'limit': null,
              'remaining': null,
              'unlimited': false,
              'windowMinutes': 10080,
              'resetsAt': '2026-07-29T07:14:22Z',
              'status': 'rate_limited',
            },
          ];
    final dashboard = source.toJson()..['accounts'] = [codex];

    await tester.pumpWidget(
      MaterialApp(
        theme: wardPulseLightTheme,
        home: Scaffold(
          body: DashboardScreen(
            onRefresh: _noRefresh,
            snapshot: DashboardSnapshot.fromJson(dashboard),
          ),
        ),
      ),
    );

    expect(find.text('Codex'), findsOneWidget);
    expect(find.text('Codex · Weekly plan'), findsOneWidget);
    expect(
      find.text(
        'Purchased usage: none reported. This account has no purchased credits right now.',
      ),
      findsOneWidget,
    );
  });

  group('the declared card order', () {
    final source = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );

    Map<String, dynamic> account(
      String provider, {
      String status = 'ok',
      int spent = 0,
      String currency = 'USD',
    }) {
      return source.primaryAccount!.toJson()
        ..['accountId'] = '$provider-local'
        ..['provider'] = provider
        ..['status'] = status
        ..['allowances'] = [
          {
            'id': switch (provider) {
              'codex' => 'codex-primary',
              'claude' => 'claude-seven-day',
              _ => '$provider-plan',
            },
            'source': 'plan',
            'label': '$provider plan',
            'usedPercent': 50.0,
            'used': null,
            'limit': null,
            'remaining': null,
            'unlimited': false,
            'windowMinutes': null,
            'resetsAt': null,
            'status': status,
          },
        ]
        ..['buckets'] = <Object>[]
        ..['modelBreakdown'] = <Object>[]
        ..['month'] = {
          'period': 'month',
          'spent': {'minorUnits': spent, 'currency': currency},
          'limit': null,
          'remaining': null,
          'usedPercent': null,
          'projectedTotal': null,
          'status': status,
        };
    }

    DashboardSnapshot snapshotOf(List<Map<String, dynamic>> accounts) {
      return DashboardSnapshot.fromJson(
        source.toJson()..['accounts'] = accounts,
      );
    }

    /// Provider plaques top to bottom.
    List<String> renderedOrder(WidgetTester tester) {
      final headers =
          [
              'OpenAI',
              'Anthropic',
              'Cursor',
            ].where((label) => find.text(label).evaluate().isNotEmpty).toList()
            ..sort(
              (left, right) => tester
                  .getTopLeft(find.text(left))
                  .dy
                  .compareTo(tester.getTopLeft(find.text(right)).dy),
            );
      return headers;
    }

    Future<void> show(
      WidgetTester tester,
      DashboardSnapshot snapshot, {
      FrozenOrder? order,
      Map<String, Set<String>> configuredBudgetPeriods = const {},
    }) async {
      await tester.pumpWidget(
        MaterialApp(
          theme: wardPulseLightTheme,
          home: Scaffold(
            body: DashboardScreen(
              snapshot: snapshot,
              order: order,
              configuredBudgetPeriods: configuredBudgetPeriods,
              onRefresh: _noRefresh,
            ),
          ),
        ),
      );
    }

    testWidgets(
      'a Plan source without windows shows its own unavailable state',
      (tester) async {
        final emptyPlan =
            account('codex')
              ..['connection'] = ProviderConnections.codexPlan.storageKey
              ..['allowances'] = <Object>[];
        final sibling = account('cursor')
          ..['connection'] = ProviderConnections.cursorPlan.storageKey;
        await show(tester, snapshotOf([emptyPlan, sibling]));
        expect(
          find.text('Codex plan · Plan usage unavailable.'),
          findsOneWidget,
        );
        expect(
          find.text('Codex plan · Purchased balance unavailable.'),
          findsOneWidget,
        );
        expect(find.text('Cursor plan · cursor plan'), findsOneWidget);
        expect(find.byType(EmptyAllowanceCard), findsNothing);
      },
    );

    testWidgets('an unresolved empty Codex record retains its legacy hint', (
      tester,
    ) async {
      final legacy =
          account('codex')
            ..['connection'] = ProviderConnections.openAiPlatform.storageKey
            ..['allowances'] = <Object>[]
            ..['credits'] = <Object>[];
      await show(tester, snapshotOf([legacy]));
      expect(
        find.text(
          'No purchased credits were reported for the connected account.',
        ),
        findsOneWidget,
      );
      expect(find.text('Plan usage'), findsNothing);
      expect(find.text('Codex plan · Plan usage unavailable.'), findsNothing);
      expect(find.byType(UsageHistoryChart), findsNothing);
    });

    testWidgets('formats singular, plural and unknown model request counts', (
      tester,
    ) async {
      final data =
          account('cursor')
            ..['allowances'] = <Object>[]
            ..['modelBreakdown'] = [
              {'model': 'model-single', 'requests': 1},
              {'model': 'model-zero', 'requests': 0},
              {'model': 'model-multiple', 'requests': 1234},
              {'model': 'model-unknown', 'requests': null},
            ];

      await show(tester, snapshotOf([data]));

      expect(find.text('1 request'), findsOneWidget);
      expect(find.text('1 requests'), findsNothing);
      expect(find.text('0 requests'), findsOneWidget);
      expect(find.text('1,234 requests'), findsOneWidget);
      expect(find.text('Unknown requests'), findsOneWidget);
    });

    testWidgets('families retain separate connection histories and models', (
      tester,
    ) async {
      const cases = <(ProviderConnectionId, String, String)>[
        (ProviderConnections.codexPlan, 'codex', 'Codex plan'),
        (
          ProviderConnections.openAiPlatform,
          'openai',
          'OpenAI · Platform reporting',
        ),
        (ProviderConnections.claudePlan, 'claude', 'Claude plan'),
        (
          ProviderConnections.anthropicPlatform,
          'claude',
          'Anthropic · Organization reporting',
        ),
        (ProviderConnections.cursorPlan, 'cursor', 'Cursor plan'),
        (
          ProviderConnections.cursorPlatform,
          'cursor',
          'Cursor · Team Admin API',
        ),
      ];
      final accounts = [
        for (final (index, (connection, provider, _)) in cases.indexed)
          account(provider)
            ..['accountId'] = 'source-$index'
            ..['connection'] = connection.storageKey
            ..['allowances'] = <Object>[]
            ..['buckets'] = [
              {
                'startAt': '2026-10-${10 + index}T00:00:00Z',
                'endAt': '2026-10-${11 + index}T00:00:00Z',
                'requests': 11 + index,
              },
            ]
            ..['modelBreakdown'] = [
              {'model': 'model-$index', 'requests': 101 + index},
            ],
      ];
      await show(tester, snapshotOf(accounts.reversed.toList()));

      for (final family in cases.map((entry) => entry.$1.provider).toSet()) {
        expect(find.text(providerFamilyLabel(family)), findsOneWidget);
      }
      expect(find.byType(Badge), findsNothing);
      final charts = tester.widgetList<UsageHistoryChart>(
        find.byType(UsageHistoryChart),
      );
      expect(charts, hasLength(4));
      // No cross-source buckets, even when both accounts have the same kind.
      expect(charts.map((chart) => chart.buckets.single.requests), [
        14, // Anthropic Platform
        16, // Cursor Platform
        11, // Codex Plan
        12, // OpenAI Platform
      ]);
      for (final (index, (connection, _, title)) in cases.indexed) {
        final declaration =
            shippedBudgetDeclarations.forSource(connection.storageKey)!;
        final caption = find.text(title);
        final chartFinder = find.widgetWithText(
          UsageHistoryChart,
          '$title · Usage history',
        );
        final modelTitle = find.text('$title · Model usage');
        final model = find.text('model-$index');
        final history = find.text('${11 + index} requests');
        expect(caption, findsOneWidget);
        if (declaration.supportsUsageHistory) {
          expect(
            tester
                .widget<UsageHistoryChart>(chartFinder)
                .buckets
                .single
                .requests,
            11 + index,
          );
          expect(
            tester.getTopLeft(caption).dy,
            lessThan(tester.getTopLeft(chartFinder).dy),
          );
        } else {
          expect(chartFinder, findsNothing);
        }
        expect(
          history,
          declaration.supportsRequests ? findsOneWidget : findsNothing,
        );
        if (!declaration.supportsModelBreakdown) {
          expect(model, findsNothing);
          expect(modelTitle, findsNothing);
          continue;
        }
        expect(model, findsOneWidget);
        expect(modelTitle, findsOneWidget);
        final panel = find.ancestor(of: model, matching: find.byType(Card));
        expect(
          find.descendant(of: panel, matching: find.textContaining('model-')),
          findsOneWidget,
        );
        expect(
          tester.getTopLeft(chartFinder).dy,
          lessThan(tester.getTopLeft(modelTitle).dy),
        );
        expect(
          tester.getTopLeft(modelTitle).dy,
          lessThan(tester.getTopLeft(model).dy),
        );
        expect(find.text('source-$index'), findsNothing);
      }
    });

    testWidgets(
      'reporting expenses align per source and stay separate from Plan balances',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);
        const sources = [
          (
            ProviderConnections.openAiPlatform,
            'openai',
            ProviderConnections.codexPlan,
            'codex',
          ),
          (
            ProviderConnections.anthropicPlatform,
            'claude',
            ProviderConnections.claudePlan,
            'claude',
          ),
          (
            ProviderConnections.cursorPlatform,
            'cursor',
            ProviderConnections.cursorPlan,
            'cursor',
          ),
        ];
        final asOf = DateTime.utc(2026, 10, 13, 11, 12);
        const amounts = {
          'today': 'USD 12.34',
          'week': 'USD 0.00',
          'month': 'No spend reported',
        };
        for (final (connection, provider, planConnection, planProvider)
            in sources) {
          final stale = connection == ProviderConnections.anthropicPlatform;
          // Anthropic declares Week and Month over completed UTC days only.
          final todayDeclared =
              connection != ProviderConnections.anthropicPlatform;
          final declared = [if (todayDeclared) 'today', 'week', 'month'];
          final reporting =
              account(provider, status: stale ? 'stale' : 'ok')
                ..['accountId'] = 'reporting-source'
                ..['connection'] = connection.storageKey
                ..['allowances'] = <Object>[]
                ..['lastSuccessfulSyncAt'] = asOf.toIso8601String()
                // Only a completed-days declaration shows the coverage end.
                ..['budgetCoverageEndExclusive'] = '2026-10-13T00:00:00Z'
                ..['buckets'] = [
                  {
                    'startAt': '2026-10-12T00:00:00Z',
                    'endAt': '2026-10-13T00:00:00Z',
                    'cost': {'minorUnits': 999, 'currency': 'USD'},
                  },
                ];
          for (final (period, spent, cap) in <(String, int?, int?)>[
            ('today', 1234, null),
            (
              'week',
              0,
              connection == ProviderConnections.cursorPlatform ? null : 10000,
            ),
            ('month', null, 50000),
          ]) {
            reporting[period] = {
              ...BudgetState.unknownPeriod(period).toJson(),
              'spent':
                  spent == null
                      ? null
                      : {'minorUnits': spent, 'currency': 'USD'},
              'limit':
                  cap == null ? null : {'minorUnits': cap, 'currency': 'USD'},
              'remaining':
                  spent != null && cap != null
                      ? {'minorUnits': cap - spent, 'currency': 'USD'}
                      : null,
              'usedPercent':
                  spent != null && cap != null ? spent / cap * 100 : null,
              'status': spent != null && cap != null ? 'ok' : 'unknown',
            };
          }
          final plan =
              account(planProvider)
                ..['accountId'] = 'plan-source'
                ..['connection'] = planConnection.storageKey
                ..['allowances'] = [
                  {
                    'id': switch (planProvider) {
                      'codex' => 'codex-primary',
                      'claude' => 'claude-seven-day',
                      _ => 'cursor-plan',
                    },
                    'source': 'plan',
                    'label': 'Included window',
                    'usedPercent': 40.0,
                    'resetsAt': '2026-10-14T00:00:00Z',
                    'status': 'ok',
                  },
                  if (planProvider != 'claude')
                    {
                      'id':
                          planProvider == 'codex'
                              ? 'codex-purchased-credits'
                              : 'cursor-on-demand',
                      'source': 'purchased',
                      'label': 'Prepaid balance',
                      'remaining': {'value': '320', 'unit': 'credits'},
                      'status': 'ok',
                    },
                  if (planProvider == 'claude')
                    {
                      'id': 'claude-extra-usage',
                      'source': 'purchased',
                      'label': 'Extra usage',
                      'used': {'value': '12.5', 'unit': 'credits'},
                      'limit': {'value': '50', 'unit': 'credits'},
                      'usedPercent': 25.0,
                      'status': 'ok',
                    },
                ];
          final snapshot = DashboardSnapshot.fromJson({
            ...snapshotOf([reporting, plan]).toJson(),
            'generatedAt': '2026-10-13T13:00:00Z',
          });
          for (final width in [360.0, 1200.0]) {
            tester.view.physicalSize = Size(width, 900);
            await show(tester, snapshot);
            await tester.pump();
            final block = find.byKey(
              const ValueKey('source-expenses.reporting-source'),
            );
            Finder period(String name) => find.descendant(
              of: block,
              matching: find.byKey(ValueKey('source-expense.$name')),
            );
            Finder inPeriod(String name, String text) =>
                find.descendant(of: period(name), matching: find.text(text));
            expect(block, findsOneWidget);
            expect(
              find.byKey(const ValueKey('source-expenses.plan-source')),
              findsNothing,
            );
            expect(find.text('Platform spend'), findsNothing);
            expect(
              find.text('Today'),
              todayDeclared ? findsOneWidget : findsNothing,
            );
            for (final label in ['Week', 'Month']) {
              expect(find.text(label), findsOneWidget);
            }
            if (todayDeclared) {
              expect(inPeriod('today', 'USD 12.34'), findsOneWidget);
              expect(inPeriod('today', 'Local cap: Not set'), findsOneWidget);
            } else {
              expect(period('today'), findsNothing);
              expect(find.text('USD 12.34'), findsNothing);
            }
            expect(inPeriod('week', 'USD 0.00'), findsOneWidget);
            expect(
              inPeriod(
                'week',
                connection == ProviderConnections.cursorPlatform
                    ? 'Local cap: Not set'
                    : 'Local cap: USD 100.00',
              ),
              findsOneWidget,
            );
            expect(inPeriod('month', 'No spend reported'), findsOneWidget);
            expect(inPeriod('month', 'Local cap: USD 500.00'), findsOneWidget);
            expect(
              tester
                  .widgetList<UsageHistoryChart>(find.byType(UsageHistoryChart))
                  .singleWhere((chart) => chart.showCost)
                  .buckets
                  .single
                  .cost
                  ?.minorUnits,
              999,
            );
            expect(
              find.descendant(
                of: block,
                matching: find.byType(LinearProgressIndicator),
              ),
              findsNothing,
            );
            expect(
              find.descendant(of: block, matching: find.byType(StatusPill)),
              stale ? findsOneWidget : findsNothing,
            );
            expect(find.byType(Badge), stale ? findsOneWidget : findsNothing);
            expect(
              find.descendant(
                of: block,
                matching: find.byTooltip(formatUtc(asOf)),
              ),
              findsOneWidget,
            );
            expect(
              find.descendant(
                of: block,
                matching: find.text('As of ${formatLocal(asOf)}'),
              ),
              findsOneWidget,
            );
            expect(
              find.descendant(
                of: block,
                matching: find.text('Through 2026-10-12 UTC'),
              ),
              todayDeclared ? findsNothing : findsOneWidget,
            );
            expect(find.text('60% left'), findsOneWidget);
            if (planProvider == 'claude') {
              expect(find.text('12.5 credits used this month'), findsOneWidget);
              expect(find.text('Monthly cap: 50 credits'), findsOneWidget);
            } else {
              expect(find.text('320 credits'), findsOneWidget);
            }
            final rows = [
              for (final name in declared) tester.getRect(period(name)),
            ];
            final first = rows.first;
            if (width < 760) {
              expect(first.left, rows[1].left);
              expect(first.right, rows.last.right);
              for (var index = 1; index < rows.length; index++) {
                expect(rows[index - 1].bottom, lessThan(rows[index].top));
              }
              final rights = {
                for (final name in declared)
                  tester.getRect(inPeriod(name, amounts[name]!)).right,
              };
              expect(rights, hasLength(1));
            } else {
              for (final row in rows.skip(1)) {
                expect(row.top, first.top);
                expect(row.width, closeTo(first.width, 0.01));
              }
            }
            expect(tester.takeException(), isNull);
          }
          if (connection == ProviderConnections.cursorPlatform) {
            reporting['status'] = 'unknown';
            reporting['lastSuccessfulSyncAt'] = null;
            reporting['buckets'] = <Object>[];
            for (final period in ['today', 'week', 'month']) {
              reporting[period] = BudgetState.unknownPeriod(period).toJson();
            }
            await show(tester, snapshotOf([reporting]));
            expect(find.text('Cursor · Team Admin API'), findsOneWidget);
            expect(find.text('No spend reported'), findsNWidgets(3));
            expect(
              find.text('Last successful report unavailable'),
              findsOneWidget,
            );
            expect(find.text('Spend'), findsNothing);
            expect(find.byType(StatusPill), findsOneWidget);
            expect(tester.takeException(), isNull);

            const work = 'Check the team billing ledger for spend.';
            const rate = 'Wait before refreshing.';
            final block = find.byKey(
              const ValueKey('source-expenses.reporting-source'),
            );
            Finder tooltip(String message) =>
                find.descendant(of: block, matching: find.byTooltip(message));
            reporting['lastSuccessfulSyncAt'] = asOf.toIso8601String();
            reporting['status'] = 'warning';
            reporting['lastError'] = {
              'code': 'reportingWorkLimit',
              'message': work,
            };
            await show(tester, snapshotOf([reporting]));
            expect(tooltip('Warning · $work'), findsOneWidget);
            reporting['status'] = 'rateLimited';
            reporting['lastError'] = {
              'code': 'reportingRateLimited',
              'message': rate,
            };
            final current = snapshotOf([reporting]);
            await show(tester, current);
            expect(tooltip('Rate limited · $rate'), findsOneWidget);

            await show(
              tester,
              current
                  .withStaleStatus(
                    syncIssue: DashboardSyncIssue.providerUnavailable,
                  )
                  .withReportingOutcomes([
                    const ConnectionReportingOutcome(
                      connection: ProviderConnections.cursorPlatform,
                      category: ReportingOutcomeCategory.transientFailure,
                      source: ReportingOutcomeSource.live,
                      freshness: ReportingOutcomeFreshness.current,
                    ),
                  ]),
            );
            expect(tooltip('Stale · Previous report · $rate'), findsOneWidget);
            expect(tooltip('Rate limited · $rate'), findsNothing);
            expect(
              find.text(
                'Cursor · Team Admin API: Could not check. Check your connection and try again.',
              ),
              findsOneWidget,
            );
          }
        }
      },
    );

    testWidgets('evaluated cap currency takes precedence over saved presence', (
      tester,
    ) async {
      final reporting = {
        ...account('openai'),
        'accountId': 'reporting-source',
        'connection': ProviderConnections.openAiPlatform.storageKey,
        'allowances': <Object>[],
        'today': const BudgetState.unknownPeriod('today').toJson(),
        'week': {
          ...const BudgetState.unknownPeriod('week').toJson(),
          'spent': {'minorUnits': 0, 'currency': 'EUR'},
          'limit': {'minorUnits': 12345, 'currency': 'EUR'},
          'remaining': {'minorUnits': 12345, 'currency': 'EUR'},
          'usedPercent': 0.0,
          'status': 'ok',
        },
        'month': {
          ...const BudgetState.unknownPeriod('month').toJson(),
          'limit': {'minorUnits': 4321, 'currency': 'GBP'},
        },
      };
      await show(
        tester,
        snapshotOf([reporting]),
        configuredBudgetPeriods: {
          ProviderConnections.openAiPlatform.storageKey: {
            'today',
            'week',
            'month',
          },
        },
      );
      await tester.pumpAndSettle();
      expect(
        find.text('Local cap: Configured · Awaiting report'),
        findsOneWidget,
      );
      expect(find.text('Local cap: EUR 123.45'), findsOneWidget);
      expect(find.text('Local cap: GBP 43.21'), findsOneWidget);
      expect(find.text('EUR 0.00'), findsOneWidget);
      expect(find.text('No spend reported'), findsNWidgets(2));
      expect(find.text('Local cap: Not set'), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('keeps meters and history separate within a connection', (
      tester,
    ) async {
      BudgetDeclarations.debugOverride = budgetDeclarationsWith({
        ProviderConnections.claudePlan.storageKey: BudgetDeclaration(
          periods: const [],
          spendCoverage: BudgetSpendCoverage.currentDay,
          planAllowanceIds: claudePlanIds,
          purchasedAllowanceIds: claudePurchasedIds,
          supportsUsageBuckets: true,
          supportsRequests: true,
          supportsUsageModelBreakdown: true,
        ),
      });
      final accounts = [account('claude'), account('claude')];
      for (final (index, data) in accounts.indexed) {
        data['accountId'] = 'source-$index';
        data['connection'] = ProviderConnections.claudePlan.storageKey;
        final meter =
            (data['allowances'] as List).single as Map<String, dynamic>;
        meter['id'] = 'claude-extra-usage';
        meter['source'] = 'purchased';
        meter['usedPercent'] = null;
        meter['remaining'] = {
          'value': index == 0 ? '1234.56' : '50',
          'unit': index == 0 ? 'credits' : 'tokens',
        };
        data['buckets'] = [
          {
            'startAt': '2026-10-${10 + index}T00:00:00Z',
            'endAt': '2026-10-${11 + index}T00:00:00Z',
            'requests': 21 + index,
          },
        ];
        data['modelBreakdown'] = [
          {'model': 'shared-model', 'requests': 31 + index},
        ];
      }
      await show(tester, snapshotOf(accounts.reversed.toList()));

      expect(find.text('Anthropic'), findsOneWidget);
      final balances = ['1,234.6 credits', '50 tokens'];
      for (final (index, balance) in balances.indexed) {
        final title = 'Claude plan · Source ${index + 1}';
        final caption = find.text(title);
        final chart = tester.widget<UsageHistoryChart>(
          find.widgetWithText(UsageHistoryChart, '$title · Usage history'),
        );
        expect(chart.buckets.single.requests, 21 + index);
        expect(find.text('$title · Model usage'), findsOneWidget);
        final source =
            find.ancestor(of: caption, matching: find.byType(Column)).first;
        expect(
          find.descendant(of: source, matching: find.text('shared-model')),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: source,
            matching: find.text('${31 + index} requests'),
          ),
          findsOneWidget,
        );
        expect(
          find.widgetWithText(AllowanceSummaryCard, '$title · claude plan'),
          findsOneWidget,
        );
        final history = find.text('${21 + index} requests');
        expect(caption, findsOneWidget);
        expect(find.text(balance), findsOneWidget);
        expect(history, findsOneWidget);
        expect(find.text('source-$index'), findsNothing);
        expect(
          tester.getTopLeft(caption).dy,
          lessThan(tester.getTopLeft(find.text(balance)).dy),
        );
        expect(
          tester.getTopLeft(find.text(balance)).dy,
          lessThan(tester.getTopLeft(history).dy),
        );
      }
      expect(
        tester.getTopLeft(find.text('21 requests')).dy,
        lessThan(tester.getTopLeft(find.text('Claude plan · Source 2')).dy),
      );
      expect(find.byType(UsageHistoryChart), findsNWidgets(2));
      expect(find.byType(Badge), findsNothing);
    });

    testWidgets('retains fallback data and shows declared empty histories', (
      tester,
    ) async {
      final mock = account('mock', status: 'stale');
      final other =
          account('other')
            ..['buckets'] = source.primaryAccount!.toJson()['buckets']
            ..['modelBreakdown'] = [
              {'model': 'fallback-model', 'requests': 7},
            ];
      final empty = account('cursor')..['allowances'] = <Object>[];
      await show(tester, snapshotOf([account('codex'), mock, other, empty]));

      expect(find.text('Mock'), findsOneWidget);
      expect(find.text('other'), findsOneWidget);
      expect(find.text('Mock · mock plan'), findsNothing);
      expect(find.text('other · Model usage'), findsOneWidget);
      expect(
        find.widgetWithText(UsageHistoryChart, 'other · Usage history'),
        findsOneWidget,
      );
      expect(find.text('fallback-model'), findsOneWidget);
      expect(find.text('Cursor'), findsOneWidget);
      expect(find.byType(UsageHistoryChart), findsNWidgets(2));
      expect(find.text('No usage history'), findsOneWidget);
      expect(dashboardProblems(snapshotOf([mock, other])).first, 'mock');
    });

    testWidgets('invalid source metadata never borrows a sibling identity', (
      tester,
    ) async {
      for (final connection in [null, 'unknown.platform', 'openai.platform']) {
        final fallback =
            account('claude')
              ..['accountId'] = 'private-source'
              ..['connection'] = connection
              ..['buckets'] = [
                {
                  'startAt': '2026-10-10T00:00:00Z',
                  'endAt': '2026-10-11T00:00:00Z',
                  'requests': 17,
                },
              ]
              ..['modelBreakdown'] = [
                {'model': 'fallback-model', 'requests': 101},
              ];
        final sibling =
            account('claude')
              ..['accountId'] = 'reporting-sibling'
              ..['connection'] =
                  ProviderConnections.anthropicPlatform.storageKey
              ..['allowances'] = <Object>[]
              ..['buckets'] = [
                {
                  'startAt': '2026-10-11T00:00:00Z',
                  'endAt': '2026-10-12T00:00:00Z',
                  'requests': 23,
                },
              ];
        await show(tester, snapshotOf([sibling, fallback]));

        final chart = tester.widget<UsageHistoryChart>(
          find.widgetWithText(UsageHistoryChart, 'Claude · Usage history'),
        );
        expect(chart.buckets.single.requests, 17);
        final siblingChart = tester.widget<UsageHistoryChart>(
          find.widgetWithText(
            UsageHistoryChart,
            'Anthropic · Organization reporting · Usage history',
          ),
        );
        expect(siblingChart.buckets.single.requests, 23);
        expect(find.text('Claude · claude plan'), findsOneWidget);
        expect(find.text('Claude · Model usage'), findsOneWidget);
        expect(find.text('fallback-model'), findsOneWidget);
        expect(find.text('private-source'), findsNothing);
        expect(find.text('reporting-sibling'), findsNothing);
        expect(find.textContaining('openai.platform'), findsNothing);
        expect(find.textContaining('unknown.platform'), findsNothing);
        expect(find.textContaining('OpenAI ·'), findsNothing);
      }
    });

    testWidgets(
      'counts a failed reporting sibling and keeps the valid source',
      (tester) async {
        final plan =
            account('codex', status: 'warning')
              ..['connection'] = ProviderConnections.codexPlan.storageKey
              ..['buckets'] = source.primaryAccount!.toJson()['buckets'];
        final cards = plan['allowances'] as List;
        cards.add({
          ...cards.single as Map<String, dynamic>,
          'id': 'codex-secondary',
        });
        final failed =
            account('openai', status: 'error')
              ..['connection'] = ProviderConnections.openAiPlatform.storageKey
              ..['allowances'] = <Object>[];
        const failure = ConnectionReportingOutcome(
          connection: ProviderConnections.openAiPlatform,
          category: ReportingOutcomeCategory.accessDenied,
          source: ReportingOutcomeSource.live,
        );
        final snapshot = snapshotOf([
          failed,
          plan,
        ]).withReportingOutcomes([failure]);
        ProviderConnectionId? repaired;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: DashboardScreen(
                snapshot: snapshot,
                onRefresh: _noRefresh,
                onEditReportingKey: (id) => repaired = id,
              ),
            ),
          ),
        );
        expect(dashboardProblems(snapshot), (
          sections: 1,
          status: ProviderStatus.error,
          first: 'openai',
        ));
        expect(find.byType(Badge), findsOneWidget);
        expect(
          find.descendant(of: find.byType(Badge), matching: find.text('3')),
          findsOneWidget,
        );
        expect(find.byType(StatusPill), findsNWidgets(3));
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('source-expenses.openai-local')),
            matching: find.byTooltip('Error'),
          ),
          findsOneWidget,
        );
        expect(find.byType(UsageHistoryChart), findsNWidgets(2));
        expect(
          find.textContaining('${failure.connectionLabel}: Access denied'),
          findsOneWidget,
        );
        await tester.tap(find.text('Edit key'));
        expect(repaired, ProviderConnections.openAiPlatform);

        // The failed account remains reachable even without any sibling data.
        await show(
          tester,
          snapshotOf([failed]).withReportingOutcomes([failure]),
        );
        expect(find.text('OpenAI'), findsOneWidget);
        expect(find.byType(UsageHistoryChart), findsOneWidget);
        expect(find.text('No usage history'), findsOneWidget);
        expect(dashboardProblems(snapshotOf([failed])).sections, 1);
      },
    );

    for (final width in [360.0, 411.0]) {
      for (final textScale in [1.0, 1.3]) {
        testWidgets(
          'both aliases fully reveal a tall OpenAI heading at $width/$textScale',
          (tester) async {
            tester.view.devicePixelRatio = 1;
            tester.view.physicalSize = Size(width, 800);
            addTearDown(tester.view.resetDevicePixelRatio);
            addTearDown(tester.view.resetPhysicalSize);

            final plan =
                account('codex', status: 'warning')
                  ..['connection'] = ProviderConnections.codexPlan.storageKey
                  ..['buckets'] = source.primaryAccount!.toJson()['buckets'];
            final cards = plan['allowances'] as List;
            cards.add({
              ...cards.single as Map<String, dynamic>,
              'id': 'weekly-primary',
              'label': 'Weekly plan',
            });
            final platform =
                account('openai')
                  ..['connection'] =
                      ProviderConnections.openAiPlatform.storageKey
                  ..['allowances'] = <Object>[]
                  ..['buckets'] = source.primaryAccount!.toJson()['buckets']
                  ..['modelBreakdown'] = [
                    {'model': 'platform-model', 'requests': 7},
                  ];
            final snapshot = snapshotOf([
              account('claude', status: 'error')
                ..['buckets'] = source.primaryAccount!.toJson()['buckets'],
              account('cursor', status: 'error')
                ..['buckets'] = source.primaryAccount!.toJson()['buckets'],
              plan,
              platform,
            ]);
            var token = 0;
            Widget dashboard(({String provider, int token})? request) {
              return MaterialApp(
                theme: wardPulseLightTheme,
                builder:
                    (context, child) => MediaQuery(
                      data: MediaQuery.of(
                        context,
                      ).copyWith(textScaler: TextScaler.linear(textScale)),
                      child: child!,
                    ),
                home: Scaffold(
                  appBar: AppBar(title: const Text('Dashboard')),
                  body: DashboardScreen(
                    snapshot: snapshot,
                    onRefresh: _noRefresh,
                    reveal: request,
                  ),
                ),
              );
            }

            Future<void> reveal(String alias) async {
              await tester.pumpWidget(
                dashboard((provider: alias, token: ++token)),
              );
              // The shell clears the request after its first frame, before
              // the next layout can finish recovering an unmounted family.
              await tester.pumpWidget(dashboard(null));
              await tester.pumpAndSettle();
              final heading = find.text('OpenAI');
              final header =
                  find.ancestor(of: heading, matching: find.byType(Row)).first;
              final badge = find.descendant(
                of: header,
                matching: find.byType(Badge),
              );
              expect(badge, findsOneWidget);
              final viewport = tester.getRect(find.byType(Scrollable).first);
              expect(
                viewport.top,
                greaterThanOrEqualTo(
                  tester.getBottomLeft(find.byType(AppBar)).dy,
                ),
              );
              // The target really exceeds the viewport, including both sources.
              expect(
                tester.getBottomRight(find.text('platform-model')).dy -
                    tester.getTopLeft(heading).dy,
                greaterThan(viewport.height),
              );
              final visibleBounds = viewport.inflate(precisionErrorTolerance);
              for (final part in [header, heading, badge]) {
                final bounds = tester.getRect(part);
                expect(bounds.left, greaterThanOrEqualTo(visibleBounds.left));
                expect(bounds.top, greaterThanOrEqualTo(visibleBounds.top));
                expect(bounds.right, lessThanOrEqualTo(visibleBounds.right));
                expect(bounds.bottom, lessThanOrEqualTo(visibleBounds.bottom));
              }
            }

            // Either alias must also work on fresh construction (tab arrival).
            for (final initialAlias in ['codex', 'openai']) {
              await tester.pumpWidget(const SizedBox.shrink());
              final otherAlias = initialAlias == 'codex' ? 'openai' : 'codex';
              await reveal(initialAlias);
              for (final (index, alias)
                  in [
                    initialAlias,
                    initialAlias,
                    otherAlias,
                    otherAlias,
                  ].indexed) {
                final scroll = tester.state<ScrollableState>(
                  find.byType(Scrollable).first,
                );
                scroll.position.jumpTo(
                  index.isEven ? 0 : scroll.position.maxScrollExtent,
                );
                await tester.pump();
                final viewport = tester.getRect(find.byType(Scrollable).first);
                final heading = find.text('OpenAI');
                // A lazy child can be unmounted; only mounted headings have
                // bounds to compare with the unobscured viewport.
                if (heading.evaluate().isNotEmpty) {
                  final bounds = tester.getRect(heading);
                  expect(
                    bounds.bottom <= viewport.top ||
                        bounds.top >= viewport.bottom,
                    isTrue,
                  );
                }
                await reveal(alias);
              }
            }
          },
        );
      }
    }

    testWidgets(
      'family spend is ordering-only and mixed currencies do not sum',
      (tester) async {
        await show(
          tester,
          snapshotOf([
            account('codex', spent: 60),
            account('openai', spent: 60),
            account('claude', spent: 100),
          ]),
        );
        expect(renderedOrder(tester), ['OpenAI', 'Anthropic']);
        await show(
          tester,
          snapshotOf([
            account('codex', spent: 600, currency: 'EUR'),
            account('openai', spent: 600),
            account('claude', spent: 100),
          ]),
        );
        expect(renderedOrder(tester), ['Anthropic', 'OpenAI']);
      },
    );

    testWidgets('needs action first, then spend, then name', (tester) async {
      await show(
        tester,
        snapshotOf([
          account('claude', spent: 100),
          account('codex', spent: 900),
          account('cursor', status: 'error'),
        ]),
      );

      // Cursor is broken and comes first though it spent nothing; Codex
      // outspends Claude and takes the rest.
      expect(renderedOrder(tester), ['Cursor', 'OpenAI', 'Anthropic']);
    });

    testWidgets('equal keys fall back to the provider, not the label', (
      tester,
    ) async {
      await show(
        tester,
        snapshotOf([account('cursor'), account('codex'), account('claude')]),
      );

      expect(renderedOrder(tester), ['Anthropic', 'Cursor', 'OpenAI']);
    });

    testWidgets('the same accounts in another order render the same screen', (
      tester,
    ) async {
      final accounts = [
        account('claude', spent: 100),
        account('codex', spent: 900),
        account('cursor', status: 'error'),
      ];

      await show(tester, snapshotOf(accounts));
      final first = renderedOrder(tester);

      await show(tester, snapshotOf(accounts.reversed.toList()));

      expect(renderedOrder(tester), first);
    });

    testWidgets('a poll that only moves spend leaves the cards alone', (
      tester,
    ) async {
      final order = FrozenOrder();
      await show(
        tester,
        snapshotOf([
          account('claude', spent: 100),
          account('codex', spent: 900),
        ]),
        order: order,
      );
      expect(renderedOrder(tester), ['OpenAI', 'Anthropic']);

      // Claude overtakes Codex on spend; the reader's list must not swap under
      // the finger, because no provider changed state.
      await show(
        tester,
        snapshotOf([
          account('claude', spent: 5000),
          account('codex', spent: 900),
        ]),
        order: order,
      );

      expect(renderedOrder(tester), ['OpenAI', 'Anthropic']);
    });

    testWidgets('a family falling into error climbs the same poll', (
      tester,
    ) async {
      final order = FrozenOrder();
      await show(
        tester,
        snapshotOf([
          account('claude', spent: 100),
          account('codex', spent: 900),
        ]),
        order: order,
      );
      expect(renderedOrder(tester), ['OpenAI', 'Anthropic']);

      // The same two families, so nothing joined or left — but one of them now
      // needs the reader, and a held order must not sit on that.
      await show(
        tester,
        snapshotOf([
          account('claude', status: 'error', spent: 100),
          account('codex', spent: 900),
        ]),
        order: order,
      );

      expect(renderedOrder(tester), ['Anthropic', 'OpenAI']);
    });

    testWidgets('a family joining reranks, and the badge follows the cards', (
      tester,
    ) async {
      final order = FrozenOrder();
      await show(
        tester,
        snapshotOf([
          account('claude', spent: 100),
          account('codex', spent: 900),
        ]),
        order: order,
      );

      final withCursor = snapshotOf([
        account('claude', spent: 100),
        account('codex', spent: 900),
        account('cursor', status: 'error'),
      ]);
      await show(tester, withCursor, order: order);

      expect(renderedOrder(tester), ['Cursor', 'OpenAI', 'Anthropic']);
      // What the app-bar mark scrolls to is read off the same order, so it
      // cannot point past a card sitting higher up.
      expect(dashboardProblems(withCursor, order).first, 'cursor');
    });
  });
}

/// Status pills inside the card that carries [label], so a leaf assertion stays
/// a leaf assertion once family and app-bar rollups change around it.
Finder _pillsInCardOf(Finder label) {
  return find.descendant(
    of: find.ancestor(of: label, matching: find.byType(Card)),
    matching: find.byType(StatusPill),
  );
}

/// These tests drive the screen, not the reload behind the pull.
Future<void> _noRefresh() async {}
