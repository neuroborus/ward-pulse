import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show ImageByteFormat, PlatformDispatcher;

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:ward_pulse_phone/app/ward_pulse_app.dart';
import 'package:ward_pulse_phone/charts/usage_history_chart.dart';
import 'package:ward_pulse_phone/dashboard/connection_snapshot_cache.dart';
import 'package:ward_pulse_phone/dashboard/dashboard_models.dart';
import 'package:ward_pulse_phone/dashboard/dashboard_repository.dart';
import 'package:ward_pulse_phone/dashboard/dashboard_screen.dart';
import 'package:ward_pulse_phone/dashboard/gemini_apps_import.dart';
import 'package:ward_pulse_phone/dashboard/gemini_monitoring_connection.dart';
import 'package:ward_pulse_phone/dashboard/google_plan_connection.dart';
import 'package:ward_pulse_phone/dashboard/phone_live_bindings.dart';
import 'package:ward_pulse_phone/dashboard/provider_status_severity.dart';
import 'package:ward_pulse_phone/dashboard/status_pill.dart';
import 'package:ward_pulse_phone/providers/connection_lifecycle.dart';
import 'package:ward_pulse_phone/providers/credential_dialog.dart';
import 'package:ward_pulse_phone/providers/gemini_monitoring_row.dart';
import 'package:ward_pulse_phone/providers/provider_connection.dart';
import 'package:ward_pulse_phone/providers/provider_connection_row.dart';
import 'package:ward_pulse_phone/providers/provider_credential_store.dart';
import 'package:ward_pulse_phone/providers/providers_screen.dart';
import 'package:ward_pulse_phone/providers/scoped_reporting_credential.dart';
import 'package:ward_pulse_phone/settings/settings_screen.dart';
import 'package:ward_pulse_phone/settings/alert_percent_threshold_editor.dart';
import 'package:ward_pulse_phone/settings/alert_threshold_preferences.dart';
import 'package:ward_pulse_phone/settings/watch_ring_preferences.dart';
import 'package:ward_pulse_phone/sync/data_mode.dart';
import 'package:ward_pulse_phone/sync/foreground_activity.dart';
import 'package:ward_pulse_phone/sync/gemini_apps_browser.dart';
import 'package:ward_pulse_phone/sync/gemini_monitoring.dart';
import 'package:ward_pulse_phone/sync/provider_reporting.dart';
import 'package:ward_pulse_phone/sync/provider_reporting_clients.dart';
import 'package:ward_pulse_phone/sync/selected_data_freshness.dart';
import 'package:ward_pulse_phone/sync/watch_sync_service.dart';

part 'gemini_provider_connection_cases.dart';
part 'gemini_apps_import_cases.dart';

const _wallet = ProviderConnections.deepSeekPlatform;
const _plan = ProviderConnections.openRouterPlan;
const _workspace = ProviderConnections.openRouterPlatform;
const _workspaceScope = 'workspace-example';
const _dailyCounts = '''
{"data":{"label":"sk-or-v1-123...abc",
"free_model_daily_requests":{"used":53,"limit":50,"remaining":0}}}
''';
const _balance = '''
{"is_available":true,"balance_infos":[
  {"currency":"USD","total_balance":"17.01350"},
  {"currency":"CNY","total_balance":"82.40"}
]}''';
const _insufficient = '''
{"is_available":false,"balance_infos":[
  {"currency":"USD"},
  {"currency":"CNY","total_balance":"0.00"}
]}''';

void main() {
  final binding =
      IntegrationTestWidgetsFlutterBinding.ensureInitialized()
        ..framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  final phase = switch (PlatformDispatcher.instance.defaultRouteName) {
    '/provider-test/save' => 'save',
    '/provider-test/relaunch' => 'relaunch',
    _ => throw StateError('Select a provider connection test phase.'),
  };
  testWidgets('DeepSeek wallet · $phase', (tester) async {
    tester.platformDispatcher.defaultRouteNameTestValue = '/';
    addTearDown(tester.platformDispatcher.clearDefaultRouteNameTestValue);
    final cases = <String>[];
    binding.reportData = {
      'phase': phase,
      'source': _wallet.storageKey,
      'cases': cases,
      'completed': false,
    };
    final transport = _TestTransport(
      Uri.https('api.deepseek.com', '/user/balance'),
    );
    final workspaceTransport = _TestTransport(
      Uri.https('openrouter.ai', '/api/v1/activity', {
        'workspace_id': _workspaceScope,
        'group_by': 'workspace',
      }),
    );
    final planTransport = _TestTransport(
      Uri.https('openrouter.ai', '/api/v1/key'),
    )..respond = () async => _response(200, _dailyCounts);
    final geminiTransport = _GeminiTransport(refresh: phase == 'relaunch');
    const geminiAuthorizer = MethodChannelGeminiMonitoringAuthorizer();
    final geminiAt = DateTime.utc(2024, 3, 1, 0, phase == 'save' ? 4 : 5);
    var planRetry = _ReplyGate<void>();
    final siblingInFlight = _ReplyGate<ProviderStreamResponse>();
    final saveBarrier = _WalletSaveBarrier();
    final geminiAppsBrowser = _GeminiAppsTestBrowser();
    final workspaceReply = _ReplyGate<ProviderStreamResponse>();
    final retry = _ReplyGate<void>();
    final beforeSend = _ReplyGate<void>();
    final inFlight = _ReplyGate<ProviderStreamResponse>();
    final held = _ReplyGate<ProviderStreamResponse>();
    final capturedAt = DateTime.utc(2026, 12, 3, phase == 'save' ? 11 : 12);
    // Keep reports ordered independently of the day the Dashboard displays.
    var displayAt = capturedAt.add(const Duration(minutes: 3));
    final elapsed = Stopwatch()..start();
    final workspaceDay = capturedAt.subtract(const Duration(days: 1));
    var reportOffset = Duration.zero;
    DateTime reportTime() => capturedAt.add(elapsed.elapsed + reportOffset);

    final authority = MethodChannelDataModeAuthority();
    final originalOverrides = HttpOverrides.current;
    HttpOverrides.global = _NoProviderNetwork();
    addTearDown(() => HttpOverrides.global = originalOverrides);
    final live = PhoneLiveBindings.create(
      cachePlatform: saveBarrier,
      clock: reportTime,
      geminiAppsBrowser: geminiAppsBrowser,
      geminiAuthorizer: geminiAuthorizer.authorize,
      cancelGeminiAuthorization: geminiAuthorizer.cancel,
      geminiMonitoringClient: GeminiMonitoringClient(
        clock: () => geminiAt,
        http: ProviderReportingHttp(transport: geminiTransport),
      ),
      openRouterPlanClient: OpenRouterPlanClient(
        http: ProviderReportingHttp(
          transport: planTransport,
          delay: (_) => planRetry.hold(),
        ),
      ),
      deepSeekWalletClient: DeepSeekWalletClient(
        http: ProviderReportingHttp(
          transport: transport,
          delay: (_) async {
            await retry.hold();
          },
        ),
      ),
      openRouterClient: OpenRouterReportingClient(
        http: ProviderReportingHttp(transport: workspaceTransport),
      ),
    );
    final store = live.credentialStore as SecureProviderCredentialStore;
    final cache = ConnectionSnapshotCache(
      connection: _wallet.storageKey,
      platform: live.cachePlatform,
      readCredentialVersion: () => store.readVersion(_wallet),
    );
    final ui = _ProviderUi(tester, store);
    final planUi = _ProviderUi(
      tester,
      store,
      source: _plan,
      title: 'OpenRouter plan',
    );
    final workspaceUi = _ProviderUi(
      tester,
      store,
      source: _workspace,
      title: 'Workspace reporting',
    );
    ConnectionSnapshotCache cacheFor(ProviderConnectionId source) =>
        ConnectionSnapshotCache(
          connection: source.storageKey,
          platform: live.cachePlatform,
          readCredentialVersion: () => store.readVersion(source),
        );
    final planCache = cacheFor(_plan);
    final workspaceCache = cacheFor(_workspace);
    final geminiAppsCache = cacheFor(_geminiAppsSource);

    var converted = false;
    Future<void> capture(String name, {String provider = 'deepseek'}) async {
      if (!converted) {
        await binding.convertFlutterSurfaceToImage();
        converted = true;
        await tester.pump();
      }
      expect(
        await binding.takeScreenshot('$provider-$phase-$name'),
        isNotEmpty,
      );
    }

    Widget app() => WardPulseApp(
      repository: live.repository,
      clock: () => displayAt,
      credentialStore: store,
      rejectionNotices: live.rejectionNotices,
      codexAccountService: live.codexAccountService,
      claudeAccountService: live.claudeAccountService,
      claudePlanPaused: live.claudePlanPaused,
      enabledConnections: live.enabledConnections,
      geminiMonitoringAction: live.geminiMonitoring?.action,
      geminiAppsImport: live.geminiAppsImport,
      alertThresholdStore: SecureAlertThresholdPreferenceStore(),
      foregroundReportingChecks: live.foregroundReportingChecks,
      scheduleHeadlessSync: (_) async {},
      watchSyncService: const _IsolatedWatch(),
      modeAuthority: authority,
      debugDataAvailable: true,
      demoRepository: const NoProvidersDashboardRepository(),
      mockRepository: const NoProvidersDashboardRepository(),
    );

    expect((await authority.read()).mode, DataMode.live);
    try {
      await tester.pumpWidget(
        RepaintBoundary(key: _providerTestFrame, child: app()),
      );
      if (phase == 'save') {
        expect(await store.readVersion(_wallet), isNull);
        for (final (label, mode) in [
          ('Demo mode', DataMode.demo),
          ('Mock data', DataMode.mock),
        ]) {
          await ui.toggleMode(label, true);
          final value = _newInertValue();
          await ui.save(value);
          await ui.expectRowText('Not verified');
          expect(transport.sends, 0);
          expect(transport.opens, 0);
          expect((await cache.capture()).record, isNull);
          cases.add('${mode.name}-save-without-check');
        }
        await ui.toggleMode('Mock data', false);
        final pausedSave = _newInertValue();
        saveBarrier.holdNextActivation = true;
        Future<void> pauseDuringSave() async {
          try {
            await saveBarrier.entered.future.timeout(
              const Duration(seconds: 10),
            );
            await _pauseAndResume('deepseek-save');
          } finally {
            saveBarrier.release();
          }
        }

        // Join the app-owned future so cleanup also waits for the save on failure.
        await Future.wait([ui.submitWalletSave(pausedSave), pauseDuringSave()]);
        expect(await store.readSecret(_wallet) == pausedSave, isTrue);
        expect(transport.opens, 0);
        expect((await cache.capture()).record, isNull);
        cases.add('activity-pause-save-keeps-key');

        final value = _newInertValue();
        transport.expectKey(value);
        await ui.save(value);
        await ui.expectRowText('Connected');
        await capture('providers');
        await ui.expectBalances(['USD 17.01350', 'CNY 82.40']);
        await capture('dashboard');
        expect(transport.sends, 1);
        final warm = (await cache.capture()).record!;
        cases.add('live-save');

        transport.respond = () async => _response(429);
        await ui.refresh();
        await retry.entered.future.timeout(const Duration(seconds: 10));
        await ui.toggleMode('Demo mode', true);
        retry.reply.complete();
        await ui.toggleMode('Demo mode', false);
        await ui.expectRowText('Not verified');
        expect(transport.sends, 2);
        expect(transport.opens, 2);
        cases.add('retired-retry');

        transport.beforeOpen = beforeSend;
        await ui.refresh();
        await beforeSend.entered.future.timeout(const Duration(seconds: 10));
        await ui.toggleMode('Mock data', true);
        beforeSend.reply.complete();
        await ui.toggleMode('Mock data', false);
        await ui.expectRowText('Not verified');
        expect(transport.sends, 2);
        expect(transport.opens, 3);
        transport.beforeOpen = null;
        cases.add('retired-pending-send');

        transport.respond = inFlight.hold;
        await ui.refresh();
        await inFlight.entered.future.timeout(const Duration(seconds: 10));
        await ui.toggleMode('Mock data', true);
        inFlight.reply.complete(_response(200, _insufficient));
        await ui.toggleMode('Mock data', false);
        await ui.expectRowText('Not verified');
        expect(transport.sends, 3);
        final retained = (await cache.capture()).record!;
        expect(retained.rowId, warm.rowId);
        expect(retained.snapshot.generatedAt, warm.snapshot.generatedAt);
        await ui.expectBalances(['USD 17.01350', 'CNY 82.40']);
        expect(await store.readSecret(_wallet) == value, isTrue);
        cases.add('retired-publication');
      } else {
        final previous = (await store.readSecret(_wallet))!;
        final bound = (await store.readVersion(_wallet))!;
        await ui.expectBalances(['USD 17.01350', 'CNY 82.40']);
        expect(transport.sends, 0);
        cases.add('startup-cache');
        final startup = await planUi.expectDashboardAccount(_plan);
        expect(startup.allowances.single.remaining?.value, '0');
        expect(planTransport.opens, 0);
        cases.add('plan-startup-cache');

        final sibling =
            ScopedReportingCredential(
              scope: _workspaceScope,
              secret: _newInertValue(),
            ).encode();
        await store.writeSecret(_workspace, sibling);

        transport.expectKey(previous);
        await ui.refresh();
        await ui.expectRowText('Connected');
        expect(transport.sends, 1);
        await capture('providers');
        cases.add('persisted-key-refresh');

        final warm = (await cache.capture()).record!;
        transport.respond = held.hold;
        try {
          await ui.refresh();
          await held.entered.future.timeout(const Duration(seconds: 10));
          await _pauseAndResume('deepseek-401');
          held.reply.complete(_response(401));
          await ui.waitForRefreshToFinish();
        } finally {
          held.cancel();
        }
        expect(transport.sends, 2);
        expect(ui.inRow(find.text('Key rejected')), findsNothing);
        expect(
          (await live.rejectionNotices.read()).where(
            (n) => n.connection == _wallet,
          ),
          isEmpty,
        );
        expect((await store.readVersion(_wallet))!.sameCache(bound), isTrue);
        final retained = (await cache.capture()).record!;
        expect(retained.rowId, warm.rowId);
        expect(retained.snapshot.toJsonString(), warm.snapshot.toJsonString());
        cases.add('activity-pause-401-discarded');

        transport.respond = () async => _response(401);
        await ui.refresh();
        await ui.expectRowText('Key rejected');
        expect((await store.readVersion(_wallet))!.sameCache(bound), isTrue);
        final originalNotice = (await live.rejectionNotices.read()).singleWhere(
          (notice) => notice.connection == _wallet,
        );
        expect(originalNotice.dismissed, isFalse);
        cases.add('live-401');

        final replacement = _newInertValue();
        transport.expectKey(replacement);
        transport.respond = () async => _response(200, _insufficient);
        await ui.save(replacement);
        await ui.expectRowText('Connected');
        await ui.expectBalances([
          'USD · Balance unavailable',
          'CNY 0.00',
          'Insufficient funds for API calls',
        ]);
        await capture('dashboard');
        expect((await store.readVersion(_wallet))!.sameCache(bound), isFalse);
        expect(await store.readSecret(_workspace) == sibling, isTrue);
        final recoveredNotice = (await live.rejectionNotices.read())
            .singleWhere((notice) => notice.connection == _wallet);
        expect(recoveredNotice.eventId, originalNotice.eventId);
        expect(recoveredNotice.dismissed, isTrue);
        cases.add('independent-reconnect');

        transport.respond = () async => _response(401);
        await ui.refresh();
        await ui.expectRowText('Key rejected');
        final deletionNotice = (await live.rejectionNotices.read()).singleWhere(
          (notice) => notice.connection == _wallet,
        );
        expect(deletionNotice.eventId, isNot(originalNotice.eventId));
        expect(deletionNotice.dismissed, isFalse);
        expect(workspaceTransport.opens, 0);
        workspaceTransport.expectKey(
          ScopedReportingCredential.decode(sibling).secret,
        );
        workspaceTransport.respond = workspaceReply.hold;
        await ui.refreshDashboard();
        await workspaceReply.entered.future.timeout(
          const Duration(seconds: 10),
        );
        await ui.remove();
        await ui.expectRowText('Not connected');
        expect(await store.readVersion(_wallet), isNull);
        expect((await cache.capture()).record, isNull);
        expect(await store.readSecret(_workspace) == sibling, isTrue);
        final retainedNotice = (await live.rejectionNotices.read()).singleWhere(
          (notice) => notice.connection == _wallet,
        );
        expect(retainedNotice.eventId, deletionNotice.eventId);
        expect(retainedNotice.dismissed, isFalse);
        expect(transport.sends, 5);
        cases.add('independent-delete');

        workspaceReply.reply.complete(
          _response(
            200,
            jsonEncode({
              'data': [
                {
                  'date': workspaceDay.toIso8601String().substring(0, 10),
                  'workspace_id': _workspaceScope,
                  'model': 'example/model',
                  'requests': 7,
                },
              ],
            }),
          ),
        );
        await ui.expectRetainedReportsWithoutWallet();
        final workspace =
            (await workspaceCache.capture()).record!.snapshot.accounts.single;
        expect(workspace.source, _workspace);
        expect(workspace.buckets.single.requests, 7);
        expect(workspaceTransport.opens, 1);
        expect(workspaceTransport.sends, 1);
        expect(workspaceTransport.matchesRequests, isTrue);
        cases.add('in-flight-workspace-survives-deletion');
      }
      expect(transport.matchesRequests, isTrue);
      expect(workspaceTransport.opens, phase == 'save' ? 0 : 1);
      binding.reportData!['walletRequests'] = transport.sends;
      binding.reportData!['siblingRequests'] = workspaceTransport.opens;
      if (phase == 'save') {
        final key = _newInertValue();
        expect(await store.readVersion(_plan), isNull);
        planTransport.expectKey(key);
        await planUi.save(key);
        await planUi.expectRowText('Connected');
        await capture('providers', provider: 'openrouter');
        await planUi.expectBalances([
          'Used: 53 requests',
          'Limit: 50 requests',
          'Remaining: 0 requests',
        ]);
        await capture('dashboard', provider: 'openrouter');
        expect(planTransport.sends, 1);
        expect(workspaceTransport.opens, 0);
        cases.add('plan-live-save');
      } else {
        final workspaceVersion = (await store.readVersion(_workspace))!;
        final workspaceReading =
            (await workspaceCache.capture()).record!.snapshot;
        final geminiAppsReading =
            (await geminiAppsCache.capture()).record!.snapshot;
        final geminiApps = geminiAppsReading.accounts.single;
        final anchor = wearReportAt(workspaceReading);
        final declarations = PhoneLiveBindings.budgetDeclarations;
        expect(declarations.isPhoneOnly(geminiApps), isFalse);
        final expectedSharedStatus = worstProviderStatus([
          sharedSurfaceStatus(workspaceReading, declarations),
          sharedSurfaceStatus(geminiAppsReading, declarations),
        ]);
        expect(expectedSharedStatus, ProviderStatus.unknown);
        final originalKey = (await store.readSecret(_plan))!;
        planTransport.expectKey(originalKey);

        Future<ProviderSnapshot> expectIndependentReport(
          ProviderStatus? cardStatus,
        ) async {
          final plan = await planUi.expectDashboardAccount(
            _plan,
            usedCount: '54',
          );
          await planUi.expectBalances(['Remaining: 0 requests']);
          final card = find.ancestor(
            of: find.text('Remaining: 0 requests'),
            matching: find.byType(AllowanceSummaryCard),
          );
          final mark = find.descendant(
            of: card,
            matching: find.byType(StatusPill),
          );
          if (cardStatus == null) {
            expect(mark, findsNothing);
          } else {
            expect(tester.widget<StatusPill>(mark).status, cardStatus);
          }
          final mixed =
              tester
                  .widget<DashboardScreen>(find.byType(DashboardScreen))
                  .snapshot;
          final workspace = mixed.accounts.singleWhere(
            (account) => account.source == _workspace,
          );
          expect(workspace.toJson(), workspaceReading.accounts.single.toJson());
          final mixedGeminiApps = mixed.accounts.singleWhere(
            (account) => account.source == _geminiAppsSource,
          );
          expect(mixedGeminiApps.toJson(), geminiApps.toJson());
          expect(wearReportAt(mixed), anchor);
          expect(
            sharedSurfaceStatus(mixed, declarations),
            expectedSharedStatus,
          );
          expect(
            (await store.readVersion(_workspace))!.sameCache(workspaceVersion),
            isTrue,
          );
          expect(workspaceTransport.sends, 1);
          return plan;
        }

        final previousPlan = (await planCache.capture()).record!;
        planTransport.respond =
            () async => _response(
              200,
              _dailyCounts.replaceFirst('"used":53', '"used":54'),
            );
        await planUi.refresh();
        await planUi.waitForRefreshToFinish();
        await planUi.expectRowText('Connected');
        final fresh = await expectIndependentReport(null);
        final refreshedPlan = (await planCache.capture()).record!;
        expect(refreshedPlan.rowId, isNot(previousPlan.rowId));
        expect(
          fresh.lastSuccessfulSyncAt!.isAfter(
            previousPlan.snapshot.generatedAt,
          ),
          isTrue,
        );
        expect(fresh.lastSuccessfulSyncAt!.isAfter(anchor!), isTrue);

        displayAt = DateTime.utc(
          capturedAt.year,
          capturedAt.month,
          capturedAt.day + 1,
        );
        // Rebuild the display clock while retaining the loaded DashboardHost.
        await tester.pumpWidget(
          RepaintBoundary(key: _providerTestFrame, child: app()),
        );
        final stale = await expectIndependentReport(ProviderStatus.stale);
        expect(stale.toJson(), fresh.toJson());
        expect((await planCache.capture()).record!.rowId, refreshedPlan.rowId);
        expect(planTransport.sends, 1);
        await capture('stale-dashboard', provider: 'openrouter');
        cases.add('plan-newer-and-stale-reports-stay-local');

        planTransport.respond =
            () async => _response(401, 'synthetic rejection');
        await planUi.refresh();
        await planUi.expectRowText('Key rejected');
        final notice = (await live.rejectionNotices.read()).singleWhere(
          (notice) => notice.connection == _plan,
        );
        expect(notice.dismissed, isFalse);
        cases.add('plan-live-401');

        final reconnected = _newInertValue();
        planTransport.expectKey(reconnected);
        planTransport.respond = () async => _response(200, _dailyCounts);
        await planUi.save(reconnected);
        await planUi.expectRowText('Connected');
        expect(workspaceTransport.sends, 1);
        final recovered = (await live.rejectionNotices.read()).singleWhere(
          (notice) => notice.connection == _plan,
        );
        expect(recovered.eventId, notice.eventId);
        expect(recovered.dismissed, isTrue);
        cases.add('plan-independent-reconnect');

        for (final replace in [true, false]) {
          planRetry = _ReplyGate<void>();
          planTransport.respond = () async => _response(429);
          final sent = planTransport.sends;
          await planUi.refresh();
          await planRetry.entered.future.timeout(const Duration(seconds: 10));
          if (replace) {
            final replacement = _newInertValue();
            await store.writeSecret(_plan, replacement);
            planTransport.expectKey(replacement);
          } else {
            await store.deleteSecret(_plan);
          }
          planRetry.reply.complete();
          await planUi.waitForEdit();
          expect(planTransport.sends, sent + 1);
          expect((await planCache.capture()).record, isNull);
        }
        expect(workspaceTransport.sends, 1);
        cases.add('plan-retry-retired-by-replacement-and-deletion');

        final finalKey = _newInertValue();
        planTransport.expectKey(finalKey);
        planTransport.respond = () async => _response(200, _dailyCounts);
        await planUi.save(finalKey);
        await planUi.expectRowText('Connected');

        // Workspace reconnect and Dashboard refresh retain the Plan generation.
        final planVersion = (await store.readVersion(_plan))!;
        final planRow = (await planCache.capture()).record!.rowId;
        final sent = planTransport.sends;
        ProviderStreamResponse workspaceReport(int requests) {
          return _response(
            200,
            jsonEncode({
              'data': [
                {
                  'date': reportTime()
                      .subtract(const Duration(days: 1))
                      .toIso8601String()
                      .substring(0, 10),
                  'workspace_id': _workspaceScope,
                  'model': 'example/model',
                  'requests': requests,
                },
              ],
            }),
          );
        }

        final managementKey = _newInertValue();
        workspaceTransport.expectKey(managementKey);
        workspaceTransport.respond = () async => workspaceReport(8);
        await workspaceUi.save(managementKey, scope: _workspaceScope);
        await workspaceUi.expectDashboardAccount(_workspace, requests: 8);
        expect(
          (await store.readVersion(_workspace))!.sameCache(workspaceVersion),
          isFalse,
        );
        expect(planTransport.sends, sent);
        expect(
          (await store.readVersion(_plan))!.sameCache(planVersion),
          isTrue,
        );
        expect((await planCache.capture()).record!.rowId, planRow);
        cases.add('workspace-independent-reconnect');

        workspaceTransport.respond = siblingInFlight.hold;
        await workspaceUi.refreshDashboard();
        await siblingInFlight.entered.future.timeout(
          const Duration(seconds: 10),
        );
        await planUi.remove();
        siblingInFlight.reply.complete(workspaceReport(9));
        await workspaceUi.expectDashboardAccount(
          _workspace,
          requests: 9,
          absentSource: _plan,
        );
        expect(planTransport.sends, sent);
        expect((await planCache.capture()).record, isNull);
        cases.add('workspace-refresh-survives-plan-delete');

        await planUi.save(finalKey);
        await planUi.expectRowText('Connected');
        final planInFlight = _ReplyGate<ProviderStreamResponse>();
        planTransport.respond = planInFlight.hold;
        try {
          await planUi.refresh();
          await planInFlight.entered.future.timeout(
            const Duration(seconds: 10),
          );
          await workspaceUi.remove();
          planInFlight.reply.complete(
            _response(200, _dailyCounts.replaceFirst('"used":53', '"used":54')),
          );
          await planUi.waitForRefreshToFinish();
          await planUi.expectRowText('Connected');
          final afterDelete = await planUi.expectDashboardAccount(
            _plan,
            usedCount: '54',
            absentSource: _workspace,
          );
          expect(afterDelete.allowances.single.remaining?.value, '0');
          expect((await workspaceCache.capture()).record, isNull);
          expect(await store.readSecret(_plan) == finalKey, isTrue);
          expect(workspaceTransport.sends, 3);
          cases.add('plan-refresh-survives-workspace-delete');
        } finally {
          planInFlight.cancel();
        }
        await planUi.remove();
      }
      expect(planTransport.matchesRequests, isTrue);
      expect(workspaceTransport.matchesRequests, isTrue);
      binding.reportData!['planRequests'] = planTransport.sends;
      binding.reportData!['workspaceRequests'] = workspaceTransport.sends;
      final gemini = _GeminiCases(
        tester,
        store,
        cacheFor(_gemini),
        geminiTransport,
        geminiAt,
        cases,
        (name) => capture(name, provider: 'gemini'),
        () => (
          opens:
              transport.opens + planTransport.opens + workspaceTransport.opens,
          sends:
              transport.sends + planTransport.sends + workspaceTransport.sends,
        ),
        workspaceTransport,
        binding.reportData!,
      );
      binding.reportData!.addAll(await gemini.run(phase));
      final requestsBeforeImport = (
        geminiTransport.requests.length,
        transport.sends,
        planTransport.sends,
        workspaceTransport.sends,
      );
      await _GeminiAppsCases(
        tester: tester,
        store: store,
        action: live.geminiAppsImport!,
        browser: geminiAppsBrowser,
        cache: geminiAppsCache,
        authority: authority,
        platform: saveBarrier,
        clock: reportTime,
        setOffset: (offset) => reportOffset = offset,
        cases: cases,
      ).run(phase);
      expect((
        geminiTransport.requests.length,
        transport.sends,
        planTransport.sends,
        workspaceTransport.sends,
      ), requestsBeforeImport);
      cases.add('gemini-apps-import-keeps-sibling-network-quiet');
    } finally {
      saveBarrier.release();
      workspaceReply.cancel();
      siblingInFlight.cancel();
      planRetry.cancel();
      retry.cancel();
      beforeSend.cancel();
      inFlight.cancel();
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
    }
    binding.reportData!['completed'] = true;
  }, timeout: const Timeout(Duration(minutes: 2)));
}

Future<void> _pauseAndResume(String name) async {
  final paused = Completer<void>();
  final resumed = Completer<void>();
  final lifecycle = AppLifecycleListener(
    onPause: () {
      if (!paused.isCompleted) paused.complete();
    },
    onResume: () {
      if (paused.isCompleted && !resumed.isCompleted) resumed.complete();
    },
  );
  try {
    // HOST backgrounds this Activity and brings the same task back.
    debugPrint('WARDPULSE_PROVIDER_TEST $name-awaiting-activity-pause');
    await resumed.future.timeout(const Duration(seconds: 25));
  } finally {
    lifecycle.dispose();
  }
}

final class _WalletSaveBarrier implements ConnectionCachePlatform {
  final entered = Completer<void>();
  final _released = Completer<void>();
  bool holdNextActivation = false;
  bool failGeminiAppsRefresh = false;
  bool failGeminiAppsActivation = false;
  Future<void> Function(String ticket)? beforeGeminiAppsActivation;
  Future<void> Function()? afterGeminiAppsActivation;

  void release() {
    holdNextActivation = false;
    if (!_released.isCompleted) _released.complete();
  }

  @override
  Future<Object?> invoke(String method, Map<String, Object?> arguments) async {
    if (arguments['connection'] == _geminiAppsSource.storageKey) {
      if (method == 'finish' && arguments['operation'] == 'activate') {
        await beforeGeminiAppsActivation?.call(
          arguments['activityTicket']! as String,
        );
        if (failGeminiAppsActivation) {
          await const MethodChannelConnectionCachePlatform().invoke(method, {
            'connection': arguments['connection'],
            'lease': arguments['lease'],
            'operation': 'failPairedSelection',
            'activityTicket': arguments['activityTicket'],
          });
          throw StateError('Synthetic Gemini Apps activation failure.');
        }
      }
      if (method == 'writeSnapshot' && failGeminiAppsRefresh) {
        return {'status': 'storageFailure'};
      }
    }
    if (holdNextActivation &&
        method == 'finish' &&
        arguments['connection'] == _wallet.storageKey &&
        arguments['operation'] == 'activate') {
      holdNextActivation = false;
      entered.complete();
      await _released.future;
    }
    final result = await const MethodChannelConnectionCachePlatform().invoke(
      method,
      arguments,
    );
    if (method == 'finish' &&
        arguments['connection'] == _geminiAppsSource.storageKey &&
        arguments['operation'] == 'activate' &&
        result is Map &&
        result['rowId'] is String) {
      await afterGeminiAppsActivation?.call();
    }
    return result;
  }
}

String _newInertValue() =>
    'wardpulse-synthetic-${DateTime.now().microsecondsSinceEpoch}';

ProviderStreamResponse _response(int status, [String body = '']) => (
  statusCode: status,
  headers: {if (status == 429) 'retry-after': '1'},
  body: Stream.value(utf8.encode(body)),
);

final class _ReplyGate<T> {
  final entered = Completer<void>();
  final reply = Completer<T>();

  Future<T> hold() {
    entered.complete();
    return reply.future;
  }

  void cancel() {
    if (entered.isCompleted && !reply.isCompleted) {
      reply.completeError(const ForegroundActivityRetired());
    }
  }
}

final class _TestTransport extends Fake
    implements ProviderStreamingHttpTransport {
  _TestTransport(this.expectedUri);

  final Uri expectedUri;
  Future<ProviderStreamResponse> Function() respond =
      () async => _response(200, _balance);
  _ReplyGate<void>? beforeOpen;
  String? _bearer;
  bool matchesRequests = true;
  int opens = 0;
  int sends = 0;

  void expectKey(String inertValue) => _bearer = 'Bearer $inertValue';

  @override
  Future<ProviderStreamRequest> openGet(Uri uri) async {
    opens++;
    matchesRequests &= uri == expectedUri;
    if (beforeOpen case final gate?) await gate.hold();
    return (
      send: (headers) {
        sends++;
        matchesRequests &=
            _bearer != null && headers['Authorization'] == _bearer;
        return respond();
      },
      abort: () {},
    );
  }
}

final class _NoProviderNetwork extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) => _OfflineClient();
}

final class _OfflineClient extends Fake implements HttpClient {
  @override
  Duration? connectionTimeout;
}

final class _IsolatedWatch extends MethodChannelWatchSyncService {
  const _IsolatedWatch();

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
  }) async {}
}

final class _ProviderUi {
  _ProviderUi(
    this.tester,
    this.store, {
    this.source = _wallet,
    this.title = 'Platform wallet',
  });

  final WidgetTester tester;
  final SecureProviderCredentialStore store;
  final ProviderConnectionId source;
  final String title;

  Finder get rowTitle => find.text(title);

  Finder inRow(Finder target) => find.descendant(
    of: find.ancestor(
      of: rowTitle,
      matching: find.byType(ProviderConnectionRow),
    ),
    matching: target,
  );

  Future<void> _until(
    FutureOr<bool> Function() ready,
    String description, {
    String Function()? timeoutFacts,
  }) async {
    final deadline = Stopwatch()..start();
    while (!await ready()) {
      if (deadline.elapsed >= const Duration(seconds: 10)) {
        fail([description, if (timeoutFacts != null) timeoutFacts()].join(' '));
      }
      await tester.pump(const Duration(milliseconds: 16));
    }
  }

  Future<void> _tap(Finder target) async {
    await _until(
      () => target.hitTestable().evaluate().length == 1,
      '$target is tappable.',
    );
    await tester.tap(target.hitTestable());
    await tester.pump();
  }

  Future<void> _tab(String label) => _tap(
    find.descendant(of: find.byType(NavigationBar), matching: find.text(label)),
  );

  Future<void> _showInList(
    Finder screen,
    Finder target, {
    Finder? anchor,
    VoidCallback? onNotVisible,
    FutureOr<bool> Function()? ready,
    String? description,
  }) async {
    final scrollables = find.descendant(
      of: screen,
      matching: find.byType(Scrollable),
    );
    final visible = target.hitTestable();
    await _until(
      () async {
        if (visible.evaluate().length == 1) return ready?.call() ?? true;
        onNotVisible?.call();
        if (target.evaluate().length == 1) {
          await tester.ensureVisible(target);
        } else if (scrollables.evaluate().isNotEmpty &&
            anchor?.hitTestable().evaluate().isNotEmpty != true) {
          // A credential reload can move the row behind the current viewport.
          // Sweep the lazy list without dragging its pull-to-refresh control.
          final scroll = scrollables.first;
          final position = tester.state<ScrollableState>(scroll).position;
          if (position.hasContentDimensions && position.hasViewportDimension) {
            final next = position.pixels + position.viewportDimension / 2;
            position.jumpTo(
              position.pixels >= position.maxScrollExtent
                  ? position.minScrollExtent
                  : next
                      .clamp(position.minScrollExtent, position.maxScrollExtent)
                      .toDouble(),
            );
          }
        }
        return false;
      },
      description ?? '$screen shows $target.',
      timeoutFacts:
          () =>
              'List mounted: ${scrollables.evaluate().isNotEmpty}. '
              'Target built: ${target.evaluate().length}. '
              'Target visible: ${visible.evaluate().length}. '
              'Row visible: ${rowTitle.hitTestable().evaluate().length}.',
    );
  }

  Finder get _providers => find.byType(ProvidersScreen);

  Future<void> _openProviders() async {
    if (_providers.evaluate().isEmpty) {
      await _tab('Providers');
    }
  }

  Future<void> toggleMode(String label, bool enabled) async {
    await _tab('Settings');
    final toggle = find.widgetWithText(SwitchListTile, label);
    final settings = find.byType(SettingsScreen);
    await _showInList(
      settings,
      toggle,
      ready: () => tester.widget<SwitchListTile>(toggle).onChanged != null,
      description: '$label is enabled.',
    );
    await _tap(toggle);
    await _showInList(
      settings,
      toggle,
      ready: () {
        final tile = tester.widget<SwitchListTile>(toggle);
        return tile.value == enabled && tile.onChanged != null;
      },
      description: '$label changed.',
    );
  }

  Future<void> waitForEdit() async {
    final row = find.ancestor(
      of: rowTitle,
      matching: find.byType(ProviderConnectionRow),
    );
    await _showInList(
      _providers,
      rowTitle,
      ready:
          () =>
              row.evaluate().length == 1 &&
              tester.widget<ProviderConnectionRow>(row).onTap != null,
      description: 'The credential row can be edited.',
    );
  }

  Future<void> _openEditor() async {
    await _openProviders();
    await waitForEdit();
    await _tap(rowTitle);
    await _until(
      () => find.byType(CredentialDialog).evaluate().isNotEmpty,
      'Key dialog opened.',
    );
  }

  Future<void> submitWalletSave(String value) async {
    await _openProviders();
    await waitForEdit();
    final providers = tester.widget<ProvidersScreen>(
      find.byType(ProvidersScreen),
    );
    await providers.onSaveReportingCredential!(
      source,
      CredentialChange.save(value),
    );
  }

  Future<void> save(String value, {String? scope}) async {
    await _openEditor();
    final fields = find.descendant(
      of: find.byType(CredentialDialog),
      matching: find.byType(TextFormField),
    );
    if (scope != null) {
      await tester.ensureVisible(fields.first);
      await tester.enterText(fields.first, scope);
    }
    final field = fields.at(scope == null ? 0 : 1);
    await tester.ensureVisible(field);
    await tester.enterText(field, value);
    await _tap(find.widgetWithText(FilledButton, 'Save'));
    await _until(
      () => find.byType(CredentialDialog).evaluate().isEmpty,
      'Key dialog closed.',
    );
    await _until(() async {
      final saved = await store.readSecret(source);
      return saved ==
          (scope == null
              ? value
              : ScopedReportingCredential(
                scope: scope,
                secret: value,
              ).encode());
    }, 'Persisted key matches the synthetic input.');
    await waitForEdit();
  }

  Future<void> remove() async {
    await _openEditor();
    await _tap(find.widgetWithText(TextButton, 'Remove'));
    await _until(
      () => find.byType(CredentialDialog).evaluate().isEmpty,
      'Key dialog closed.',
    );
    await _until(
      () async => await store.readSecret(source) == null,
      'Persisted key is absent.',
    );
  }

  Finder get _refresh => inRow(
    find.byWidgetPredicate(
      (widget) => widget is IconButton && widget.tooltip == 'Refresh',
    ),
  );

  Future<void> refresh() async {
    await _openProviders();
    await waitForRefreshToFinish();
    await _tap(_refresh);
  }

  Future<void> waitForRefreshToFinish() => _showInList(
    _providers,
    _refresh,
    anchor: rowTitle,
    ready:
        () =>
            _refresh.evaluate().length == 1 &&
            tester.widget<IconButton>(_refresh).onPressed != null,
    description: 'The source refresh is enabled.',
  );

  Future<void> expectRowText(String text) async {
    await _openProviders();
    await _showInList(
      _providers,
      inRow(find.text(text)),
      anchor: rowTitle,
      description: 'The source shows $text.',
    );
  }

  Future<void> expectBalances(List<String> labels) async {
    await _tab('Dashboard');
    for (final label in labels) {
      await _showInList(find.byType(DashboardScreen), find.text(label));
    }
  }

  Future<void> refreshDashboard() async {
    await _tab('Dashboard');
    final refresh = find.descendant(
      of: find.byType(AppBar),
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is IconButton &&
            widget.tooltip == 'Refresh' &&
            widget.onPressed != null,
      ),
    );
    await _tap(refresh);
  }

  Future<ProviderSnapshot> expectDashboardAccount(
    ProviderConnectionId connection, {
    int? requests,
    String? usedCount,
    ProviderConnectionId? absentSource,
  }) async {
    await _tab('Dashboard');
    final dashboard = find.byType(DashboardScreen);
    ProviderSnapshot? account;
    await _until(() {
      if (dashboard.evaluate().length != 1) return false;
      final accounts =
          tester.widget<DashboardScreen>(dashboard).snapshot.accounts;
      if (absentSource != null &&
          accounts.any((account) => account.source == absentSource)) {
        return false;
      }
      account =
          accounts
              .where((account) => account.source == connection)
              .singleOrNull;
      final current = account;
      if (current == null) return false;
      return (requests == null ||
              current.buckets.singleOrNull?.requests == requests) &&
          (usedCount == null ||
              current.allowances.singleOrNull?.used?.value == usedCount);
    }, 'Dashboard shows the expected ${connection.storageKey} report.');
    return account!;
  }

  Future<void> expectRetainedReportsWithoutWallet() async {
    await _tab('Dashboard');
    final dashboard = find.byType(DashboardScreen);
    await _until(
      () {
        if (dashboard.evaluate().length != 1) return false;
        final accounts =
            tester.widget<DashboardScreen>(dashboard).snapshot.accounts;
        ProviderSnapshot? reportFor(ProviderConnectionId source) =>
            accounts.where((account) => account.source == source).singleOrNull;

        return reportFor(_plan) != null &&
            reportFor(_workspace)?.buckets.singleOrNull?.requests == 7 &&
            reportFor(_gemini) != null &&
            accounts.every((account) => account.source != _wallet);
      },
      'Dashboard shows OpenRouter Plan, Workspace and Gemini reports '
      'and has cleared the wallet.',
    );
    final warning = find.byTooltip(
      'Dismiss DeepSeek · Platform wallet rejection warning',
    );
    await _showInList(dashboard, warning);
    expect(warning.hitTestable(), findsOneWidget);
    expect(find.text('Prepaid wallet'), findsNothing);
    expect(find.text('USD · Balance unavailable'), findsNothing);
    expect(find.text('CNY 0.00'), findsNothing);
  }
}
