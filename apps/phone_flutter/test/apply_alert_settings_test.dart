import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ward_pulse_phone/dashboard/apply_alert_settings.dart';
import 'package:ward_pulse_phone/dashboard/dashboard_models.dart';
import 'package:ward_pulse_phone/providers/connection_lifecycle.dart';
import 'package:ward_pulse_phone/providers/provider_connection.dart';
import 'package:ward_pulse_phone/settings/alert_threshold_preferences.dart';

import 'selected_data_freshness_test_support.dart';

void main() {
  const condition = AlertCondition.crossed(
    key: AlertConditionKey(
      provider: 'codex',
      accountId: 'account-a',
      connection: 'openai.plan',
      target: AllowanceAlertTarget(
        source: AllowanceSource.plan,
        id: 'window-a',
      ),
    ),
    alert: AlertSummary(severity: 'warning', message: 'configured alert'),
  );
  final version = CredentialVersion({
    'generation': 'g1',
    'revision': 'r1',
    'epoch': 'e1',
    'identity': 'digest1',
  });
  final outcome = ConnectionReportingOutcome(
    connection: ProviderConnections.openAiPlatform,
    category: ReportingOutcomeCategory.accessDenied,
    source: ReportingOutcomeSource.live,
    credentialVersion: version,
  );
  final versions = {
    ProviderConnections.openAiPlatform.storageKey: version.values,
  };

  for (final includeAlerts in [false, true]) {
    test(
      'disabled rules clear observations without FFI (alerts: $includeAlerts)',
      () {
        final snapshot = DashboardSnapshot.empty().withSyncIssue(
          DashboardSyncIssue.rateLimited,
          details: 'provider floor',
        );
        final withAlerts = DashboardSnapshot(
          generatedAt: snapshot.generatedAt,
          overallStatus: snapshot.overallStatus,
          accounts: snapshot.accounts,
          todayTotal: snapshot.todayTotal,
          weekTotal: snapshot.weekTotal,
          monthTotal: snapshot.monthTotal,
          alerts: includeAlerts ? [condition.alert!] : const [],
          alertConditions: const [condition],
          watchSummary: snapshot.watchSummary,
          syncIssue: snapshot.syncIssue,
          syncDetails: snapshot.syncDetails,
          connectionVersions: versions,
          reportingOutcomes: [outcome],
        );

        final applied = applyUserAlertSettings(
          withAlerts,
          const AlertThresholdPreferences(
            connections: {
              'openai.plan': ConnectionAlertThresholds(
                planWindows: {'unavailable': AlertPercentThreshold()},
              ),
            },
          ),
          applyJson: (_, _) => throw StateError('Disabled effect was invoked.'),
        );

        expect(applied.alerts, isEmpty);
        expect(applied.alertConditions, isEmpty);
        expect(applied.syncIssue, DashboardSyncIssue.rateLimited);
        expect(applied.syncDetails, 'provider floor');
        expect(applied.reportingOutcomes, [outcome]);
        expect(applied.connectionVersions, versions);
        final expected = withAlerts.toJson()..remove('alertConditions');
        expected['alerts'] = <Object>[];
        expect(applied.toJson(), expected);
        expect(
          applyUserAlertSettings(
            applied,
            const AlertThresholdPreferences(),
            applyJson:
                (_, _) => throw StateError('Disabled effect was invoked.'),
          ),
          same(applied),
        );
        const ApplyAlertSettings compatible = applyUserAlertSettings;
        expect(
          compatible(withAlerts, const AlertThresholdPreferences()).alerts,
          isEmpty,
        );
        expect(
          compatible(applied, const AlertThresholdPreferences()),
          same(applied),
        );
      },
    );
  }

  for (final withSyncIssue in [false, true]) {
    test('enabled effect restores metadata (sync issue: $withSyncIssue)', () {
      final shared = DashboardSnapshot.fromJsonString(
        File(
          '../../fixtures/snapshots/dashboard_today.json',
        ).readAsStringSync(),
      );
      var snapshot = shared
          .withConnectionVersions(versions)
          .withReportingOutcomes([outcome]);
      if (withSyncIssue) {
        snapshot = snapshot.withSyncIssue(
          DashboardSyncIssue.permissionDenied,
          details: 'sanitized reporting issue',
        );
      }
      final settings = const AlertThresholdPreferences().withConnection(
        ProviderConnections.openAiPlatform,
        const ConnectionAlertThresholds(
          planWindows: {
            'window-a': AlertPercentThreshold(at: 0),
            'window-b': AlertPercentThreshold(at: 100),
            'window-c': AlertPercentThreshold(at: 83),
            'unavailable': AlertPercentThreshold(),
          },
        ),
      );
      var calls = 0;
      late Map<String, dynamic> transformed;
      final applied = applyUserAlertSettings(
        snapshot,
        settings,
        applyJson: (source, rules) {
          calls++;
          final input = jsonDecode(source) as Map<String, dynamic>;
          // Exact shared data also proves that phone-only fields never reach the effect.
          expect(input, shared.toJson());
          expect(jsonDecode(rules), settings.toJson());
          transformed = {
            ...input,
            'generatedAt': '2026-10-16T12:00:00.000Z',
            'alerts': [
              {'severity': 'warning', 'message': 'configured alert'},
            ],
            'alertConditions': [condition.toJson()],
          };
          return jsonEncode(transformed);
        },
      );

      expect(calls, 1);
      expect(applied.toJson(), transformed);
      expect(applied.reportingOutcomes, [outcome]);
      expect(applied.reportingOutcomes.single.credentialVersion, same(version));
      expect(applied.connectionVersions, versions);
      expect(applied.syncIssue, snapshot.syncIssue);
      expect(applied.syncDetails, snapshot.syncDetails);
    });
  }

  test('an undeclared OpenAI Plan crossing leaves the raw account intact', () {
    final account = freshnessAccount(
      'codex',
      'openai.plan',
      allowances: [freshnessAllowance('undeclared-window', usedPercent: 80)],
    );
    final snapshot = freshnessSnapshot([account], overall: ProviderStatus.ok);
    final applied = applyUserAlertSettings(
      snapshot,
      const AlertThresholdPreferences(
        connections: {
          'openai.plan': ConnectionAlertThresholds(
            plan: AlertPercentThreshold(at: 70),
          ),
        },
      ),
    );
    expect(applied.accounts.single.toJson(), account.toJson());
    expect(applied.overallStatus, ProviderStatus.ok);
    expect(applied.alertConditions, isEmpty);
    expect(applied.alerts, isEmpty);
  });

  for (final (percent, retained, state) in [
    (80.0, false, AlertConditionState.crossed),
    (null, false, AlertConditionState.unknown),
    (80.0, true, AlertConditionState.crossed),
  ]) {
    test(
      'a report-defined OpenAI window observes $state (retained: $retained)',
      () {
        const window = 'reported-limit-primary';
        final account = freshnessAccount(
          'codex',
          'openai.plan',
          status: retained ? ProviderStatus.stale : ProviderStatus.ok,
          allowances: [freshnessAllowance(window, usedPercent: percent)],
        );
        final applied = applyUserAlertSettings(
          freshnessSnapshot([account]),
          const AlertThresholdPreferences(
            connections: {
              'openai.plan': ConnectionAlertThresholds(
                plan: AlertPercentThreshold(at: 70),
              ),
            },
          ),
        );
        final observed = applied.alertConditions.single;
        expect(
          observed.key.target,
          const AllowanceAlertTarget(source: AllowanceSource.plan, id: window),
        );
        expect(observed.state, state);
        expect(applied.accounts.single.allowances.single.usedPercent, percent);
        expect(
          applied.accounts.single.lastSuccessfulSyncAt,
          account.lastSuccessfulSyncAt,
        );
        expect(
          applied.accounts.single.status,
          percent == null ? ProviderStatus.ok : ProviderStatus.warning,
        );
        if (percent == null) {
          expect(applied.alerts, isEmpty);
        } else {
          expect(applied.alerts.single.toJson(), observed.alert!.toJson());
        }
      },
    );
  }

  test(
    'Anthropic Platform applies Week rules and retains the raw Today budget',
    () {
      final account = freshnessAccount('claude', 'anthropic.platform');
      final applied = applyUserAlertSettings(
        freshnessSnapshot([account]),
        const AlertThresholdPreferences(
          connections: {
            'anthropic.platform': ConnectionAlertThresholds(
              today: AlertPercentThreshold(at: 20),
              week: AlertPercentThreshold(at: 80),
              budget: ConnectionBudget(today: 3000, week: 3000),
            ),
          },
        ),
      );
      expect(applied.accounts.single.today.toJson(), account.today.toJson());
      final week = applied.accounts.single.week;
      expect(week.spent!.minorUnits, 2500);
      expect(week.limit!.minorUnits, 3000);
      expect(week.usedPercent, closeTo(83.33, 0.01));
      final observed = applied.alertConditions.single;
      expect(
        observed.key.target,
        const BudgetAlertTarget(period: AlertBudgetPeriod.week),
      );
      expect(observed.state, AlertConditionState.crossed);
      expect(applied.alerts.single.toJson(), observed.alert!.toJson());
    },
  );

  test(
    'count-only and reserved Plan sources apply no saved rules or limits',
    () {
      const rules = ConnectionAlertThresholds(
        plan: AlertPercentThreshold(at: 20),
        today: AlertPercentThreshold(at: 20),
        budget: ConnectionBudget(today: 3000),
      );
      final accounts = [
        for (final provider in ['openrouter', 'deepseek'])
          freshnessAccount(
            provider,
            '$provider.plan',
            allowances: [
              freshnessAllowance(
                provider == 'openrouter'
                    ? 'free-model-daily-requests'
                    : 'weekly',
                usedPercent: 90,
              ),
            ],
          ),
      ];
      final applied = applyUserAlertSettings(
        freshnessSnapshot(accounts),
        const AlertThresholdPreferences(
          connections: {'openrouter.plan': rules, 'deepseek.plan': rules},
        ),
      );
      expect(
        applied.accounts.map((account) => account.toJson()),
        accounts.map((account) => account.toJson()),
      );
      expect(applied.alertConditions, isEmpty);
      expect(applied.alerts, isEmpty);
    },
  );

  test(
    'legacy monthly display metadata does not change alert or history ownership',
    () {
      const key = 'historical.claude';
      final account = ProviderSnapshot.fromJson({
        ...freshnessAccount(
          'claude',
          key,
          allowances: [
            freshnessAllowance(
              'claude-extra-usage',
              purchased: true,
              usedPercent: 80,
            ),
          ],
        ).toJson(),
        'historyOwner': {'connection': key, 'identity': 'synthetic'},
        'buckets': [
          {
            'startAt': '2026-10-12T00:00:00Z',
            'endAt': '2026-10-13T00:00:00Z',
            'requests': 7,
          },
        ],
      });
      const rules = ConnectionAlertThresholds(
        purchased: AlertPercentThreshold(at: 70),
      );
      final snapshot = freshnessSnapshot([account]);
      final canonicalOnly = applyUserAlertSettings(
        snapshot,
        const AlertThresholdPreferences(connections: {'anthropic.plan': rules}),
      );
      expect(canonicalOnly.alertConditions, isEmpty);
      final originalRoute = applyUserAlertSettings(
        snapshot,
        const AlertThresholdPreferences(connections: {key: rules}),
      );
      final result = originalRoute.accounts.single;
      expect(result.connection, key);
      expect(result.source, isNull);
      expect(result.historyOwner, account.historyOwner);
      expect(result.buckets.single.requests, 7);
      final observed = originalRoute.alertConditions.single;
      expect(observed.key.connection, key);
      expect(observed.key.historyOwner, account.historyOwner);
      expect(observed.state, AlertConditionState.crossed);
    },
  );
}
