import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:ward_pulse_phone/app/ward_pulse_app.dart';
import 'package:ward_pulse_phone/dashboard/dashboard_models.dart';
import 'package:ward_pulse_phone/dashboard/dashboard_screen.dart';
import 'package:ward_pulse_phone/dashboard/phone_live_bindings.dart';
import 'package:ward_pulse_phone/dashboard/status_pill.dart';
import 'package:ward_pulse_phone/providers/provider_connection.dart';
import 'package:ward_pulse_phone/settings/debug_data_preferences.dart';
import 'package:ward_pulse_phone/settings/watch_ring_preferences.dart';
import 'package:ward_pulse_phone/sync/data_mode.dart';
import 'package:ward_pulse_phone/sync/watch_sync_service.dart';
import 'package:ward_pulse_phone/widget/phone_widget_navigation.dart';

import '../test/connection_cache_test_support.dart';
import '../test/cursor_billing_test_support.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets(
    'Cursor renders fresh requests and unavailable billed spend on Android',
    (tester) async {
      const connection = ProviderConnections.cursorPlatform;
      final capturedAt = DateTime.utc(2026, 12, 2, 12);
      final transport = SyntheticCursorBillingTransport(capturedAt);
      final storage = FakeSecureStorage();
      final live = PhoneLiveBindings.create(
        claudePlanPaused: true,
        secureStorage: storage,
        clock: () => capturedAt,
        cursorReportingClient: transport.client(),
      );
      final mode = MethodChannelDataModeAuthority(
        platform: live.cachePlatform,
        legacy: SecureDebugDataPreferenceStore(storage: storage),
      );
      expect((await mode.read()).mode, DataMode.live);
      final watch = _IsolatedWatch();
      await live.credentialStore.writeSecret(connection, 'synthetic-team-key');

      try {
        await tester.pumpWidget(
          WardPulseApp(
            repository: live.repository,
            credentialStore: live.credentialStore,
            claudePlanPaused: true,
            modeAuthority: mode,
            watchSyncService: watch,
            phoneWidgetNavigationService: _NoNavigation(),
            scheduleHeadlessSync: (_) async {},
          ),
        );
        final accepted = (await tester.runAsync(() => watch.accepted.future))!;
        await tester.pumpAndSettle();
        final screen = tester.widget<DashboardScreen>(
          find.byType(DashboardScreen),
        );
        final account = screen.snapshot.accounts.single;
        final outcome = screen.snapshot.reportingOutcomes.single;
        binding.reportData = {
          'scope': 'Cursor Team billing limit with Android production FFI',
          'snapshot': screen.snapshot.toJson(),
          'dailyPosts': transport.dailyRequests,
          'billingGets': transport.billingRequests,
          'outcome': outcome.label,
          'completed': false,
        };
        expect(accepted.generatedAt, capturedAt);
        expect(account.lastSuccessfulSyncAt, capturedAt);
        expect(account.buckets.single.requests, 11);
        expect(account.status, ProviderStatus.warning);
        expect(account.lastError?.code, 'reportingWorkLimit');
        expect(outcome.connection, connection);
        expect(outcome.category, ReportingOutcomeCategory.success);
        expect(outcome.source, ReportingOutcomeSource.live);
        expect(outcome.freshness, ReportingOutcomeFreshness.current);
        expect(transport.dailyRequests, 1);
        expect(transport.billingRequests, 100);
        for (final budget in [account.today, account.week, account.month]) {
          expect(budget.spent, isNull);
          expect(budget.usedPercent, isNull);
        }

        final expense = find.byKey(
          const ValueKey('source-expenses.cursor-team-local'),
        );
        final requestCount = find.text('11 requests');
        expect(find.text('No spend reported'), findsNWidgets(3));
        expect(
          find.descendant(
            of: find.byTooltip(formatUtc(capturedAt)),
            matching: find.textContaining('As of '),
          ),
          findsOneWidget,
        );
        expect(requestCount, findsOneWidget);
        await binding.convertFlutterSurfaceToImage();
        await tester.ensureVisible(requestCount);
        await tester.pumpAndSettle();
        expect(
          await binding.takeScreenshot('cursor-billing-fresh-requests'),
          isNotEmpty,
        );

        final status = find.descendant(
          of: expense,
          matching: find.byType(StatusPill),
        );
        await tester.ensureVisible(status);
        await tester.tap(status);
        await tester.pumpAndSettle();
        expect(
          find.text('Warning · ${account.lastError!.message}'),
          findsOneWidget,
        );
        expect(
          await binding.takeScreenshot('cursor-billing-unavailable-spend'),
          isNotEmpty,
        );

        await tester.tap(find.text('Providers'));
        await tester.pumpAndSettle();
        expect(find.text('Connected'), findsOneWidget);
      } finally {
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
        await live.credentialStore.deleteSecret(connection);
      }
      binding.reportData!['completed'] = true;
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );
}

final class _IsolatedWatch implements WatchSyncService {
  final accepted = Completer<DashboardSnapshot>();

  @override
  Future<WatchRefreshIntent?> bindWatchRefreshListener(
    void Function(WatchRefreshIntent) onRefresh,
  ) async => null;

  @override
  void unbindWatchRefreshListener() {}

  @override
  Future<bool> isEstablished() async => true;

  @override
  Future<void> resume() async {}

  @override
  Future<void> sync(
    DashboardSnapshot snapshot,
    WatchRingPreferences ringPreferences, {
    DateTime? manualRefreshAnchorAt,
    bool mockDataMode = false,
    Future<bool> Function()? isCurrent,
  }) async {
    if (isCurrent != null && !await isCurrent()) {
      throw const WatchSummarySuperseded();
    }
    if (!accepted.isCompleted) accepted.complete(snapshot);
  }
}

final class _NoNavigation implements PhoneWidgetNavigationService {
  @override
  void bind(void Function() openDashboard) {}

  @override
  void unbind() {}
}
