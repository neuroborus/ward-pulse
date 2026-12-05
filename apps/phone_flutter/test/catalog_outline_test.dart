import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ward_pulse_phone/app/catalog_outline.dart';
import 'package:ward_pulse_phone/dashboard/dashboard_models.dart';
import 'package:ward_pulse_phone/providers/budget_declarations.dart';
import 'package:ward_pulse_phone/providers/provider_connection.dart';
import 'package:ward_pulse_phone/settings/watch_ring_preferences.dart';
import 'package:ward_pulse_phone/sync/watch_sync_service.dart';
import 'package:ward_pulse_phone/watchface/watchface_screen.dart';
import 'package:ward_pulse_phone/widget/phone_widget_preferences.dart';
import 'package:ward_pulse_phone/widget/widget_screen.dart';

import 'budget_declarations_test_support.dart';
import 'selected_data_freshness_test_support.dart';

void main() {
  setUp(injectBudgetDeclarations);

  test('known unsupported watch IDs use no band before or after a report', () {
    final declarations = budgetDeclarationsWith({
      'openai.plan': BudgetDeclaration(
        periods: const [],
        spendCoverage: BudgetSpendCoverage.currentDay,
      ),
    });
    const saved = WatchRingPreferences(
      selectedIds: [
        codexPlanRingId,
        'allowance.codex.historical-window',
        cursorOtherPoolId,
      ],
    );
    final populated = freshnessSnapshot([
      freshnessAccount('codex', 'openai.plan'),
      freshnessAccount(
        'codex',
        'historical.codex',
        allowances: [freshnessAllowance('historical-window')],
      ),
      freshnessAccount(
        'cursor',
        'cursor.plan',
        allowances: [
          freshnessAllowance('cursor-plan-other', usedPercent: null),
        ],
      ),
    ]);
    for (final snapshot in [null, DashboardSnapshot.empty(), populated]) {
      final active = watchRingSelectionIds(
        snapshot,
        saved,
        budgetDeclarations: declarations,
      );
      expect(active, saved.selectedIds!.skip(1));
      expect(watchRingSlotCost(active, budgetDeclarations: declarations), 2);
      expect(watchRingSelectionIds(snapshot, saved), saved.selectedIds);
    }
    expect(
      watchRingSlotCost(saved.migratedIds, budgetDeclarations: declarations),
      2,
    );
  });

  test('an eligible sibling owns the reported window and its slots', () {
    const window = 'claude-five-hour';
    const widgetId = 'allowance.claude.$window';
    final snapshot = freshnessSnapshot([
      freshnessAccount(
        'claude',
        'anthropic.plan',
        allowances: [freshnessAllowance(window, usedPercent: 90)],
      ),
      freshnessAccount(
        'claude',
        'anthropic.platform',
        allowances: [freshnessAllowance(window, usedPercent: 20)],
      ),
    ]);
    final declarations = budgetDeclarationsWith({
      'anthropic.plan': BudgetDeclaration(
        periods: const [],
        spendCoverage: BudgetSpendCoverage.currentDay,
      ),
      'anthropic.platform': BudgetDeclaration(
        periods: const [],
        spendCoverage: BudgetSpendCoverage.currentDay,
        planAllowanceIds: const [AllowanceId.exact(window)],
      ),
    });
    const watch = WatchRingPreferences(selectedIds: [claudePlanRingId]);
    final rings = resolveWatchRings(
      snapshot,
      watch,
      budgetDeclarations: declarations,
      claudePlanPaused: false,
    );
    expect(rings.single.account?.source, ProviderConnections.anthropicPlatform);
    expect(rings.single.usedPercent, 20);
    expect(
      watchRingSlotCost(
        watch.migratedIds,
        snapshot: snapshot,
        budgetDeclarations: declarations,
        claudePlanPaused: false,
      ),
      1,
    );
    expect(
      watchRingCapacityReason(
        [...watch.migratedIds, codexPlanRingId],
        maxSlots: 1,
        snapshot: snapshot,
        budgetDeclarations: declarations,
        claudePlanPaused: false,
      ),
      isNotNull,
    );
    final rows = resolvePhoneWidgetMetrics(
      snapshot,
      const PhoneWidgetPreferences(selectedIds: [widgetId]),
      budgetDeclarations: declarations,
    );
    expect(rows.single.account?.source, ProviderConnections.anthropicPlatform);
    expect(rows.single.usedPercent, 20);
  });

  testWidgets(
    'a saved unsupported watch window frees capacity without being deleted',
    (tester) async {
      final snapshot = freshnessSnapshot([
        freshnessAccount(
          'cursor',
          'cursor.plan',
          allowances: [freshnessAllowance('cursor-plan-other')],
        ),
        freshnessAccount(
          'codex',
          'openai.plan',
          allowances: [freshnessAllowance('codex-primary')],
        ),
      ]);
      final declarations = budgetDeclarationsWith({
        'cursor.plan': BudgetDeclaration(
          periods: const [],
          spendCoverage: BudgetSpendCoverage.currentDay,
        ),
      });
      const saved = WatchRingPreferences(
        selectedIds: [
          cursorOtherPoolId,
          'allowance.legacy.first',
          'allowance.legacy.second',
        ],
      );
      WatchRingPreferences? written;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: WatchfaceScreen(
              snapshot: snapshot,
              ringPreferences: saved,
              budgetDeclarations: declarations,
              onRefresh: () async {},
              onRingPreferencesChanged: (
                update, {
                required ringId,
                required selected,
              }) async {
                written = update(saved);
              },
            ),
          ),
        ),
      );
      expect(find.textContaining('2 of 3 slots used'), findsOneWidget);
      expect(find.text('Saved metric: $cursorOtherPoolId'), findsOneWidget);
      final codex = find.widgetWithText(CheckboxListTile, 'Codex plan');
      expect(tester.widget<CheckboxListTile>(codex).onChanged, isNotNull);
      await tester.ensureVisible(codex);
      await tester.tap(codex);
      await tester.pumpAndSettle();
      final updated = written!;
      expect(updated.selectedIds, [...saved.selectedIds!, codexPlanRingId]);
      expect(
        watchRingSelectionIds(
          snapshot,
          updated,
          budgetDeclarations: declarations,
        ),
        [...saved.selectedIds!.skip(1), codexPlanRingId],
      );
      expect(watchRingSelectionIds(snapshot, updated), updated.selectedIds);
    },
  );

  test(
    'legacy-format Plan slots return with their original ID on both surfaces',
    () {
      const window = 'reported-primary';
      const id = 'allowance.codex.$window';
      const watch = WatchRingPreferences(selectedIds: [id]);
      const widget = PhoneWidgetPreferences(selectedIds: [id]);
      final snapshot = freshnessSnapshot([
        freshnessAccount(
          'codex',
          'openai.plan',
          allowances: [freshnessAllowance(window)],
        ),
      ]);
      final withoutReading = freshnessSnapshot([
        freshnessAccount(
          'codex',
          'openai.plan',
          allowances: [freshnessAllowance('codex-primary')],
        ),
      ]);
      final restricted = budgetDeclarationsWith({
        'openai.plan': BudgetDeclaration(
          periods: const [],
          spendCoverage: BudgetSpendCoverage.currentDay,
          planAllowanceIds: const [AllowanceId.exact('codex-primary')],
        ),
      });
      for (final report in [snapshot, withoutReading]) {
        expect(
          watchRingSelectionIds(report, watch, budgetDeclarations: restricted),
          isEmpty,
        );
        expect(
          watchRingSlotCost(
            [id],
            snapshot: report,
            budgetDeclarations: restricted,
          ),
          0,
        );
        expect(
          widget.slotIds(snapshot: report, budgetDeclarations: restricted),
          isEmpty,
        );
      }
      expect(watch.migratedIds, [id]);
      expect(widget.storedIds, [id]);

      final legacyReading = freshnessSnapshot([
        ...withoutReading.accounts,
        freshnessAccount(
          'codex',
          'historical.codex',
          allowances: [freshnessAllowance(window)],
        ),
      ]);
      expect(
        watchRingSelectionIds(
          legacyReading,
          watch,
          budgetDeclarations: restricted,
        ),
        [id],
      );
      expect(
        widget.slotIds(snapshot: legacyReading, budgetDeclarations: restricted),
        [id],
      );

      for (final report in [withoutReading, snapshot]) {
        expect(watchRingSelectionIds(report, watch), [id]);
        expect(widget.slotIds(snapshot: report), [id]);
      }
      expect(watchRingSlotCost([id], snapshot: snapshot), 1);
      expect(resolveWatchRings(snapshot, watch).single.id, id);
      expect(resolvePhoneWidgetMetrics(snapshot, widget).single.id, id);
    },
  );

  test(
    'a collapsed choice can use any declared constituent without a report',
    () {
      final restricted = budgetDeclarationsWith({
        'openai.plan': BudgetDeclaration(
          periods: const [],
          spendCoverage: BudgetSpendCoverage.currentDay,
          planAllowanceIds: const [AllowanceId.exact('codex-secondary')],
        ),
      });
      const ids = [codexPlanRingId, codexSparkRingId];
      expect(
        watchRingSelectionIds(
          null,
          const WatchRingPreferences(selectedIds: ids),
          budgetDeclarations: restricted,
        ),
        [codexPlanRingId],
      );
    },
  );

  testWidgets('an inactive legacy-format Watchface choice can be removed', (
    tester,
  ) async {
    const id = cursorOtherPoolId;
    var preferences = const WatchRingPreferences(selectedIds: [id]);
    final restricted = budgetDeclarationsWith({
      'cursor.plan': BudgetDeclaration(
        periods: const [],
        spendCoverage: BudgetSpendCoverage.currentDay,
        planAllowanceIds: const [AllowanceId.exact('cursor-plan-models')],
      ),
    });
    final snapshot = freshnessSnapshot([
      freshnessAccount(
        'cursor',
        'cursor.plan',
        allowances: [freshnessAllowance('cursor-plan-other')],
      ),
    ]);
    Future<void> show(BudgetDeclarations declarations) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WatchfaceScreen(
            snapshot: snapshot,
            ringPreferences: preferences,
            budgetDeclarations: declarations,
            onRefresh: () async {},
            onRingPreferencesChanged: (
              update, {
              required ringId,
              required selected,
            }) async {
              expect((ringId, selected), (id, false));
              preferences = update(preferences);
            },
          ),
        ),
      ),
    );
    await show(restricted);
    final remove = find.descendant(
      of: find.widgetWithText(ListTile, 'Saved metric: $id'),
      matching: find.widgetWithText(TextButton, 'Remove'),
    );
    await tester.ensureVisible(remove);
    await tester.tap(remove);
    await tester.pumpAndSettle();
    expect(preferences.selectedIds, isEmpty);

    await show(shippedBudgetDeclarations);
    final choice = find.widgetWithText(CheckboxListTile, 'cursor-plan-other');
    expect(tester.widget<CheckboxListTile>(choice).value, isFalse);
    expect(resolveWatchRings(snapshot, preferences), isEmpty);
  });

  testWidgets('a saved Watchface window can be removed while ineligible', (
    tester,
  ) async {
    const source = 'google.antigravity.plan';
    const fiveHour = 'allowance.$source.five-hour';
    const weekly = 'allowance.$source.weekly';
    var preferences = const WatchRingPreferences(
      selectedIds: [fiveHour, weekly],
    );
    (String, bool)? edit;

    DashboardSnapshot report({required bool hasFiveHour}) => freshnessSnapshot([
      freshnessAccount(
        'google',
        source,
        allowances: [
          if (hasFiveHour) freshnessAllowance('five-hour'),
          freshnessAllowance('weekly'),
        ],
      ),
    ]);

    Future<void> show(DashboardSnapshot snapshot) => tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: WatchfaceScreen(
            snapshot: snapshot,
            ringPreferences: preferences,
            onRefresh: () async {},
            onRingPreferencesChanged: (
              update, {
              required ringId,
              required selected,
            }) async {
              edit = (ringId, selected);
              preferences = update(preferences);
            },
          ),
        ),
      ),
    );

    final weeklyOnly = report(hasFiveHour: false);
    await show(weeklyOnly);
    expect(find.textContaining('1 of 3 slots used'), findsOneWidget);
    final remove = find.descendant(
      of: find.widgetWithText(ListTile, 'Saved metric: $fiveHour'),
      matching: find.widgetWithText(TextButton, 'Remove'),
    );
    await tester.ensureVisible(remove);
    await tester.tap(remove);
    await tester.pumpAndSettle();
    expect(edit, (fiveHour, false));
    expect(preferences.selectedIds, [weekly]);

    final restored = report(hasFiveHour: true);
    await show(restored);
    final offered = find.widgetWithText(CheckboxListTile, 'five-hour');
    expect(tester.widget<CheckboxListTile>(offered).value, isFalse);
    expect(find.textContaining('1 of 3 slots used'), findsOneWidget);
    expect(resolveWatchRings(restored, preferences).single.id, weekly);
  });

  testWidgets(
    'an undeclared saved budget is removable and produces no Wear ring',
    (tester) async {
      const id = 'budget.anthropic.platform.today';
      final snapshot = freshnessSnapshot([
        freshnessAccount('claude', 'anthropic.platform'),
      ]);
      var preferences = const WatchRingPreferences(selectedIds: [id]);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder:
                  (context, setState) => WatchfaceScreen(
                    snapshot: snapshot,
                    ringPreferences: preferences,
                    onRefresh: () async {},
                    onRingPreferencesChanged: (
                      update, {
                      required ringId,
                      required selected,
                    }) async {
                      setState(() => preferences = update(preferences));
                    },
                  ),
            ),
          ),
        ),
      );

      expect(find.textContaining('0 of 3 slots used'), findsOneWidget);
      final payload = WatchDashboardSummaryPayload.fromSnapshot(
        snapshot,
        preferences,
        clock: freshnessSuccessAt,
      );
      for (final (version, json) in [
        (9, payload.encode()),
        (10, payload.encodeSummary()),
      ]) {
        final projection = jsonDecode(json) as Map<String, dynamic>;
        expect(projection['schemaVersion'], version);
        expect(projection['rings'], isEmpty);
        expect(projection.containsKey('selectedRingDataUnavailable'), isFalse);
      }

      final row = find.widgetWithText(ListTile, 'Saved metric: $id');
      final remove = find.descendant(
        of: row,
        matching: find.widgetWithText(TextButton, 'Remove'),
      );
      await tester.scrollUntilVisible(
        remove.hitTestable(),
        150,
        scrollable: find.byType(Scrollable),
      );
      await tester.pumpAndSettle();
      expect(remove.hitTestable(), findsOneWidget);
      await tester.tap(remove);
      await tester.pumpAndSettle();
      expect(preferences.selectedIds, isEmpty);
      expect(row, findsNothing);
    },
  );

  testWidgets(
    'a hidden purchased metric leaves a widget slot and keeps its order',
    (tester) async {
      const purchased = 'allowance.codex.codex-purchased-credits';
      const month = 'budget.openai.platform.month';
      const saved = PhoneWidgetPreferences(
        selectedIds: [
          purchased,
          'allowance.codex.codex-primary',
          cursorOwnPoolId,
          cursorOtherPoolId,
          'budget.openai.platform.today',
          'budget.openai.platform.week',
        ],
      );
      final declarations = budgetDeclarationsWith({
        'openai.plan': BudgetDeclaration(
          periods: const [],
          spendCoverage: BudgetSpendCoverage.currentDay,
          planAllowanceIds: codexPlanIds,
        ),
      });
      final snapshot = freshnessSnapshot([
        freshnessAccount(
          'codex',
          'openai.plan',
          allowances: [
            freshnessAllowance('codex-primary'),
            freshnessAllowance('codex-purchased-credits', purchased: true),
          ],
        ),
        freshnessAccount(
          'cursor',
          'cursor.plan',
          allowances: [
            freshnessAllowance('cursor-plan-models'),
            freshnessAllowance('cursor-plan-other'),
          ],
        ),
        freshnessAccount('openai', 'openai.platform'),
      ]);
      var preferences = saved;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder:
                  (context, setState) => WidgetScreen(
                    snapshot: snapshot,
                    preferences: preferences,
                    budgetDeclarations: declarations,
                    onRefresh: () async {},
                    onPreferencesChanged: (update) async {
                      setState(() => preferences = update(preferences));
                    },
                  ),
            ),
          ),
        ),
      );
      expect(
        saved.slotIds(budgetDeclarations: declarations),
        saved.selectedIds!.skip(1),
      );
      expect(find.textContaining('5 of 6 slots used'), findsOneWidget);
      expect(
        find.widgetWithText(CheckboxListTile, 'Saved metric: $purchased'),
        findsNothing,
      );
      final candidate = find.widgetWithText(CheckboxListTile, 'Month');
      final scrollable = find.descendant(
        of: find.byType(WidgetScreen),
        matching: find.byType(Scrollable),
      );
      expect(tester.widget<CheckboxListTile>(candidate).onChanged, isNotNull);
      await tester.scrollUntilVisible(
        candidate.hitTestable(),
        200,
        scrollable: scrollable,
      );
      await tester.pumpAndSettle();
      expect(candidate.hitTestable(), findsOneWidget);
      await tester.tap(candidate);
      await tester.pumpAndSettle();
      final updated = preferences;
      expect(updated.storedIds, [...saved.selectedIds!, month]);
      expect(find.textContaining('6 of 6 slots used'), findsOneWidget);
      expect(
        resolvePhoneWidgetMetrics(
          snapshot,
          updated,
          budgetDeclarations: declarations,
        ).map((metric) => metric.id),
        [...saved.selectedIds!.skip(1), month],
      );
      expect(updated.slotIds(), saved.selectedIds);
      final removalRow = find.widgetWithText(
        ListTile,
        'Saved metric: $purchased',
      );
      final remove = find.descendant(
        of: removalRow,
        matching: find.widgetWithText(TextButton, 'Remove'),
      );
      await tester.scrollUntilVisible(
        remove.hitTestable(),
        200,
        scrollable: scrollable,
      );
      await tester.pumpAndSettle();
      expect(remove.hitTestable(), findsOneWidget);
      await tester.tap(remove);
      await tester.pumpAndSettle();
      expect(preferences.storedIds, [...saved.selectedIds!.skip(1), month]);
      expect(removalRow, findsNothing);
    },
  );

  testWidgets(
    'known uncapped spend can be selected only in the widget picker',
    (tester) async {
      final snapshot = DashboardSnapshot.fromJson({
        ...DashboardSnapshot.empty().toJson(),
        'accounts': [
          {
            'accountId': 'local-report',
            'provider': 'claude',
            'connection': 'anthropic.platform',
            'status': 'ok',
            'credits': <Object>[],
            'buckets': <Object>[],
            'modelBreakdown': <Object>[],
            'allowances': <Object>[],
            for (final period in ['today', 'week', 'month'])
              period: {
                ...BudgetState.unknownPeriod(period).toJson(),
                if (period != 'month')
                  'spent': const Money(minorUnits: 0, currency: 'USD').toJson(),
              },
          },
        ],
      });
      List<String>? saved;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: WidgetScreen(
              snapshot: snapshot,
              budgetDeclarations: shippedBudgetDeclarations,
              preferences: const PhoneWidgetPreferences(selectedIds: []),
              onPreferencesChanged: (update) async {
                saved =
                    update(
                      const PhoneWidgetPreferences(selectedIds: []),
                    ).selectedIds;
              },
              onRefresh: () async {},
            ),
          ),
        ),
      );
      // Anthropic declares no Today budget, whatever spend the data carries.
      expect(find.text('Today'), findsNothing);
      final week = find.widgetWithText(CheckboxListTile, 'Week');
      expect(tester.widget<CheckboxListTile>(week).onChanged, isNotNull);
      await tester.ensureVisible(week);
      await tester.tap(week);
      await tester.pump();
      expect(saved, ['budget.anthropic.platform.week']);
      final watchMetric = watchRingCatalog(
        snapshot,
        budgetDeclarations: shippedBudgetDeclarations,
      ).singleWhere((m) => m.id.endsWith('.week'));
      expect(watchMetric.isAvailable, isFalse);
    },
  );

  WatchRingMetric metric(String id, String label) => WatchRingMetric(
    id: id,
    label: label,
    usedPercent: 10,
    status: ProviderStatus.ok,
  );

  for (final widgetPicker in [false, true]) {
    testWidgets('saved Anthropic budget removal: widget=$widgetPicker', (
      tester,
    ) async {
      const outcomes = [
        ConnectionReportingOutcome(
          connection: ProviderConnections.anthropicPlatform,
          category: ReportingOutcomeCategory.accessDenied,
          source: ReportingOutcomeSource.live,
        ),
        ConnectionReportingOutcome(
          connection: ProviderConnections.openAiPlatform,
          category: ReportingOutcomeCategory.accessDenied,
          source: ReportingOutcomeSource.live,
        ),
      ];
      const selected = ['budget.anthropic.platform.week'];
      for (final (snapshot, hasOutcome) in <(DashboardSnapshot?, bool)>[
        (null, true),
        (DashboardSnapshot.empty(), true),
        (DashboardSnapshot.empty(), false),
      ]) {
        final reportingOutcomes =
            hasOutcome ? outcomes : const <ConnectionReportingOutcome>[];
        List<String>? saved;
        final Widget picker;
        if (widgetPicker) {
          picker = WidgetScreen(
            snapshot: snapshot,
            reportingOutcomes: reportingOutcomes,
            budgetDeclarations: shippedBudgetDeclarations,
            preferences: const PhoneWidgetPreferences(selectedIds: selected),
            onPreferencesChanged: (update) async {
              saved =
                  update(
                    const PhoneWidgetPreferences(selectedIds: selected),
                  ).selectedIds;
            },
            onRefresh: () async {},
          );
        } else {
          const ringPrefs = WatchRingPreferences(selectedIds: selected);
          picker = WatchfaceScreen(
            snapshot: snapshot,
            reportingOutcomes: reportingOutcomes,
            budgetDeclarations: shippedBudgetDeclarations,
            ringPreferences: ringPrefs,
            onRingPreferencesChanged: (
              update, {
              String? ringId,
              bool? selected,
            }) async {
              saved = update(ringPrefs).selectedIds;
            },
            onRefresh: () async {},
          );
        }
        await tester.pumpWidget(MaterialApp(home: Scaffold(body: picker)));
        final tiles = tester.widgetList<CheckboxListTile>(
          find.byType(CheckboxListTile),
        );
        // Declared periods only: Anthropic Week and Month and all three OpenAI
        // periods carry the spend reason; only the saved choice is removable.
        expect(tiles, hasLength(hasOutcome ? 5 : 1));
        expect(tiles.where((tile) => tile.onChanged != null), hasLength(1));
        expect(
          find.byWidgetPredicate(
            (widget) =>
                widget is Tooltip &&
                widget.message ==
                    'Reported spend is unavailable for this period.',
          ),
          findsNWidgets(hasOutcome ? 5 : 0),
        );
        final selectedTile = find.byWidgetPredicate(
          (widget) => widget is CheckboxListTile && widget.value == true,
        );
        expect(selectedTile, findsOneWidget);
        await tester.ensureVisible(selectedTile);
        await tester.tap(selectedTile);
        await tester.pump();
        expect(saved, isEmpty);
      }
    });
  }

  testWidgets('saved unavailable Extra usage stays removable', (tester) async {
    const selected = ['allowance.claude.claude-extra-usage'];
    final snapshots = <DashboardSnapshot?>[
      null,
      DashboardSnapshot.empty(),
      for (final percent in [null, -1.0, double.nan, double.infinity])
        DashboardSnapshot.fromJson({
          ...DashboardSnapshot.empty().toJson(),
          'accounts': [
            {
              'accountId': 'claude-local',
              'provider': 'claude',
              'connection': 'anthropic.plan',
              'status': 'ok',
              'credits': <Object>[],
              'buckets': <Object>[],
              'modelBreakdown': <Object>[],
              for (final period in ['today', 'week', 'month'])
                period: BudgetState.unknownPeriod(period).toJson(),
              'allowances': [
                {
                  'id': 'claude-extra-usage',
                  'status': 'ok',
                  'source': 'purchased',
                  'label': 'Extra usage',
                  'usedPercent': percent,
                  'limit': null,
                },
              ],
            },
          ],
        }),
    ];
    for (final data in snapshots) {
      List<String>? saved;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: WidgetScreen(
              snapshot: data,
              preferences: const PhoneWidgetPreferences(selectedIds: selected),
              onPreferencesChanged: (update) async {
                saved =
                    update(
                      const PhoneWidgetPreferences(selectedIds: selected),
                    ).selectedIds;
              },
              onRefresh: () async {},
            ),
          ),
        ),
      );
      final row = find.byWidgetPredicate(
        (widget) => widget is CheckboxListTile && widget.value == true,
      );
      expect(row, findsOneWidget);
      expect(tester.widget<CheckboxListTile>(row).onChanged, isNotNull);
      await tester.ensureVisible(row);
      await tester.tap(row);
      await tester.pump();
      expect(saved, isEmpty);
    }
  });

  testWidgets('one heading per kind, one per connection, rows under them', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: CatalogOutline(
              catalog: [
                metric('allowance.codex.codex-weekly', 'Weekly plan'),
                metric('budget.openai.plan.today', 'Today'),
                metric('budget.anthropic.platform.week', 'Week'),
              ],
              rowBuilder: (_, title) => ListTile(title: Text(title)),
            ),
          ),
        ),
      ),
    );

    // The plan allowance and the plan budget are the same subscription, so they
    // share one heading rather than appearing as two connections.
    expect(find.text('Plan'), findsOneWidget);
    expect(find.text('Codex'), findsOneWidget);
    expect(find.text('Platform'), findsOneWidget);
    expect(find.text('Anthropic'), findsOneWidget);

    // Rows keep only what tells them apart under that heading.
    expect(find.text('Weekly plan'), findsOneWidget);
    expect(find.text('Today'), findsOneWidget);
    expect(find.text('Week'), findsOneWidget);

    // Plan before Platform whatever order the catalog was built in: the
    // subscription is what a reader came to check.
    expect(
      tester.getTopLeft(find.text('Plan')).dy,
      lessThan(tester.getTopLeft(find.text('Platform')).dy),
    );
  });

  testWidgets('the declared kind order does not follow the catalog', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: CatalogOutline(
              // Platform first here, and it still lands second.
              catalog: [
                metric('budget.anthropic.platform.week', 'Week'),
                metric('allowance.codex.codex-weekly', 'Weekly plan'),
              ],
              rowBuilder: (_, title) => ListTile(title: Text(title)),
            ),
          ),
        ),
      ),
    );

    expect(
      tester.getTopLeft(find.text('Plan')).dy,
      lessThan(tester.getTopLeft(find.text('Platform')).dy),
    );
  });
}
