import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:ward_pulse_phone/dashboard/dashboard_models.dart';
import 'package:ward_pulse_phone/providers/provider_connection.dart';
import 'package:ward_pulse_phone/settings/watch_ring_preferences.dart';
import 'package:ward_pulse_phone/sync/credit_request_runway.dart';
import 'package:ward_pulse_phone/widget/phone_widget_preferences.dart';

import 'budget_declarations_test_support.dart';
import 'selected_data_freshness_test_support.dart';

void main() {
  setUp(injectBudgetDeclarations);
  final snapshot = DashboardSnapshot.fromJsonString(
    File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
  );

  test('dated metric selection fits six widget rows and two watch pairs', () {
    // Generated seed-280 IDs; Rust owns the detailed percentage/date assertions.
    final source = _threePairSnapshot(fableUsed: 36.9).toJson();
    final codex = (source['accounts'] as List).first as Map<String, dynamic>;
    (codex['allowances'] as List).add(
      _purchasedAllowance('codex-purchased-credits', remaining: 1200),
    );
    final dashboard = DashboardSnapshot.fromJson(source);
    const widgetIds = [
      'allowance.codex.codex-primary',
      'allowance.claude.claude-five-hour',
      'allowance.claude.claude-seven-day',
      claudeFableRingId,
      cursorOwnPoolId,
      cursorOtherPoolId,
    ];
    expect(
      resolvePhoneWidgetMetrics(
        dashboard,
        const PhoneWidgetPreferences(selectedIds: widgetIds),
      ).map((ring) => ring.id),
      widgetIds,
    );
    expect(purchasedCreditsRemainingForProvider(dashboard, 'codex'), 1200);
    const selected = [
      codexPlanRingId,
      claudePlanRingId,
      claudeFableRingId,
      cursorOwnPoolId,
      cursorOtherPoolId,
    ];
    expect(watchRingCapacityReason(selected), isNull);
    final bands = pairWatchRings(
      resolveWatchRings(
        dashboard,
        const WatchRingPreferences(selectedIds: selected),
      ),
    );
    expect(bands, hasLength(3));
    expect(bands.where((band) => band.$2 != null), hasLength(2));
  });

  test('mock accounts offer no rings at all', () {
    expect(watchRingCatalog(snapshot), isEmpty);
    expect(watchRingCatalog(null), isEmpty);
  });

  test('saved Plan windows only use slots while eligible', () {
    const antigravity = 'google.antigravity.plan';
    const gemini = 'google.gemini-apps.plan';
    const fiveHour = 'allowance.$antigravity.five-hour';
    const weekly = 'allowance.$antigravity.weekly';
    const geminiFiveHour = 'allowance.$gemini.five-hour';
    const ids = [fiveHour, weekly, geminiFiveHour];
    const watch = WatchRingPreferences(selectedIds: ids);
    const widget = PhoneWidgetPreferences(selectedIds: ids);
    final sibling = freshnessAccount(
      'google',
      gemini,
      allowances: [
        freshnessAllowance('five-hour'),
        freshnessAllowance('weekly'),
      ],
    );
    final unknown = freshnessSnapshot([sibling]);
    final undeclaredOnly = freshnessSnapshot([
      sibling,
      freshnessAccount(
        'google',
        antigravity,
        allowances: [freshnessAllowance('undeclared-window')],
      ),
    ]);
    final weeklyOnly = freshnessSnapshot([
      sibling,
      freshnessAccount(
        'google',
        antigravity,
        status: ProviderStatus.unknown,
        allowances: [freshnessAllowance('weekly', usedPercent: null)],
      ),
    ]);
    final restored = freshnessSnapshot([
      sibling,
      freshnessAccount(
        'google',
        antigravity,
        status: ProviderStatus.unknown,
        allowances: [
          freshnessAllowance('weekly', usedPercent: null),
          freshnessAllowance('five-hour', usedPercent: null),
        ],
      ),
    ]);

    for (final (snapshot, active) in [
      (unknown, ids),
      (undeclaredOnly, ids),
      (weeklyOnly, const [weekly, geminiFiveHour]),
      (weeklyOnly.withStaleStatus(), const [weekly, geminiFiveHour]),
      (restored, ids),
    ]) {
      expect(watchRingSelectionIds(snapshot, watch), active);
      expect(watchRingSlotCost(ids, snapshot: snapshot), active.length);
      expect(widget.slotIds(snapshot: snapshot), active);
      expect(watch.migratedIds, ids);
      expect(widget.storedIds, ids);
    }
    expect(
      watchRingCapacityReason([...ids, cursorOwnPoolId], snapshot: weeklyOnly),
      isNull,
    );
  });

  test(
    'a declared pool keeps its saved identity when its reading recovers',
    () {
      final snapshot = _threePairSnapshot();
      final cursor = snapshot.accounts.singleWhere(
        (account) => account.source == ProviderConnections.cursorPlan,
      );
      final missing = {
        ...cursor.toJson(),
        'allowances': [
          for (final allowance in cursor.allowances)
            {
              ...allowance.toJson(),
              if (allowance.id == 'cursor-plan-other') 'usedPercent': null,
            },
        ],
      };
      final unavailable = snapshot.withAccounts([
        ProviderSnapshot.fromJson(missing),
      ]);
      const watch = WatchRingPreferences(selectedIds: [cursorOtherPoolId]);
      const widget = PhoneWidgetPreferences(selectedIds: [cursorOtherPoolId]);
      final offered = watchRingCatalog(
        unavailable,
      ).singleWhere((metric) => metric.id == cursorOtherPoolId);
      expect(offered.label, 'Other Models');
      expect(offered.isAvailable, isFalse);
      expect(watchRingSelectionIds(unavailable, watch), [cursorOtherPoolId]);
      expect(resolveWatchRings(unavailable, watch), isEmpty);
      final widgetMetric = phoneWidgetCatalog(
        unavailable,
      ).singleWhere((metric) => metric.id == cursorOtherPoolId);
      expect(widgetMetric.isAvailable, isFalse);
      expect(resolvePhoneWidgetMetrics(unavailable, widget), isEmpty);
      expect(resolveWatchRings(snapshot, watch).single.id, cursorOtherPoolId);
      expect(
        resolvePhoneWidgetMetrics(snapshot, widget).single.isAvailable,
        isTrue,
      );
    },
  );

  test('offers exactly the declared Anthropic budget periods', () {
    final json = _planAndBudgetSnapshot().toJson();
    final platform = (json['accounts'] as List).last as Map<String, dynamic>;
    platform['budgetCoverageEndExclusive'] = '2026-07-19T00:00:00Z';
    final catalog = watchRingCatalog(
      DashboardSnapshot.fromJson(json),
      budgetDeclarations: shippedBudgetDeclarations,
    );

    // No Today row despite the reported Today spend: Anthropic declares none.
    expect(catalog.map((ring) => ring.id), [
      'allowance.codex.weekly-primary',
      'budget.anthropic.platform.week',
      'budget.anthropic.platform.month',
    ]);
    final week = catalog[1];
    expect(week.isAvailable, isFalse);
    expect(week.unavailableReason, contains('Reported spend'));
    // A sentence-style reason takes the cutoff as its own sentence.
    expect(
      week.catalogSubtitle,
      'Reported spend is unavailable for this period. Through 2026-07-18 UTC.',
    );
    expect(week.catalogTitle, 'Anthropic platform · Week');
    expect(catalog.last.isAvailable, isTrue);
    // Completed-day spend names the last UTC day it counts.
    expect(
      catalog.last.catalogSubtitle,
      '60% left · ${ProviderStatus.ok.label} · Through 2026-07-18 UTC',
    );
    expect(catalog.first.catalogSubtitle, isNot(contains('Through')));
  });

  test(
    'Cursor calendar budget IDs and saved choices survive unavailable periods',
    () {
      const todayId = 'budget.cursor.platform.today';
      const weekId = 'budget.cursor.platform.week';
      const monthId = 'budget.cursor.platform.month';
      const selected = WatchRingPreferences(selectedIds: [monthId, weekId]);
      for (final (spent, limit, reason) in <(Money?, Money?, String?)>[
        (
          null,
          const Money(minorUnits: 10000, currency: 'USD'),
          'Reported spend',
        ),
        (
          const Money(minorUnits: 0, currency: 'USD'),
          null,
          'Set this period’s limit',
        ),
        (
          const Money(minorUnits: 0, currency: 'USD'),
          const Money(minorUnits: 0, currency: 'USD'),
          'positive limit in USD',
        ),
        (
          const Money(minorUnits: 0, currency: 'USD'),
          const Money(minorUnits: 10000, currency: 'EUR'),
          'positive limit in USD',
        ),
        (
          const Money(minorUnits: 0, currency: 'USD'),
          const Money(minorUnits: 10000, currency: 'USD'),
          null,
        ),
      ]) {
        final json = _planAndBudgetSnapshot().toJson();
        final account = (json['accounts'] as List).last as Map<String, dynamic>;
        account['provider'] = 'cursor';
        account['connection'] = 'cursor.platform';
        account['accountId'] = 'cursor-platform';
        account['today'] = {
          ..._spentBudget('today', usedPercent: 0),
          'spent': spent?.toJson(),
          'limit': limit?.toJson(),
        };
        final snapshot = DashboardSnapshot.fromJson(json);
        final catalog =
            watchRingCatalog(snapshot)
                .where((metric) => metric.id.startsWith('budget.cursor.'))
                .toList();
        expect(catalog.map((metric) => metric.id), [todayId, weekId, monthId]);
        expect(catalog.first.isAvailable, reason == null);
        expect(catalog.first.usedPercent, reason == null ? 0 : null);
        expect(
          catalog.first.unavailableReason,
          reason == null ? isNull : contains(reason),
        );
        expect(catalog[1].unavailableReason, contains('Reported spend'));
        expect(catalog.last.limit?.minorUnits, 10000);
        expect(catalog.last.usedPercent, 40);
        expect(watchRingSelectionIds(snapshot, selected), selected.selectedIds);
        expect(
          resolveWatchRings(snapshot, selected).map((metric) => metric.id),
          [monthId],
        );
        expect(
          resolveWatchRings(
            snapshot,
            const WatchRingPreferences(selectedIds: []),
          ),
          isEmpty,
        );
      }
      final failed = DashboardSnapshot.empty().withReportingOutcomes([
        const ConnectionReportingOutcome(
          connection: ProviderConnections.cursorPlatform,
          category: ReportingOutcomeCategory.transientFailure,
          source: ReportingOutcomeSource.live,
        ),
      ]);
      final cold = watchRingCatalog(
        null,
        reportingOutcomes: failed.reportingOutcomes,
      );
      expect(cold.map((metric) => metric.id), [todayId, weekId, monthId]);
      expect(cold.every((metric) => !metric.isAvailable), isTrue);
      expect(watchRingSelectionIds(failed, selected), selected.selectedIds);
      expect(resolveWatchRings(failed, selected), isEmpty);
      expect(
        watchRingSelectionIds(failed, const WatchRingPreferences()),
        isEmpty,
      );
      expect(
        phoneWidgetCatalog(
          null,
          reportingOutcomes: failed.reportingOutcomes,
        ).map((metric) => metric.id),
        [todayId, weekId, monthId],
      );
    },
  );

  test('budget percentages need reported spend and a usable ceiling', () {
    final cases = <(Money?, Money?, double, String?)>[
      (
        null,
        const Money(minorUnits: 10000, currency: 'USD'),
        40,
        'Reported spend',
      ),
      (
        const Money(minorUnits: 4000, currency: 'USD'),
        null,
        40,
        // The reason names the budget entry, not the alert dialog.
        'Set this period’s limit under Providers · Budget limits',
      ),
      (
        const Money(minorUnits: 4000, currency: 'USD'),
        const Money(minorUnits: 0, currency: 'USD'),
        40,
        'positive limit in USD',
      ),
      (
        const Money(minorUnits: 4000, currency: 'USD'),
        const Money(minorUnits: 10000, currency: 'EUR'),
        40,
        'positive limit in USD',
      ),
      (
        const Money(minorUnits: 0, currency: 'USD'),
        const Money(minorUnits: 10000, currency: 'USD'),
        0,
        null,
      ),
    ];
    for (final (spent, limit, usedPercent, reason) in cases) {
      final json = _planAndBudgetSnapshot().toJson();
      // OpenAI Platform declares Today, so the row stays even without spend.
      final account =
          (json['accounts'] as List)[1] as Map<String, dynamic>
            ..['accountId'] = 'openai-platform'
            ..['provider'] = 'openai'
            ..['connection'] = 'openai.platform';
      account['today'] = {
        ..._spentBudget('today', usedPercent: usedPercent),
        'spent': spent?.toJson(),
        'limit': limit?.toJson(),
        'remaining': null,
      };
      final catalog = watchRingCatalog(
        DashboardSnapshot.fromJson(json),
        budgetDeclarations: shippedBudgetDeclarations,
      );
      final today = catalog.singleWhere(
        (metric) => metric.id == 'budget.openai.platform.today',
      );
      expect(today.isAvailable, reason == null);
      expect(today.usedPercent, reason == null ? usedPercent : null);
      expect(today.limit?.toJson(), limit?.toJson());
      expect(
        today.unavailableReason,
        reason == null ? isNull : contains(reason),
      );
    }
  });

  test(
    'cold reporting failures retain removable budget IDs without plan rows',
    () {
      final declarations = shippedBudgetDeclarations;
      final failed = DashboardSnapshot.empty().withReportingOutcomes([
        for (final connection in [
          ProviderConnections.anthropicPlatform,
          ProviderConnections.openAiPlatform,
        ])
          ConnectionReportingOutcome(
            connection: connection,
            category: ReportingOutcomeCategory.accessDenied,
            source: ReportingOutcomeSource.live,
          ),
      ]);
      final catalog = watchRingCatalog(
        failed,
        budgetDeclarations: declarations,
      );
      final withoutSnapshot = watchRingCatalog(
        null,
        reportingOutcomes: failed.reportingOutcomes,
        budgetDeclarations: declarations,
      );
      final widgetCatalog = phoneWidgetCatalog(
        null,
        reportingOutcomes: failed.reportingOutcomes,
        budgetDeclarations: declarations,
      );
      expect(
        withoutSnapshot.map((metric) => metric.id),
        catalog.map((metric) => metric.id),
      );
      expect(
        widgetCatalog.map((metric) => metric.id),
        catalog.map((metric) => metric.id),
      );
      // Every declared period, and only those: Anthropic has no Today.
      expect(catalog.map((metric) => metric.id), [
        'budget.openai.platform.today',
        'budget.openai.platform.week',
        'budget.openai.platform.month',
        'budget.anthropic.platform.week',
        'budget.anthropic.platform.month',
      ]);
      expect(catalog.every((metric) => !metric.isAvailable), isTrue);
      expect(catalog.map((metric) => metric.unavailableReason).toSet(), {
        'Reported spend is unavailable for this period.',
      });
      const selected = WatchRingPreferences(
        selectedIds: ['budget.anthropic.platform.week'],
      );
      expect(
        watchRingSelectionIds(
          failed,
          selected,
          budgetDeclarations: declarations,
        ),
        selected.selectedIds,
      );
      expect(
        resolveWatchRings(failed, selected, budgetDeclarations: declarations),
        isEmpty,
      );
      expect(
        watchRingSelectionIds(
          failed,
          const WatchRingPreferences(),
          budgetDeclarations: declarations,
        ),
        isEmpty,
      );
      expect(
        watchRingSelectionIds(
          failed,
          const WatchRingPreferences(selectedIds: []),
          budgetDeclarations: declarations,
        ),
        isEmpty,
      );

      // A legacy OpenAI account without a connection key answers for the
      // failed source: its known spend replaces the placeholder row.
      final legacy =
          snapshot.primaryAccount!.toJson()
            ..remove('connection')
            ..['accountId'] = 'openai-legacy'
            ..['provider'] = 'openai'
            ..['allowances'] = <Object>[]
            ..['buckets'] = <Object>[]
            ..['modelBreakdown'] = <Object>[]
            ..['today'] = _spentBudget('today')
            ..['week'] = _reportsNothingBudget('week')
            ..['month'] = _reportsNothingBudget('month');
      final legacySnapshot = DashboardSnapshot.fromJson(
        failed.toJson()..['accounts'] = [legacy],
      );
      final withLegacy = legacySnapshot.withReportingOutcomes(
        failed.reportingOutcomes,
      );
      for (final rows in [
        watchRingCatalog(withLegacy, budgetDeclarations: declarations),
        phoneWidgetCatalog(withLegacy, budgetDeclarations: declarations),
      ]) {
        final openAi = [
          for (final metric in rows)
            if (metric.id.startsWith('budget.openai.')) metric,
        ];
        expect(openAi.map((metric) => metric.id), [
          'budget.openai.platform.today',
          'budget.openai.platform.week',
          'budget.openai.platform.month',
        ]);
        expect(openAi.first.spent?.minorUnits, 4000);
        expect(openAi.first.account?.accountId, 'openai-legacy');
        expect(openAi.first.unavailableReason, contains('Budget limits'));
        expect(openAi[1].unavailableReason, contains('Reported spend'));
      }
    },
  );

  test('defaults to the first available percent metrics when unset', () {
    final rings = resolveWatchRings(
      _planAndBudgetSnapshot(),
      const WatchRingPreferences(),
    );

    // Plan windows first; a budget ring without a limit is not a candidate.
    expect(rings.map((ring) => ring.id), [
      'allowance.codex.weekly-primary',
      'budget.anthropic.platform.month',
    ]);
    expect(rings.every((ring) => ring.usedPercent != null), isTrue);
  });

  test('honors an explicit empty selection', () {
    final rings = resolveWatchRings(
      _planAndBudgetSnapshot(),
      const WatchRingPreferences(selectedIds: []),
    );

    expect(rings, isEmpty);
  });

  test('keeps selection order and drops unavailable ids', () {
    final rings = resolveWatchRings(
      _planAndBudgetSnapshot(),
      const WatchRingPreferences(
        selectedIds: [
          'budget.anthropic.platform.month',
          'missing',
          'allowance.codex.weekly-primary',
        ],
      ),
    );

    expect(rings.map((ring) => ring.id), [
      'budget.anthropic.platform.month',
      'allowance.codex.weekly-primary',
    ]);
  });

  test('keeps invalid stored ids for correction instead of trimming', () {
    const preferences = WatchRingPreferences(
      selectedIds: ['a', 'b', 'c', 'd', 'e'],
    );

    expect(preferences.migratedIds, preferences.selectedIds);
    expect(
      watchRingCapacityReason(preferences.migratedIds),
      contains('3 bands'),
    );
  });

  test('the surface keeps four rings when they are three bands', () {
    final withPair = _cursorPairAndCodexSnapshot();
    const picked = WatchRingPreferences(
      selectedIds: [
        cursorOwnPoolId,
        cursorOtherPoolId,
        'allowance.codex.weekly-primary',
      ],
    );

    final surface = orderWatchRingsForSurface(
      resolveWatchRings(withPair, picked),
      snapshot: withPair,
    );
    // Cutting at three rings dropped a pool and the band arrived undivided.
    expect(surface.map((ring) => ring.id), contains(cursorOwnPoolId));
    expect(surface.map((ring) => ring.id), contains(cursorOtherPoolId));
    final packed = pairWatchRings(surface);
    // Two bands: Codex is tighter and sorts first, the pair follows whole.
    expect(packed.length, 2);
    expect(packed.last.$1.id, cursorOwnPoolId);
    expect(packed.last.$2?.id, cursorOtherPoolId);
  });

  test('a saved budget of a source no connection names uses no slot', () {
    // Earlier builds could save this key for a legacy OpenAI account.
    const legacy = 'budget.openai.legacy.today';
    const ids = [legacy, 'budget.openai.platform.today'];
    final declarations = shippedBudgetDeclarations;

    expect(
      isUndeclaredBudgetRing(legacy, budgetDeclarations: declarations),
      isTrue,
    );
    expect(watchRingSlotCost(ids, budgetDeclarations: declarations), 1);
    expect(const WatchRingPreferences(selectedIds: ids).migratedIds, ids);
    const widget = PhoneWidgetPreferences(selectedIds: ids);
    expect(widget.storedIds, ids);
    expect(widget.slotIds(budgetDeclarations: declarations), [ids.last]);
  });

  test(
    'migration preserves an over-capacity selection including both halves',
    () {
      const crowded = WatchRingPreferences(
        selectedIds: [
          'allowance.claude.plan',
          'budget.anthropic.platform.week',
          cursorOwnPoolId,
          'budget.anthropic.platform.today',
          cursorOtherPoolId,
        ],
      );

      final saved = crowded.migratedIds;
      expect(saved, [
        'allowance.claude.plan',
        'budget.anthropic.platform.week',
        cursorOwnPoolId,
        'budget.anthropic.platform.today',
        cursorOtherPoolId,
      ]);
      // Undeclared Anthropic Today stays saved but uses no band.
      expect(
        watchRingSlotCost(saved, budgetDeclarations: shippedBudgetDeclarations),
        3,
      );
      expect(
        watchRingCapacityReason(
          saved,
          budgetDeclarations: shippedBudgetDeclarations,
        ),
        isNull,
      );
      final withMonth =
          WatchRingPreferences(
            selectedIds: [...saved, 'budget.anthropic.platform.month'],
          ).migratedIds;
      expect(withMonth, containsAll([cursorOwnPoolId, cursorOtherPoolId]));
      expect(
        watchRingSlotCost(
          withMonth,
          budgetDeclarations: shippedBudgetDeclarations,
        ),
        4,
      );
      expect(
        watchRingCapacityReason(
          withMonth,
          budgetDeclarations: shippedBudgetDeclarations,
        ),
        contains('3 bands'),
      );
    },
  );

  test('a pair leaves room for a third band', () {
    // Four rows, three bands: counting ids instead of bands cut the last tick,
    // so the third arc could never be chosen once a pair was.
    const withPair = WatchRingPreferences(
      selectedIds: [
        cursorOwnPoolId,
        cursorOtherPoolId,
        'allowance.claude.plan',
        'budget.anthropic.platform.week',
      ],
    );

    expect(withPair.clampedIds, withPair.selectedIds);
    expect(watchRingSlotCost(withPair.migratedIds), 3);
  });

  WatchRingMetric ring(String id, double used) => WatchRingMetric(
    id: id,
    label: id,
    usedPercent: used,
    status: ProviderStatus.ok,
  );

  test('Fable keeps its own catalogue row, title and weekly subtitle', () {
    final catalog = watchRingCatalog(_threePairSnapshot());
    final claude = catalog.singleWhere((ring) => ring.id == claudePlanRingId);
    final fable = catalog.singleWhere((ring) => ring.id == claudeFableRingId);
    expect(claude.catalogTitle, 'Claude plan');
    expect(claude.label, '5h');
    expect(claude.usedPercent, 40);
    expect(fable.catalogTitle, 'Claude · Fable');
    expect(fable.catalogSubtitle, 'Fable weekly · 10% left · OK');
    expect(fable.usedPercent, 90);
    expect(
      migrateWatchRingSelectedIds([
        claudeFableRingId,
        claudePlanRingId,
        claudeFableRingId,
      ]),
      [claudeFableRingId, claudePlanRingId],
    );
  });

  for (final innerIsTighter in [true, false]) {
    test(
      'Claude stays inside Fable when tighter half changes: $innerIsTighter',
      () {
        final claude = ring(claudePlanRingId, innerIsTighter ? 100 : 10);
        final fable = ring(claudeFableRingId, innerIsTighter ? 10 : 100);
        final middle = ring(codexPlanRingId, 50);
        final surface = orderWatchRingsForSurface([middle, fable, claude]);
        expect(pairWatchRings(surface), [(claude, fable), (middle, null)]);
        for (final half in [claude, fable]) {
          expect(pairWatchRings([half]), [(half, null)]);
        }
      },
    );
  }

  test(
    'defaults admit catalogue order and reject the third pair completion',
    () {
      final dashboard = _threePairSnapshot();
      final selected = watchRingSelectionIds(
        dashboard,
        const WatchRingPreferences(),
      );
      expect(selected, [
        codexPlanRingId,
        codexSparkRingId,
        cursorOwnPoolId,
        cursorOtherPoolId,
        claudePlanRingId,
      ]);
      expect(watchRingCapacityReason(selected), isNull);
      expect(watchRingSlotCost([...selected, claudeFableRingId]), 3);
      expect(
        watchRingCapacityReason([...selected, claudeFableRingId]),
        contains('two paired bands'),
      );
      // Surface ordering must not conceal an invalid explicit selection.
      final explicit = WatchRingPreferences(
        selectedIds: [...selected, claudeFableRingId],
      );
      final ordered = orderWatchRingsForSurface(
        resolveWatchRings(dashboard, explicit),
      );
      expect(ordered, hasLength(6));
      expect(watchRingSelectionIds(dashboard, explicit), explicit.selectedIds);
      expect(
        watchRingPayloadSubtitle(dashboard, explicit),
        contains('correct ring choices'),
      );
    },
  );

  test(
    'capacity counts saved unknown halves without treating them as zero',
    () {
      final dashboard = _threePairSnapshot(fableUsed: null);
      const preferences = WatchRingPreferences(
        selectedIds: [claudePlanRingId, claudeFableRingId],
      );
      final fable = watchRingCatalog(
        dashboard,
      ).singleWhere((ring) => ring.id == claudeFableRingId);
      expect(fable.isAvailable, isFalse);
      expect(fable.usedPercent, isNull);
      expect(
        watchRingSelectionIds(dashboard, preferences),
        preferences.selectedIds,
      );
      expect(
        resolveWatchRings(dashboard, preferences).single.id,
        claudePlanRingId,
      );
      final zero = watchRingCatalog(
        _threePairSnapshot(fableUsed: 100),
      ).singleWhere((ring) => ring.id == claudeFableRingId);
      expect(zero.isAvailable, isTrue);
      expect(zero.remainingPercent, 0);
      expect(
        watchRingCapacityReason([
          codexPlanRingId,
          codexSparkRingId,
          cursorOwnPoolId,
          cursorOtherPoolId,
          claudePlanRingId,
          claudeFableRingId,
        ]),
        contains('two paired bands'),
      );
    },
  );

  test(
    'secure preferences preserve invalid choices through partial correction',
    () async {
      const key = 'wardpulse.watch.ringIds';
      const ids = [
        codexPlanRingId,
        codexSparkRingId,
        cursorOwnPoolId,
        cursorOtherPoolId,
        claudePlanRingId,
        claudeFableRingId,
        'missing',
      ];
      FlutterSecureStorage.setMockInitialValues({key: jsonEncode(ids)});
      const storage = FlutterSecureStorage();
      final store = SecureWatchRingPreferenceStore(storage: storage);
      expect((await store.read()).selectedIds, ids);
      expect(jsonDecode((await storage.read(key: key))!), ids);
      final corrected = ids.where((id) => id != 'missing').toList();
      await store.write(WatchRingPreferences(selectedIds: corrected));
      expect((await store.read()).selectedIds, corrected);
      expect(watchRingCapacityReason(corrected), contains('two paired bands'));
    },
  );

  for (final innerIsTighter in [true, false]) {
    test('pairs Cursor inner-first when inner is tighter: $innerIsTighter', () {
      final inner = ring(cursorOwnPoolId, innerIsTighter ? 90 : 10);
      final outer = ring(cursorOtherPoolId, innerIsTighter ? 10 : 90);
      final tightest = ring('allowance.codex.codex-primary', 95);
      final middle = ring(claudePlanRingId, 40);
      final packed = pairWatchRings(
        orderWatchRingsForSurface([inner, outer, middle, tightest]),
      );

      // The pair follows the tighter half, but its internal order never swaps.
      expect(packed, [(tightest, null), (inner, outer), (middle, null)]);
    });
  }

  for (final id in [cursorOwnPoolId, cursorOtherPoolId]) {
    test('a lone $id is an ordinary ring', () {
      final single = ring(id, 10);
      expect(pairWatchRings([single]), [(single, null)]);
      expect(watchRingSlotCost([id]), 1);
    });
  }

  test('packing an empty selection produces no bands', () {
    expect(pairWatchRings([]), isEmpty);
    expect(watchRingSlotCost([]), 0);
  });

  test('two pools cost one slot, one pool costs one too', () {
    // The pair is a band, not two rings: picking both spends a single slot, so
    // a third ring still fits (`WATCH_RING_DESIGN.md`, Split band).
    expect(watchRingSlotCost([cursorOwnPoolId, cursorOtherPoolId]), 1);
    expect(watchRingSlotCost([cursorOtherPoolId, cursorOwnPoolId]), 1);
    expect(watchRingSlotCost([cursorOwnPoolId]), 1);
    expect(
      watchRingSlotCost([
        cursorOwnPoolId,
        cursorOtherPoolId,
        'allowance.claude.plan',
        'budget.anthropic.platform.week',
      ]),
      3,
    );
  });

  test('surface order keeps exhausted first among known selected rings', () {
    const rings = [
      WatchRingMetric(
        id: 'a',
        label: 'A',
        usedPercent: 20,
        status: ProviderStatus.ok,
      ),
      WatchRingMetric(
        id: 'b',
        label: 'B',
        usedPercent: 100,
        status: ProviderStatus.ok,
      ),
      WatchRingMetric(
        id: 'c',
        label: 'C',
        usedPercent: 80,
        status: ProviderStatus.ok,
      ),
    ];

    expect(orderWatchRingsForSurface(rings).map((ring) => ring.id), [
      'b',
      'c',
      'a',
    ]);
  });

  test('missing and nonfinite metrics cannot become zero rings', () {
    final rings = [
      for (final value in [null, double.nan, double.infinity, -1.0, 100.0])
        WatchRingMetric(
          id: 'allowance.claude.$value',
          label: 'Claude',
          usedPercent: value,
          status: ProviderStatus.ok,
        ),
    ];
    final kept = orderWatchRingsForSurface(rings);
    expect(kept, hasLength(1));
    expect(kept.single.remainingPercent, 0);
  });

  test('equal plan percent prefers lower credit request runway', () {
    final dash = _twoPlanProvidersSnapshot(
      codexUsed: 40,
      claudeUsed: 40,
      codexCredits: 3,
      claudeCredits: 12,
    );
    final rings = orderWatchRingsForSurface([
      const WatchRingMetric(
        id: 'allowance.claude.plan',
        label: 'Weekly',
        usedPercent: 40,
        status: ProviderStatus.ok,
      ),
      const WatchRingMetric(
        id: 'allowance.codex.weekly-primary',
        label: 'Weekly plan',
        usedPercent: 40,
        status: ProviderStatus.ok,
      ),
    ], snapshot: dash);

    expect(rings.map((ring) => ring.id), [
      'allowance.codex.weekly-primary',
      'allowance.claude.plan',
    ]);
  });

  test(
    'unlimited credits do not win secondary tightness over finite runway',
    () {
      final dash = _twoPlanProvidersSnapshot(
        codexUsed: 50,
        claudeUsed: 50,
        codexCredits: 4,
        claudeUnlimitedPurchased: true,
      );
      final rings = orderWatchRingsForSurface([
        const WatchRingMetric(
          id: 'allowance.claude.plan',
          label: 'Weekly',
          usedPercent: 50,
          status: ProviderStatus.ok,
        ),
        const WatchRingMetric(
          id: 'allowance.codex.weekly-primary',
          label: 'Weekly plan',
          usedPercent: 50,
          status: ProviderStatus.ok,
        ),
      ], snapshot: dash);

      expect(rings.first.id, 'allowance.codex.weekly-primary');
    },
  );

  test('missing credits on both sides falls through to stable ring id', () {
    final dash = _twoPlanProvidersSnapshot(codexUsed: 50, claudeUsed: 50);
    final rings = orderWatchRingsForSurface([
      const WatchRingMetric(
        id: 'allowance.claude.plan',
        label: 'Weekly',
        usedPercent: 50,
        status: ProviderStatus.ok,
      ),
      const WatchRingMetric(
        id: 'allowance.codex.weekly-primary',
        label: 'Weekly plan',
        usedPercent: 50,
        status: ProviderStatus.ok,
      ),
    ], snapshot: dash);

    expect(rings.map((ring) => ring.id), [
      'allowance.claude.plan',
      'allowance.codex.weekly-primary',
    ]);
  });

  group('Codex plan collapse', () {
    AllowanceState window(String id, double? used) => AllowanceState.fromJson({
      ..._planAllowance(
        id: id,
        label:
            id.startsWith('spark')
                ? (id.endsWith('primary') ? 'Spark 5h' : 'Spark Weekly')
                : 'Weekly plan',
        usedPercent: used ?? 0,
        windowMinutes: 300,
      ),
      'usedPercent': used,
    });

    test(
      'limits collapse independently with stable titles and window subtitles',
      () {
        final rings = collapseCodexPlanRings([
          window('spark-secondary', 80),
          window('codex-primary', 30),
          window('spark-primary', 20),
          window('codex-secondary', 10),
        ]);
        expect(rings.map((r) => r.id), [codexPlanRingId, codexSparkRingId]);
        expect(rings.map((r) => r.usedPercent), [30, 80]);
        expect(rings.map((r) => r.catalogTitle), [
          'Codex plan',
          'Codex · Spark',
        ]);
        expect(rings.last.catalogSubtitle, 'Spark Weekly · 20% left · OK');
        final switched =
            collapseCodexPlanRings([
              window('spark-primary', 90),
              window('spark-secondary', 80),
            ]).single;
        expect(switched.catalogTitle, rings.last.catalogTitle);
        expect(switched.label, 'Spark 5h');
        expect(switched.catalogSubtitle, 'Spark 5h · 10% left · OK');
      },
    );

    test('empty, unavailable and exhausted limits follow Claude semantics', () {
      expect(collapseCodexPlanRings([]), isEmpty);
      final unavailable =
          collapseCodexPlanRings([
            window('codex-secondary', null),
            window('codex-primary', null),
          ]).single;
      expect(unavailable.id, codexPlanRingId);
      expect(unavailable.isAvailable, isFalse);
      expect(
        unavailable.unavailableReason,
        'This allowance has no percentage to show.',
      );
      final rings = collapseCodexPlanRings([
        window('codex-primary', 100),
        window('codex-secondary', 100),
        window('spark-primary', null),
        window('spark-secondary', 40),
      ]);
      expect(rings.map((r) => r.usedPercent), [100, 40]);
      expect(orderWatchRingsForSurface(rings).map((ring) => ring.id), [
        codexPlanRingId,
        codexSparkRingId,
      ]);
    });

    test('missing halves resolve to an ordinary surviving ring', () {
      for (final (mainUsed, sparkUsed, expected) in [
        (null, 40.0, codexSparkRingId),
        (40.0, null, codexPlanRingId),
      ]) {
        final source = _cursorPairAndCodexSnapshot();
        final codex =
            source.accounts.firstWhere((a) => a.provider == 'codex').toJson()
              ..['allowances'] = [
                window('codex-primary', mainUsed).toJson(),
                window('spark-primary', sparkUsed).toJson(),
              ];
        final dashboard = DashboardSnapshot.fromJson(
          source.toJson()..['accounts'] = [codex],
        );
        final bands = pairWatchRings(
          orderWatchRingsForSurface(
            resolveWatchRings(
              dashboard,
              const WatchRingPreferences(
                selectedIds: [codexPlanRingId, codexSparkRingId],
              ),
            ),
          ),
        );
        expect(bands.single.$1.id, expected);
        expect(bands.single.$2, isNull);
      }
    });

    test('known zero halves keep their paired identities and slot', () {
      for (final (mainUsed, sparkUsed) in [
        (100.0, 40.0),
        (40.0, 100.0),
        (100.0, 100.0),
      ]) {
        final source = _cursorPairAndCodexSnapshot();
        final codex =
            source.accounts.firstWhere((a) => a.provider == 'codex').toJson()
              ..['allowances'] = [
                window('codex-primary', mainUsed).toJson(),
                window('spark-primary', sparkUsed).toJson(),
              ];
        final dashboard = DashboardSnapshot.fromJson(
          source.toJson()..['accounts'] = [codex],
        );
        final bands = pairWatchRings(
          orderWatchRingsForSurface(
            resolveWatchRings(
              dashboard,
              const WatchRingPreferences(
                selectedIds: [codexPlanRingId, codexSparkRingId],
              ),
            ),
          ),
        );
        expect(bands, hasLength(1));
        expect(bands.single.$1.id, codexPlanRingId);
        expect(bands.single.$1.usedPercent, mainUsed);
        expect(bands.single.$2!.id, codexSparkRingId);
        expect(bands.single.$2!.usedPercent, sparkUsed);
      }
    });

    test('tightest windows include exhaustion and ties prefer primary', () {
      for (final reversed in [false, true]) {
        final windows = [
          window('spark-secondary', 50),
          window('spark-primary', 50),
        ];
        expect(
          collapseCodexPlanRings(
            reversed ? windows.reversed : windows,
          ).single.label,
          'Spark 5h',
        );
      }
      expect(
        collapseCodexPlanRings([
          window('spark-primary', 25),
          window('spark-secondary', 100),
        ]).single.usedPercent,
        100,
      );
      expect(
        collapseCodexPlanRings([
          window('spark-primary', 100),
          window('spark-secondary', 25),
        ]).single.label,
        'Spark 5h',
      );
    });
  });

  test(
    'Codex migration deduplicates before budgeting and preserves first order',
    () {
      const original = [
        'allowance.codex.spark-secondary',
        'allowance.codex.spark-primary',
        'allowance.codex.codex-secondary',
        'allowance.codex.codex-primary',
        cursorOtherPoolId,
        cursorPlanRingId,
        claudePlanRingId,
      ];
      const expected = [
        codexSparkRingId,
        codexPlanRingId,
        cursorOtherPoolId,
        cursorOwnPoolId,
        claudePlanRingId,
      ];
      expect(migrateWatchRingSelectedIds(original), expected);
      expect(migrateWatchRingSelectedIds(expected), expected);
      expect(
        const WatchRingPreferences(selectedIds: original).migratedIds,
        expected,
      );
      expect(watchRingPreferencesFromStoredIds(original).selectedIds, expected);
      expect(watchRingSlotCost(expected), 3);
      expect(const WatchRingPreferences().usesDefaults, isTrue);
      expect(watchRingPreferencesFromStoredIds([]).usesDefaults, isFalse);
    },
  );

  test(
    'secure preferences migrate on read and write without losing later bands',
    () async {
      const key = 'wardpulse.watch.ringIds';
      const original = [
        'allowance.codex.codex-primary',
        'allowance.codex.codex-secondary',
        'allowance.codex.spark-primary',
        'allowance.codex.spark-secondary',
        cursorOwnPoolId,
        cursorOtherPoolId,
        claudePlanRingId,
      ];
      const expected = [
        codexPlanRingId,
        codexSparkRingId,
        cursorOwnPoolId,
        cursorOtherPoolId,
        claudePlanRingId,
      ];
      FlutterSecureStorage.setMockInitialValues({key: jsonEncode(original)});
      const storage = FlutterSecureStorage();
      final store = SecureWatchRingPreferenceStore(storage: storage);
      expect((await store.read()).selectedIds, expected);
      expect(jsonDecode((await storage.read(key: key))!), expected);
      expect((await store.read()).selectedIds, expected);
      await store.write(const WatchRingPreferences(selectedIds: original));
      expect(jsonDecode((await storage.read(key: key))!), expected);
      await store.write(const WatchRingPreferences(selectedIds: []));
      expect((await store.read()).selectedIds, isEmpty);
      await store.write(const WatchRingPreferences());
      expect((await store.read()).usesDefaults, isTrue);
    },
  );

  for (final innerIsTighter in [false, true]) {
    test(
      'two pairs fit three bands with Codex inner-first: $innerIsTighter',
      () {
        final codex = ring(codexPlanRingId, innerIsTighter ? 80 : 20);
        final spark = ring(codexSparkRingId, innerIsTighter ? 20 : 80);
        final cursor = ring(cursorOwnPoolId, 90);
        final other = ring(cursorOtherPoolId, 10);
        final claude = ring(claudePlanRingId, 50);
        final packed = pairWatchRings(
          orderWatchRingsForSurface([spark, claude, other, codex, cursor]),
        );
        expect(packed, [(cursor, other), (codex, spark), (claude, null)]);
        for (final half in [codex, spark]) {
          expect(pairWatchRings([half]), [(half, null)]);
        }
      },
    );
  }

  group('Claude plan collapse', () {
    test('catalog exposes one Claude plan slot for multiple windows', () {
      final dash = _claudeCodexSnapshot(
        fiveHourUsed: 40,
        sevenDayUsed: 70,
        codexUsed: 10,
      );
      final ids = watchRingCatalog(dash).map((m) => m.id).toList();

      expect(ids.where((id) => id == claudePlanRingId), hasLength(1));
      expect(ids, isNot(contains('allowance.claude.claude-five-hour')));
      expect(ids, isNot(contains('allowance.claude.claude-seven-day')));
      expect(ids, contains('allowance.codex.weekly-primary'));
    });

    test('picks the tighter window and short Glance label', () {
      final dash = _claudeCodexSnapshot(
        fiveHourUsed: 40,
        sevenDayUsed: 70,
        codexUsed: 10,
      );
      final collapsed =
          collapseClaudePlanRing(
            dash.accounts.firstWhere((a) => a.provider == 'claude').allowances,
          )!;

      expect(collapsed.id, claudePlanRingId);
      expect(collapsed.label, 'Weekly');
      expect(collapsed.catalogTitle, 'Claude plan');
      expect(collapsed.catalogSubtitle, 'Weekly · 30% left · OK');
      expect(collapsed.usedPercent, 70);
    });

    test('exhausted 5h stays ahead of usable weekly until recovery', () {
      final blocked = _claudeCodexSnapshot(
        fiveHourUsed: 100,
        sevenDayUsed: 77,
        codexUsed: 10,
      );
      final selected = orderWatchRingsForSurface(
        resolveWatchRings(
          blocked,
          const WatchRingPreferences(
            selectedIds: [codexPlanRingId, claudePlanRingId],
          ),
        ),
      );
      expect(selected.first.id, claudePlanRingId);
      expect(selected.first.label, '5h');
      expect(selected.first.remainingPercent, 0);
      final recovered = _claudeCodexSnapshot(
        fiveHourUsed: 45,
        sevenDayUsed: 77,
        codexUsed: 10,
      );
      final next = watchRingCatalog(
        recovered,
      ).firstWhere((ring) => ring.id == claudePlanRingId);
      expect(next.label, 'Weekly');
      expect(next.remainingPercent, 23);
    });

    test('tie-break prefers 5h over weekly', () {
      final dash = _claudeCodexSnapshot(
        fiveHourUsed: 55,
        sevenDayUsed: 55,
        codexUsed: 10,
      );
      final collapsed =
          collapseClaudePlanRing(
            dash.accounts.firstWhere((a) => a.provider == 'claude').allowances,
          )!;

      expect(collapsed.label, '5h');
      expect(collapsed.usedPercent, 55);
    });

    test('keeps an exhausted weekly window as the tightest restriction', () {
      final dash = _claudeCodexSnapshot(
        fiveHourUsed: 40,
        sevenDayUsed: 100,
        codexUsed: 10,
      );
      final collapsed =
          collapseClaudePlanRing(
            dash.accounts.firstWhere((a) => a.provider == 'claude').allowances,
          )!;

      expect(collapsed.label, 'Weekly');
      expect(collapsed.usedPercent, 100);
    });

    test('migrates legacy Claude window ids to one plan slot', () {
      expect(
        migrateWatchRingSelectedIds([
          'budget.anthropic.platform.month',
          'allowance.claude.claude-five-hour',
          'allowance.claude.claude-seven-day',
          'allowance.codex.weekly-primary',
        ]),
        [
          'budget.anthropic.platform.month',
          claudePlanRingId,
          'allowance.codex.weekly-primary',
        ],
      );
    });

    test('surface has one Claude ring with Codex, not two', () {
      final dash = _claudeCodexSnapshot(
        fiveHourUsed: 40,
        sevenDayUsed: 70,
        codexUsed: 10,
      );
      final rings = orderWatchRingsForSurface(
        resolveWatchRings(
          dash,
          const WatchRingPreferences(
            selectedIds: [
              'allowance.codex.weekly-primary',
              'allowance.claude.claude-five-hour',
              'allowance.claude.claude-seven-day',
            ],
          ),
        ),
        snapshot: dash,
      );

      expect(rings.map((r) => r.id), [
        claudePlanRingId,
        'allowance.codex.weekly-primary',
      ]);
      expect(rings.map((r) => r.label), ['Weekly', 'Weekly plan']);
    });
  });

  test('drops retired purchased meter ring ids from prefs', () {
    expect(
      migrateWatchRingSelectedIds([
        'allowance.claude.claude-extra-usage',
        'allowance.cursor.cursor-plan-models',
        'allowance.cursor.cursor-on-demand',
        'allowance.codex.codex-purchased-credits',
      ]),
      // A pool id is a catalog row and survives as itself.
      [cursorOwnPoolId],
    );
  });

  test('a stored pair keeps both pools and still costs one slot', () {
    const stored = [cursorOwnPoolId, cursorOtherPoolId, claudePlanRingId];

    expect(migrateWatchRingSelectedIds(stored), stored);
    // Three ids, two bands: the budget for a third ring is untouched.
    expect(watchRingSlotCost(migrateWatchRingSelectedIds(stored)), 2);
  });

  test('the retired one-row id unfolds into the pools it stood for', () {
    // One build stored the pair as a single row; those users keep both pools.
    expect(migrateWatchRingSelectedIds([cursorPlanRingId, claudePlanRingId]), [
      cursorOwnPoolId,
      cursorOtherPoolId,
      claudePlanRingId,
    ]);
  });

  test('a stored selection of only retired ids reads back as unset', () {
    // Upgrade path: the summed budgets were the only rings a platform-only
    // user could pick, so an emptied selection must not mean "no rings".
    expect(
      watchRingPreferencesFromStoredIds([
        'budget.today',
        'budget.week',
      ]).usesDefaults,
      isTrue,
    );
    // Stored empty stays the user's explicit choice.
    expect(watchRingPreferencesFromStoredIds([]).selectedIds, isEmpty);
    expect(
      watchRingPreferencesFromStoredIds([
        'budget.today',
        'budget.anthropic.platform.month',
      ]).selectedIds,
      ['budget.anthropic.platform.month'],
    );
  });

  test('drops the retired summed budget ring ids from prefs', () {
    // The sum stood for no single connection, so there is no successor id.
    expect(
      migrateWatchRingSelectedIds([
        'budget.today',
        'budget.anthropic.platform.month',
        'budget.week',
        'budget.month',
      ]),
      ['budget.anthropic.platform.month'],
    );
  });

  test('includes Cursor Models and Other Models in watch ring catalog', () {
    final cursor = _asPlanConnection(
      Map<String, dynamic>.from(
        (snapshot.toJson()['accounts'] as List).first as Map,
      ),
      'cursor.plan',
    );
    cursor['provider'] = 'cursor';
    cursor['accountId'] = 'cursor-local';
    cursor['allowances'] = [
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
      {
        'id': 'cursor-on-demand',
        'source': 'purchased',
        'label': 'On-demand usage',
        'usedPercent': 45.0,
        'used': {'value': '4.50', 'unit': 'credits'},
        'limit': {'value': '10.00', 'unit': 'credits'},
        'remaining': {'value': '5.50', 'unit': 'credits'},
        'unlimited': false,
        'windowMinutes': null,
        'resetsAt': null,
        'status': 'ok',
      },
    ];
    final withCursor = DashboardSnapshot.fromJson({
      ...snapshot.toJson(),
      'accounts': [cursor],
      'todayTotal': {
        'period': 'today',
        'spent': null,
        'limit': null,
        'remaining': null,
        'usedPercent': null,
        'projectedTotal': null,
        'status': 'unknown',
        'statusExplanation': null,
      },
      'weekTotal': {
        'period': 'week',
        'spent': null,
        'limit': null,
        'remaining': null,
        'usedPercent': null,
        'projectedTotal': null,
        'status': 'unknown',
        'statusExplanation': null,
      },
      'monthTotal': {
        'period': 'month',
        'spent': null,
        'limit': null,
        'remaining': null,
        'usedPercent': null,
        'projectedTotal': null,
        'status': 'unknown',
        'statusExplanation': null,
      },
    });

    // Both pools are offered on their own: a band is shared only when the user
    // ticks both (`WATCH_RING_DESIGN.md`, Split band).
    final catalogIds =
        watchRingCatalog(withCursor).map((ring) => ring.id).toList();
    expect(catalogIds, contains(cursorOwnPoolId));
    expect(catalogIds, contains(cursorOtherPoolId));
    expect(catalogIds, isNot(contains(cursorPlanRingId)));
    expect(catalogIds, isNot(contains('allowance.cursor.cursor-on-demand')));

    final surface = orderWatchRingsForSurface(
      resolveWatchRings(withCursor, const WatchRingPreferences()),
      snapshot: withCursor,
    );
    // Exhausted Other Models remains selected; purchased on-demand is not a ring.
    expect(surface.map((ring) => ring.id), [
      'allowance.cursor.cursor-plan-other',
      'allowance.cursor.cursor-plan-models',
    ]);
  });

  test('a pool answers to the row the user ticked', () {
    final withPair = _cursorPairAndCodexSnapshot();
    const picked = WatchRingPreferences(selectedIds: [cursorOwnPoolId]);

    // The Watchface tab ticks catalog rows, so the selection speaks their ids.
    expect(watchRingSelectionIds(withPair, picked), [cursorOwnPoolId]);
    expect(resolveWatchRings(withPair, picked).map((ring) => ring.id), [
      cursorOwnPoolId,
    ]);
    // Unticking removes what was ticked; before this the screen looked for a
    // pool by an id the catalog never showed, and the ring lived on.
    final left = [...watchRingSelectionIds(withPair, picked)]
      ..remove(cursorOwnPoolId);
    expect(left, isEmpty);
  });

  test('the band is shared only when both pools are ticked', () {
    final withPair = _cursorPairAndCodexSnapshot();
    const both = WatchRingPreferences(
      selectedIds: [cursorOwnPoolId, cursorOtherPoolId],
    );

    // Two rows, one band: the payload packs them into a single entry.
    final packed = pairWatchRings(resolveWatchRings(withPair, both));
    expect(packed.length, 1);
    expect(packed.single.$1.id, cursorOwnPoolId);
    expect(packed.single.$2?.id, cursorOtherPoolId);

    // One pool alone stays an ordinary ring, undivided.
    const own = WatchRingPreferences(selectedIds: [cursorOwnPoolId]);
    final alone = pairWatchRings(resolveWatchRings(withPair, own));
    expect(alone.single.$2, isNull);
  });

  test('the payload preview counts a pair as one band', () {
    final withPair = _cursorPairAndCodexSnapshot();

    // Three pools, two bands, three payload entries would be wrong: the pair is
    // one entry and one slot, named by the row the user checked.
    expect(
      watchRingPayloadSubtitle(withPair, const WatchRingPreferences()),
      '2 rings · Codex · Weekly plan, Cursor plan',
    );

    // Alone, a pair reads like any single band — through its tighter half.
    expect(
      watchRingPayloadSubtitle(
        withPair,
        const WatchRingPreferences(
          selectedIds: [cursorOwnPoolId, cursorOtherPoolId],
        ),
      ),
      'Cursor plan 53% left',
    );
  });

  test('catalog titles name the family without repeating it', () {
    WatchRingMetric metric(String id, String label) => WatchRingMetric(
      id: id,
      label: label,
      usedPercent: 10,
      status: ProviderStatus.ok,
    );

    // The collision this exists for: one `Weekly plan` per provider.
    expect(
      metric('allowance.codex.weekly-primary', 'Weekly plan').catalogTitle,
      'Codex · Weekly plan',
    );
    expect(
      metric('allowance.claude.claude-seven-day', 'Weekly plan').catalogTitle,
      'Claude · Weekly plan',
    );

    // Already opens with its family.
    expect(
      metric(
        'allowance.cursor.cursor-plan-models',
        'Cursor Models',
      ).catalogTitle,
      'Cursor Models',
    );
    // A budget ring names its connection: three `Month` rows are ambiguous.
    expect(
      metric('budget.anthropic.platform.month', 'Month').catalogTitle,
      'Anthropic platform · Month',
    );
    // Unknown connection key — keep the bare period rather than invent one.
    expect(metric('budget.mock.plan.today', 'Today').catalogTitle, 'Today');
  });

  test('excludes purchased Claude Extra usage from watch ring catalog', () {
    final dash = _claudeCodexSnapshot(
      fiveHourUsed: 40,
      sevenDayUsed: 70,
      codexUsed: 10,
    );
    final claude = Map<String, Object?>.from(
      (dash.toJson()['accounts'] as List).firstWhere(
            (account) => (account as Map)['provider'] == 'claude',
          )
          as Map,
    );
    final allowances = List<Object?>.from(claude['allowances'] as List);
    allowances.add({
      'id': 'claude-extra-usage',
      'source': 'purchased',
      'label': 'Extra usage',
      'usedPercent': 84.0,
      'used': {'value': '84.90', 'unit': 'credits'},
      'limit': {'value': '100.00', 'unit': 'credits'},
      'remaining': {'value': '15.10', 'unit': 'credits'},
      'unlimited': false,
      'windowMinutes': null,
      'resetsAt': null,
      'status': 'warning',
    });
    claude['allowances'] = allowances;
    final withExtra = DashboardSnapshot.fromJson({
      ...dash.toJson(),
      'accounts': [claude, ...(dash.toJson()['accounts'] as List).skip(1)],
    });

    final catalogIds =
        watchRingCatalog(withExtra).map((ring) => ring.id).toList();
    expect(catalogIds, contains(claudePlanRingId));
    expect(catalogIds, isNot(contains('allowance.claude.claude-extra-usage')));
  });
}

/// A plan window plus a spend-reporting platform connection: Anthropic
/// platform carries Today spend it does not declare and Month spend with a
/// limit; Week is unavailable.
DashboardSnapshot _planAndBudgetSnapshot() {
  final source = DashboardSnapshot.fromJsonString(
    File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
  );
  final codex = _asPlanConnection(
    source.primaryAccount!.toJson()
      ..['accountId'] = 'codex-local'
      ..['provider'] = 'codex'
      ..['allowances'] = [
        _planAllowance(
          id: 'weekly-primary',
          label: 'Weekly plan',
          usedPercent: 55,
          windowMinutes: 10080,
        ),
      ]
      ..['buckets'] = <Object>[]
      ..['modelBreakdown'] = <Object>[],
    'openai.plan',
  );
  final platform =
      source.primaryAccount!.toJson()
        ..['accountId'] = 'anthropic-platform'
        ..['provider'] = 'claude'
        ..['connection'] = 'anthropic.platform'
        ..['allowances'] = <Object>[]
        ..['buckets'] = <Object>[]
        ..['modelBreakdown'] = <Object>[]
        ..['today'] = _spentBudget('today')
        ..['week'] = _reportsNothingBudget('week')
        ..['month'] = _spentBudget('month', usedPercent: 40);

  return DashboardSnapshot.fromJson(
    source.toJson()..['accounts'] = [codex, platform],
  );
}

/// Plan connections report no spend, so they offer no budget ring.
Map<String, dynamic> _asPlanConnection(
  Map<String, dynamic> account,
  String connection,
) {
  return account
    ..['connection'] = connection
    ..['today'] = _reportsNothingBudget('today')
    ..['week'] = _reportsNothingBudget('week')
    ..['month'] = _reportsNothingBudget('month');
}

Map<String, dynamic> _reportsNothingBudget(String period) {
  return {
    'period': period,
    'spent': null,
    'limit': null,
    'remaining': null,
    'usedPercent': null,
    'projectedTotal': null,
    'status': 'unknown',
  };
}

/// Reported spend; a percentage only exists once the user set a local limit.
Map<String, dynamic> _spentBudget(String period, {double? usedPercent}) {
  final limited = usedPercent != null;
  return {
    'period': period,
    'spent': {'minorUnits': 4000, 'currency': 'USD'},
    'limit': limited ? {'minorUnits': 10000, 'currency': 'USD'} : null,
    'remaining': limited ? {'minorUnits': 6000, 'currency': 'USD'} : null,
    'usedPercent': usedPercent,
    'projectedTotal': null,
    'status': 'ok',
  };
}

/// Synthetic catalogue order: two complete pairs before the Claude/Fable pair.
DashboardSnapshot _threePairSnapshot({double? fableUsed = 90}) {
  final source = _claudeCodexSnapshot(
    fiveHourUsed: 40,
    sevenDayUsed: 20,
    codexUsed: 10,
  );
  final claude = source.accounts.first.toJson();
  claude['allowances'] = [
    ...source.accounts.first.allowances.map((a) => a.toJson()),
    {
      ..._planAllowance(
        id: 'claude-seven-day-fable',
        label: 'Fable weekly',
        usedPercent: fableUsed ?? 0,
        windowMinutes: 10080,
      ),
      'usedPercent': fableUsed,
      'status':
          fableUsed == null
              ? 'unknown'
              : fableUsed >= 100
              ? 'rateLimited'
              : 'ok',
    },
  ];
  final codex =
      source.accounts.last.toJson()
        ..['allowances'] = [
          _planAllowance(
            id: 'codex-primary',
            label: '5h',
            usedPercent: 10,
            windowMinutes: 300,
          ),
          _planAllowance(
            id: 'spark-primary',
            label: 'Spark 5h',
            usedPercent: 20,
            windowMinutes: 300,
          ),
        ];
  return DashboardSnapshot.fromJson(
    source.toJson()
      ..['accounts'] = [
        codex,
        _cursorPairAndCodexSnapshot().accounts.first.toJson(),
        claude,
      ],
  );
}

DashboardSnapshot _claudeCodexSnapshot({
  required double fiveHourUsed,
  required double sevenDayUsed,
  required double codexUsed,
}) {
  final source = DashboardSnapshot.fromJsonString(
    File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
  );
  final claude = _asPlanConnection(
    source.primaryAccount!.toJson()
      ..['accountId'] = 'claude-local'
      ..['provider'] = 'claude'
      ..['allowances'] = [
        _planAllowance(
          id: 'claude-five-hour',
          label: '5-hour session',
          usedPercent: fiveHourUsed,
          windowMinutes: 300,
        ),
        _planAllowance(
          id: 'claude-seven-day',
          label: 'Weekly plan',
          usedPercent: sevenDayUsed,
          windowMinutes: 10080,
        ),
      ]
      ..['buckets'] = <Object>[]
      ..['modelBreakdown'] = <Object>[],
    'anthropic.plan',
  );
  final codex = _asPlanConnection(
    source.primaryAccount!.toJson()
      ..['accountId'] = 'codex-local'
      ..['provider'] = 'codex'
      ..['allowances'] = [
        _planAllowance(
          id: 'weekly-primary',
          label: 'Weekly plan',
          usedPercent: codexUsed,
          windowMinutes: 10080,
        ),
      ]
      ..['buckets'] = <Object>[]
      ..['modelBreakdown'] = <Object>[],
    'openai.plan',
  );

  return DashboardSnapshot.fromJson(
    source.toJson()..['accounts'] = [claude, codex],
  );
}

/// Cursor with both plan pools alive, beside a tighter Codex plan.
DashboardSnapshot _cursorPairAndCodexSnapshot() {
  final source = DashboardSnapshot.fromJsonString(
    File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
  );
  final cursor = _asPlanConnection(
    source.primaryAccount!.toJson()
      ..['accountId'] = 'cursor-local'
      ..['provider'] = 'cursor'
      ..['allowances'] = [
        _planAllowance(
          id: 'cursor-plan-models',
          label: 'Cursor Models',
          usedPercent: 47,
          windowMinutes: 43200,
        ),
        _planAllowance(
          id: 'cursor-plan-other',
          label: 'Other Models',
          usedPercent: 38,
          windowMinutes: 43200,
        ),
      ]
      ..['buckets'] = <Object>[]
      ..['modelBreakdown'] = <Object>[],
    'cursor.plan',
  );
  final codex = _asPlanConnection(
    source.primaryAccount!.toJson()
      ..['accountId'] = 'codex-local'
      ..['provider'] = 'codex'
      ..['allowances'] = [
        _planAllowance(
          id: 'weekly-primary',
          label: 'Weekly plan',
          usedPercent: 92,
          windowMinutes: 10080,
        ),
      ]
      ..['buckets'] = <Object>[]
      ..['modelBreakdown'] = <Object>[],
    'openai.plan',
  );

  return DashboardSnapshot.fromJson(
    source.toJson()..['accounts'] = [cursor, codex],
  );
}

DashboardSnapshot _twoPlanProvidersSnapshot({
  required double codexUsed,
  required double claudeUsed,
  double? codexCredits,
  double? claudeCredits,
  bool claudeUnlimitedPurchased = false,
}) {
  final source = DashboardSnapshot.fromJsonString(
    File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
  );
  final claudeAllowances = <Map<String, dynamic>>[
    _planAllowance(
      id: 'claude-seven-day',
      label: 'Weekly plan',
      usedPercent: claudeUsed,
      windowMinutes: 10080,
    ),
  ];
  if (claudeUnlimitedPurchased) {
    claudeAllowances.add(
      _purchasedAllowance('claude-extra-usage', unlimited: true),
    );
  } else if (claudeCredits != null) {
    claudeAllowances.add(
      _purchasedAllowance('claude-extra-usage', remaining: claudeCredits),
    );
  }
  final codexAllowances = <Map<String, dynamic>>[
    _planAllowance(
      id: 'weekly-primary',
      label: 'Weekly plan',
      usedPercent: codexUsed,
      windowMinutes: 10080,
    ),
  ];
  if (codexCredits != null) {
    codexAllowances.add(
      _purchasedAllowance('codex-purchased-credits', remaining: codexCredits),
    );
  }

  final claude = _asPlanConnection(
    source.primaryAccount!.toJson()
      ..['accountId'] = 'claude-local'
      ..['provider'] = 'claude'
      ..['allowances'] = claudeAllowances
      ..['buckets'] = <Object>[]
      ..['modelBreakdown'] = <Object>[],
    'anthropic.plan',
  );
  final codex = _asPlanConnection(
    source.primaryAccount!.toJson()
      ..['accountId'] = 'codex-local'
      ..['provider'] = 'codex'
      ..['allowances'] = codexAllowances
      ..['buckets'] = <Object>[]
      ..['modelBreakdown'] = <Object>[],
    'openai.plan',
  );

  return DashboardSnapshot.fromJson(
    source.toJson()..['accounts'] = [claude, codex],
  );
}

Map<String, dynamic> _planAllowance({
  required String id,
  required String label,
  required double usedPercent,
  required int windowMinutes,
}) {
  return {
    'id': id,
    'source': 'plan',
    'label': label,
    'usedPercent': usedPercent,
    'used': null,
    'limit': null,
    'remaining': null,
    'unlimited': false,
    'windowMinutes': windowMinutes,
    'resetsAt': null,
    'status': 'ok',
  };
}

Map<String, dynamic> _purchasedAllowance(
  String id, {
  double? remaining,
  bool unlimited = false,
}) {
  return {
    'id': id,
    'source': 'purchased',
    'label': 'Purchased credits',
    'usedPercent': null,
    'used': null,
    'limit': null,
    'remaining':
        remaining == null
            ? null
            : {'value': remaining.toString(), 'unit': 'credits'},
    'unlimited': unlimited,
    'windowMinutes': null,
    'resetsAt': null,
    'status': 'ok',
  };
}
