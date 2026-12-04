import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ward_pulse_phone/dashboard/dashboard_models.dart';
import 'package:ward_pulse_phone/providers/budget_declarations.dart';
import 'package:ward_pulse_phone/settings/watch_ring_preferences.dart';
import 'package:ward_pulse_phone/widget/phone_widget_preferences.dart';
import 'package:ward_pulse_phone/widget/phone_widget_payload.dart';
import 'package:ward_pulse_phone/widget/widget_screen.dart';

import 'budget_declarations_test_support.dart';

void main() {
  setUp(injectBudgetDeclarations);
  test(
    'widget expenses distinguish known uncapped, saved unknown and empty defaults',
    () {
      expect(
        phoneWidgetMoneyText(
          const Money(minorUnits: -9223372036854775808, currency: 'EUR'),
        ),
        '-EUR 92233720368547758.08',
      );
      final source = DashboardSnapshot.fromJson({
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
                  'spent': const Money(minorUnits: 0, currency: 'EUR').toJson(),
              },
          },
        ],
      });
      final declarations = shippedBudgetDeclarations;
      final catalog = phoneWidgetCatalog(
        source,
        budgetDeclarations: declarations,
      );
      // Reported Today spend offers no row: Anthropic declares no Today.
      expect(catalog.map((m) => m.id), [
        'budget.anthropic.platform.week',
        'budget.anthropic.platform.month',
      ]);
      final known = catalog.first;
      expect(phoneWidgetMetricIsAvailable(known), isTrue);
      expect(
        known.isAvailable,
        isFalse,
        reason: 'Shared Watch cap eligibility stays unchanged.',
      );
      expect(
        resolvePhoneWidgetMetrics(
          source,
          const PhoneWidgetPreferences(),
          budgetDeclarations: declarations,
        ).map((m) => m.id),
        ['budget.anthropic.platform.week'],
      );
      expect(
        phoneWidgetMetricSubtitle(known),
        contains('EUR 0.00 spent · No cap'),
      );
      const saved = PhoneWidgetPreferences(
        selectedIds: [
          'budget.anthropic.platform.today',
          'budget.anthropic.platform.month',
        ],
      );
      final unknown =
          resolvePhoneWidgetMetrics(
            source,
            saved,
            budgetDeclarations: declarations,
          ).single;
      expect(unknown.id, 'budget.anthropic.platform.month');
      expect(phoneWidgetMetricIsAvailable(unknown), isFalse);
      final savedSubtitle = phoneWidgetPayloadSubtitle(
        source,
        saved,
        budgetDeclarations: declarations,
      );
      expect(savedSubtitle, contains('Unavailable'));
      expect(savedSubtitle, isNot(contains('%')));
      expect(
        phoneWidgetPayloadSubtitle(
          source,
          const PhoneWidgetPreferences(selectedIds: []),
          budgetDeclarations: declarations,
        ),
        'No metrics selected',
      );
      expect(
        phoneWidgetPayloadSubtitle(
          DashboardSnapshot.empty(),
          const PhoneWidgetPreferences(),
          budgetDeclarations: declarations,
        ),
        'No default metrics available',
      );
      const missing = PhoneWidgetPreferences(
        selectedIds: ['allowance.claude.missing'],
      );
      expect(
        resolvePhoneWidgetMetrics(
          source,
          missing,
          budgetDeclarations: declarations,
        ),
        isEmpty,
      );
      expect(
        phoneWidgetPayloadSubtitle(
          source,
          missing,
          budgetDeclarations: declarations,
        ),
        '1 selected · No current metrics available',
      );
    },
  );

  testWidgets('an undeclared saved budget keeps its place but uses no slot', (
    tester,
  ) async {
    const key = 'wardpulse.widget.selectedIds';
    const hidden = 'budget.anthropic.platform.today';
    const eligible = [
      'budget.anthropic.platform.week',
      'budget.anthropic.platform.month',
      'budget.cursor.platform.today',
      'budget.cursor.platform.week',
      'budget.cursor.platform.month',
    ];
    FlutterSecureStorage.setMockInitialValues({
      key: jsonEncode([hidden, ...eligible]),
    });
    const storage = FlutterSecureStorage();
    final store = SecurePhoneWidgetPreferenceStore(storage: storage);
    final snapshot = DashboardSnapshot.fromJson({
      ...DashboardSnapshot.empty().toJson(),
      'accounts': [
        _spendingAccount('claude', 'anthropic.platform'),
        _spendingAccount('cursor', 'cursor.platform'),
        {
          ..._spendingAccount('cursor', 'cursor.plan'),
          'allowances': [
            {
              'id': 'cursor-plan-models',
              'status': 'ok',
              'source': 'plan',
              'label': 'Cursor Models',
              'usedPercent': 40.0,
            },
          ],
        },
      ],
    });
    Future<void>? saving;
    Future<PhoneWidgetPreferences> pumpPicker(
      BudgetDeclarations declarations,
    ) async {
      final preferences = await store.read();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: WidgetScreen(
              snapshot: snapshot,
              preferences: preferences,
              budgetDeclarations: declarations,
              onPreferencesChanged:
                  (update) => saving = store.write(update(preferences)),
              onRefresh: () async {},
            ),
          ),
        ),
      );
      return preferences;
    }

    Iterable<CheckboxListTile> checkedTiles() {
      final tiles = tester.widgetList<CheckboxListTile>(
        find.byType(CheckboxListTile),
      );
      return tiles.where((tile) => tile.value == true);
    }

    final models = find.widgetWithText(CheckboxListTile, 'Cursor Models');

    await pumpPicker(shippedBudgetDeclarations);
    expect(checkedTiles(), hasLength(5));
    await tester.ensureVisible(models);
    await tester.tap(models);
    await tester.pump();
    await saving;
    expect(jsonDecode((await storage.read(key: key))!), [
      hidden,
      ...eligible,
      cursorOwnPoolId,
    ]);

    final reread = await pumpPicker(shippedBudgetDeclarations);
    expect(reread.slotIds(budgetDeclarations: shippedBudgetDeclarations), [
      ...eligible,
      cursorOwnPoolId,
    ]);
    expect(checkedTiles(), hasLength(6));

    // Declared again, Today returns to its saved place among the six slots.
    await pumpPicker(anthropicTodayDeclared);
    expect(reread.slotIds(budgetDeclarations: anthropicTodayDeclared), [
      hidden,
      ...eligible,
    ]);
    expect(reread.storedIds.last, cursorOwnPoolId);
    expect(checkedTiles(), hasLength(6));
    expect(tester.widget<CheckboxListTile>(models).value, isFalse);
  });

  test(
    'widget keeps six independent rows even when three watch pairs would not fit',
    () {
      final base = DashboardSnapshot.fromJsonString(
        File(
          '../../fixtures/snapshots/dashboard_today.json',
        ).readAsStringSync(),
      );
      final dashboard = DashboardSnapshot.fromJson(
        base.toJson()
          ..['accounts'] = [
            for (final (provider, connection, ids) in [
              (
                'claude',
                'anthropic.plan',
                ['claude-five-hour', 'claude-seven-day-fable'],
              ),
              ('codex', 'openai.plan', ['codex-primary', 'spark-primary']),
              (
                'cursor',
                'cursor.plan',
                ['cursor-plan-models', 'cursor-plan-other'],
              ),
            ])
              {
                ...base.primaryAccount!.toJson(),
                'provider': provider,
                'connection': connection,
                'allowances': [
                  for (final id in ids)
                    {
                      'id': id,
                      'label': id,
                      'source': 'plan',
                      'usedPercent': 100.0,
                      'windowMinutes': 10080,
                      'resetsAt': '2026-11-08T08:00:00Z',
                      'status': 'rateLimited',
                    },
                ],
              },
          ],
      );
      const ids = [
        'allowance.claude.claude-five-hour',
        claudeFableRingId,
        'allowance.codex.codex-primary',
        'allowance.codex.spark-primary',
        cursorOwnPoolId,
        cursorOtherPoolId,
      ];
      expect(
        watchRingCapacityReason(migrateWatchRingSelectedIds(ids)),
        isNotNull,
      );
      final preferences = phoneWidgetPreferencesFromStoredIds(ids);
      expect(preferences.selectedIds, ids);
      expect(
        resolvePhoneWidgetMetrics(dashboard, preferences).map((m) => m.id),
        ids,
      );
      final payload = buildPhoneWidgetPayload(dashboard, preferences);
      expect(payload.rows, hasLength(6));
      expect(payload.rows.every((row) => row.remainingPercent == 0), isTrue);
      expect(
        payload.rows.every(
          (row) => row.resetsAt == DateTime.utc(2026, 11, 8, 8),
        ),
        isTrue,
      );
      expect(
        payload.rows.map((row) => row.poolLabel),
        unorderedEquals(ids.map((id) => id.split('.').last)),
      );
    },
  );

  test('Codex widget keeps every window and its saved selection', () {
    final base = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );
    const ids = [
      'codex-primary',
      'codex-secondary',
      'spark-primary',
      'spark-secondary',
    ];
    final snapshot = DashboardSnapshot.fromJson(
      base.toJson()
        ..['accounts'] = [
          {
            ...base.primaryAccount!.toJson(),
            'provider': 'codex',
            'connection': 'openai.plan',
            'allowances': [
              for (final id in ids)
                {
                  'id': id,
                  'source': 'plan',
                  'label': id,
                  'usedPercent': 100.0,
                  'used': null,
                  'limit': null,
                  'remaining': null,
                  'unlimited': false,
                  'windowMinutes': 300,
                  'resetsAt': null,
                  'status': 'ok',
                },
            ],
          },
        ],
    );
    final selected = [for (final id in ids) 'allowance.codex.$id'];
    final preferences = phoneWidgetPreferencesFromStoredIds(selected);
    expect(preferences.migratedIds, selected);
    expect(PhoneWidgetPreferences(selectedIds: selected).migratedIds, selected);
    expect(phoneWidgetCatalog(snapshot).take(4).map((m) => m.id), selected);
    expect(
      resolvePhoneWidgetMetrics(snapshot, preferences).map((m) => m.id),
      selected,
    );
    expect(watchRingCatalog(snapshot).take(2).map((m) => m.id), [
      codexPlanRingId,
      codexSparkRingId,
    ]);
  });

  test('defaults are unset and clamp to large slot count', () {
    const prefs = PhoneWidgetPreferences();
    expect(prefs.usesDefaults, isTrue);
    expect(prefs.migratedIds, isEmpty);
    expect(phoneWidgetSlotCount, 6);
    expect(phoneWidgetSlotCount, greaterThan(watchRingSlotCount));
  });

  test('migrate expands collapsed Claude plan alias to window ids', () {
    final migrated = migratePhoneWidgetSelectedIds([
      claudePlanRingId,
      'allowance.cursor.cursor-plan-models',
    ]);
    expect(migrated.first, 'allowance.claude.claude-five-hour');
    expect(migrated, contains('allowance.claude.claude-seven-day'));
    expect(migrated, contains('allowance.cursor.cursor-plan-models'));
    expect(migrated, isNot(contains(claudePlanRingId)));
    expect(migrated.length, lessThanOrEqualTo(phoneWidgetSlotCount));
  });

  test('migrate keeps Claude windows and purchased meters expanded', () {
    final migrated = migratePhoneWidgetSelectedIds([
      'allowance.claude.claude-five-hour',
      'allowance.claude.claude-extra-usage',
      'budget.anthropic.platform.today',
      // Retired sum: no successor id, so it just leaves the selection.
      'budget.week',
      'allowance.claude.claude-seven-day',
      claudePlanRingId,
    ]);
    expect(migrated, [
      'allowance.claude.claude-five-hour',
      'allowance.claude.claude-extra-usage',
      'budget.anthropic.platform.today',
      'allowance.claude.claude-seven-day',
      'allowance.claude.claude-seven-day-opus',
      'allowance.claude.claude-seven-day-sonnet',
    ]);
    expect(migrated, isNot(contains(claudePlanRingId)));
  });

  test('a stored selection of only retired ids reads back as unset', () {
    expect(
      phoneWidgetPreferencesFromStoredIds(['budget.month']).usesDefaults,
      isTrue,
    );
    // Stored empty stays the user's explicit choice.
    expect(phoneWidgetPreferencesFromStoredIds([]).selectedIds, isEmpty);
  });

  test('a legacy read in flight cannot overwrite a newer empty save', () async {
    const key = 'wardpulse.widget.selectedIds';
    FlutterSecureStorage.setMockInitialValues({
      key: jsonEncode([claudePlanRingId]),
    });
    const storage = FlutterSecureStorage();
    final store = SecurePhoneWidgetPreferenceStore(storage: storage);
    final legacy = store.read();
    await store.write(const PhoneWidgetPreferences(selectedIds: []));
    expect(
      (await legacy).selectedIds,
      migratePhoneWidgetSelectedIds([claudePlanRingId]),
    );
    expect(await storage.read(key: key), '[]');
    expect((await store.read()).selectedIds, isEmpty);
  });

  test('phone widget catalog expands Claude windows and purchased meters', () {
    final base = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );
    final mock = Map<String, Object?>.from(
      (base.toJson()['accounts'] as List).first as Map,
    );
    final claude = {
      ...mock,
      'accountId': 'claude-1',
      'provider': 'claude',
      'allowances': [
        {
          'id': 'claude-five-hour',
          'source': 'plan',
          'label': '5h',
          'usedPercent': 40.0,
          'used': null,
          'limit': null,
          'remaining': null,
          'unlimited': false,
          'windowMinutes': 300,
          'resetsAt': null,
          'status': 'ok',
        },
        {
          'id': 'claude-seven-day',
          'source': 'plan',
          'label': 'Weekly',
          'usedPercent': 55.0,
          'used': null,
          'limit': null,
          'remaining': null,
          'unlimited': false,
          'windowMinutes': 10080,
          'resetsAt': null,
          'status': 'ok',
        },
        {
          'id': 'claude-extra-usage',
          'source': 'purchased',
          'label': 'Extra usage',
          'usedPercent': 20.0,
          'used': null,
          'limit': null,
          'remaining': null,
          'unlimited': false,
          'windowMinutes': null,
          'resetsAt': null,
          'status': 'ok',
        },
      ],
      'buckets': <Object?>[],
      'modelBreakdown': <Object?>[],
      'credits': <Object?>[],
    };
    final snapshot = DashboardSnapshot.fromJson({
      ...base.toJson(),
      'accounts': [claude],
    });

    final widgetIds = phoneWidgetCatalog(snapshot).map((m) => m.id).toSet();
    final watchIds = watchRingCatalog(snapshot).map((m) => m.id).toSet();
    expect(widgetIds, contains('allowance.claude.claude-five-hour'));
    expect(widgetIds, contains('allowance.claude.claude-seven-day'));
    expect(widgetIds, contains('allowance.claude.claude-extra-usage'));
    expect(widgetIds, isNot(contains(claudePlanRingId)));
    expect(watchIds, contains(claudePlanRingId));
    expect(watchIds, isNot(contains('allowance.claude.claude-extra-usage')));
  });

  test('Extra usage percent eligibility is independent of monthly cap', () {
    const id = 'allowance.claude.claude-extra-usage';
    const preferences = PhoneWidgetPreferences(selectedIds: [id]);
    for (final percent in [
      0.0,
      20.0,
      100.0,
      150.0,
      null,
      -1.0,
      double.nan,
      double.infinity,
    ]) {
      final snapshot = DashboardSnapshot.fromJson({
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
      });
      final eligible = percent != null && percent.isFinite && percent >= 0;
      final metric = phoneWidgetCatalog(
        snapshot,
      ).singleWhere((metric) => metric.id == id);
      expect(metric.isAvailable, eligible);
      expect(
        resolvePhoneWidgetMetrics(
          snapshot,
          preferences,
        ).map((metric) => metric.id),
        eligible ? [id] : isEmpty,
      );
      expect(preferences.migratedIds, [id]);
      expect(
        watchRingCatalog(snapshot).map((metric) => metric.id),
        isNot(contains(id)),
      );
    }
  });

  test('defaults prefer plan windows including exhausted Cursor pools', () {
    final base = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );
    final account = Map<String, Object?>.from(base.primaryAccount!.toJson());
    final claude = {
      ...account,
      'accountId': 'claude-1',
      'provider': 'claude',
      'allowances': [
        {
          'id': 'claude-five-hour',
          'source': 'plan',
          'label': '5h',
          'usedPercent': 40.0,
          'used': null,
          'limit': null,
          'remaining': null,
          'unlimited': false,
          'windowMinutes': 300,
          'resetsAt': null,
          'status': 'ok',
        },
        {
          'id': 'claude-seven-day',
          'source': 'plan',
          'label': 'Weekly',
          'usedPercent': 55.0,
          'used': null,
          'limit': null,
          'remaining': null,
          'unlimited': false,
          'windowMinutes': 10080,
          'resetsAt': null,
          'status': 'ok',
        },
        {
          'id': 'claude-extra-usage',
          'source': 'purchased',
          'label': 'Extra usage',
          'usedPercent': 10.0,
          'used': null,
          'limit': null,
          'remaining': null,
          'unlimited': false,
          'windowMinutes': null,
          'resetsAt': null,
          'status': 'ok',
        },
      ],
      'buckets': <Object?>[],
      'modelBreakdown': <Object?>[],
      'credits': <Object?>[],
    };
    final cursor = {
      ...account,
      'accountId': 'cursor-local',
      'provider': 'cursor',
      'status': 'rateLimited',
      'allowances': [
        {
          'id': 'cursor-plan-models',
          'source': 'plan',
          'label': 'Cursor Models',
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
          'id': 'cursor-plan-other',
          'source': 'plan',
          'label': 'Other Models',
          'usedPercent': 40.0,
          'used': null,
          'limit': null,
          'remaining': null,
          'unlimited': false,
          'windowMinutes': null,
          'resetsAt': null,
          'status': 'ok',
        },
      ],
      'buckets': <Object?>[],
      'modelBreakdown': <Object?>[],
      'credits': <Object?>[],
    };
    final snapshot = DashboardSnapshot.fromJson({
      ...base.toJson(),
      'accounts': [claude, cursor],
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

    final labels =
        resolvePhoneWidgetMetrics(
          snapshot,
          const PhoneWidgetPreferences(),
        ).map((m) => m.label).toList();
    expect(
      labels,
      containsAll(['5h', 'Weekly', 'Cursor Models', 'Other Models']),
    );
    expect(labels.indexOf('5h'), lessThan(labels.indexOf('Extra usage')));

    // The preview names families too, or two `Weekly plan` rows read alike.
    expect(
      phoneWidgetPayloadSubtitle(snapshot, const PhoneWidgetPreferences()),
      contains('Cursor · Other Models'),
    );
  });
}

/// A source with known spend in every period.
Map<String, Object?> _spendingAccount(String provider, String connection) => {
  'accountId': connection,
  'provider': provider,
  'connection': connection,
  'status': 'ok',
  'credits': <Object>[],
  'buckets': <Object>[],
  'modelBreakdown': <Object>[],
  'allowances': <Object>[],
  for (final period in ['today', 'week', 'month'])
    period: {
      ...BudgetState.unknownPeriod(period).toJson(),
      'spent': const Money(minorUnits: 1200, currency: 'USD').toJson(),
    },
};
