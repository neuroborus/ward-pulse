import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ward_pulse_bindings/ward_pulse_bindings.dart'
    show normalizeOpenRouterPlanReportJson;
import 'package:ward_pulse_phone/app/ward_pulse_app.dart';
import 'package:ward_pulse_phone/dashboard/apply_alert_settings.dart';
import 'package:ward_pulse_phone/dashboard/connection_snapshot_cache.dart';
import 'package:ward_pulse_phone/dashboard/dashboard_models.dart';
import 'package:ward_pulse_phone/dashboard/dashboard_load.dart';
import 'package:ward_pulse_phone/dashboard/gemini_apps_import.dart';
import 'package:ward_pulse_phone/dashboard/phone_live_bindings.dart';
import 'package:ward_pulse_phone/sync/openai_reporting_client.dart';
import 'package:ward_pulse_phone/sync/provider_reporting_clients.dart';
import 'package:ward_pulse_phone/providers/connection_lifecycle.dart';
import 'package:ward_pulse_phone/providers/codex_account_row.dart';
import 'package:ward_pulse_phone/providers/codex_account_store.dart';
import 'package:ward_pulse_phone/providers/claude_account_store.dart';
import 'package:ward_pulse_phone/sync/claude_account_client.dart';
import 'package:ward_pulse_phone/sync/codex_account_client.dart';
import 'package:ward_pulse_phone/providers/connection_rejection_notice.dart';
import 'package:ward_pulse_phone/providers/cursor_plan_row.dart';
import 'package:ward_pulse_phone/providers/credential_dialog.dart';
import 'package:ward_pulse_phone/providers/gemini_apps_plan_row.dart';
import 'package:ward_pulse_phone/sync/provider_reporting.dart';
import 'package:ward_pulse_phone/dashboard/plan_recoveries.dart';
import 'package:ward_pulse_phone/dashboard/provider_status_color.dart';
import 'package:ward_pulse_phone/dashboard/dashboard_repository.dart';
import 'package:ward_pulse_phone/dashboard/dashboard_screen.dart';
import 'package:ward_pulse_phone/dashboard/google_plan_connection.dart';
import 'package:ward_pulse_phone/dashboard/status_pill.dart';
import 'package:ward_pulse_phone/dashboard/merging_connection_repository.dart';
import 'package:ward_pulse_phone/providers/provider_connection.dart';
import 'package:ward_pulse_phone/providers/alert_threshold_dialogs.dart';
import 'package:ward_pulse_phone/providers/provider_connection_row.dart';
import 'package:ward_pulse_phone/providers/providers_screen.dart';
import 'package:ward_pulse_phone/providers/provider_credential_store.dart';
import 'package:ward_pulse_phone/providers/scoped_reporting_credential.dart';
import 'package:ward_pulse_phone/settings/alert_threshold_preferences.dart';
import 'package:ward_pulse_phone/settings/alert_notification_preferences.dart';
import 'package:ward_pulse_phone/settings/notification_permission_preferences.dart';
import 'package:ward_pulse_phone/settings/settings_screen.dart';
import 'package:ward_pulse_phone/sync/alert_notifications.dart';
import 'package:ward_pulse_phone/sync/notification_coordinator.dart';
import 'package:ward_pulse_phone/sync/headless_provider_sync.dart';
import 'package:ward_pulse_phone/sync/manual_refresh_window.dart';
import 'package:ward_pulse_phone/sync/automatic_poll.dart';
import 'package:ward_pulse_phone/settings/alert_percent_threshold_editor.dart';
import 'package:ward_pulse_phone/settings/watch_ring_preferences.dart';
import 'package:ward_pulse_phone/sync/data_mode.dart';
import 'package:ward_pulse_phone/sync/foreground_activity.dart';
import 'package:ward_pulse_phone/sync/gemini_apps_browser.dart';
import 'package:ward_pulse_phone/settings/refresh_interval_preferences.dart';
import 'package:ward_pulse_phone/widget/phone_widget_preferences.dart';
import 'package:ward_pulse_phone/widget/phone_widget_payload.dart';
import 'package:ward_pulse_phone/widget/phone_widget_sync.dart';
import 'package:ward_pulse_phone/widget/widget_screen.dart';
import 'package:ward_pulse_phone/sync/poll_cadence.dart';
import 'package:ward_pulse_phone/sync/provider_sync_scheduler.dart';
import 'package:ward_pulse_phone/sync/provider_sync_logger.dart';
import 'package:ward_pulse_phone/settings/recovery_notification_preferences.dart';
import 'package:ward_pulse_phone/sync/recovery_notifications.dart';
import 'package:ward_pulse_phone/sync/recovery_wake.dart';
import 'package:ward_pulse_phone/sync/recovery_watchlist.dart';
import 'package:ward_pulse_phone/sync/watch_sync_service.dart';
import 'package:ward_pulse_phone/watchface/watchface_screen.dart';

import 'budget_declarations_test_support.dart';
import 'connection_cache_test_support.dart';
import 'selected_data_freshness_test_support.dart';

void main() {
  setUp(injectBudgetDeclarations);
  // Cases that keep the default Wear service still need its startup reply.
  setUp(answerNoPendingWatchRefresh);

  group('plan retirement reconciliation', () {
    late NativeCacheTestBridge bridge;
    setUpAll(() async => bridge = await NativeCacheTestBridge.start());
    tearDownAll(() => bridge.close());
    setUp(() async {
      await bridge.reset();
      await bridge.invoke('authority', 'initializeMode', {});
    });

    for (final (scenario, feedback) in [
      ('save succeeds', 'Gemini Apps Plan updated'),
      ('save fails', 'Could not save Gemini Apps Plan'),
      ('Live mode retires', null),
    ]) {
      testWidgets('Gemini Apps approval outlives its row when $scenario', (
        tester,
      ) async {
        await tester.runAsync(() async {
          const source = ProviderConnectionId.googleGeminiAppsPlan;
          const deadline = Duration(seconds: 10);
          const ticket = 'fixture-activity';
          const activityChannel = MethodChannel(
            'app.wardpulse/foreground_activity',
          );
          const browserChannel = MethodChannel(
            'app.wardpulse/gemini_apps_import',
          );
          final now = DateTime.utc(2026, 12, 3, 8);
          final fingerprint = 'a' * 64;
          final platform = bridge.platform('foreground');
          final fails = scenario == 'save fails';
          final secure = FakeSecureStorage()..failWrite = fails;
          final store = SecureProviderCredentialStore(
            storage: secure,
            platform: platform,
          );
          final cache = ConnectionSnapshotCache(
            connection: source.storageKey,
            platform: platform,
            readCredentialVersion: () => store.readVersion(source),
          );
          final authority = MemoryDataModeAuthority();
          final owner = GeminiAppsImport(
            connection: GooglePlanConnection.geminiApps(
              credentialStore: store,
              platform: platform,
              cache: cache,
            ),
            access: store.credentialAccess(source)!,
            modeAuthority: authority,
            browser: const MethodChannelGeminiAppsBrowser(),
            clock: () => now,
          );
          final connection = providerConnectionCatalog(
            debugMode: true,
          ).singleWhere((row) => row.id == source);
          final ready = Completer<void>();
          final approving = Completer<void>();
          final activityEnded = Completer<void>();
          final release = Completer<void>();
          final navigation = _GeminiAppsDialogObserver();
          final showRow = ValueNotifier(true);
          final messenger = GlobalKey<ScaffoldMessengerState>();
          final channels = tester.binding.defaultBinaryMessenger;
          late String receipt;
          var changes = 0;
          try {
            await bridge.invoke('test', 'setClock', {
              'value': now.millisecondsSinceEpoch,
            });
            await bridge.invoke('test', 'setActivity', {'ticket': ticket});
            channels.setMockMethodCallHandler(activityChannel, (call) async {
              switch (call.method) {
                case 'begin':
                  approving.complete();
                  await release.future;
                  return ticket;
                case 'valid':
                  return call.arguments == ticket;
                case 'end':
                  await bridge.invoke('test', 'setActivity', {});
                  if (!activityEnded.isCompleted) activityEnded.complete();
                  return null;
                default:
                  throw MissingPluginException();
              }
            });
            channels.setMockMethodCallHandler(browserChannel, (call) async {
              return switch (call.method) {
                'begin' => ticket,
                'valid' || 'openFirefox' => call.arguments == ticket,
                'paste' => receipt,
                _ => throw MissingPluginException(),
              };
            });
            await tester.pumpWidget(
              MaterialApp(
                scaffoldMessengerKey: messenger,
                navigatorObservers: [navigation],
                home: Scaffold(
                  body: ValueListenableBuilder<bool>(
                    valueListenable: showRow,
                    builder:
                        (context, visible, child) =>
                            visible ? child! : const SizedBox.shrink(),
                    child: GeminiAppsPlanRow(
                      connection: connection,
                      action: owner,
                      buildControls:
                          ({leading = const [], required status}) => (
                            status: status,
                            actions: leading,
                          ),
                      onChanged: () async {
                        changes++;
                      },
                      onInitialRead: () => ready.complete,
                    ),
                  ),
                ),
              ),
            );
            await ready.future.timeout(deadline);
            await tester.idle();
            await tester.pump();
            final row = tester.state<State<GeminiAppsPlanRow>>(
              find.byType(GeminiAppsPlanRow),
            );
            final scaffoldMessenger = messenger.currentState!;
            await tester.tap(find.text('Connect'));
            final dialog = await navigation.opened.future.timeout(deadline);
            // The busy row keeps animating behind the dialog.
            await tester.pump();
            await tester.pump(dialog.transitionDuration);
            final code =
                tester
                    .widget<Text>(
                      find.byKey(const ValueKey('gemini-apps-action-code')),
                    )
                    .data!;
            receipt =
                'WPG1:${jsonEncode([
                  code,
                  fingerprint,
                  now.millisecondsSinceEpoch,
                  ['0', now.add(const Duration(hours: 1)).millisecondsSinceEpoch],
                  [null, null],
                ])}';
            await tester.tap(find.text('Open Firefox'));
            await tester.idle();
            await tester.pump();
            final paste = find.widgetWithText(TextButton, 'Paste');
            expect(tester.widget<TextButton>(paste).onPressed, isNotNull);
            await tester.tap(paste);
            await tester.idle();
            await tester.pump();
            final approve = find.widgetWithText(FilledButton, 'Approve');
            expect(tester.widget<FilledButton>(approve).onPressed, isNotNull);
            await tester.tap(approve);
            await approving.future.timeout(deadline);

            showRow.value = false;
            await tester.pump();
            expect(row.mounted, isFalse);
            expect(messenger.currentState, same(scaffoldMessenger));
            expect(find.text('Import Gemini Apps Plan'), findsOneWidget);
            if (feedback == null) await authority.switchTo(DataMode.demo);

            release.complete();
            await navigation.closed.future.timeout(deadline);
            await tester.pumpAndSettle();
            expect(find.byType(AlertDialog), findsNothing);
            final snackbar = find.byType(SnackBar);
            if (feedback == null) {
              expect(snackbar, findsNothing);
            } else {
              expect(find.widgetWithText(SnackBar, feedback), findsOneWidget);
              scaffoldMessenger.removeCurrentSnackBar();
              await tester.pumpAndSettle();
              expect(snackbar, findsNothing);
            }
            expect(changes, feedback == null ? 0 : 1);
            if (fails) {
              expect(await owner.readBinding(), GeminiAppsBinding.recovery);
              expect(secure.values, isEmpty);
            } else {
              final saved = feedback != null;
              expect(
                await store.readSecret(source),
                saved ? fingerprint : null,
              );
              final reading = (await cache.capture()).record;
              expect(
                reading?.snapshot.accounts.single.source,
                saved ? source : null,
              );
            }
          } finally {
            await owner.cancelPending();
            if (!release.isCompleted) release.complete();
            await tester.pumpWidget(const SizedBox.shrink());
            if (approving.isCompleted)
              await activityEnded.future.timeout(deadline);
            showRow.dispose();
            channels.setMockMethodCallHandler(activityChannel, null);
            channels.setMockMethodCallHandler(browserChannel, null);
            browserChannel.setMethodCallHandler(null);
          }
        });
      });
    }

    testWidgets('Gemini Apps Retry survives rearrangement during recovery', (
      tester,
    ) async {
      await tester.runAsync(() async {
        const source = ProviderConnectionId.googleGeminiAppsPlan;
        const deadline = Duration(seconds: 10);
        const ticket = 'fixture-activity';
        const activityChannel = MethodChannel(
          'app.wardpulse/foreground_activity',
        );
        const browserChannel = MethodChannel(
          'app.wardpulse/gemini_apps_import',
        );
        final now = DateTime.utc(2026, 12, 3, 8);
        final confirmedFingerprint = 'a' * 64;
        final replacementFingerprint = 'b' * 64;
        final platform = bridge.platform('foreground');
        final secure = FakeSecureStorage();
        final store = SecureProviderCredentialStore(
          storage: secure,
          platform: platform,
        );
        final access = store.credentialAccess(source)!;
        final cache = ConnectionSnapshotCache(
          connection: source.storageKey,
          platform: platform,
          readCredentialVersion: () => store.readVersion(source),
        );
        final owner = GeminiAppsImport(
          connection: GooglePlanConnection.geminiApps(
            credentialStore: store,
            platform: platform,
            cache: cache,
          ),
          access: access,
          modeAuthority: MemoryDataModeAuthority(),
          browser: const MethodChannelGeminiAppsBrowser(),
          clock: () => now,
        );
        final connection = providerConnectionCatalog(
          debugMode: true,
        ).singleWhere((row) => row.id == source);
        final channels = tester.binding.defaultBinaryMessenger;
        final navigation = _GeminiAppsDialogObserver();
        final rearranged = ValueNotifier(false);
        final reconciling = Completer<void>();
        final release = Completer<void>();
        final recoveryActivityEnded = Completer<void>();
        var sessions = 0;
        String? session;
        String? receipt;

        String reading(String code, String fingerprint) =>
            'WPG1:${jsonEncode([
              code,
              fingerprint,
              now.millisecondsSinceEpoch,
              ['0', now.add(const Duration(hours: 1)).millisecondsSinceEpoch],
              [null, null],
            ])}';

        Future<GeminiAppsImportAction> preview(
          GeminiAppsImportIntent intent,
          String fingerprint,
        ) async {
          final action = await owner.begin(intent);
          await owner.openFirefox(action);
          receipt = reading(action.code, fingerprint);
          await owner.paste(action);
          return action;
        }

        final row = find.byType(GeminiAppsPlanRow);
        final binding = find.descendant(
          of: row,
          matching: find.byType(FutureBuilder<GeminiAppsBinding>),
        );
        Future<void> settleBinding() async {
          final read = tester.widget<FutureBuilder<GeminiAppsBinding>>(binding);
          await read.future!.timeout(deadline);
          await tester.pump();
        }

        try {
          await bridge.invoke('test', 'setClock', {
            'value': now.millisecondsSinceEpoch,
          });
          channels.setMockMethodCallHandler(activityChannel, (call) async {
            switch (call.method) {
              case 'begin':
                await bridge.invoke('test', 'setActivity', {'ticket': ticket});
                return ticket;
              case 'valid':
                return call.arguments == ticket;
              case 'end':
                await bridge.invoke('test', 'setActivity', {});
                if (reconciling.isCompleted &&
                    !recoveryActivityEnded.isCompleted) {
                  recoveryActivityEnded.complete();
                }
                return null;
              default:
                throw MissingPluginException();
            }
          });
          channels.setMockMethodCallHandler(browserChannel, (call) async {
            return switch (call.method) {
              'begin' => session = 'fixture-browser-${++sessions}',
              'valid' || 'openFirefox' => call.arguments == session,
              'paste' => receipt,
              _ => throw MissingPluginException(),
            };
          });

          final connect = await preview(
            GeminiAppsImportIntent.connect,
            confirmedFingerprint,
          );
          await owner.approve(connect);
          final confirmedRowId = (await cache.capture()).record!.rowId!;
          final confirmedVersion = (await access.read())!.version;
          final reconnect = await preview(
            GeminiAppsImportIntent.reconnect,
            replacementFingerprint,
          );
          secure.failWrite = true;
          await expectLater(owner.approve(reconnect), throwsStateError);
          secure.failWrite = false;
          expect(await access.isPairedSelectionFenced(), isTrue);

          await tester.pumpWidget(
            MaterialApp(
              navigatorObservers: [navigation],
              home: Scaffold(
                body: ValueListenableBuilder<bool>(
                  valueListenable: rearranged,
                  builder: (context, behindSibling, child) {
                    const sibling = SizedBox(height: 2000);
                    return ListView(
                      children:
                          behindSibling ? [sibling, child!] : [child!, sibling],
                    );
                  },
                  child: GeminiAppsPlanRow(
                    connection: connection,
                    action: owner,
                    buildControls:
                        ({leading = const [], required status}) => (
                          status: status,
                          actions: leading,
                        ),
                    onChanged: () {
                      rearranged.value = true;
                      reconciling.complete();
                      return release.future;
                    },
                  ),
                ),
              ),
            ),
          );
          await settleBinding();
          final original = tester.state<State<GeminiAppsPlanRow>>(row);
          final route = ModalRoute.of(original.context)!;
          expect(route.isCurrent, isTrue);
          final retry = find.widgetWithText(TextButton, 'Retry');
          expect(
            tester.widget<TextButton>(retry.hitTestable()).onPressed,
            isNotNull,
          );
          await tester.tap(retry);
          await reconciling.future.timeout(deadline);
          await tester.pump();
          expect(original.mounted, isFalse);
          expect(route.isCurrent, isTrue);
          expect(navigation.opened.isCompleted, isFalse);
          expect(sessions, 2);

          rearranged.value = false;
          await tester.pump();
          await settleBinding();
          expect(
            tester.state<State<GeminiAppsPlanRow>>(row),
            isNot(same(original)),
          );
          final reconnectControl = find.widgetWithText(TextButton, 'Reconnect');
          final busyDuringRecovery =
              tester.widget<TextButton>(reconnectControl).onPressed == null;

          release.complete();
          final dialog = await navigation.opened.future.timeout(deadline);
          await tester.pump();
          await tester.pump(dialog.transitionDuration);
          expect(dialog.isCurrent, isTrue);
          expect(find.byType(AlertDialog), findsOneWidget);
          expect(sessions, 3);
          expect(busyDuringRecovery, isTrue);
          final code =
              tester
                  .widget<Text>(
                    find.byKey(const ValueKey('gemini-apps-action-code')),
                  )
                  .data!;
          expect(code != reconnect.code, isTrue);
          expect(find.text('Approve'), findsNothing);
          await tester.tap(find.text('Open Firefox'));
          await tester.idle();
          await tester.pump();
          receipt = reading(code, replacementFingerprint);
          await tester.tap(find.text('Paste'));
          await tester.idle();
          await tester.pump();
          final approve = find.widgetWithText(FilledButton, 'Approve');
          expect(tester.widget<FilledButton>(approve).onPressed, isNotNull);
          await tester.tap(find.text('Cancel'));
          await navigation.closed.future.timeout(deadline);
          await tester.idle();
          await tester.pump();
          await settleBinding();
          await tester.pumpAndSettle();
          expect(route.isCurrent, isTrue);
          expect(find.byType(AlertDialog), findsNothing);
          expect(
            tester.widget<TextButton>(reconnectControl).onPressed,
            isNotNull,
          );
          expect(await access.isPairedSelectionFenced(), isFalse);
          final restored = (await access.read())!;
          expect(restored.version.sameCache(confirmedVersion), isTrue);
          expect(restored.version.revision, confirmedVersion.revision);
          expect(restored.value == confirmedFingerprint, isTrue);
          expect((await cache.capture()).record!.rowId, confirmedRowId);
        } finally {
          try {
            final cancellation = owner.cancelPending();
            if (!release.isCompleted) release.complete();
            await cancellation;
            await tester.pumpWidget(const SizedBox.shrink());
            if (reconciling.isCompleted) {
              await recoveryActivityEnded.future.timeout(deadline);
            }
          } finally {
            rearranged.dispose();
            channels.setMockMethodCallHandler(activityChannel, null);
            channels.setMockMethodCallHandler(browserChannel, null);
            browserChannel.setMethodCallHandler(null);
          }
        }
      });
    });

    for (final path in ['refresh', 'retained', 'scheduled']) {
      final retireAccepted = path == 'retained';
      final scheduled = path == 'scheduled';
      testWidgets(
        switch (path) {
          'retained' =>
            'paired cleanup waits for retained reads and finishes while Wear is pending',
          'scheduled' =>
            'paired cleanup and Activity release finish while scheduled Wear readiness is held',
          _ =>
            'paired cleanup waits for the current load after refresh supersedes reconciliation',
        },
        (tester) async {
          await tester.runAsync(() async {
            const gemini = ProviderConnectionId.googleGeminiAppsPlan;
            const sibling = ProviderConnectionId.googleAntigravityPlan;
            const deadline = Duration(seconds: 10);
            const activity = MethodChannelForegroundActivity();
            const activityChannel = MethodChannel(
              'app.wardpulse/foreground_activity',
            );
            final secure = FakeSecureStorage()..serializeOperations = true;
            final platform = bridge.platform('foreground');
            final store = SecureProviderCredentialStore(
              storage: secure,
              platform: platform,
            );
            final authority = MethodChannelDataModeAuthority(
              platform: platform,
            );
            final sample = DashboardSnapshot.fromJsonString(
              File(
                '../../fixtures/snapshots/dashboard_google.json',
              ).readAsStringSync(),
            );
            final replacementAt = sample.generatedAt.add(
              const Duration(minutes: 1),
            );
            Future<bool> storeReport(
              ProviderConnectionId source, {
              DateTime? observedAt,
            }) async {
              final cache = ConnectionSnapshotCache(
                connection: source.storageKey,
                platform: platform,
                readCredentialVersion: () => store.readVersion(source),
              );
              final account = ProviderSnapshot.fromJson({
                ...sample.accounts.single.toJson(),
                'connection': source.storageKey,
                if (observedAt != null)
                  'lastSuccessfulSyncAt': observedAt.toIso8601String(),
              });
              final report = sample.withAccounts([account]);
              return cache.store(
                observedAt == null
                    ? report
                    : DashboardSnapshot.fromJson({
                      ...report.toJson(),
                      'generatedAt': observedAt.toIso8601String(),
                    }),
                (await store.readVersion(source))!,
              );
            }

            for (final source in [gemini, sibling]) {
              await store.writeSecret(source, 'local-test@example.invalid');
              expect(await storeReport(source), isTrue);
            }
            String slot(ProviderConnectionId source) =>
                secure.values.keys.singleWhere(
                  (key) => key.startsWith(
                    'wardpulse.connection.${source.storageKey}.',
                  ),
                );
            final retiredSlot = slot(gemini);
            final siblingSlot = slot(sibling);
            final connection = GooglePlanConnection.geminiApps(
              credentialStore: store,
              platform: platform,
            );
            final action = GeminiAppsImport(
              connection: connection,
              access: store.credentialAccess(gemini)!,
              modeAuthority: authority,
              browser: const MethodChannelGeminiAppsBrowser(),
              activity: activity,
            );
            final repository = connection.cachedRepository(
              fallback: GooglePlanConnection.antigravity(
                credentialStore: store,
                platform: platform,
                runCommand: (_) => throw StateError('Unexpected CLI command.'),
              ).cachedRepository(
                fallback: const NoProvidersDashboardRepository(),
              ),
            );
            final firstPublished = Completer<void>();
            final siblingPublished = Completer<DashboardSnapshot>();
            bool currentSibling(DashboardSnapshot snapshot) =>
                snapshot.accounts.length == 1 &&
                snapshot.accounts.single.source == sibling &&
                (!retireAccepted ||
                    snapshot.accounts.single.lastSuccessfulSyncAt ==
                        replacementAt);
            final watch =
                _FakeWatchSyncService()
                  ..established = false
                  // Leave an owed summary for the scheduled tick, even when
                  // the Plan repositories only read their caches.
                  ..fail = scheduled
                  ..onSync = (snapshot) {
                    if (!firstPublished.isCompleted) {
                      firstPublished.complete();
                    } else if (!siblingPublished.isCompleted &&
                        currentSibling(snapshot)) {
                      siblingPublished.complete(snapshot);
                    }
                  };
            final enteredReconciliation = Completer<void>();
            final releaseReconciliation = Completer<void>();
            final enteredSiblingRead = Completer<void>();
            final releaseSiblingRead = Completer<void>();
            final deleteQueued = Completer<bool>();
            final deleteStarted = Completer<void>();
            final releaseDelete = Completer<void>();
            final releaseLauncher = Completer<void>();
            final launcherPublished = Completer<DashboardSnapshot>();
            final wearWaiting = Completer<void>();
            final releaseWear = Completer<void>();
            final scheduledDrop = Completer<DashboardSnapshot>();
            final scheduler = _ManualProviderSyncScheduler();
            var siblingReadFinished = false;
            final widgetSync = _FakePhoneWidgetSyncService();
            const publication = MethodChannel(
              'app.wardpulse/widget_publication',
            );
            final messenger = tester.binding.defaultBinaryMessenger;
            Future<void>? recovery;
            Future<void>? refreshing;
            String? activityTicket;
            var nextActivity = 0;
            try {
              messenger.setMockMethodCallHandler(activityChannel, (call) async {
                switch (call.method) {
                  case 'begin':
                    if (activityTicket != null) return null;
                    final ticket =
                        activityTicket = 'recovery-${++nextActivity}';
                    await bridge.invoke('test', 'setActivity', {
                      'ticket': ticket,
                    });
                    return ticket;
                  case 'valid':
                    return activityTicket != null &&
                        call.arguments == activityTicket;
                  case 'end':
                    if (call.arguments == activityTicket) {
                      activityTicket = null;
                      await bridge.invoke('test', 'setActivity', {});
                    }
                    return null;
                  default:
                    throw MissingPluginException();
                }
              });
              await tester.pumpWidget(
                WardPulseApp(
                  repository: repository,
                  credentialStore: store,
                  phoneWidgetSyncService: widgetSync,
                  watchSyncService: watch,
                  syncScheduler: scheduler,
                  modeAuthority: authority,
                  scheduleHeadlessSync: (_) async {},
                ),
              );
              await firstPublished.future.timeout(deadline);
              watch.established = true;
              await tester.tap(find.text('Providers'));
              await tester.pump();
              final screen = tester.widget<ProvidersScreen>(
                find.byType(ProvidersScreen),
              );
              if (scheduled) {
                watch.fail = false;
                watch.onDrop = scheduledDrop.complete;
                watch.beforeSync = () {
                  watch.beforeSync = null;
                  wearWaiting.complete();
                  return releaseWear.future;
                };
                scheduler.tick();
                await wearWaiting.future.timeout(deadline);
              }
              widgetSync.beforeLoad = () {
                widgetSync.beforeLoad = null;
                enteredReconciliation.complete();
                return releaseReconciliation.future;
              };
              secure.onDeleteQueued = (key) {
                if (key == retiredSlot) {
                  deleteQueued.complete(siblingReadFinished);
                }
              };
              secure.beforeDelete = (key) async {
                if (key != retiredSlot) return;
                deleteStarted.complete();
                await releaseDelete.future;
              };
              final disconnect = action.disconnect(
                onSelectionChanged: screen.onGeminiAppsChanged!,
              );
              recovery = disconnect;
              Future<void> finishRecovery() async {
                releaseDelete.complete();
                await disconnect.timeout(deadline);
                expect(secure.values.containsKey(retiredSlot), isFalse);
                expect(activityTicket, isNull);
                expect(releaseWear.isCompleted, isFalse);
                final siblingTicket = await activity.begin();
                expect(siblingTicket, isNotNull);
                await activity.end(siblingTicket!);
              }

              await enteredReconciliation.future.timeout(deadline);
              Future<void> holdSiblingRead(String key) async {
                if (key != siblingSlot || enteredSiblingRead.isCompleted)
                  return;
                enteredSiblingRead.complete();
                await releaseSiblingRead.future;
                siblingReadFinished = true;
              }

              Future<void>? retired;
              if (!scheduled) {
                await tester.pump();
                final load =
                    tester
                        .widget<FutureBuilder<DashboardSnapshot>>(
                          find.byType(FutureBuilder<DashboardSnapshot>),
                        )
                        .future!;
                retired = expectLater(
                  load,
                  throwsA(
                    isA<DashboardLoadException>().having(
                      (error) => error.details,
                      'details',
                      'Connection changed during refresh.',
                    ),
                  ),
                );
              }

              if (retireAccepted) {
                watch.beforeSync = () {
                  if (!wearWaiting.isCompleted) wearWaiting.complete();
                  return releaseWear.future;
                };
                widgetSync.input = const PhoneWidgetPublicationInput(load: 1);
                widgetSync.beforeSync = (snapshot) async {
                  if (currentSibling(snapshot)) await releaseLauncher.future;
                };
                widgetSync.onSync = (snapshot) {
                  if (currentSibling(snapshot) &&
                      !launcherPublished.isCompleted) {
                    launcherPublished.complete(snapshot);
                  }
                };
                var retires = true;
                var replacedSibling = false;
                messenger.setMockMethodCallHandler(publication, (call) async {
                  if (call.method != 'accept') throw MissingPluginException();
                  if (retires) {
                    retires = false;
                    replacedSibling = await storeReport(
                      sibling,
                      observedAt: replacementAt,
                    );
                    secure.beforeRead = holdSiblingRead;
                  }
                  return true;
                });
                releaseReconciliation.complete();
                await retired!.timeout(deadline);
                expect(replacedSibling, isTrue);
              } else {
                secure.beforeRead = holdSiblingRead;
                if (!scheduled) {
                  refreshing = screen.onRefresh();
                  await enteredSiblingRead.future.timeout(deadline);
                }
                releaseReconciliation.complete();
                await retired?.timeout(deadline);
              }
              await enteredSiblingRead.future.timeout(deadline);
              await tester.idle();
              expect(deleteQueued.isCompleted, isFalse);
              expect(activityTicket, isNotNull);
              releaseSiblingRead.complete();
              if (retireAccepted) await wearWaiting.future.timeout(deadline);
              expect(await deleteQueued.future.timeout(deadline), isTrue);
              await deleteStarted.future.timeout(deadline);
              expect(secure.values.containsKey(retiredSlot), isTrue);
              if (retireAccepted) {
                expect(launcherPublished.isCompleted, isFalse);
                releaseLauncher.complete();
                expect(
                  (await launcherPublished.future.timeout(
                    deadline,
                  )).accounts.single.lastSuccessfulSyncAt,
                  replacementAt,
                );
                await finishRecovery();
                expect(siblingPublished.isCompleted, isFalse);
                releaseWear.complete();
              }
              final published = await siblingPublished.future.timeout(deadline);
              expect(published.accounts.single.source, sibling);
              if (scheduled) {
                await finishRecovery();
                releaseWear.complete();
                final stale = await scheduledDrop.future.timeout(deadline);
                expect(
                  stale.accounts.map((account) => account.source),
                  contains(gemini),
                );
              }
            } finally {
              for (final release in [
                releaseReconciliation,
                releaseSiblingRead,
                releaseDelete,
                releaseLauncher,
                releaseWear,
              ]) {
                if (!release.isCompleted) release.complete();
              }
              try {
                await refreshing;
                await recovery;
              } finally {
                await tester.pumpWidget(const SizedBox());
                await scheduler.dispose();
                messenger.setMockMethodCallHandler(activityChannel, null);
                if (retireAccepted) {
                  messenger.setMockMethodCallHandler(publication, null);
                }
                await bridge.invoke('test', 'setActivity', {});
              }
            }
          });
        },
        timeout: const Timeout(Duration(seconds: 60)),
      );
    }

    for (final (label, automatic) in [
      ('a due tick', true),
      ('a Wear refresh tap', false),
    ]) {
      testWidgets(
        '$label refreshes Workspace during a held OpenRouter Plan check',
        (tester) async {
          await tester.runAsync(() async {
            const plan = ProviderConnections.openRouterPlan;
            const workspace = ProviderConnections.openRouterPlatform;
            const scope = 'workspace-example';
            const activity = MethodChannel('app.wardpulse/foreground_activity');
            const ticket = 'plan-activity';
            const deadline = Duration(seconds: 10);
            var now = DateTime.utc(2026, 12, 4, 12);
            final planSent = Completer<void>();
            final planReply = Completer<ProviderStreamResponse>();
            final requests = <String>[];
            final transport = _OpenRouterPollTransport((uri) async {
              requests.add(uri.path);
              if (uri.path == '/api/v1/key') {
                if (!planSent.isCompleted) planSent.complete();
                return planReply.future;
              }
              final body = jsonEncode({
                'data': [
                  {
                    'date': '2026-12-03',
                    'workspace_id': scope,
                    'model': 'example/model',
                    'requests': now.hour,
                  },
                ],
              });
              return (
                statusCode: 200,
                headers: const <String, String>{},
                body: Stream.value(utf8.encode(body)),
              );
            });
            final platform = bridge.platform('foreground');
            final authority = MethodChannelDataModeAuthority(
              platform: platform,
            );
            final http = ProviderReportingHttp(transport: transport);
            final live = PhoneLiveBindings.create(
              secureStorage: FakeSecureStorage(),
              cachePlatform: platform,
              clock: () => now,
              openRouterPlanClient: OpenRouterPlanClient(http: http),
              openRouterClient: OpenRouterReportingClient(http: http),
            );
            final scheduler = _ManualProviderSyncScheduler();
            final watch = _FakeWatchSyncService();
            final initial = Completer<void>();
            final refreshed = Completer<void>();
            watch.onSync = (snapshot) {
              final requests =
                  snapshot.accounts
                      .where((account) => account.source == workspace)
                      .singleOrNull
                      ?.buckets
                      .singleOrNull
                      ?.requests;
              if (requests == 12 && !initial.isCompleted) initial.complete();
              if (requests == 13 && !refreshed.isCompleted)
                refreshed.complete();
            };
            Future<void> setNativeClock() async {
              await bridge.invoke('test', 'setClock', {
                'value': now.millisecondsSinceEpoch,
              });
            }

            final messenger = tester.binding.defaultBinaryMessenger;
            messenger.setMockMethodCallHandler(activity, (call) async {
              return switch (call.method) {
                'begin' => ticket,
                'valid' => call.arguments == ticket,
                'end' => null,
                _ => throw StateError('Unexpected Activity method'),
              };
            });
            Future<void>? checking;
            try {
              await bridge.invoke('test', 'setActivity', {'ticket': ticket});
              await setNativeClock();
              await live.credentialStore.writeSecret(
                plan,
                'synthetic-plan-key',
              );
              await live.credentialStore.writeSecret(
                workspace,
                const ScopedReportingCredential(
                  scope: scope,
                  secret: 'synthetic-workspace-key',
                ).encode(),
              );
              await tester.pumpWidget(
                WardPulseApp(
                  clock: () => now,
                  repository: live.repository,
                  credentialStore: live.credentialStore,
                  enabledConnections: live.enabledConnections,
                  foregroundReportingChecks: live.foregroundReportingChecks,
                  syncScheduler: scheduler,
                  watchSyncService: watch,
                  scheduleHeadlessSync: (_) async {},
                  modeAuthority: authority,
                ),
              );
              await initial.future.timeout(deadline);
              await tester.tap(find.text('Providers'));
              await tester.pump();
              final navigation = tester.widget<NavigationBar>(
                find.byType(NavigationBar),
              );
              expect(
                navigation.destinations[navigation.selectedIndex],
                isA<NavigationDestination>().having(
                  (destination) => destination.label,
                  'label',
                  'Providers',
                ),
              );
              final providers = find.byType(ProvidersScreen);
              expect(providers, findsOneWidget);
              final screen = tester.widget<ProvidersScreen>(providers);
              final refresh = screen.onRefreshReportingConnection;
              expect(refresh, isNotNull);
              checking = refresh!(plan);
              await planSent.future.timeout(deadline);

              now = now.add(const Duration(hours: 1));
              await setNativeClock();
              if (automatic) {
                scheduler.tick();
              } else {
                watch.receive!(_legacyWatchIntent(await authority.read()));
              }
              await refreshed.future.timeout(deadline);
              expect(requests, [
                '/api/v1/activity',
                '/api/v1/key',
                '/api/v1/activity',
              ]);
              if (!automatic) expect(watch.anchors.last, now);
            } finally {
              planReply.complete((
                statusCode: 200,
                headers: const <String, String>{},
                body: Stream.value(utf8.encode('{"data":{}}')),
              ));
              try {
                await checking;
              } finally {
                await tester.pumpWidget(const SizedBox());
                messenger.setMockMethodCallHandler(activity, null);
                await scheduler.dispose();
              }
            }
          });
        },
        timeout: const Timeout(Duration(seconds: 60)),
      );
    }

    testWidgets(
      'paused Claude stays out of manual, scheduled, and Wear-request refreshes',
      (tester) async {
        await tester.runAsync(() async {
          final secure = FakeSecureStorage();
          final platform = bridge.platform('foreground');
          var instant = DateTime.utc(2026, 1, 1, 12);
          await SecureClaudeAccountStore(
            storage: secure,
            platform: platform,
          ).write(
            ClaudeAccountSession(
              accessToken: 'fake-upgrade-access',
              refreshToken: 'fake-upgrade-refresh',
              accountId: 'fake-upgrade-account',
              expiresAt: instant,
            ),
          );
          final personalRequests = <Uri>[];
          final live = PhoneLiveBindings.create(
            claudePlanPaused: true,
            secureStorage: secure,
            cachePlatform: platform,
            clock: () => instant,
            claudeClient: ClaudeAccountClient(
              clock: () => instant,
              transport: _RecordingClaudeTransport(personalRequests),
            ),
            cursorClient: CursorPlanClient(
              http: ProviderReportingHttp(transport: _PlanReportingTransport()),
            ),
          );
          await live.credentialStore.writeSecret(
            ProviderConnections.cursorPlan,
            'fake-cursor-session',
          );
          final scheduler = _ManualProviderSyncScheduler();
          final watch = _FakeWatchSyncService();
          final publications = <DateTime, Completer<DashboardSnapshot>>{};
          watch.onSync = (snapshot) {
            final publication = publications[snapshot.generatedAt];
            if (publication != null && !publication.isCompleted) {
              publication.complete(snapshot);
            }
          };
          Future<DashboardSnapshot> refresh(
            Future<void> Function() trigger,
          ) async {
            final published =
                publications[instant] = Completer<DashboardSnapshot>();
            await bridge.invoke('test', 'setClock', {
              'value': instant.millisecondsSinceEpoch,
            });
            await trigger();
            final snapshot = await published.future;
            await tester.pumpAndSettle();
            instant = instant.add(const Duration(hours: 1));
            return snapshot;
          }

          try {
            // Keep the expired session installed during all four loads. The
            // live repository must exclude it even before cleanup runs.
            final snapshots = [
              await refresh(
                () => tester.pumpWidget(
                  WardPulseApp(
                    repository: live.repository,
                    credentialStore: live.credentialStore,
                    claudeAccountService: live.claudeAccountService,
                    claudePlanPaused: live.claudePlanPaused,
                    rejectionNotices: live.rejectionNotices,
                    syncScheduler: scheduler,
                    watchSyncService: watch,
                    readExhaustedWindows: (_) => const [],
                  ),
                ),
              ),
              await refresh(() async => scheduler.tick()),
              await refresh(() => tester.tap(find.byTooltip('Refresh'))),
              await refresh(() async => watch.refreshHandler!()),
            ];
            for (final snapshot in snapshots) {
              expect(snapshot.accounts.map((account) => account.connection), [
                'cursor.plan',
              ]);
              expect(snapshot.alerts, isEmpty);
            }
            expect(personalRequests, isEmpty);
          } finally {
            try {
              await tester.pumpWidget(const SizedBox());
            } finally {
              await scheduler.dispose();
            }
          }
        });
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );

    testWidgets(
      'Codex encrypted-read failure reconciles before post-lease cleanup feedback',
      (tester) async {
        await tester.runAsync(() async {
          const id = ProviderConnections.codexPlan;
          final secure = FakeSecureStorage();
          final platform = ObservingCachePlatform(
            bridge.platform('foreground'),
          );
          final now = DateTime.utc(2026, 11, 18, 12);
          final live = PhoneLiveBindings.create(
            secureStorage: secure,
            cachePlatform: platform,
            codexClient: CodexAccountClient(
              transport: _PlanCodexTransport(),
              clock: () => now,
            ),
            openAiClient: OpenAiReportingClient(
              http: ProviderReportingHttp(transport: _PlanReportingTransport()),
            ),
          );
          final store = SecureCodexAccountStore(
            storage: secure,
            platform: platform,
          );
          final session = CodexAccountSession(
            accessToken: 'synthetic-access',
            refreshToken: 'synthetic-refresh',
            accountId: 'synthetic-account',
            refreshedAt: now,
          );
          await store.write(session);
          final keys = <String>[];
          secure.onRead = (key, _) => keys.add(key);
          await store.readVersioned();
          final slot = keys.singleWhere(
            (key) => secure.values[key] == jsonEncode(session.toJson()),
          );
          await live.credentialStore.writeSecret(
            ProviderConnections.openAiPlatform,
            'synthetic-reporting-key',
          );
          final initialSync = Completer<void>();
          final removalSync = Completer<void>();
          final cleanupStarted = Completer<void>();
          final releaseCleanup = Completer<void>();
          const channel = MethodChannel('app.wardpulse/watch_sync');
          final messenger = tester.binding.defaultBinaryMessenger;
          final payloads = <Map>[];
          messenger.setMockMethodCallHandler(channel, (call) async {
            payloads.add(
              jsonDecode((call.arguments as Map)['payload'] as String) as Map,
            );
            if (!initialSync.isCompleted) {
              initialSync.complete();
            } else if (!removalSync.isCompleted) {
              removalSync.complete();
            }
            return null;
          });
          final replies = <Future<Object?>>[];
          var joined = 0;
          bridge.onInvoke = replies.add;
          secure.onRead =
              (key, completion) => replies.add(
                completion.then<Object?>(
                  (value) => value,
                  onError: (_) => null,
                ),
              );
          Future<void> drain() async {
            do {
              final batch = replies.sublist(joined);
              joined = replies.length;
              await Future.wait(batch);
              await tester.idle();
              await tester.pump();
              await tester.idle();
            } while (joined != replies.length);
          }

          String? deletionLease;
          var deletionReleased = false, settled = false;
          platform.onComplete = (method, args, result) {
            if (args['connection'] != id.storageKey) return;
            if (method == 'acquire' && args['action'] == 'delete') {
              deletionLease = (result! as Map)['lease'] as String;
            }
            if (method == 'finish' &&
                deletionLease != null &&
                args['lease'] == deletionLease &&
                args['operation'] == 'release') {
              deletionReleased = true;
              // Earlier cleanup under the lease has already completed normally.
              secure.beforeDelete = (key) async {
                if (key == 'wardpulse.codex-companion.config') {
                  cleanupStarted.complete();
                  await releaseCleanup.future;
                  throw StateError('Synthetic post-lease companion failure.');
                }
              };
            }
          };
          Future<void>? editing;
          try {
            tester.view.physicalSize = Size(
              tester.view.physicalSize.width,
              2400 * tester.view.devicePixelRatio,
            );
            await tester.pumpWidget(
              WardPulseApp(
                repository: live.repository,
                credentialStore: live.credentialStore,
                codexAccountService: live.codexAccountService,
                claudeAccountService: live.claudeAccountService,
                rejectionNotices: live.rejectionNotices,
                watchSyncService: const MethodChannelWatchSyncService(),
              ),
            );
            await initialSync.future;
            await drain();
            final app = find.byType(FutureBuilder<DashboardSnapshot>);
            final beforeLoad =
                tester.widget<FutureBuilder<DashboardSnapshot>>(app).future!;
            final before = await beforeLoad;
            expect(
              before.accounts.map((a) => a.connection),
              containsAll(['openai.plan', 'openai.platform']),
            );
            await tester.tap(find.text('Providers'));
            await drain();
            await tester.scrollUntilVisible(
              find.text('Codex plan'),
              300,
              scrollable: find.byType(Scrollable).first,
            );
            await drain();
            final row = find.byType(CodexAccountRow);
            final owner = tester.state(row);
            final rowFinder = find.widgetWithText(
              ProviderConnectionRow,
              'Codex plan',
            );
            expect(
              find.descendant(of: rowFinder, matching: find.text('Connected')),
              findsOneWidget,
            );
            secure.failReadKey = slot;
            editing =
                (tester.widget<ProviderConnectionRow>(rowFinder).onTap
                        as dynamic)()
                    as Future<void>;
            editing = editing.then((_) {
              settled = true;
            });
            await tester.pumpAndSettle();
            await tester.tap(find.text('Disconnect'));
            await cleanupStarted.future;
            await tester.pump();
            final load =
                tester.widget<FutureBuilder<DashboardSnapshot>>(app).future!;
            final accepted = await load;
            await removalSync.future;
            await drain();
            final visible =
                tester
                    .widget<ProvidersScreen>(find.byType(ProvidersScreen))
                    .snapshot!;
            final payload = payloads.last;
            expect(
              [
                deletionReleased,
                owner.mounted && identical(tester.state(row), owner),
                find
                    .descendant(
                      of: rowFinder,
                      matching: find.text('Not connected'),
                    )
                    .hitTestable()
                    .evaluate()
                    .length,
                identical(beforeLoad, load),
                accepted.accounts.any((a) => a.connection == 'openai.plan'),
                visible.accounts.any((a) => a.connection == 'openai.plan'),
                accepted.accounts.any(
                  (a) =>
                      a.connection == 'openai.platform' &&
                      a.status == ProviderStatus.ok,
                ),
                visible.accounts.any(
                  (a) =>
                      a.connection == 'openai.platform' &&
                      a.status == ProviderStatus.ok,
                ),
                (payload['providers'] as List).any(
                  (p) => p['provider'] == 'codex',
                ),
                (payload['providers'] as List).any(
                  (p) => p['provider'] == 'openai',
                ),
                payloads.length,
                settled,
              ],
              [
                true,
                true,
                1,
                false,
                false,
                false,
                true,
                true,
                false,
                true,
                2,
                false,
              ],
              reason:
                  'The owned row, app, Providers and watch must reconcile '
                  'once while only post-lease companion cleanup is held.',
            );
            expect(
              find.text('Disconnected, but local cleanup remains'),
              findsNothing,
            );
            releaseCleanup.complete();
            await editing;
            await drain();
            expect(
              find.text('Disconnected, but local cleanup remains'),
              findsOneWidget,
            );
            expect(
              tester.widget<FutureBuilder<DashboardSnapshot>>(app).future,
              same(load),
            );
            expect(payloads, hasLength(2));
          } finally {
            if (!releaseCleanup.isCompleted) releaseCleanup.complete();
            try {
              if (find.byType(AlertDialog).evaluate().isNotEmpty) {
                Navigator.of(tester.element(find.byType(AlertDialog))).pop();
              }
              try {
                await tester.pumpWidget(const SizedBox());
              } finally {
                if (editing != null) await editing;
              }
            } finally {
              try {
                await drain();
              } finally {
                platform.onComplete = null;
                secure.beforeDelete = null;
                secure.onRead = null;
                bridge.onInvoke = null;
                messenger.setMockMethodCallHandler(channel, null);
                tester.view.resetPhysicalSize();
              }
            }
          }
        });
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );

    for (final advancedRemove in [false, true]) {
      for (final syncFails in [false, true]) {
        testWidgets(
          'committed Cursor ${advancedRemove ? 'Advanced Remove' : 'Disconnect'} '
          'reconciles open surfaces despite '
          '${syncFails ? 'downstream sync failure' : 'label cleanup failure'}',
          (tester) async {
            await tester.runAsync(() async {
              final secure = FakeSecureStorage();
              final platform = bridge.platform('foreground');
              final http = ProviderReportingHttp(
                transport: _PlanReportingTransport(),
              );
              final live = PhoneLiveBindings.create(
                secureStorage: secure,
                cachePlatform: platform,
                cursorClient: CursorPlanClient(http: http),
                openAiClient: OpenAiReportingClient(http: http),
              );
              final credentials = live.credentialStore;
              const id = ProviderConnections.cursorPlan;
              await credentials.writeSecret(id, 'synthetic-cursor-session');
              await credentials.writeLabel(id, 'Synthetic plan');
              await credentials.writeSecret(
                ProviderConnections.openAiPlatform,
                'synthetic-reporting-key',
              );
              final initialSync = Completer<void>();
              final removalSync = Completer<void>();
              final cleanupStarted = Completer<void>();
              final releaseCleanup = Completer<void>();
              const channel = MethodChannel('app.wardpulse/watch_sync');
              final messenger = tester.binding.defaultBinaryMessenger;
              final payloads = <Map>[];
              var failSync = false;
              var removing = false;
              messenger.setMockMethodCallHandler(channel, (call) async {
                expect(call.method, 'syncWatchSummary');
                payloads.add(
                  jsonDecode((call.arguments as Map)['payload'] as String)
                      as Map,
                );
                final signal = removing ? removalSync : initialSync;
                if (!signal.isCompleted) signal.complete();
                if (failSync) {
                  throw PlatformException(code: 'synthetic_sync_failure');
                }
                return null;
              });
              Future<void>? editing;
              var removalCompleted = false;
              final replies = <Future<Object?>>[];
              final readLabels = <String>{};
              var joinedReplies = 0;
              bridge.onInvoke = replies.add;
              secure.onRead = (key, completion) {
                replies.add(completion);
                if (key.endsWith('.label')) readLabels.add(key);
              };
              try {
                tester.view.physicalSize = Size(
                  tester.view.physicalSize.width,
                  2400 * tester.view.devicePixelRatio,
                );
                await tester.pumpWidget(
                  WardPulseApp(
                    repository: live.repository,
                    credentialStore: credentials,
                    codexAccountService: live.codexAccountService,
                    claudeAccountService: live.claudeAccountService,
                    rejectionNotices: live.rejectionNotices,
                    watchSyncService: const MethodChannelWatchSyncService(),
                  ),
                );
                await initialSync.future;
                await tester.pumpAndSettle();
                final before =
                    await tester
                        .widget<FutureBuilder<DashboardSnapshot>>(
                          find.byType(FutureBuilder<DashboardSnapshot>),
                        )
                        .future!;
                expect(
                  before.accounts.map((a) => a.connection),
                  containsAll(['cursor.plan', 'openai.platform']),
                );
                final oldVersion = before.connectionVersions[id.storageKey]!;
                expect(
                  await bridge.invoke('proof', 'readSnapshot', {
                    'connection': id.storageKey,
                    'expected': oldVersion,
                  }),
                  isNotNull,
                );
                readLabels.clear();
                await tester.tap(find.text('Providers'));
                await tester.pump();
                // Join real acquire/finish/currentness replies and store reads,
                // including serial successors from credential discovery and all
                // mounted plan rows. Drain real microtask continuations too:
                // serialized service completions can follow their last reply.
                do {
                  final batch = replies.sublist(joinedReplies);
                  joinedReplies = replies.length;
                  await Future.wait(batch);
                  await tester.idle();
                  await tester.pump();
                  await tester.idle();
                } while (joinedReplies != replies.length);
                expect(
                  readLabels,
                  containsAll(
                    providerConnectionCatalog()
                        .where((connection) => connection.secretHint != null)
                        .map(
                          (connection) =>
                              connection.id ==
                                      ProviderConnections.openAiPlatform
                                  ? 'wardpulse.openai.admin-api-key.label'
                                  : 'wardpulse.${connection.id.storageKey}.label',
                        ),
                  ),
                );
                expect(find.byType(RowProgress), findsNothing);
                await tester.scrollUntilVisible(
                  find.text('Cursor plan'),
                  300,
                  scrollable: find.byType(Scrollable).first,
                );
                await tester.pump();
                // Scrolling may mount any plan row; join its complete read chain
                // before publishing, then collect reads started by that frame.
                do {
                  final batch = replies.sublist(joinedReplies);
                  joinedReplies = replies.length;
                  await Future.wait(batch);
                  await tester.idle();
                  await tester.pump();
                  await tester.idle();
                } while (joinedReplies != replies.length);
                expect(find.byType(RowProgress), findsNothing);
                final rowFinder = find.widgetWithText(
                  ProviderConnectionRow,
                  'Cursor plan',
                );
                final cursorRow = find.byType(CursorPlanRow);
                final rowState = tester.state(cursorRow);
                expect(rowState.mounted, isTrue);
                expect(
                  find.descendant(
                    of: rowFinder,
                    matching: find.text('Connected'),
                  ),
                  findsOneWidget,
                );
                final beforeLoad =
                    tester
                        .widget<FutureBuilder<DashboardSnapshot>>(
                          find.byType(FutureBuilder<DashboardSnapshot>),
                        )
                        .future;
                secure.failDeleteKey = 'wardpulse.cursor.plan.label';
                secure.beforeDelete = (key) async {
                  if (key == secure.failDeleteKey) {
                    cleanupStarted.complete();
                    await releaseCleanup.future;
                  }
                };
                failSync = syncFails;
                removing = true;
                // Invoke the real entrypoint callback, retaining its completion so
                // OLD can reach the stale-surface oracle without awaiting a reload
                // that it never requests. No new lifecycle Dart API is used here.
                if (advancedRemove) {
                  final helpButton = find.descendant(
                    of: rowFinder,
                    matching: find.byWidgetPredicate(
                      (widget) =>
                          widget is IconButton &&
                          widget.tooltip == 'About Cursor plan sign-in',
                    ),
                  );
                  editing =
                      (tester.widget<IconButton>(helpButton).onPressed
                              as dynamic)()
                          as Future<void>;
                  await tester.pumpAndSettle();
                  await tester.tap(find.text('Advanced paste'));
                } else {
                  editing =
                      (tester.widget<ProviderConnectionRow>(rowFinder).onTap
                              as dynamic)()
                          as Future<void>;
                }
                editing = editing.then((_) {
                  removalCompleted = true;
                });
                await tester.pumpAndSettle();
                await tester.tap(
                  find.text(advancedRemove ? 'Remove' : 'Disconnect'),
                );
                await cleanupStarted.future;
                await tester.pump();
                final load =
                    tester
                        .widget<FutureBuilder<DashboardSnapshot>>(
                          find.byType(FutureBuilder<DashboardSnapshot>),
                        )
                        .future!;
                final accepted = await load;
                if (!identical(beforeLoad, load)) await removalSync.future;
                // Join publication reads and their serial successors before
                // rendering the completed work; animation is not I/O readiness.
                do {
                  final batch = replies.sublist(joinedReplies);
                  joinedReplies = replies.length;
                  await Future.wait(batch);
                  await tester.idle();
                  await tester.pump();
                  await tester.idle();
                } while (joinedReplies != replies.length);
                // OLD retains an animating busy row until cleanup is released;
                // finish the dialog transition without waiting for that spinner.
                await tester.pump();
                await tester.pump(const Duration(seconds: 1));
                final lease = Map<String, Object?>.from(
                  (await bridge.invoke('proof', 'acquire', {
                        'connection': id.storageKey,
                        'action': 'read',
                      }))!
                      as Map,
                );
                try {
                  expect(lease['mode'], 'deleted');
                } finally {
                  await bridge.invoke('proof', 'finish', {
                    'connection': id.storageKey,
                    'lease': lease['lease'],
                    'operation': 'release',
                  });
                }
                expect(
                  await bridge.invoke('proof', 'valid', {
                    'connection': id.storageKey,
                    'expected': oldVersion,
                  }),
                  isFalse,
                );
                expect(
                  await bridge.invoke('proof', 'readSnapshot', {
                    'connection': id.storageKey,
                    'expected': oldVersion,
                  }),
                  isNull,
                );
                expect(
                  await SecureProviderCredentialStore(
                    storage: secure,
                    platform: bridge.platform('cold'),
                  ).readSecret(id),
                  isNull,
                );
                final defaultRows = cursorRow.evaluate().length;
                final allCursorRows = find.byType(
                  CursorPlanRow,
                  skipOffstage: false,
                );
                final retainedRows = allCursorRows.evaluate().length;
                final sameOwner =
                    rowState.mounted &&
                    defaultRows == 1 &&
                    identical(tester.state(cursorRow), rowState);
                final disconnectedContent = find.descendant(
                  of: rowFinder,
                  matching: find.text('Not connected'),
                );
                final disconnectedVisible =
                    disconnectedContent.hitTestable().evaluate().length == 1;
                final rowRemoved = sameOwner && disconnectedVisible;
                final visible =
                    tester
                        .widget<ProvidersScreen>(find.byType(ProvidersScreen))
                        .snapshot!;
                final payload = payloads.last;
                // Collect every surface before the joint oracle, including the
                // accepted app input and actual watch-summary encoding, while
                // label cleanup is still held outside the retirement lease.
                expect(
                  [
                    rowRemoved,
                    accepted.accounts.any((a) => a.connection == 'cursor.plan'),
                    visible.accounts.any((a) => a.connection == 'cursor.plan'),
                    accepted.accounts.any(
                      (a) =>
                          a.connection == 'openai.platform' &&
                          a.status == ProviderStatus.ok,
                    ),
                    visible.accounts.any(
                      (a) =>
                          a.connection == 'openai.platform' &&
                          a.status == ProviderStatus.ok,
                    ),
                    (payload['providers'] as List).any(
                      (p) => p['provider'] == 'cursor',
                    ),
                    (payload['providers'] as List).any(
                      (p) => p['provider'] == 'openai',
                    ),
                    removalCompleted,
                  ],
                  [true, false, false, true, true, false, true, false],
                  reason:
                      'Retirement must reconcile the open row, accepted data '
                      'and watch summary before cleanup finishes, retaining the '
                      'healthy sibling. Cursor rows: default=$defaultRows, '
                      'including offstage=$retainedRows, '
                      'original mounted=${rowState.mounted}, '
                      'same owner=$sameOwner.',
                );
                expect(
                  find.text('Disconnected, but local cleanup remains'),
                  findsNothing,
                );
                releaseCleanup.complete();
                await editing;
                await tester.pump();
                expect(
                  find.text('Disconnected, but local cleanup remains'),
                  findsOneWidget,
                );
                expect(
                  tester
                      .widget<FutureBuilder<DashboardSnapshot>>(
                        find.byType(FutureBuilder<DashboardSnapshot>),
                      )
                      .future,
                  same(load),
                  reason: 'Cleanup must not request a second app reload.',
                );
              } finally {
                try {
                  if (!releaseCleanup.isCompleted) releaseCleanup.complete();
                  try {
                    if (find.byType(AlertDialog).evaluate().isNotEmpty) {
                      Navigator.of(
                        tester.element(find.byType(AlertDialog)),
                      ).pop();
                    }
                  } finally {
                    try {
                      await tester.pumpWidget(const SizedBox());
                    } finally {
                      if (editing != null) await editing;
                    }
                  }
                } finally {
                  try {
                    // Unmounted continuations may still release leases or start
                    // successor reads. Drain them before closing the native bridge.
                    do {
                      final batch = replies.sublist(joinedReplies);
                      joinedReplies = replies.length;
                      await Future.wait(batch);
                      await tester.idle();
                      await tester.pump();
                      await tester.idle();
                    } while (joinedReplies != replies.length);
                  } finally {
                    bridge.onInvoke = null;
                    secure.onRead = null;
                    messenger.setMockMethodCallHandler(channel, null);
                    tester.view.resetPhysicalSize();
                  }
                }
              }
            });
          },
          timeout: const Timeout(Duration(seconds: 60)),
        );
      }
    }
  });

  for (final row in providerConnectionCatalog().where(
    (row) => !row.requiresAction,
  )) {
    testWidgets(
      'historical warning reveals ${row.id.storageKey} without editing or dismissal',
      (tester) async {
        final notices = _RejectionNotices(
          ConnectionRejectionNotice(
            connection: row.id,
            eventId: 'synthetic-event',
            dismissed: false,
          ),
        );
        Widget app() => WardPulseApp(
          repository: const NoProvidersDashboardRepository(),
          rejectionNotices: notices,
        );
        await tester.pumpWidget(app());
        await tester.pumpAndSettle();
        final label = '${providerFamilyLabel(row.id.provider)} · ${row.title}';
        final body = find.byTooltip('Review $label connection');
        await tester.ensureVisible(body);
        await tester.tap(body);
        await tester.pumpAndSettle();
        final target = find.text(row.title);
        expect(target.hitTestable(), findsOneWidget);
        final focused = FocusManager.instance.primaryFocus!.context!;
        expect(
          find.descendant(
            of: find.byElementPredicate(
              (element) => identical(element, focused),
            ),
            matching: target,
          ),
          findsOneWidget,
        );
        expect(find.byType(AlertDialog), findsNothing);
        expect(notices.event.dismissed, isFalse);
        await tester.tap(find.text('Dashboard'));
        await tester.pumpAndSettle();
        expect(body, findsOneWidget);
        await tester.ensureVisible(
          find.byTooltip('Dismiss $label rejection warning'),
        );
        await tester.tap(find.byTooltip('Dismiss $label rejection warning'));
        await tester.pumpAndSettle();
        expect(find.byType(ProvidersScreen), findsNothing);
        expect(notices.event.dismissed, isTrue);
        expect(body, findsNothing);
        await tester.pumpWidget(const SizedBox());
        await tester.pumpWidget(app());
        await tester.pumpAndSettle();
        expect(body, findsNothing);
      },
    );
  }

  for (final scale in [1.0, 1.6]) {
    testWidgets(
      'warning body settles late reporting recovery above navigation at $scale',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(390, 844);
        tester.platformDispatcher.textScaleFactorTestValue = scale;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
          tester.platformDispatcher.clearTextScaleFactorTestValue();
        });
        const id = ProviderConnections.openAiPlatform;
        final store = _MemoryCredentialStore();
        for (final connection in [
          id,
          ProviderConnections.anthropicPlatform,
          ProviderConnections.cursorPlatform,
        ]) {
          await store.writeSecret(connection, 'synthetic-key');
        }
        final outcome = ConnectionReportingOutcome(
          connection: id,
          credentialVersion: store.version(id),
          category: ReportingOutcomeCategory.transientFailure,
          source: ReportingOutcomeSource.live,
          freshness: ReportingOutcomeFreshness.current,
        );
        final repository = _PublicationRepository(
          DashboardSnapshot.empty()
              .withConnectionVersions({id.storageKey: store.version(id).values})
              .withReportingOutcomes([outcome]),
        );
        final notices = _RejectionNotices(
          const ConnectionRejectionNotice(
            connection: id,
            eventId: 'synthetic-event',
            dismissed: false,
          ),
        );
        await tester.pumpWidget(
          WardPulseApp(
            repository: repository,
            credentialStore: store,
            rejectionNotices: notices,
          ),
        );
        await tester.pumpAndSettle();
        final loads = repository.loads;
        final release = Completer<void>();
        addTearDown(() {
          if (!release.isCompleted) release.complete();
        });
        store.beforeReadLabel = (connection) async {
          if (connection == id) await release.future;
        };
        final warning = find.byTooltip(
          'Review OpenAI · Platform reporting connection',
        );
        await tester.ensureVisible(warning);
        await tester.tap(warning);
        // Keep the initial read and its progress indicators active while the
        // old bounded discovery/animation path would already acknowledge.
        for (var frame = 0; frame < 4; frame++) {
          await tester.pump();
        }
        await tester.pump(const Duration(milliseconds: 250));
        await tester.pump();
        expect(find.byType(AlertDialog), findsNothing);
        expect(notices.event.dismissed, isFalse);
        expect(find.text('Could not check'), findsNothing);
        release.complete();
        await tester.pumpAndSettle();
        final row = find.widgetWithText(
          ProviderConnectionRow,
          'Platform reporting',
        );
        final viewport = tester.getRect(
          find.descendant(
            of: find.byType(ProvidersScreen),
            matching: find.byType(Viewport),
          ),
        );
        expect(
          viewport.bottom,
          lessThanOrEqualTo(tester.getTopLeft(find.byType(NavigationBar)).dy),
        );
        for (final target in [
          row,
          find.descendant(of: row, matching: find.text('Could not check')),
          find.descendant(
            of: row,
            matching: find.text(
              '${outcome.connectionLabel}\n${outcome.supportingCopy}',
            ),
          ),
          find.descendant(of: row, matching: find.byTooltip('Budget limits')),
          find.descendant(
            of: row,
            matching: find.byTooltip('Alert thresholds'),
          ),
        ]) {
          final rect = tester.getRect(target);
          expect(
            viewport.inflate(0.5).contains(rect.topLeft),
            isTrue,
            reason: '$rect outside $viewport',
          );
          expect(
            viewport.inflate(0.5).contains(rect.bottomRight),
            isTrue,
            reason: '$rect outside $viewport',
          );
        }
        final focused = FocusManager.instance.primaryFocus!.context!;
        expect(
          find.descendant(
            of: find.byElementPredicate(
              (element) => identical(element, focused),
            ),
            matching: row,
          ),
          findsOneWidget,
        );
        expect(find.byType(AlertDialog), findsNothing);
        expect(notices.event.dismissed, isFalse);
        expect(repository.loads, loads);
      },
    );
  }

  testWidgets(
    'unsaved invalid reporting input cannot create a saved rejection event',
    (tester) async {
      final notices = _RejectionNotices.empty();
      final store = _MemoryCredentialStore();
      final repository = _PublicationRepository(DashboardSnapshot.empty());
      await tester.pumpWidget(
        WardPulseApp(
          repository: repository,
          credentialStore: store,
          rejectionNotices: notices,
        ),
      );
      await tester.pumpAndSettle();
      final loads = repository.loads;
      await tester.tap(find.text('Providers'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Organization reporting'));
      await tester.tap(find.text('Organization reporting'));
      await tester.pumpAndSettle();
      await tester.enterText(
        _credentialValueField(),
        'sk-ant-admin01-synthetic',
      );
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(
        await store.readSecret(ProviderConnections.anthropicPlatform),
        isNull,
      );
      expect(repository.loads, loads);
      expect(await notices.read(), isEmpty);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Dashboard'));
      await tester.pumpAndSettle();
      expect(
        find.byTooltip('Review Anthropic · Organization reporting connection'),
        findsNothing,
      );
    },
  );

  testWidgets(
    'failed snapshot and failed dismissal retain independently actionable warning',
    (tester) async {
      final notices = _RejectionNotices(
        const ConnectionRejectionNotice(
          connection: ProviderConnections.claudePlan,
          eventId: 'synthetic-event',
          dismissed: false,
        ),
      )..failDismiss = true;
      final repository = _FailingDashboardRepository(
        DashboardSyncIssue.claudeAuthentication,
        null,
        (
          connection: notices.event.connection.storageKey,
          eventId: notices.event.eventId,
        ),
      );
      await tester.pumpWidget(
        WardPulseApp(repository: repository, rejectionNotices: notices),
      );
      await tester.pumpAndSettle();
      final dismiss = find.byTooltip(
        'Dismiss Anthropic · Claude plan rejection warning',
      );
      expect(
        find.byTooltip('Review Anthropic · Claude plan connection'),
        findsOneWidget,
      );
      await tester.tap(dismiss);
      await tester.pumpAndSettle();
      expect(dismiss, findsOneWidget);
      expect(find.byType(ProvidersScreen), findsNothing);
      expect(
        find.text(DashboardSyncIssue.claudeAuthentication.message),
        findsNothing,
      );
      expect(
        find.byTooltip(DashboardSyncIssue.claudeAuthentication.message),
        findsNothing,
      );
      notices.failDismiss = false;
      await tester.tap(dismiss);
      await tester.pumpAndSettle();
      expect(dismiss, findsNothing);
      expect(find.byType(ProvidersScreen), findsNothing);
      expect(
        find.text(DashboardSyncIssue.claudeAuthentication.message),
        findsNothing,
      );
      expect(
        find.byTooltip(DashboardSyncIssue.claudeAuthentication.message),
        findsNothing,
      );
    },
  );

  for (final independent in [false, true]) {
    testWidgets(
      'failed Dashboard with a dismissed key rejection ${independent ? 'retains independent disclosure' : 'suppresses matching disclosure'}',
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
        final details =
            independent
                ? 'Usage · HTTP 503 · service_unavailable'
                : 'Usage · HTTP 401 · invalid_api_key';
        final repository = _CountingDashboardRepository(() {
          throw DashboardLoadException.withOutcomes(
            issue: issue,
            details: details,
            syncRejection:
                independent
                    ? null
                    : (
                      connection: notice.connection.storageKey,
                      eventId: notice.eventId,
                    ),
            reportingOutcomes: [
              ConnectionReportingOutcome(
                connection: notice.connection,
                category: ReportingOutcomeCategory.authenticationRejected,
                source: ReportingOutcomeSource.live,
                credentialVersion: CredentialVersion({
                  'committedConnection': notice.eventId,
                }),
              ),
              if (independent)
                const ConnectionReportingOutcome(
                  connection: ProviderConnections.cursorPlatform,
                  category: ReportingOutcomeCategory.accessDenied,
                  source: ReportingOutcomeSource.live,
                ),
            ],
          );
        });
        await tester.pumpWidget(
          WardPulseApp(
            repository: repository,
            rejectionNotices: _RejectionNotices(notice),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Dashboard unavailable'), findsOneWidget);
        expect(find.text(issue.message), findsNothing);
        expect(
          find.textContaining('OpenAI · Platform reporting: Key rejected'),
          findsNothing,
        );
        final generic = find.byTooltip(issue.message);
        expect(generic, independent ? findsOneWidget : findsNothing);
        if (independent) {
          expect(
            find.textContaining('Cursor · Team Admin API: Access denied'),
            findsOneWidget,
          );
          await tester.longPress(generic);
          await tester.pumpAndSettle();
          expect(find.text(issue.message), findsOneWidget);
        }
        await tester.tap(find.text('Details'));
        await tester.pumpAndSettle();
        expect(find.text('Error details'), findsOneWidget);
        expect(find.text(details), findsOneWidget);
        await tester.tap(find.text('Close'));
        await tester.pumpAndSettle();
        expect(find.text('Error details'), findsNothing);
        if (independent) {
          await tester.tap(find.widgetWithText(TextButton, 'Edit key'));
          await tester.pumpAndSettle();
          expect(
            find.descendant(
              of: find.byType(AlertDialog),
              matching: find.text('Cursor · Team Admin API'),
            ),
            findsOneWidget,
          );
        } else {
          expect(find.text('Edit key'), findsNothing);
        }
      },
    );
  }

  testWidgets('saved warning remains actionable before any snapshot resolves', (
    tester,
  ) async {
    final pending = Completer<DashboardSnapshot>();
    final notices = _RejectionNotices(
      const ConnectionRejectionNotice(
        connection: ProviderConnections.cursorPlan,
        eventId: 'synthetic-event',
        dismissed: false,
      ),
    );
    final repository = _PublicationRepository(DashboardSnapshot.empty())
      ..response = pending.future;
    await tester.pumpWidget(
      WardPulseApp(repository: repository, rejectionNotices: notices),
    );
    await tester.pump();
    expect(
      find.byTooltip('Review Cursor · Cursor plan connection'),
      findsOneWidget,
    );
    pending.complete(DashboardSnapshot.empty());
    await tester.pumpAndSettle();
  });

  testWidgets('late notice read cannot revive a confirmed dismissal', (
    tester,
  ) async {
    final notices = _RejectionNotices(
      const ConnectionRejectionNotice(
        connection: ProviderConnections.claudePlan,
        eventId: 'synthetic-event',
        dismissed: false,
      ),
    );
    await tester.pumpWidget(
      WardPulseApp(
        repository: const NoProvidersDashboardRepository(),
        rejectionNotices: notices,
      ),
    );
    await tester.pumpAndSettle();
    final old = notices.event;
    final delayed = Completer<List<ConnectionRejectionNotice>>();
    notices.nextRead = delayed.future;
    await _notificationLifecycle(tester, AppLifecycleState.resumed);
    await tester.tap(
      find.byTooltip('Dismiss Anthropic · Claude plan rejection warning'),
    );
    await tester.pumpAndSettle();
    delayed.complete([old]);
    await tester.pumpAndSettle();
    expect(
      find.byTooltip('Review Anthropic · Claude plan connection'),
      findsNothing,
    );
  });

  for (final failed in [false, true]) {
    testWidgets(
      'default-On bootstrap is independent of ${failed ? 'failed' : 'held'} provider loading',
      (tester) async {
        await _notificationLifecycle(tester, AppLifecycleState.resumed);
        final pending = Completer<DashboardSnapshot>();
        final snapshot = DashboardSnapshot.empty();
        final repository =
            _PublicationRepository(snapshot)
              ..failLoad = failed
              ..response = failed ? null : pending.future;
        final storage = FakeSecureStorage();
        var requests = 0;
        var statusReads = 0;
        var allowed = true;
        final decision = Completer<bool>();
        final coordinator = PhoneNotificationCoordinator(
          attempts: SecureNotificationPermissionAttemptStore(storage: storage),
          initialize: () async {},
          requestPermission: () async {
            requests++;
            return decision.future;
          },
          readStatus: () async {
            statusReads++;
            return allowed;
          },
        );
        try {
          await tester.pumpWidget(
            _notificationApp(coordinator, repository: repository),
          );
          await tester.pump();
          expect(repository.loads, 1);
          expect(requests, 1);
          expect(
            await SecureNotificationPermissionAttemptStore(
              storage: storage,
            ).read(),
            isTrue,
          );
          await tester.tap(find.text('Settings'));
          await tester.pumpAndSettle();
          expect(statusReads, 1);
          expect(find.text('Notifications are blocked'), findsNothing);
          allowed = false;
          decision.complete(false);
          await tester.pumpAndSettle();
          expect(statusReads, 2);
          expect(find.text('Notifications are blocked'), findsOneWidget);
          expect(requests, 1);
        } finally {
          await tester.pumpWidget(const SizedBox());
          if (!decision.isCompleted) decision.complete(false);
          if (!pending.isCompleted) pending.complete(snapshot);
          await tester.pump();
        }
      },
    );
  }

  for (final choices in [(false, false), (true, false), (false, true)]) {
    testWidgets(
      'blocked warning preserves saved choices $choices without asking',
      (tester) async {
        if (choices == (false, false)) {
          tester.view.physicalSize = const Size(320, 800);
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
        }
        await _notificationLifecycle(tester, AppLifecycleState.resumed);
        final storage = FakeSecureStorage();
        final attempts = SecureNotificationPermissionAttemptStore(
          storage: storage,
        );
        await attempts.write(true);
        var writes = 0;
        storage.beforeWrite = (_) async {
          writes++;
        };
        final alerts = _NotificationChoice()..enabled = choices.$1;
        final recoveries = _NotificationChoice()..enabled = choices.$2;
        var requests = 0;
        final coordinator = PhoneNotificationCoordinator(
          attempts: attempts,
          initialize: () async {},
          requestPermission: () async {
            requests++;
            return false;
          },
          readStatus: () async => false,
        );
        await tester.pumpWidget(
          _notificationApp(coordinator, alerts: alerts, recoveries: recoveries),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Settings'));
        await tester.pumpAndSettle();
        expect(find.text('Notifications are blocked'), findsOneWidget);
        await tester.ensureVisible(find.text('Enable notifications'));
        expect(tester.takeException(), isNull);
        final settings = tester.widget<SettingsScreen>(
          find.byType(SettingsScreen),
        );
        expect(settings.alertNotificationsEnabled, choices.$1);
        expect(settings.recoveryNotificationsEnabled, choices.$2);
        expect(alerts.writes + recoveries.writes, 0);
        expect(requests, 0);
        expect(writes, 0);
        expect(await attempts.read(), isTrue);
        expect(storage.deleted, isEmpty);
      },
    );
  }

  testWidgets(
    'Settings entry and resumed return read actual status, failures stay unknown',
    (tester) async {
      await _notificationLifecycle(tester, AppLifecycleState.resumed);
      final reads = <Completer<bool?>>[];
      final storage = FakeSecureStorage();
      var requests = 0;
      final coordinator = PhoneNotificationCoordinator(
        attempts: SecureNotificationPermissionAttemptStore(storage: storage),
        initialize: () async {},
        requestPermission: () async {
          requests++;
          return false;
        },
        readStatus: () {
          final read = Completer<bool?>();
          reads.add(read);
          return read.future;
        },
      );
      try {
        await tester.pumpWidget(
          _notificationApp(
            coordinator,
            alerts: _NotificationChoice()..enabled = false,
            recoveries: _NotificationChoice()..enabled = false,
          ),
        );
        await tester.pumpAndSettle();
        expect(reads, isEmpty);
        await tester.tap(find.text('Settings'));
        await tester.pump();
        expect(reads, hasLength(1));
        expect(find.text('Notifications are blocked'), findsNothing);
        reads[0].complete(false);
        await tester.pumpAndSettle();
        expect(find.text('Notifications are blocked'), findsOneWidget);
        await _notificationLifecycle(tester, AppLifecycleState.inactive);
        await tester.pump();
        expect(reads, hasLength(1));
        await _notificationLifecycle(tester, AppLifecycleState.resumed);
        await tester.pump();
        expect(reads, hasLength(2));
        expect(find.text('Notifications are blocked'), findsNothing);
        reads[1].complete(true);
        await tester.pumpAndSettle();
        expect(find.text('Notifications are blocked'), findsNothing);
        await tester.tap(find.text('Dashboard'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Settings'));
        await tester.pump();
        expect(reads, hasLength(3));
        reads[2].complete(null);
        await tester.pumpAndSettle();
        expect(find.text('Notifications are blocked'), findsNothing);
        await _notificationLifecycle(tester, AppLifecycleState.inactive);
        await _notificationLifecycle(tester, AppLifecycleState.resumed);
        await tester.pump();
        expect(reads, hasLength(4));
        reads[3].completeError(StateError('Status unavailable.'));
        await tester.pumpAndSettle();
        expect(find.text('Notifications are blocked'), findsNothing);
        expect(requests, 0);
        expect(storage.values, isEmpty);
        expect(storage.deleted, isEmpty);
      } finally {
        await tester.pumpWidget(const SizedBox());
        for (final read in reads) {
          if (!read.isCompleted) read.complete(null);
        }
        await tester.pump();
      }
    },
  );

  testWidgets(
    'status rejects older reads, replaced coordinators and disposed results',
    (tester) async {
      await _notificationLifecycle(tester, AppLifecycleState.resumed);
      final oldReads = <Completer<bool?>>[];
      final newReads = <Completer<bool?>>[];
      final alerts = _NotificationChoice()..enabled = false;
      final recoveries = _NotificationChoice()..enabled = false;
      PhoneNotificationCoordinator coordinator(List<Completer<bool?>> reads) =>
          PhoneNotificationCoordinator(
            initialize: () async {},
            readStatus: () {
              final read = Completer<bool?>();
              reads.add(read);
              return read.future;
            },
          );
      final oldCoordinator = coordinator(oldReads);
      final newCoordinator = coordinator(newReads);
      Future<void> resume() async {
        await _notificationLifecycle(tester, AppLifecycleState.inactive);
        await _notificationLifecycle(tester, AppLifecycleState.resumed);
        await tester.pump();
      }

      try {
        await tester.pumpWidget(
          _notificationApp(
            oldCoordinator,
            alerts: alerts,
            recoveries: recoveries,
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Settings'));
        await tester.pump();
        await resume();
        expect(oldReads, hasLength(2));
        oldReads[1].complete(true);
        await tester.pumpAndSettle();
        oldReads[0].complete(false);
        await tester.pumpAndSettle();
        expect(find.text('Notifications are blocked'), findsNothing);
        await resume();
        expect(oldReads, hasLength(3));
        await tester.pumpWidget(
          _notificationApp(
            newCoordinator,
            alerts: alerts,
            recoveries: recoveries,
          ),
        );
        expect(newReads, hasLength(1));
        newReads[0].complete(true);
        await tester.pumpAndSettle();
        oldReads[2].complete(false);
        await tester.pumpAndSettle();
        expect(find.text('Notifications are blocked'), findsNothing);
        await resume();
        expect(newReads, hasLength(2));
        await tester.pumpWidget(const SizedBox());
        newReads[1].complete(false);
        await tester.pump();
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox());
        for (final read in [...oldReads, ...newReads]) {
          if (!read.isCompleted) read.complete(null);
        }
        await tester.pump();
      }
    },
  );

  for (final alert in [true, false]) {
    testWidgets(
      '${alert ? 'alert' : 'recovery'} permission decision refreshes status with provider load held',
      (tester) async {
        await _notificationLifecycle(tester, AppLifecycleState.resumed);
        final snapshot = DashboardSnapshot.empty();
        final load = Completer<DashboardSnapshot>();
        final decision = Completer<bool>();
        final storage = FakeSecureStorage();
        final alerts = _NotificationChoice()..enabled = false;
        final recoveries = _NotificationChoice()..enabled = false;
        var requests = 0;
        var allowed = true;
        final coordinator = PhoneNotificationCoordinator(
          attempts: SecureNotificationPermissionAttemptStore(storage: storage),
          initialize: () async {},
          requestPermission: () {
            requests++;
            return decision.future;
          },
          readStatus: () async => allowed,
        );
        try {
          await tester.pumpWidget(
            _notificationApp(
              coordinator,
              repository: _PublicationRepository(snapshot)
                ..response = load.future,
              alerts: alerts,
              recoveries: recoveries,
            ),
          );
          await tester.pump();
          await tester.tap(find.text('Settings'));
          await tester.pumpAndSettle();
          final settings = tester.widget<SettingsScreen>(
            find.byType(SettingsScreen),
          );
          expect(find.text('Notifications are blocked'), findsNothing);
          final changing =
              alert
                  ? settings.onAlertNotificationsChanged(true)
                  : settings.onRecoveryNotificationsChanged(true);
          await tester.pump();
          expect(requests, 1);
          allowed = false;
          decision.complete(alert);
          expect(await changing, alert);
          await tester.pumpAndSettle();
          expect(find.text('Notifications are blocked'), findsOneWidget);
          expect(alerts.enabled, alert);
          expect(recoveries.enabled, !alert);
          expect(requests, 1);
          expect(
            await SecureNotificationPermissionAttemptStore(
              storage: storage,
            ).read(),
            isTrue,
          );
        } finally {
          await tester.pumpWidget(const SizedBox());
          if (!decision.isCompleted) decision.complete(false);
          if (!load.isCompleted) load.complete(snapshot);
          await tester.pump();
        }
      },
    );
  }

  for (final outcome in [true, false, null, 'exception']) {
    testWidgets(
      'notification settings navigation $outcome guards duplicates and preserves policy',
      (tester) async {
        await _notificationLifecycle(tester, AppLifecycleState.resumed);
        final storage = FakeSecureStorage();
        var writes = 0;
        storage.beforeWrite = (_) async {
          writes++;
        };
        final alerts = _NotificationChoice()..enabled = false;
        final recoveries = _NotificationChoice()..enabled = false;
        var opens = 0;
        var reads = 0;
        var requests = 0;
        var allowed = false;
        var opening = Completer<bool?>();
        final coordinator = PhoneNotificationCoordinator(
          attempts: SecureNotificationPermissionAttemptStore(storage: storage),
          initialize: () async {},
          requestPermission: () async {
            requests++;
            return false;
          },
          readStatus: () async {
            reads++;
            return allowed;
          },
          openSettings: () {
            opens++;
            return opening.future;
          },
        );
        Future<void> tapAction() async {
          await tester.ensureVisible(find.text('Enable notifications'));
          await tester.tap(find.text('Enable notifications'));
        }

        try {
          await tester.pumpWidget(
            _notificationApp(
              coordinator,
              alerts: alerts,
              recoveries: recoveries,
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('Settings'));
          await tester.pumpAndSettle();
          await tapAction();
          await tapAction();
          await tester.pump();
          expect(opens, 1);
          expect(
            tester
                .widget<TextButton>(
                  find.widgetWithText(TextButton, 'Enable notifications'),
                )
                .onPressed,
            isNull,
          );
          await tester.tap(find.text('Dashboard'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Settings'));
          await tester.pumpAndSettle();
          await tapAction();
          expect(
            opens,
            1,
          ); // The coordinator also guards a remounted Settings tab.
          if (outcome == 'exception') {
            opening.completeError(StateError('Settings unavailable.'));
          } else {
            opening.complete(outcome as bool?);
          }
          await tester.pumpAndSettle();
          expect(reads, 2); // Launch completion is not a status read or grant.
          expect(find.text('Notifications are blocked'), findsOneWidget);
          expect(
            find.text('Could not open Android notification settings'),
            outcome == true ? findsNothing : findsOneWidget,
          );
          expect(
            tester
                .widget<TextButton>(
                  find.widgetWithText(TextButton, 'Enable notifications'),
                )
                .onPressed,
            isNotNull,
          );
          if (outcome == true) {
            await _notificationLifecycle(tester, AppLifecycleState.inactive);
            await _notificationLifecycle(tester, AppLifecycleState.resumed);
            await tester.pumpAndSettle();
            expect(find.text('Notifications are blocked'), findsOneWidget);
            allowed = true;
            await _notificationLifecycle(tester, AppLifecycleState.inactive);
            await _notificationLifecycle(tester, AppLifecycleState.resumed);
            await tester.pumpAndSettle();
            expect(find.text('Notifications are blocked'), findsNothing);
          } else {
            opening = Completer<bool?>();
            await tapAction();
            expect(opens, 2);
            opening.complete(true);
            await tester.pumpAndSettle();
            expect(find.text('Notifications are blocked'), findsOneWidget);
          }
          expect(alerts.enabled, isFalse);
          expect(recoveries.enabled, isFalse);
          expect(alerts.writes + recoveries.writes, 0);
          expect(requests, 0);
          expect(writes, 0);
          expect(storage.values, isEmpty);
          expect(storage.deleted, isEmpty);
        } finally {
          await tester.pumpWidget(const SizedBox());
          if (!opening.isCompleted) opening.complete(false);
          await tester.pump();
        }
      },
    );
  }

  for (final choices in [(false, false), (true, false), (false, true)]) {
    testWidgets('bootstrap respects saved delivery choices $choices', (
      tester,
    ) async {
      await _notificationLifecycle(tester, AppLifecycleState.resumed);
      final storage = FakeSecureStorage();
      final alerts = SecureAlertNotificationPreferenceStore(storage: storage);
      final recoveries = SecureRecoveryNotificationPreferenceStore(
        storage: storage,
      );
      await alerts.write(choices.$1);
      await recoveries.write(choices.$2);
      var requests = 0;
      var initializations = 0;
      PhoneNotificationCoordinator coordinator() =>
          PhoneNotificationCoordinator(
            attempts: SecureNotificationPermissionAttemptStore(
              storage: storage,
            ),
            initialize: () async {
              initializations++;
            },
            requestPermission: () async {
              requests++;
              return false;
            },
          );
      for (var mount = 0; mount < 2; mount++) {
        await tester.pumpWidget(
          _notificationApp(
            coordinator(),
            alerts: alerts,
            recoveries: recoveries,
          ),
        );
        await tester.pumpAndSettle();
        await tester.pumpWidget(const SizedBox());
        await tester.pumpAndSettle();
      }
      expect(requests, choices.$1 || choices.$2 ? 1 : 0);
      expect(initializations, 2); // Includes both saved Off, before any post.
      expect(await alerts.read(), choices.$1);
      expect(await recoveries.read(), choices.$2);
    });
  }

  for (final refresh in [false, true]) {
    for (final failed in [false, true]) {
      testWidgets(
        '${refresh ? 'refresh' : 'initial'} ${failed ? 'failed' : 'held'} choices cannot authorize an ask from cached On${refresh && !failed ? ' after saved Off' : ''}',
        (tester) async {
          await _notificationLifecycle(tester, AppLifecycleState.inactive);
          final alerts = _NotificationChoice();
          final recoveries = _NotificationChoice();
          final affected = refresh ? recoveries : alerts;
          final release = Completer<void>();
          var requests = 0;
          final coordinator = PhoneNotificationCoordinator(
            attempts: SecureNotificationPermissionAttemptStore(
              storage: FakeSecureStorage(),
            ),
            initialize: () async {},
            requestPermission: () async {
              requests++;
              return false;
            },
          );
          void delayRead() {
            affected.failRead = failed;
            affected.hold = failed ? null : release.future;
          }

          Future<void>? refreshing;
          try {
            if (!refresh) delayRead();
            await tester.pumpWidget(
              _notificationApp(
                coordinator,
                alerts: alerts,
                recoveries: recoveries,
              ),
            );
            if (refresh) {
              await tester.pumpAndSettle();
              await tester.tap(find.text('Settings'));
              await tester.pumpAndSettle();
              delayRead();
              refreshing =
                  tester
                      .widget<SettingsScreen>(find.byType(SettingsScreen))
                      .onRefresh();
            }
            await tester.pump();
            if (refresh && !failed) {
              final settings = tester.widget<SettingsScreen>(
                find.byType(SettingsScreen),
              );
              await settings.onAlertNotificationsChanged(false);
              await settings.onRecoveryNotificationsChanged(false);
            }
            await _notificationLifecycle(tester, AppLifecycleState.resumed);
            expect(
              requests,
              0,
            ); // Resumed alone is insufficient without its frame.
            if (!refresh && !failed) {
              release.complete();
              await tester.idle();
              expect(
                requests,
                0,
              ); // Choices are resolved; no resumed frame yet.
            }
            await tester.pump();
            expect(requests, !refresh && !failed ? 1 : 0);
            if (!release.isCompleted) release.complete();
            await refreshing;
            await tester.pumpAndSettle();
            expect(requests, failed || refresh ? 0 : 1);
            if (failed) {
              affected.failRead = false;
              await tester.tap(find.text('Settings'));
              await tester.pumpAndSettle();
              await tester
                  .widget<SettingsScreen>(find.byType(SettingsScreen))
                  .onRefresh();
              await tester.pumpAndSettle();
              expect(requests, 1);
            }
          } finally {
            await tester.pumpWidget(const SizedBox());
            if (!release.isCompleted) release.complete();
            await refreshing;
            await _notificationLifecycle(tester, AppLifecycleState.resumed);
            await tester.pump();
          }
        },
      );
    }
  }

  for (final dispose in [false, true]) {
    testWidgets(
      'foreground readiness is rechecked after initialization (${dispose ? 'disposed' : 'paused'})',
      (tester) async {
        await _notificationLifecycle(tester, AppLifecycleState.resumed);
        final ready = Completer<void>();
        var requests = 0;
        final coordinator = PhoneNotificationCoordinator(
          attempts: SecureNotificationPermissionAttemptStore(
            storage: FakeSecureStorage(),
          ),
          initialize: () => ready.future,
          requestPermission: () async {
            requests++;
            return true;
          },
        );
        try {
          await tester.pumpWidget(_notificationApp(coordinator));
          await tester.pumpAndSettle();
          expect(requests, 0);
          if (dispose) {
            await tester.pumpWidget(const SizedBox());
          } else {
            await _notificationLifecycle(tester, AppLifecycleState.paused);
          }
          ready.complete();
          await tester.pump();
          expect(requests, 0);
          await _notificationLifecycle(tester, AppLifecycleState.resumed);
          if (dispose) await tester.pumpWidget(_notificationApp(coordinator));
          await tester.pumpAndSettle();
          expect(requests, 1);
        } finally {
          await tester.pumpWidget(const SizedBox());
          if (!ready.isCompleted) ready.complete();
          await _notificationLifecycle(tester, AppLifecycleState.resumed);
          await tester.pump();
        }
      },
    );
  }

  testWidgets(
    'changed-Off choices cancel a durable preparation without losing explicit retry',
    (tester) async {
      await _notificationLifecycle(tester, AppLifecycleState.resumed);
      final claimed = Completer<void>();
      final release = Completer<void>();
      final storage =
          FakeSecureStorage()
            ..beforeWrite = (_) async {
              if (!claimed.isCompleted) claimed.complete();
              await release.future;
            };
      var requests = 0;
      final attempts = SecureNotificationPermissionAttemptStore(
        storage: storage,
      );
      final coordinator = PhoneNotificationCoordinator(
        attempts: attempts,
        initialize: () async {},
        requestPermission: () async {
          requests++;
          return false;
        },
      );
      final alerts = _NotificationChoice();
      final recoveries = _NotificationChoice();
      try {
        await tester.pumpWidget(
          _notificationApp(coordinator, alerts: alerts, recoveries: recoveries),
        );
        await tester.pumpAndSettle();
        expect(claimed.isCompleted, isTrue);
        await tester.tap(find.text('Settings'));
        await tester.pumpAndSettle();
        final settings = tester.widget<SettingsScreen>(
          find.byType(SettingsScreen),
        );
        await settings.onAlertNotificationsChanged(false);
        await settings.onRecoveryNotificationsChanged(false);
        release.complete();
        await tester.pumpAndSettle();
        expect(requests, 0);
        expect(await attempts.read(), isFalse);
        expect(await settings.onAlertNotificationsChanged(true), isFalse);
        await tester.pumpAndSettle();
        expect(requests, 1);
        expect(await attempts.read(), isTrue);
        expect(recoveries.enabled, isFalse);
      } finally {
        await tester.pumpWidget(const SizedBox());
        if (!release.isCompleted) release.complete();
        await tester.pump();
      }
    },
  );

  testWidgets(
    'startup and timer are automatic; resume does not fetch; manual refresh bypasses',
    (tester) async {
      final origins = <AutomaticPollOrigin?>[];
      var deny = false;
      final source = _alertTestSnapshot();
      final repository = _CountingDashboardRepository(() {
        final poll = AutomaticPollContext.current;
        origins.add(poll?.origin);
        if (deny && poll != null)
          poll.skipped['anthropic.plan'] = AutomaticPollSkipped(
            'anthropic.plan',
            CredentialVersion({}),
            DateTime.utc(2026, 11, 6),
          );
        return source;
      });
      final scheduler = _ManualProviderSyncScheduler();
      addTearDown(scheduler.dispose);
      final watch = _FakeWatchSyncService(),
          widget = _FakePhoneWidgetSyncService();
      await tester.pumpWidget(
        WardPulseApp(
          repository: repository,
          syncScheduler: scheduler,
          watchSyncService: watch,
          phoneWidgetSyncService: widget,
          readExhaustedWindows: (_) => [],
          readPlanRecoveries: (_, _) => [],
        ),
      );
      await tester.pumpAndSettle();
      expect(origins, [AutomaticPollOrigin.periodic]);
      final pushes = watch.syncedSnapshots.length,
          widgets = widget.syncedSnapshots.length;
      await _notificationLifecycle(tester, AppLifecycleState.paused);
      await _notificationLifecycle(tester, AppLifecycleState.resumed);
      expect(origins, hasLength(1));
      deny = true;
      scheduler.tick();
      await tester.pumpAndSettle();
      expect(origins.last, AutomaticPollOrigin.periodic);
      expect(watch.syncedSnapshots, hasLength(pushes));
      expect(widget.syncedSnapshots, hasLength(widgets));
      await tester.tap(find.byTooltip('Refresh'));
      await tester.pumpAndSettle();
      expect(origins.last, isNull);
      expect(watch.syncedSnapshots.length, greaterThan(pushes));
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    },
  );

  testWidgets('schedules foreground and injected headless work together', (
    tester,
  ) async {
    final app = WardPulseApp(
      repository: ValueDashboardRepository(DashboardSnapshot.empty()),
    );
    expect(app.scheduleHeadlessSync, HeadlessProviderSync.schedule);
    final foreground = _ManualProviderSyncScheduler();
    addTearDown(foreground.dispose);
    final headless = <Duration>[];
    await tester.pumpWidget(
      WardPulseApp(
        repository: app.repository,
        syncScheduler: foreground,
        scheduleHeadlessSync: (interval) async => headless.add(interval),
      ),
    );
    await tester.pumpAndSettle();
    expect(foreground.scheduledInterval, isNotNull);
    expect(headless, [foreground.scheduledInterval]);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpAndSettle();
  });

  for (final brightness in Brightness.values) {
    testWidgets(
      'app bar keeps the WardPulse mark and title in ${brightness.name}',
      (tester) async {
        tester.platformDispatcher.platformBrightnessTestValue = brightness;
        addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);

        await tester.pumpWidget(
          WardPulseApp(repository: const NoProvidersDashboardRepository()),
        );
        await tester.pumpAndSettle();

        final appBar = find.byType(AppBar);
        final leading = tester.widget<AppBar>(appBar).leading;
        expect(leading, isA<Center>());
        final mark = (leading! as Center).child;
        expect(mark, isA<Image>());
        final image = mark! as Image;
        final asset = image.image as AssetImage;

        expect(asset.assetName, 'assets/brand/wardpulse.png');
        expect(image.width, 32);
        expect(image.height, 32);
        expect(image.excludeFromSemantics, isTrue);
        expect(
          find.descendant(of: appBar, matching: find.text('WardPulse')),
          findsOneWidget,
        );
        expect(Theme.of(tester.element(appBar)).brightness, brightness);
      },
    );
  }

  testWidgets('renders mock history and opens Providers catalog', (
    tester,
  ) async {
    final fixture =
        File(
          '../../fixtures/snapshots/dashboard_today.json',
        ).readAsStringSync();
    final snapshot = DashboardSnapshot.fromJsonString(fixture);

    await tester.pumpWidget(
      WardPulseApp(repository: ValueDashboardRepository(snapshot)),
    );
    await tester.pumpAndSettle();

    expect(find.text('WardPulse'), findsOneWidget);

    final dashboard = find.byType(Scrollable).first;
    await tester.scrollUntilVisible(
      find.text('Mock · Usage history'),
      300,
      scrollable: dashboard,
    );
    expect(find.text('Mock · Usage history'), findsOneWidget);
    expect(find.text('4 buckets'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.text('mock-fast'),
      300,
      scrollable: dashboard,
    );
    expect(find.text('mock-fast'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.text('No alerts'),
      300,
      scrollable: dashboard,
    );
    expect(find.text('No alerts'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('source-expense.today')),
      -300,
      scrollable: dashboard,
    );
    expect(find.text('Today'), findsWidgets);

    await tester.tap(find.text('Providers'));
    await tester.pumpAndSettle();

    // Which family sits where is the tab's own business
    // (providers_screen_test.dart); this test only asks that the catalog
    // opened, so it scrolls to the row instead of assuming a position.
    await tester.scrollUntilVisible(
      find.text('Codex plan'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Codex plan'), findsOneWidget);
    expect(find.text('Not connected'), findsWidgets);
  });

  testWidgets('syncs an empty watch summary when no providers are connected', (
    tester,
  ) async {
    final watchSyncService = _FakeWatchSyncService();

    await tester.pumpWidget(
      WardPulseApp(
        repository: const NoProvidersDashboardRepository(),
        watchSyncService: watchSyncService,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Connect a provider'), findsOneWidget);
    expect(watchSyncService.syncedSnapshots, hasLength(1));
    expect(watchSyncService.syncedSnapshots.single.accounts, isEmpty);
  });

  testWidgets('Wear refresh reloads when the phone has no providers', (
    tester,
  ) async {
    final watchSyncService = _FakeWatchSyncService();
    var loads = 0;
    final repository = _CountingDashboardRepository(() {
      loads += 1;
      return DashboardSnapshot.empty(
        generatedAt: DateTime.utc(
          2026,
          7,
          26,
          12,
        ).subtract(Duration(minutes: loads == 1 ? 10 : 0)),
      );
    });

    await tester.pumpWidget(
      WardPulseApp(repository: repository, watchSyncService: watchSyncService),
    );
    await tester.pumpAndSettle();
    expect(loads, 1);
    expect(watchSyncService.syncedSnapshots, hasLength(1));

    watchSyncService.refreshHandler!();
    await tester.pumpAndSettle();

    expect(loads, 2);
    expect(watchSyncService.syncedSnapshots.length, greaterThanOrEqualTo(2));
  });

  testWidgets(
    'Wear refresh failure retains the warm live connection as stale',
    (tester) async {
      final snapshot = _asConnection(
        DashboardSnapshot.fromJsonString(
          File(
            '../../fixtures/snapshots/dashboard_today.json',
          ).readAsStringSync(),
        ),
      );
      var failReport = false;
      final repository = MergingConnectionRepository(
        fallback: const NoProvidersDashboardRepository(),
        loadReport: () async {
          if (failReport) {
            throw StateError('Network unavailable');
          }
          return 'report';
        },
        normalizeReport: (_) => snapshot.toJsonString(),
        mapError: (_) => const DashboardLoadException(),
        logger: const NullProviderSyncLogger(),
      );
      final watch = _FakeWatchSyncService();
      await tester.pumpWidget(
        WardPulseApp(repository: repository, watchSyncService: watch),
      );
      await tester.pumpAndSettle();
      expect(
        watch.syncedSnapshots.last.accounts.single.accountId,
        'anthropic-platform',
      );

      failReport = true;
      watch.refreshHandler!();
      await tester.pumpAndSettle();

      final retained = watch.syncedSnapshots.last;
      expect(retained.overallStatus, ProviderStatus.stale);
      expect(retained.syncIssue, DashboardSyncIssue.dashboardUnavailable);
      expect(retained.generatedAt, snapshot.generatedAt);
      expect(retained.accounts.single.accountId, 'anthropic-platform');
      expect(retained.accounts.single.status, ProviderStatus.stale);
      expect(
        retained.accounts.single.today.toJson(),
        snapshot.accounts.single.today.toJson(),
      );
      expect(find.text('Usage dashboard'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('queues a development watch sync', (tester) async {
    final snapshot = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );
    final watchSyncService = _FakeWatchSyncService();

    await tester.pumpWidget(
      WardPulseApp(
        repository: ValueDashboardRepository(snapshot),
        watchSyncService: watchSyncService,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();
    expect(watchSyncService.syncedSnapshots, [snapshot]);

    await tester.scrollUntilVisible(
      find.text('Send to watch'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.drag(find.byType(Scrollable).first, const Offset(0, -160));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Sync'));
    await tester.pumpAndSettle();

    expect(watchSyncService.syncedSnapshots, [snapshot, snapshot]);
    expect(find.text('Watch summary queued'), findsOneWidget);
  });

  testWidgets('Settings sync reports a superseded send whose retry fails', (
    tester,
  ) async {
    final snapshot = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );
    final watchSyncService = _FakeWatchSyncService();

    await tester.pumpWidget(
      WardPulseApp(
        repository: ValueDashboardRepository(snapshot),
        watchSyncService: watchSyncService,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('Send to watch'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.drag(find.byType(Scrollable).first, const Offset(0, -160));
    await tester.pumpAndSettle();

    // A save outruns the explicit send; its retry then finds the watch
    // unavailable, which is not a queued summary.
    var superseded = false;
    watchSyncService.beforeSync = () async {
      if (superseded) {
        watchSyncService.fail = true;
        return;
      }
      superseded = true;
      throw const WatchSummarySuperseded();
    };
    final resumes = watchSyncService.resumes;
    await tester.tap(find.widgetWithText(FilledButton, 'Sync'));
    await tester.pumpAndSettle();

    expect(superseded, isTrue);
    expect(watchSyncService.syncedSnapshots, [snapshot, snapshot]);
    expect(find.text('Watch summary queued'), findsNothing);
    expect(find.text('Watch sync unavailable'), findsOneWidget);
    // Explicit sync still resumes pending or owed native publication.
    expect(watchSyncService.resumes, greaterThan(resumes));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Settings sync reports invalid saved capacity without queuing', (
    tester,
  ) async {
    const ids = [
      codexPlanRingId,
      codexSparkRingId,
      cursorOwnPoolId,
      cursorOtherPoolId,
      claudePlanRingId,
      claudeFableRingId,
    ];
    final store =
        _MemoryWatchRingStore()
          ..value = const WatchRingPreferences(selectedIds: ids);
    final published = <String>[];
    var resumes = 0;
    const channel = MethodChannel('app.wardpulse/watch_sync');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'resumeWatchSummary') {
        resumes++;
        return null;
      }
      expect(call.method, 'syncWatchSummary');
      published.add((call.arguments as Map)['payload'] as String);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await tester.pumpWidget(
      WardPulseApp(
        repository: ValueDashboardRepository(
          _threePairDashboard(fableUsed: null),
        ),
        watchRingPreferenceStore: store,
      ),
    );
    await tester.pumpAndSettle();
    expect(published, isEmpty);
    // Without a replacement, native pending or owed publication resumes.
    expect(resumes, isPositive);
    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('Send to watch'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.drag(find.byType(Scrollable).first, const Offset(0, -160));
    await tester.pumpAndSettle();
    final resumesBeforeTap = resumes;
    await tester.tap(find.widgetWithText(FilledButton, 'Sync'));
    await tester.pumpAndSettle();

    expect(
      find.descendant(
        of: find.widgetWithText(ListTile, 'Send to watch'),
        matching: find.text(
          'Watch updates paused · correct ring choices to resume',
        ),
      ),
      findsOneWidget,
    );
    expect(find.text('Watch summary queued'), findsNothing);
    expect(published, isEmpty);
    // The tap itself resumes pending or owed native publication.
    expect(resumes, greaterThan(resumesBeforeTap));
    expect(store.value.selectedIds, ids);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a superseded Settings Sync whose retry finds invalid choices is not queued',
    (tester) async {
      final store =
          _MemoryWatchRingStore()
            ..value = const WatchRingPreferences(
              selectedIds: [codexPlanRingId, cursorOwnPoolId],
            );
      final watch = _FakeWatchSyncService();
      await tester.pumpWidget(
        WardPulseApp(
          repository: ValueDashboardRepository(
            _threePairDashboard(fableUsed: null),
          ),
          watchRingPreferenceStore: store,
          watchSyncService: watch,
        ),
      );
      await tester.pumpAndSettle();
      final synced = watch.syncedSnapshots.length;
      expect(synced, isPositive);
      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Send to watch'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.drag(find.byType(Scrollable).first, const Offset(0, -160));
      await tester.pumpAndSettle();

      final release = Completer<void>();
      var held = false;
      watch.beforeSync = () async {
        watch.beforeSync = null;
        held = true;
        await release.future;
        // A newer load was accepted meanwhile, so native refuses this one.
        throw const WatchSummarySuperseded();
      };
      await tester.tap(find.widgetWithText(FilledButton, 'Sync'));
      await tester.pump();
      await tester.pump();
      expect(held, isTrue);
      // Choices saved outside this engine exceed capacity; the newer load
      // reads them, and the retry answers from its acceptance.
      store.value = const WatchRingPreferences(
        selectedIds: [
          codexPlanRingId,
          codexSparkRingId,
          cursorOwnPoolId,
          cursorOtherPoolId,
          claudePlanRingId,
          claudeFableRingId,
        ],
      );
      unawaited(
        tester
            .state<RefreshIndicatorState>(
              find.descendant(
                of: find.byType(SettingsScreen),
                matching: find.byType(RefreshIndicator),
              ),
            )
            .show(),
      );
      for (var frame = 0; frame < 20; frame++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      final resumes = watch.resumes;
      release.complete();
      await tester.pumpAndSettle();

      // No summary was handed over, so none is reported as queued.
      expect(watch.syncedSnapshots, hasLength(synced));
      expect(find.text('Watch summary queued'), findsNothing);
      // Pending or owed native publication still resumes.
      expect(watch.resumes, greaterThan(resumes));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Settings shows systemic sections without Watch display', (
    tester,
  ) async {
    final snapshot = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );

    await tester.pumpWidget(
      WardPulseApp(repository: ValueDashboardRepository(snapshot)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();

    expect(find.text('Display'), findsNothing);
    expect(find.text('Alerts'), findsNothing);
    expect(find.text('Refresh'), findsOneWidget);
    expect(find.text('Watch display'), findsNothing);
    expect(
      find.textContaining('Temporary until the Watchface tab'),
      findsNothing,
    );
    await tester.scrollUntilVisible(
      find.widgetWithText(ListTile, 'Watch summary'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Diagnostics'), findsOneWidget);
    expect(find.text('Sync'), findsWidgets);
    expect(find.text('Watch summary'), findsOneWidget);
    expect(find.text('Widget summary'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Help'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.widgetWithText(ListTile, 'Help'), findsOneWidget);
  });

  testWidgets('Settings keeps a phone-only fault out of Watch health', (
    tester,
  ) async {
    const details = 'OpenRouter Plan · HTTP 401';
    final reading = freshnessSnapshot([
      freshnessAccount(
        'openrouter',
        'openrouter.plan',
        status: ProviderStatus.stale,
      ),
      freshnessAccount('openrouter', 'openrouter.platform'),
    ], overall: ProviderStatus.stale);
    final snapshot = DashboardSnapshot.fromJson({
      ...reading.toJson(),
      'watchSummary': {...reading.watchSummary.toJson(), 'status': 'stale'},
    }).withSyncIssue(DashboardSyncIssue.authentication, details: details);

    await tester.pumpWidget(
      WardPulseApp(repository: ValueDashboardRepository(snapshot)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();
    final watch = find.widgetWithText(ListTile, 'Watch summary');
    await tester.scrollUntilVisible(
      watch,
      300,
      scrollable: find.byType(Scrollable).first,
    );
    final watchStatus = tester.widget<StatusPill>(
      find.descendant(of: watch, matching: find.byType(StatusPill)),
    );
    expect(watchStatus.status, ProviderStatus.ok);
    expect(
      find.descendant(of: watch, matching: find.byTooltip('OK')),
      findsOneWidget,
    );

    final sync = find.widgetWithText(ListTile, 'Sync');
    final syncStatus = tester.widget<StatusPill>(
      find.descendant(of: sync, matching: find.byType(StatusPill)),
    );
    expect(syncStatus.status, ProviderStatus.stale);
    expect(syncStatus.tooltip, contains(details));
  });

  testWidgets('Settings keeps Help, Privacy Policy, Legal without snapshot', (
    tester,
  ) async {
    await tester.pumpWidget(
      WardPulseApp(
        repository: const _FailingDashboardRepository(
          DashboardSyncIssue.dashboardUnavailable,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();

    expect(find.text('Debug'), findsNothing);
    expect(find.text('Diagnostics'), findsNothing);
    await tester.scrollUntilVisible(
      find.text('Help'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.widgetWithText(ListTile, 'Help'), findsOneWidget);
    await tester.scrollUntilVisible(
      find.text('Legal'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Legal'), findsOneWidget);
    final helpTop = tester.getTopLeft(find.text('Help')).dy;
    final privacyTop = tester.getTopLeft(find.text('Privacy Policy')).dy;
    expect(privacyTop, greaterThan(helpTop));
    expect(tester.getTopLeft(find.text('Legal')).dy, greaterThan(privacyTop));
    final disclaimer = find.text(
      'WardPulse is an independent usage monitor. It is not affiliated with, '
      'endorsed by, or sponsored by OpenAI, Anthropic, Cursor, Google, or any '
      'other provider. Product names are trademarks of their respective owners.',
    );
    // The header can come into view a step before the card under it.
    await tester.scrollUntilVisible(
      disclaimer,
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(disclaimer, findsOneWidget);
  });

  testWidgets('Settings Widget summary follows current widget preferences', (
    tester,
  ) async {
    final fixture = _asConnection(
      DashboardSnapshot.fromJsonString(
        File(
          '../../fixtures/snapshots/dashboard_today.json',
        ).readAsStringSync(),
      ),
    );
    // Both sources carry a cutoff; only the completed-day source names it.
    final anthropic =
        fixture.primaryAccount!.toJson()
          ..['budgetCoverageEndExclusive'] = '2026-07-19T00:00:00Z';
    final source = DashboardSnapshot.fromJson({
      ...fixture.toJson(),
      'accounts': [
        anthropic,
        {
          ...anthropic,
          'accountId': 'cursor-platform',
          'provider': 'cursor',
          'connection': ProviderConnections.cursorPlatform.storageKey,
        },
      ],
    });
    final snapshot = source.withStaleStatus();
    final preferences =
        _MemoryPhoneWidgetStore()
          ..value = const PhoneWidgetPreferences(
            selectedIds: [
              'budget.anthropic.platform.week',
              'budget.anthropic.platform.today',
            ],
          );
    await tester.pumpWidget(
      WardPulseApp(
        repository: ValueDashboardRepository(snapshot),
        phoneWidgetPreferenceStore: preferences,
        applyAlertSettings: (current, _) => current,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();
    final summary = find.widgetWithText(ListTile, 'Widget summary');
    await tester.scrollUntilVisible(
      summary,
      300,
      scrollable: find.byType(Scrollable).first,
    );
    final settings = tester.widget<SettingsScreen>(find.byType(SettingsScreen));
    expect(
      settings.widgetPreferences?.selectedIds,
      preferences.value.selectedIds,
    );
    final tile = tester.widget<ListTile>(summary);
    expect(
      (tile.subtitle as Text).data,
      phoneWidgetPayloadSubtitle(snapshot, preferences.value),
    );
    expect(tile.onTap, isNull);
    expect(tile.onLongPress, isNull);
    expect(tile.trailing, isNull);
    final sync = find.byWidgetPredicate(
      (widget) =>
          widget is ListTile &&
          widget.title is Text &&
          (widget.title as Text).data == 'Sync',
    );
    expect(
      tester
          .widget<StatusPill>(
            find.descendant(of: sync, matching: find.byType(StatusPill)),
          )
          .status,
      ProviderStatus.stale,
    );

    await tester.tap(find.text('Widget'));
    await tester.pumpAndSettle();
    // Cursor alone offers Today; Anthropic Week and Month name their cutoff.
    expect(find.widgetWithText(CheckboxListTile, 'Today'), findsOneWidget);
    final covered = find.textContaining('Through 2026-07-18 UTC');
    expect(covered, findsNWidgets(2));
    final week = find.ancestor(
      of: covered.first,
      matching: find.byType(CheckboxListTile),
    );
    expect(tester.widget<CheckboxListTile>(week).value, isTrue);
    await tester.ensureVisible(week);
    await tester.tap(week);
    await tester.pumpAndSettle();
    // The undeclared Today stays saved without using a slot.
    expect(preferences.value.selectedIds, ['budget.anthropic.platform.today']);
    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      summary,
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(
      (tester.widget<ListTile>(summary).subtitle as Text).data,
      'No metrics selected',
    );
  });

  for (final (row, url) in [
    ('Help', 'https://neuroborus.github.io/ward-pulse/'),
    (
      'Privacy Policy',
      'https://neuroborus.github.io/ward-pulse/product/privacy-policy/',
    ),
  ]) {
    testWidgets('Settings $row opens its public page in an external browser', (
      tester,
    ) async {
      const channel = MethodChannel('plugins.flutter.io/url_launcher');
      final messenger = tester.binding.defaultBinaryMessenger;
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return true;
      });

      await tester.pumpWidget(
        WardPulseApp(repository: const NoProvidersDashboardRepository()),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text(row),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.text(row));
      await tester.pumpAndSettle();

      expect(calls, hasLength(1));
      expect(calls.single.method, 'launch');
      expect(
        calls.single.arguments,
        allOf(
          containsPair('url', url),
          containsPair('useWebView', false),
          containsPair('useSafariVC', false),
          containsPair('universalLinksOnly', false),
          containsPair('headers', isEmpty),
        ),
      );
      expect(find.byType(SnackBar), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  // Both rows share one launcher; Help covers exception and disposal guards.
  for (final (row, throwsException, disposeBeforeCompletion) in [
    ('Help', false, false),
    ('Help', false, true),
    ('Help', true, false),
    ('Help', true, true),
    ('Privacy Policy', false, false),
  ]) {
    testWidgets('Settings $row handles '
        '${throwsException ? 'a platform exception' : 'a false launch result'}'
        '${disposeBeforeCompletion ? ' after disposal' : ''}', (tester) async {
      const channel = MethodChannel('plugins.flutter.io/url_launcher');
      final messenger = tester.binding.defaultBinaryMessenger;
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final completion = Completer<bool>();
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return completion.future;
      });

      await tester.pumpWidget(
        WardPulseApp(repository: const NoProvidersDashboardRepository()),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text(row),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.text(row));
      await tester.pump();
      expect(calls, hasLength(1));
      expect(calls.single.method, 'launch');
      expect(find.byType(SnackBar), findsNothing);

      if (disposeBeforeCompletion) {
        await tester.pumpWidget(const SizedBox.shrink());
      }
      if (throwsException) {
        completion.completeError(PlatformException(code: 'launch_failed'));
      } else {
        completion.complete(false);
      }
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      expect(
        find.text('Could not open the browser'),
        disposeBeforeCompletion ? findsNothing : findsOneWidget,
      );
    });
  }

  testWidgets('slot cards say where metrics come from when there are none', (
    tester,
  ) async {
    await tester.pumpWidget(
      WardPulseApp(repository: const NoProvidersDashboardRepository()),
    );
    await tester.pumpAndSettle();

    for (final tab in ['Watchface', 'Widget']) {
      await tester.tap(find.text(tab));
      await tester.pumpAndSettle();
      // A bare header card would read as a broken screen.
      expect(find.text('No metrics yet'), findsOneWidget, reason: tab);
      expect(find.byType(CheckboxListTile), findsNothing, reason: tab);
    }
  });

  for (final trigger in ['refresh', 'scheduled']) {
    testWidgets(
      '$trigger rechecks revision after delayed ownership validation',
      (tester) async {
        final live = DashboardSnapshot.fromJsonString(
          File(
            '../../fixtures/snapshots/dashboard_today.json',
          ).readAsStringSync(),
        );
        final repository = _PublicationRepository(live);
        final watch = _FakeWatchSyncService();
        final scheduler = _ManualProviderSyncScheduler();
        addTearDown(scheduler.dispose);
        await tester.pumpWidget(
          WardPulseApp(
            repository: repository,
            watchSyncService: watch,
            syncScheduler: scheduler,
          ),
        );
        await tester.pumpAndSettle();
        repository.delayNextValidation = true;
        if (trigger == 'refresh') {
          await tester.tap(find.byTooltip('Refresh'));
        } else {
          scheduler.tick();
        }
        await tester.pump();
        await tester.pump();
        expect(repository.validationStarted, isTrue);
        repository.snapshot = DashboardSnapshot.empty();
        await tester.tap(find.byTooltip('Refresh'));
        await tester.pumpAndSettle();
        expect(watch.syncedSnapshots.last.accounts, isEmpty);
        repository.validation.complete(true);
        await tester.pumpAndSettle();
        expect(watch.syncedSnapshots.last.accounts, isEmpty);
        expect(find.text('Connect a provider'), findsWidgets);
        expect(tester.takeException(), isNull);
      },
    );
  }
  testWidgets('delayed alert write cannot reinstate a removed account', (
    tester,
  ) async {
    final live = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );
    final repository = _PublicationRepository(live);
    final scheduler = _ManualProviderSyncScheduler();
    addTearDown(scheduler.dispose);
    final store = _DelayedAlertThresholdStore();
    final watch = _FakeWatchSyncService();
    final phoneWidget = _FakePhoneWidgetSyncService();
    final inputs = <DashboardSnapshot>[];
    await tester.pumpWidget(
      WardPulseApp(
        repository: repository,
        syncScheduler: scheduler,
        watchSyncService: watch,
        phoneWidgetSyncService: phoneWidget,
        alertThresholdStore: store,
        applyAlertSettings: (current, _) {
          inputs.add(current);
          return current;
        },
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Providers'));
    await tester.pumpAndSettle();
    final button = find.descendant(
      of: find.ancestor(
        of: find.text('Platform reporting'),
        matching: find.byType(ProviderConnectionRow),
      ),
      matching: find.byWidgetPredicate(
        (widget) => widget is IconButton && widget.tooltip == 'Budget limits',
      ),
    );
    await tester.scrollUntilVisible(
      button,
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(button.hitTestable(), findsOneWidget);
    await tester.tap(button);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).first, '25');
    await tester.tap(find.text('Save'));
    await tester.pump();
    expect(store.started, isTrue);
    repository.snapshot = DashboardSnapshot.empty();
    scheduler.tick();
    await tester.pump();
    await tester.pump();
    store.release.complete();
    await tester.pumpAndSettle();
    expect(watch.syncedSnapshots.last.accounts, isEmpty);
    expect(phoneWidget.syncedSnapshots.last.accounts, isEmpty);
    await tester
        .widget<ProvidersScreen>(find.byType(ProvidersScreen))
        .onAlertThresholdsChanged(
          (current) => current.withConnection(
            ProviderConnections.codexPlan,
            const ConnectionAlertThresholds(
              plan: AlertPercentThreshold(at: 70),
            ),
          ),
        );
    await tester.pumpAndSettle();
    expect(inputs.last.accounts, isEmpty);
    expect(watch.syncedSnapshots.last.accounts, isEmpty);
    expect(phoneWidget.syncedSnapshots.last.accounts, isEmpty);
    await tester.tap(find.text('Dashboard'));
    await tester.pumpAndSettle();
    expect(find.text('Connect a provider'), findsWidgets);
    expect(
      store.value
          .forConnection(ProviderConnections.openAiPlatform)
          .budget
          .today,
      2500,
    );
  });

  testWidgets('alert edits reevaluate owned input and publish both surfaces', (
    tester,
  ) async {
    final source = _alertTestSnapshot();
    final repository = _PublicationRepository(source);
    final scheduler = _ManualProviderSyncScheduler();
    addTearDown(scheduler.dispose);
    final watch = _FakeWatchSyncService();
    final phoneWidget = _FakePhoneWidgetSyncService();
    final store = _MemoryAlertThresholdStore();
    store.value = store.value.withConnection(
      ProviderConnections.codexPlan,
      const ConnectionAlertThresholds(plan: AlertPercentThreshold(at: 70)),
    );
    final inputs = <DashboardSnapshot>[];
    await tester.pumpWidget(
      WardPulseApp(
        repository: repository,
        syncScheduler: scheduler,
        watchSyncService: watch,
        phoneWidgetSyncService: phoneWidget,
        alertThresholdStore: store,
        applyAlertSettings: (snapshot, settings) {
          inputs.add(snapshot);
          // Deliberately nonidentity: proves shell reevaluation, not native math.
          return applyUserAlertSettings(
            snapshot,
            settings,
            applyJson: (input, _) {
              final json = jsonDecode(input) as Map<String, dynamic>;
              final accounts = json['accounts'] as List;
              final account = accounts.first as Map<String, dynamic>;
              final windows = account['allowances'] as List;
              final rules = settings.forConnection(
                ProviderConnections.codexPlan,
              );
              final at =
                  (rules.planWindows['window-a-primary'] ?? rules.plan).at;
              if (windows.isNotEmpty && at != null && at <= 75) {
                account['status'] = 'warning';
                (windows.first as Map<String, dynamic>)['status'] = 'warning';
                json['alerts'] = [
                  {'severity': 'warning', 'message': 'Configured window alert'},
                ];
              }
              return jsonEncode(json);
            },
          );
        },
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Providers'));
    await tester.pumpAndSettle();

    void expectPublished(bool crossed) {
      final snapshot = watch.syncedSnapshots.last;
      expect(phoneWidget.syncedSnapshots.last, same(snapshot));
      expect(
        snapshot.accounts.first.status,
        crossed ? ProviderStatus.warning : ProviderStatus.ok,
      );
      expect(
        snapshot.accounts.first.allowances.single.status,
        crossed ? ProviderStatus.warning : ProviderStatus.ok,
      );
      expect(snapshot.alerts, crossed ? isNotEmpty : isEmpty);
      expect(snapshot.accounts.skip(1).map((account) => account.status), [
        ProviderStatus.warning,
        ProviderStatus.rateLimited,
        ProviderStatus.authRequired,
      ]);
      expect(snapshot.todayTotal.toJson(), source.todayTotal.toJson());
      expect(snapshot.accounts.first.today.status, ProviderStatus.warning);
      expect(snapshot.syncIssue, repository.snapshot.syncIssue);
      expect(snapshot.syncDetails, repository.snapshot.syncDetails);
      expect(
        snapshot.connectionVersions,
        repository.snapshot.connectionVersions,
      );
      expect(snapshot.reportingOutcomes, repository.snapshot.reportingOutcomes);
    }

    expectPublished(true);
    const edits = [
      // Explicit Off suppresses the enabled fallback.
      ConnectionAlertThresholds(
        plan: AlertPercentThreshold(at: 70),
        planWindows: {'window-a-primary': AlertPercentThreshold()},
      ),
      // Removing that entry resumes inheritance.
      ConnectionAlertThresholds(plan: AlertPercentThreshold(at: 70)),
      ConnectionAlertThresholds(plan: AlertPercentThreshold(at: 90)),
      ConnectionAlertThresholds(
        planWindows: {'window-a-primary': AlertPercentThreshold(at: 70)},
      ),
      ConnectionAlertThresholds(
        planWindows: {'window-a-primary': AlertPercentThreshold()},
      ),
    ];
    for (var index = 0; index < edits.length; index++) {
      // Either failed delivery must leave the other independent path usable.
      watch.fail = index == 0;
      phoneWidget.fail = index == 1;
      await tester
          .widget<ProvidersScreen>(find.byType(ProvidersScreen))
          .onAlertThresholdsChanged(
            (current) => current.withConnection(
              ProviderConnections.codexPlan,
              edits[index],
            ),
          );
      await tester.pumpAndSettle();
      expectPublished(index == 1 || index == 3);
      expect(repository.loads, 1);
      expect(inputs, everyElement(same(source)));
      expect(watch.syncedSnapshots, hasLength(index + 2));
      expect(phoneWidget.syncedSnapshots, hasLength(index + 2));
    }
    watch.fail = false;
    phoneWidget.fail = false;

    // A missing window keeps its rule; the same ID returns with a new label.
    repository.snapshot = _alertTestSnapshot(includeWindow: false);
    scheduler.tick();
    await tester.pumpAndSettle();
    await tester
        .widget<ProvidersScreen>(find.byType(ProvidersScreen))
        .onAlertThresholdsChanged(
          (current) => current.withConnection(
            ProviderConnections.codexPlan,
            const ConnectionAlertThresholds(
              planWindows: {'window-a-primary': AlertPercentThreshold(at: 70)},
            ),
          ),
        );
    await tester.pumpAndSettle();
    expect(inputs.last, same(repository.snapshot));
    expect(watch.syncedSnapshots.last.alerts, isEmpty);
    repository.snapshot = _alertTestSnapshot(windowLabel: 'Renamed');
    scheduler.tick();
    await tester.pumpAndSettle();
    expectPublished(true);
    expect(inputs.last, same(repository.snapshot));
    expect(
      watch.syncedSnapshots.last.accounts.first.allowances.single.label,
      'Renamed',
    );
    expect(repository.loads, 3);
    expect(
      AlertThresholdPreferences.decode(store.value.encode())
          .forConnection(ProviderConnections.codexPlan)
          .planWindows['window-a-primary']!
          .at,
      70,
    );
    expect(tester.takeException(), isNull);
  });

  for (final refreshFirst in [true, false]) {
    testWidgets(
      'in-flight refresh converges with alert save (refresh first: $refreshFirst)',
      (tester) async {
        final source = _alertTestSnapshot();
        final newer = _alertTestSnapshot(windowLabel: 'New data');
        final repository = _PublicationRepository(source);
        final store = _DelayedAlertThresholdStore();
        final watch = _FakeWatchSyncService();
        final phoneWidget = _FakePhoneWidgetSyncService();
        await tester.pumpWidget(
          WardPulseApp(
            repository: repository,
            alertThresholdStore: store,
            watchSyncService: watch,
            phoneWidgetSyncService: phoneWidget,
            applyAlertSettings:
                (snapshot, settings) => applyUserAlertSettings(
                  snapshot,
                  settings,
                  applyJson:
                      (input, _) => jsonEncode({
                        ...jsonDecode(input) as Map<String, dynamic>,
                        'alerts': [
                          {
                            'severity': 'warning',
                            'message': 'Configured alert',
                          },
                        ],
                      }),
                ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Providers'));
        await tester.pumpAndSettle();
        final refresh = Completer<DashboardSnapshot>();
        repository.response = refresh.future;
        await tester.tap(find.byTooltip('Refresh'));
        await tester.pumpAndSettle();
        expect(repository.loads, 2);

        final save = tester
            .widget<ProvidersScreen>(find.byType(ProvidersScreen))
            .onAlertThresholdsChanged(
              (current) => current.withConnection(
                ProviderConnections.codexPlan,
                const ConnectionAlertThresholds(
                  plan: AlertPercentThreshold(at: 70),
                ),
              ),
            );
        await tester.pump();
        expect(store.started, isTrue);
        if (refreshFirst) {
          refresh.complete(newer);
          await tester.pumpAndSettle();
        }
        store.release.complete();
        await save;
        await tester.pumpAndSettle();
        if (!refreshFirst) {
          // The edit is visible while the original foreground future is pending.
          await tester.tap(find.text('Dashboard'));
          await tester.pumpAndSettle();
          final interim =
              tester
                  .widget<DashboardScreen>(find.byType(DashboardScreen))
                  .snapshot;
          expect(interim.accounts.first.allowances.single.label, 'Window A');
          expect(interim.alerts.single.message, 'Configured alert');
          refresh.complete(newer);
          await tester.pumpAndSettle();
        } else {
          await tester.tap(find.text('Dashboard'));
          await tester.pumpAndSettle();
        }

        final displayed =
            tester
                .widget<DashboardScreen>(find.byType(DashboardScreen))
                .snapshot;
        expect(displayed.accounts.first.allowances.single.label, 'New data');
        expect(displayed.alerts.single.message, 'Configured alert');
        expect(displayed.toJson(), watch.syncedSnapshots.last.toJson());
        expect(displayed.toJson(), phoneWidget.syncedSnapshots.last.toJson());
        expect(repository.loads, 2);
        expect(
          store.value.forConnection(ProviderConnections.codexPlan).plan.at,
          70,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final failure in ['evaluation', 'persistence']) {
    testWidgets('$failure failure preserves state and releases queued edits', (
      tester,
    ) async {
      final store = _MemoryAlertThresholdStore();
      final watch = _FakeWatchSyncService();
      final phoneWidget = _FakePhoneWidgetSyncService();
      var failEvaluation = false;
      await tester.pumpWidget(
        WardPulseApp(
          repository: ValueDashboardRepository(_alertTestSnapshot()),
          watchSyncService: watch,
          phoneWidgetSyncService: phoneWidget,
          alertThresholdStore: store,
          applyAlertSettings: (snapshot, _) {
            if (failEvaluation) {
              failEvaluation = false;
              throw StateError('Evaluation unavailable');
            }
            return snapshot;
          },
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Providers'));
      await tester.pumpAndSettle();
      final providers = tester.widget<ProvidersScreen>(
        find.byType(ProvidersScreen),
      );
      final previous = watch.syncedSnapshots.single;
      failEvaluation = failure == 'evaluation';
      store.failNextWrite = failure == 'persistence';
      final failed = providers.onAlertThresholdsChanged(
        (current) => current.withConnection(
          ProviderConnections.codexPlan,
          const ConnectionAlertThresholds(plan: AlertPercentThreshold(at: 70)),
        ),
      );
      final observedFailure = expectLater(failed, throwsStateError);
      final queued = providers.onAlertThresholdsChanged((current) {
        expect(current.connections, isEmpty);
        expect(store.value.connections, isEmpty);
        expect(store.writes, failure == 'evaluation' ? 0 : 1);
        expect(watch.syncedSnapshots, [previous]);
        expect(phoneWidget.syncedSnapshots, [previous]);
        return current.withConnection(
          ProviderConnections.cursorPlan,
          const ConnectionAlertThresholds(plan: AlertPercentThreshold(at: 90)),
        );
      });
      await observedFailure;
      await queued;
      await tester.pumpAndSettle();
      expect(
        store.value.forConnection(ProviderConnections.codexPlan).isEnabled,
        isFalse,
      );
      expect(
        store.value.forConnection(ProviderConnections.cursorPlan).plan.at,
        90,
      );
      expect(watch.syncedSnapshots, hasLength(2));
      expect(phoneWidget.syncedSnapshots, hasLength(2));
      expect(
        tester
            .widget<ProvidersScreen>(find.byType(ProvidersScreen))
            .alertThresholds!
            .toJson(),
        store.value.toJson(),
      );
      expect(tester.takeException(), isNull);
    });
  }

  for (final failureFirst in [true, false]) {
    testWidgets(
      'alert save updates scheduled fallback (failure first: $failureFirst)',
      (tester) async {
        final source = _alertTestSnapshot();
        final repository = _PublicationRepository(source);
        final store = _DelayedAlertThresholdStore();
        store.value = store.value.withConnection(
          ProviderConnections.codexPlan,
          const ConnectionAlertThresholds(plan: AlertPercentThreshold(at: 70)),
        );
        final scheduler = _ManualProviderSyncScheduler();
        addTearDown(scheduler.dispose);
        final watch = _FakeWatchSyncService();
        final phoneWidget = _FakePhoneWidgetSyncService();
        final inputs = <DashboardSnapshot>[];
        await tester.pumpWidget(
          WardPulseApp(
            repository: repository,
            alertThresholdStore: store,
            syncScheduler: scheduler,
            watchSyncService: watch,
            phoneWidgetSyncService: phoneWidget,
            applyAlertSettings: (snapshot, settings) {
              inputs.add(snapshot);
              return applyUserAlertSettings(
                snapshot,
                settings,
                applyJson:
                    (input, _) => jsonEncode({
                      ...jsonDecode(input) as Map<String, dynamic>,
                      'alerts': [
                        {'severity': 'warning', 'message': 'Configured alert'},
                      ],
                    }),
              );
            },
          ),
        );
        await tester.pumpAndSettle();
        expect(watch.syncedSnapshots.single.alerts, isNotEmpty);
        await tester.tap(find.text('Providers'));
        await tester.pumpAndSettle();
        final save = tester
            .widget<ProvidersScreen>(find.byType(ProvidersScreen))
            .onAlertThresholdsChanged(
              (current) => current.withConnection(
                ProviderConnections.codexPlan,
                const ConnectionAlertThresholds(),
              ),
            );
        await tester.pump();
        expect(store.started, isTrue);
        final refresh = Completer<DashboardSnapshot>();
        repository.response = refresh.future;
        scheduler.tick();
        await tester.pumpAndSettle();
        expect(repository.loads, 2);
        if (failureFirst) {
          refresh.completeError(const DashboardLoadException());
          await tester.pumpAndSettle();
        }
        store.release.complete();
        await save;
        await tester.pumpAndSettle();
        if (!failureFirst) {
          refresh.completeError(const DashboardLoadException());
          await tester.pumpAndSettle();
        }
        await tester.tap(find.text('Dashboard'));
        await tester.pumpAndSettle();
        final displayed =
            tester
                .widget<DashboardScreen>(find.byType(DashboardScreen))
                .snapshot;
        expect(displayed.toJson(), source.toJson());
        expect(displayed.alerts, isEmpty);
        expect(watch.syncedSnapshots.last.toJson(), displayed.toJson());
        expect(phoneWidget.syncedSnapshots.last.toJson(), displayed.toJson());
        expect(watch.syncedSnapshots, hasLength(2));
        expect(phoneWidget.syncedSnapshots, hasLength(2));
        expect(inputs, [source, source]);
        expect(store.value.hasEnabledRules, isFalse);
        expect(repository.loads, 2);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'alert write rechecks ownership before publishing either surface',
    (tester) async {
      final source = _alertTestSnapshot();
      final repository = _PublicationRepository(source);
      final store = _DelayedAlertThresholdStore();
      final watch = _FakeWatchSyncService();
      final phoneWidget = _FakePhoneWidgetSyncService();
      await tester.pumpWidget(
        WardPulseApp(
          repository: repository,
          alertThresholdStore: store,
          watchSyncService: watch,
          phoneWidgetSyncService: phoneWidget,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Providers'));
      await tester.pumpAndSettle();
      final save = tester
          .widget<ProvidersScreen>(find.byType(ProvidersScreen))
          .onAlertThresholdsChanged(
            (current) => current.withConnection(
              ProviderConnections.codexPlan,
              const ConnectionAlertThresholds(
                plan: AlertPercentThreshold(at: 70),
              ),
            ),
          );
      await tester.pump();
      expect(store.started, isTrue);
      repository.current = false;
      store.release.complete();
      await save;
      await tester.pumpAndSettle();
      expect(watch.syncedSnapshots, [source]);
      expect(phoneWidget.syncedSnapshots, [source]);
      expect(
        store.value.forConnection(ProviderConnections.codexPlan).plan.at,
        70,
      );
      // The retired acceptance hands both surfaces to a guarded cache-only
      // load, which stays retired too, and then to retained input, whose
      // bounded cache-only reads stay retired as well; no provider poll
      // follows.
      expect(repository.loads, greaterThan(1));
      expect(repository.loads, lessThanOrEqualTo(1 + 1 + 2 * 3));
      expect(repository.cacheOnlyLoads.first, isFalse);
      expect(repository.cacheOnlyLoads.skip(1), everyElement(isTrue));
      expect(repository.livePolls, hasLength(1));
      expect(tester.takeException(), isNull);
    },
  );

  for (final retirement in [
    'foreground',
    'scheduled',
    'credentials',
    'fallback',
  ]) {
    testWidgets('$retirement load keeps only usable owned alert input', (
      tester,
    ) async {
      final source = _alertTestSnapshot();
      final repository = _PublicationRepository(source);
      final scheduler = _ManualProviderSyncScheduler();
      addTearDown(scheduler.dispose);
      final watch = _FakeWatchSyncService();
      final phoneWidget = _FakePhoneWidgetSyncService();
      final inputs = <DashboardSnapshot>[];
      await tester.pumpWidget(
        WardPulseApp(
          repository: repository,
          syncScheduler: scheduler,
          watchSyncService: watch,
          phoneWidgetSyncService: phoneWidget,
          applyAlertSettings: (snapshot, _) {
            inputs.add(snapshot);
            return snapshot;
          },
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Providers'));
      await tester.pumpAndSettle();
      repository.failLoad = true;
      repository.current = retirement != 'scheduled';
      if (retirement == 'credentials') {
        tester
            .widget<ProvidersScreen>(find.byType(ProvidersScreen))
            .onCredentialsChanged();
      } else if (retirement == 'foreground') {
        await tester.tap(find.byTooltip('Refresh'));
      } else {
        scheduler.tick();
      }
      await tester.pumpAndSettle();
      await tester
          .widget<ProvidersScreen>(find.byType(ProvidersScreen))
          .onAlertThresholdsChanged(
            (current) => current.withConnection(
              ProviderConnections.codexPlan,
              const ConnectionAlertThresholds(
                plan: AlertPercentThreshold(at: 70),
              ),
            ),
          );
      await tester.pumpAndSettle();
      final retained = retirement == 'fallback';
      expect(inputs, retained ? [source, source] : [source]);
      expect(watch.syncedSnapshots, retained ? [source, source] : [source]);
      expect(
        phoneWidget.syncedSnapshots,
        retained ? [source, source] : [source],
      );
      expect(
        tester
            .widget<ProvidersScreen>(find.byType(ProvidersScreen))
            .alertThresholds!
            .forConnection(ProviderConnections.codexPlan)
            .plan
            .at,
        70,
      );
      expect(tester.takeException(), isNull);
    });
  }

  // Under a native authority the save itself retires both surfaces, so its
  // early exits still owe a replacement from the current retained input.
  for (final exit in ['no acceptance', 'unconfirmed ownership']) {
    testWidgets(
      'an alert-rule save under a native authority with $exit republishes both surfaces',
      (tester) async {
        final source = _alertTestSnapshot();
        final repository = _PublicationRepository(source);
        final watch = _FakeWatchSyncService();
        final revisions = <int?>[];
        watch.onSync = (_) {
          revisions.add(PhoneWidgetPublicationInput.current?.settingsRevision);
        };
        final launcher = _FakePhoneWidgetSyncService()..settingsRevision = 0;
        await tester.pumpWidget(
          WardPulseApp(
            repository: repository,
            alertThresholdStore: _MemoryAlertThresholdStore(),
            watchSyncService: watch,
            phoneWidgetSyncService: launcher,
            applyAlertSettings: (snapshot, _) => snapshot,
          ),
        );
        await tester.pumpAndSettle();
        expect(watch.syncedSnapshots, [source]);
        expect(launcher.syncedSnapshots, [source]);
        await tester.tap(find.text('Providers'));
        await tester.pumpAndSettle();
        if (exit == 'no acceptance') {
          // An offline refresh fails and leaves the Dashboard no acceptance;
          // the cache still holds the report.
          repository.failPolling = true;
          await tester.tap(find.byTooltip('Refresh'));
          await tester.pumpAndSettle();
        } else {
          // The save's own ownership check cannot complete.
          repository.beforeValidation = () {
            repository.beforeValidation = null;
            throw StateError('Ownership unavailable');
          };
        }
        final polls = repository.livePolls.length;
        await tester
            .widget<ProvidersScreen>(find.byType(ProvidersScreen))
            .onAlertThresholdsChanged(
              (current) => current.withConnection(
                ProviderConnections.codexPlan,
                const ConnectionAlertThresholds(
                  plan: AlertPercentThreshold(at: 70),
                ),
              ),
            );
        await tester.pumpAndSettle();

        // One cache-only retained read replaces both under the settled
        // revision, without a provider poll.
        expect(launcher.settingsRevision, 1);
        expect(watch.syncedSnapshots, [source, source]);
        expect(revisions.last, 1);
        expect(launcher.syncedSnapshots, [source, source]);
        expect(launcher.syncedInputs.last?.settingsRevision, 1);
        expect(repository.cacheOnlyLoads.last, isTrue);
        expect(repository.livePolls, hasLength(polls));
        expect(
          tester
              .widget<ProvidersScreen>(find.byType(ProvidersScreen))
              .alertThresholds!
              .forConnection(ProviderConnections.codexPlan)
              .plan
              .at,
          70,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'an alert-rule save whose acceptance a failed refresh clears republishes both surfaces',
    (tester) async {
      final source = _alertTestSnapshot();
      final repository = _PublicationRepository(source);
      final store = _DelayedAlertThresholdStore();
      final watch = _FakeWatchSyncService();
      final revisions = <int?>[];
      watch.onSync = (_) {
        revisions.add(PhoneWidgetPublicationInput.current?.settingsRevision);
      };
      final launcher = _FakePhoneWidgetSyncService()..settingsRevision = 0;
      await tester.pumpWidget(
        WardPulseApp(
          repository: repository,
          alertThresholdStore: store,
          watchSyncService: watch,
          phoneWidgetSyncService: launcher,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();
      expect(watch.syncedSnapshots, [source]);
      expect(launcher.syncedSnapshots, [source]);
      await tester.tap(find.text('Providers'));
      await tester.pumpAndSettle();
      // An offline refresh is still fetching when the save starts.
      final refresh = Completer<DashboardSnapshot>();
      repository.response = refresh.future;
      await tester.tap(find.byTooltip('Refresh'));
      await tester.pump();
      final save = tester
          .widget<ProvidersScreen>(find.byType(ProvidersScreen))
          .onAlertThresholdsChanged(
            (current) => current.withConnection(
              ProviderConnections.codexPlan,
              const ConnectionAlertThresholds(
                plan: AlertPercentThreshold(at: 70),
              ),
            ),
          );
      await tester.pump();
      expect(store.started, isTrue);
      // The fetch fails during the write and clears the acceptance, while
      // the cache still holds the report.
      refresh.completeError(const DashboardLoadException());
      repository.response = null;
      await tester.pumpAndSettle();
      final loads = repository.loads;
      final polls = repository.livePolls.length;
      store.release.complete();
      await save;
      await tester.pumpAndSettle();

      // One cache-only retained read replaces both under the settled
      // revision, without a provider poll.
      expect(launcher.settingsRevision, 1);
      expect(watch.syncedSnapshots, [source, source]);
      expect(revisions.last, 1);
      expect(launcher.syncedSnapshots, [source, source]);
      expect(launcher.syncedInputs.last?.settingsRevision, 1);
      expect(repository.loads, loads + 1);
      expect(repository.cacheOnlyLoads.last, isTrue);
      expect(repository.livePolls, hasLength(polls));
      expect(
        store.value.forConnection(ProviderConnections.codexPlan).plan.at,
        70,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'an alert-rule save over a retired source with unread ring choices republishes the launcher',
    (tester) async {
      final source = _alertTestSnapshot();
      final retained = _alertTestSnapshot(windowLabel: 'Retained');
      final repository = _PublicationRepository(source);
      final watch = _FakeWatchSyncService();
      // The saved ring choices cannot be read, so no watch summary builds.
      final rings = _MemoryWatchRingStore();
      rings.beforeRead = () async => throw StateError('Storage unavailable');
      final launcher = _FakePhoneWidgetSyncService()..settingsRevision = 0;
      await tester.pumpWidget(
        WardPulseApp(
          repository: repository,
          alertThresholdStore: _MemoryAlertThresholdStore(),
          watchSyncService: watch,
          watchRingPreferenceStore: rings,
          phoneWidgetSyncService: launcher,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();
      expect(watch.syncedSnapshots, isEmpty);
      expect(launcher.syncedSnapshots, [source]);
      await tester.tap(find.text('Providers'));
      await tester.pumpAndSettle();
      // Work elsewhere retired the accepted report; the cache holds another.
      repository.retired = source;
      repository.snapshot = retained;
      final polls = repository.livePolls.length;
      await tester
          .widget<ProvidersScreen>(find.byType(ProvidersScreen))
          .onAlertThresholdsChanged(
            (current) => current.withConnection(
              ProviderConnections.codexPlan,
              const ConnectionAlertThresholds(
                plan: AlertPercentThreshold(at: 70),
              ),
            ),
          );
      await tester.pumpAndSettle();

      // The acceptance can no longer publish, so the launcher frame the save
      // retired is republished once from retained input under its revision.
      expect(launcher.settingsRevision, 1);
      expect(launcher.syncedSnapshots, [source, retained]);
      expect(launcher.syncedInputs.last?.settingsRevision, 1);
      expect(watch.syncedSnapshots, isEmpty);
      expect(repository.cacheOnlyLoads.last, isTrue);
      expect(repository.livePolls, hasLength(polls));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'Watchface composes overlapping picker saves across tab replacement',
    (tester) async {
      const todayId = 'budget.openai.platform.today';
      const weekId = 'budget.openai.platform.week';
      final releases = [Completer<void>(), Completer<void>()];
      try {
        final store =
            _MemoryWatchRingStore()
              ..value = const WatchRingPreferences(selectedIds: []);
        store.beforeWrite = (_) => releases[store.writes.length - 1].future;
        final sync = _FakeWatchSyncService();
        Widget app() => WardPulseApp(
          repository: ValueDashboardRepository(_surfaceSelectionSnapshot()),
          watchRingPreferenceStore: store,
          watchSyncService: sync,
          applyAlertSettings: (current, _) => current,
        );
        await tester.pumpWidget(app());
        await tester.pumpAndSettle();
        await tester.tap(find.text('Watchface'));
        await tester.pumpAndSettle();
        final today = find.widgetWithText(CheckboxListTile, 'Today');
        final week = find.widgetWithText(CheckboxListTile, 'Week');
        await tester.ensureVisible(today);
        await tester.tap(today);
        await tester.pumpAndSettle();
        expect(store.writes.single.selectedIds, [todayId]);

        await tester.tap(find.text('Widget'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Watchface'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(week);
        await tester.tap(week);
        await tester.pumpAndSettle();
        expect(store.value.selectedIds, isEmpty);
        expect(sync.syncedPreferences.last.selectedIds, isEmpty);

        releases[0].complete();
        await tester.pumpAndSettle();
        expect(store.value.selectedIds, [todayId]);
        expect(store.writes.map((value) => value.selectedIds).toList(), [
          [todayId],
          [todayId, weekId],
        ]);
        expect(sync.syncedPreferences.last.selectedIds, [todayId]);
        expect(tester.widget<CheckboxListTile>(today).value, isTrue);
        expect(tester.widget<CheckboxListTile>(week).value, isTrue);
        expect(find.text('Saving…'), findsOneWidget);

        releases[1].complete();
        await tester.pumpAndSettle();
        expect(store.value.selectedIds, [todayId, weekId]);
        expect(sync.syncedPreferences.last.selectedIds, [todayId, weekId]);
        expect(find.text('Saving…'), findsNothing);
        await tester.pumpWidget(const SizedBox());
        await tester.pumpWidget(app());
        await tester.pumpAndSettle();
        expect(store.reads, 2);
        await tester.tap(find.text('Watchface'));
        await tester.pumpAndSettle();
        expect(tester.widget<CheckboxListTile>(today).value, isTrue);
        expect(tester.widget<CheckboxListTile>(week).value, isTrue);
        expect(sync.syncedPreferences.last.selectedIds, [todayId, weekId]);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox());
        for (final release in releases) {
          if (!release.isCompleted) release.complete();
        }
        await tester.pumpAndSettle();
      }
    },
  );

  testWidgets(
    'Widget composes overlapping picker saves across tab replacement',
    (tester) async {
      const todayId = 'budget.openai.platform.today';
      const weekId = 'budget.openai.platform.week';
      final releases = [Completer<void>(), Completer<void>()];
      try {
        final store =
            _MemoryPhoneWidgetStore()
              ..value = const PhoneWidgetPreferences(selectedIds: []);
        store.beforeWrite = (_) => releases[store.writes.length - 1].future;
        final sync = _FakePhoneWidgetSyncService();
        Widget app() => WardPulseApp(
          repository: ValueDashboardRepository(_surfaceSelectionSnapshot()),
          phoneWidgetPreferenceStore: store,
          phoneWidgetSyncService: sync,
          applyAlertSettings: (current, _) => current,
        );
        await tester.pumpWidget(app());
        await tester.pumpAndSettle();
        await tester.tap(find.text('Widget'));
        await tester.pumpAndSettle();
        final today = find.widgetWithText(CheckboxListTile, 'Today');
        final week = find.widgetWithText(CheckboxListTile, 'Week');
        await tester.ensureVisible(today);
        await tester.tap(today);
        await tester.pumpAndSettle();
        expect(store.writes.single.selectedIds, [todayId]);

        await tester.tap(find.text('Watchface'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Widget'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(week);
        await tester.tap(week);
        await tester.pumpAndSettle();
        expect(store.value.selectedIds, isEmpty);
        expect(sync.syncedPreferences.last.selectedIds, isEmpty);

        releases[0].complete();
        await tester.pumpAndSettle();
        expect(store.value.selectedIds, [todayId]);
        expect(store.writes.map((value) => value.selectedIds).toList(), [
          [todayId],
          [todayId, weekId],
        ]);
        expect(sync.syncedPreferences.last.selectedIds, [todayId]);
        expect(tester.widget<CheckboxListTile>(today).value, isTrue);
        expect(tester.widget<CheckboxListTile>(week).value, isTrue);
        expect(find.text('Saving…'), findsOneWidget);

        releases[1].complete();
        await tester.pumpAndSettle();
        expect(store.value.selectedIds, [todayId, weekId]);
        expect(sync.syncedPreferences.last.selectedIds, [todayId, weekId]);
        expect(find.text('Saving…'), findsNothing);
        await tester.pumpWidget(const SizedBox());
        await tester.pumpWidget(app());
        await tester.pumpAndSettle();
        expect(store.reads, 2);
        await tester.tap(find.text('Widget'));
        await tester.pumpAndSettle();
        expect(tester.widget<CheckboxListTile>(today).value, isTrue);
        expect(tester.widget<CheckboxListTile>(week).value, isTrue);
        expect(sync.syncedPreferences.last.selectedIds, [todayId, weekId]);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox());
        for (final release in releases) {
          if (!release.isCompleted) release.complete();
        }
        await tester.pumpAndSettle();
      }
    },
  );

  testWidgets('an older ring save failure keeps the composite pending', (
    tester,
  ) async {
    const todayId = 'budget.openai.platform.today';
    const weekId = 'budget.openai.platform.week';
    final releases = [Completer<void>(), Completer<void>()];
    try {
      final store =
          _MemoryWatchRingStore()
            ..value = const WatchRingPreferences(selectedIds: []);
      store.beforeWrite = (_) => releases[store.writes.length - 1].future;
      final sync = _FakeWatchSyncService();
      await tester.pumpWidget(
        WardPulseApp(
          repository: ValueDashboardRepository(_surfaceSelectionSnapshot()),
          watchRingPreferenceStore: store,
          watchSyncService: sync,
          applyAlertSettings: (current, _) => current,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Watchface'));
      await tester.pumpAndSettle();
      final today = find.widgetWithText(CheckboxListTile, 'Today');
      final week = find.widgetWithText(CheckboxListTile, 'Week');
      await tester.ensureVisible(today);
      await tester.tap(today);
      await tester.pumpAndSettle();
      await tester.ensureVisible(week);
      await tester.tap(week);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Widget'));
      await tester.pumpAndSettle();
      releases[0].completeError(StateError('Storage unavailable'));
      await tester.pumpAndSettle();
      expect(find.text('Could not update ring slots'), findsOneWidget);
      expect(store.value.selectedIds, isEmpty);
      expect(sync.syncedPreferences.last.selectedIds, isEmpty);
      expect(store.writes.last.selectedIds, [todayId, weekId]);
      await tester.tap(find.text('Watchface'));
      await tester.pumpAndSettle();
      expect(tester.widget<CheckboxListTile>(today).value, isTrue);
      expect(tester.widget<CheckboxListTile>(week).value, isTrue);
      expect(find.text('Saving…'), findsOneWidget);
      releases[1].complete();
      await tester.pumpAndSettle();
      expect(store.value.selectedIds, [todayId, weekId]);
      expect(sync.syncedPreferences.last.selectedIds, [todayId, weekId]);
      expect(find.text('Saving…'), findsNothing);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox());
      for (final release in releases) {
        if (!release.isCompleted) release.complete();
      }
      await tester.pumpAndSettle();
    }
  });

  testWidgets(
    'a latest widget failure rolls back and a later edit survives disposal',
    (tester) async {
      const todayId = 'budget.openai.platform.today';
      const monthId = 'budget.openai.platform.month';
      final releases = [Completer<void>(), Completer<void>()];
      try {
        final store =
            _MemoryPhoneWidgetStore()
              ..value = const PhoneWidgetPreferences(selectedIds: [todayId]);
        store.beforeWrite = (_) => releases[store.writes.length - 1].future;
        final sync = _FakePhoneWidgetSyncService();
        Widget app() => WardPulseApp(
          repository: ValueDashboardRepository(_surfaceSelectionSnapshot()),
          phoneWidgetPreferenceStore: store,
          phoneWidgetSyncService: sync,
          applyAlertSettings: (current, _) => current,
        );
        await tester.pumpWidget(app());
        await tester.pumpAndSettle();
        await tester.tap(find.text('Widget'));
        await tester.pumpAndSettle();
        final week = find.widgetWithText(CheckboxListTile, 'Week');
        await tester.ensureVisible(week);
        await tester.tap(week);
        await tester.pumpAndSettle();
        await tester.tap(find.text('Watchface'));
        await tester.pumpAndSettle();
        releases[0].completeError(StateError('Storage unavailable'));
        await tester.pumpAndSettle();
        expect(find.text('Could not update widget metrics'), findsOneWidget);
        expect(sync.syncedPreferences, hasLength(1));
        await tester.tap(find.text('Widget'));
        await tester.pumpAndSettle();
        expect(store.value.selectedIds, [todayId]);
        expect(tester.widget<CheckboxListTile>(week).value, isFalse);
        expect(
          tester
              .widget<CheckboxListTile>(
                find.widgetWithText(CheckboxListTile, 'Today'),
              )
              .value,
          isTrue,
        );
        expect(find.text('Saving…'), findsNothing);
        final month = find.widgetWithText(CheckboxListTile, 'Month');
        await tester.ensureVisible(month);
        await tester.pumpAndSettle();
        await tester.tap(month);
        await tester.pumpAndSettle();
        expect(store.writes.last.selectedIds, [todayId, monthId]);
        await tester.pumpWidget(const SizedBox());
        releases[1].complete();
        await tester.pumpAndSettle();
        expect(store.value.selectedIds, [todayId, monthId]);
        expect(sync.syncedPreferences, hasLength(1));
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(app());
        await tester.pumpAndSettle();
        await tester.tap(find.text('Widget'));
        await tester.pumpAndSettle();
        expect(tester.widget<CheckboxListTile>(month).value, isTrue);
        expect(sync.syncedPreferences.last.selectedIds, [todayId, monthId]);
      } finally {
        await tester.pumpWidget(const SizedBox());
        for (final release in releases) {
          if (!release.isCompleted) release.complete();
        }
        await tester.pumpAndSettle();
      }
    },
  );

  testWidgets('surface capacity uses pending choices before a picker rebuild', (
    tester,
  ) async {
    const todayId = 'budget.openai.platform.today';
    const ringIds = [codexPlanRingId, cursorOwnPoolId];
    const widgetIds = [
      'missing.a',
      'missing.b',
      'missing.c',
      'missing.d',
      'missing.e',
    ];
    final ringRelease = Completer<void>();
    final widgetRelease = Completer<void>();
    try {
      final rings =
          _MemoryWatchRingStore()
            ..value = const WatchRingPreferences(selectedIds: ringIds)
            ..beforeWrite = (_) => ringRelease.future;
      final widgets =
          _MemoryPhoneWidgetStore()
            ..value = const PhoneWidgetPreferences(selectedIds: widgetIds)
            ..beforeWrite = (_) => widgetRelease.future;
      await tester.pumpWidget(
        WardPulseApp(
          repository: ValueDashboardRepository(_surfaceSelectionSnapshot()),
          watchRingPreferenceStore: rings,
          phoneWidgetPreferenceStore: widgets,
          applyAlertSettings: (current, _) => current,
        ),
      );
      await tester.pumpAndSettle();
      final today = find.widgetWithText(CheckboxListTile, 'Today');
      final week = find.widgetWithText(CheckboxListTile, 'Week');
      await tester.tap(find.text('Watchface'));
      await tester.pumpAndSettle();
      final addRingToday = tester.widget<CheckboxListTile>(today).onChanged!;
      final addRingWeek = tester.widget<CheckboxListTile>(week).onChanged!;
      addRingToday(true);
      addRingWeek(true);
      addRingToday(true);
      await tester.pumpAndSettle();
      expect(rings.writes.single.selectedIds, [...ringIds, todayId]);
      expect(find.textContaining('3 of 3 slots used'), findsOneWidget);
      expect(tester.widget<CheckboxListTile>(week).onChanged, isNull);
      await tester.tap(find.text('Widget'));
      await tester.pumpAndSettle();
      final addWidgetToday = tester.widget<CheckboxListTile>(today).onChanged!;
      final addWidgetWeek = tester.widget<CheckboxListTile>(week).onChanged!;
      addWidgetToday(true);
      addWidgetWeek(true);
      addWidgetToday(true);
      await tester.pumpAndSettle();
      expect(widgets.writes.single.selectedIds, [...widgetIds, todayId]);
      expect(find.textContaining('6 of 6 slots used'), findsOneWidget);
      expect(tester.widget<CheckboxListTile>(week).onChanged, isNull);
      widgetRelease.complete();
      await tester.pumpAndSettle();
      expect(widgets.value.selectedIds, [...widgetIds, todayId]);
      expect(rings.value.selectedIds, ringIds);
      ringRelease.complete();
      await tester.pumpAndSettle();
      expect(rings.value.selectedIds, [...ringIds, todayId]);
      expect(tester.takeException(), isNull);
    } finally {
      await tester.pumpWidget(const SizedBox());
      for (final release in [ringRelease, widgetRelease]) {
        if (!release.isCompleted) release.complete();
      }
      await tester.pumpAndSettle();
    }
  });

  testWidgets(
    'refresh reads cannot replace accepted edits with old data or defaults',
    (tester) async {
      const todayId = 'budget.openai.platform.today';
      const weekId = 'budget.openai.platform.week';
      final ringRead = Completer<void>();
      final widgetRead = Completer<void>();
      final ringWrite = Completer<void>();
      final widgetWrite = Completer<void>();
      try {
        final rings =
            _MemoryWatchRingStore()
              ..value = const WatchRingPreferences(selectedIds: [todayId])
              ..beforeWrite = (_) => ringWrite.future;
        final widgets =
            _MemoryPhoneWidgetStore()
              ..value = const PhoneWidgetPreferences(selectedIds: [todayId])
              ..beforeWrite = (_) => widgetWrite.future;
        final watchSync = _FakeWatchSyncService();
        final widgetSync = _FakePhoneWidgetSyncService();
        await tester.pumpWidget(
          WardPulseApp(
            repository: ValueDashboardRepository(_surfaceSelectionSnapshot()),
            watchRingPreferenceStore: rings,
            phoneWidgetPreferenceStore: widgets,
            watchSyncService: watchSync,
            phoneWidgetSyncService: widgetSync,
            applyAlertSettings: (current, _) => current,
          ),
        );
        await tester.pumpAndSettle();
        rings.value = const WatchRingPreferences(selectedIds: []);
        rings.beforeRead = () => ringRead.future;
        widgets.beforeRead = () => widgetRead.future;
        await tester.tap(find.text('Watchface'));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('Refresh'));
        await tester.pumpAndSettle();
        expect(rings.reads, 2);
        final week = find.widgetWithText(CheckboxListTile, 'Week');
        await tester.ensureVisible(week);
        await tester.tap(week);
        await tester.pumpAndSettle();
        expect(rings.writes, isEmpty);
        ringRead.complete();
        await tester.pumpAndSettle();
        expect(rings.writes.single.selectedIds, [todayId, weekId]);
        expect(widgets.reads, 2);
        await tester.tap(find.text('Widget'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(week);
        await tester.tap(week);
        await tester.pumpAndSettle();
        expect(widgets.writes, isEmpty);
        widgetRead.completeError(StateError('Storage unavailable'));
        await tester.pumpAndSettle();
        expect(widgets.writes.single.selectedIds, [todayId, weekId]);
        expect(watchSync.syncedPreferences.last.selectedIds, [todayId]);
        expect(widgetSync.syncedPreferences.last.selectedIds, [todayId]);
        expect(tester.widget<CheckboxListTile>(week).value, isTrue);
        expect(find.text('Saving…'), findsOneWidget);
        await tester.tap(find.byTooltip('Refresh'));
        await tester.pumpAndSettle();
        expect(rings.reads, 2);
        expect(widgets.reads, 2);
        widgetWrite.complete();
        await tester.pumpAndSettle();
        expect(widgets.value.selectedIds, [todayId, weekId]);
        expect(widgetSync.syncedPreferences.last.selectedIds, [
          todayId,
          weekId,
        ]);
        expect(watchSync.syncedPreferences.last.selectedIds, [todayId]);
        await tester.tap(find.text('Watchface'));
        await tester.pumpAndSettle();
        expect(tester.widget<CheckboxListTile>(week).value, isTrue);
        expect(find.text('Saving…'), findsOneWidget);
        ringWrite.complete();
        await tester.pumpAndSettle();
        expect(rings.value.selectedIds, [todayId, weekId]);
        expect(watchSync.syncedPreferences.last.selectedIds, [todayId, weekId]);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox());
        for (final release in [ringRead, widgetRead, ringWrite, widgetWrite]) {
          if (!release.isCompleted) release.complete();
        }
        await tester.pumpAndSettle();
      }
    },
  );

  testWidgets(
    'a failed warm rules read keeps the cap and crossing through a budget edit',
    (tester) async {
      final repository = _PublicationRepository(_surfaceSelectionSnapshot());
      final rules = _MemoryAlertThresholdStore()..value = _savedExpenseRules;
      final rings =
          _MemoryWatchRingStore()
            ..value = const WatchRingPreferences(selectedIds: []);
      final widgets =
          _MemoryPhoneWidgetStore()
            ..value = const PhoneWidgetPreferences(selectedIds: []);
      final watch = _FakeWatchSyncService();
      final launcher = _FakePhoneWidgetSyncService();
      final markers = _MemoryAlertConditions();
      final notifier = _FakeAlertNotifier();
      await tester.pumpWidget(
        WardPulseApp(
          repository: repository,
          alertThresholdStore: rules,
          watchRingPreferenceStore: rings,
          phoneWidgetPreferenceStore: widgets,
          applyAlertSettings: _applyExpenseRules,
          watchSyncService: watch,
          phoneWidgetSyncService: launcher,
          alertConditionStore: markers,
          alertNotifier: notifier,
        ),
      );
      await tester.pumpAndSettle();
      expect(markers.values, {_expenseAlertKey: false});
      for (final tab in ['Watchface', 'Widget']) {
        await tester.tap(find.text(tab));
        await tester.pumpAndSettle();
        final today = find.widgetWithText(CheckboxListTile, 'Today');
        await tester.ensureVisible(today);
        await tester.tap(today);
        await tester.pumpAndSettle();
      }
      expect(rings.value.selectedIds, [_expenseRingId]);
      expect(widgets.value.selectedIds, [_expenseRingId]);

      rules.failRead = true;
      repository.snapshot = _surfaceSelectionSnapshot(spent: 850);
      await tester.tap(find.byTooltip('Refresh'));
      await tester.pumpAndSettle();
      expect(rules.reads, 2);
      expect(notifier.posts, [_expenseAlertKey]);
      expect(notifier.bodies, ['Reached your alert threshold: 20% left.']);
      expect(watch.payload['rings'], [
        containsPair('limit', {'minorUnits': 1000, 'currency': 'USD'}),
      ]);
      expect(launcher.payload.rows.single.cap?.minorUnits, 1000);
      await tester.tap(find.text('Dashboard'));
      await tester.pumpAndSettle();
      expect(find.text('Local cap: USD 10.00'), findsOneWidget);

      await _openPlatformBudgetAction(tester);
      final fields = find.descendant(
        of: find.byType(ConnectionBudgetDialog),
        matching: find.byType(TextField),
      );
      expect(tester.widget<TextField>(fields.first).controller!.text, '10.00');
      await tester.enterText(fields.first, '10.50');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(rules.writes, 1);
      expect(
        rules.value.toJson(),
        _savedExpenseRules
            .withConnection(
              ProviderConnections.openAiPlatform,
              _savedExpenseRules
                  .forConnection(ProviderConnections.openAiPlatform)
                  .copyWith(
                    budget: const ConnectionBudget(
                      today: 1050,
                      week: 2600,
                      month: 4000,
                    ),
                  ),
            )
            .toJson(),
      );
      expect(markers.values, {_expenseAlertKey: true});
      expect(notifier.posts, [_expenseAlertKey]);
      expect(watch.payload['rings'], [
        containsPair('limit', {'minorUnits': 1050, 'currency': 'USD'}),
      ]);
      expect(launcher.payload.rows.single.cap?.minorUnits, 1050);
      await tester.tap(find.text('Dashboard'));
      await tester.pumpAndSettle();
      expect(find.text('Local cap: USD 10.50'), findsOneWidget);
    },
  );

  testWidgets(
    'a skipped poll publishes a saved cap after edit ownership is rejected',
    (tester) async {
      final source = _surfaceSelectionSnapshot();
      final polls = <AutomaticPollContext>[];
      var rejectEditedCap = false;
      var rejectedValidations = 0;
      final repository = _CountingDashboardRepository(
        () {
          if (AutomaticPollContext.current case final poll?) {
            if (polls.isNotEmpty) {
              const connection = 'openai.platform';
              poll.skipped[connection] = AutomaticPollSkipped(
                connection,
                CredentialVersion({}),
                DateTime.utc(2026, 11, 6),
              );
            }
            polls.add(poll);
          }
          return source;
        },
        validateSnapshot: (snapshot) async {
          if (rejectEditedCap &&
              snapshot.accounts.first.today.limit?.minorUnits == 2000) {
            rejectedValidations++;
            return false;
          }
          return true;
        },
      );
      final scheduler = _ManualProviderSyncScheduler();
      addTearDown(scheduler.dispose);
      final rules = _MemoryAlertThresholdStore()..value = _savedExpenseRules;
      final watch = _FakeWatchSyncService();
      final launcher = _FakePhoneWidgetSyncService();
      await tester.pumpWidget(
        WardPulseApp(
          repository: repository,
          syncScheduler: scheduler,
          alertThresholdStore: rules,
          applyAlertSettings: _applyExpenseRules,
          watchRingPreferenceStore:
              _MemoryWatchRingStore()
                ..value = const WatchRingPreferences(
                  selectedIds: [_expenseRingId],
                ),
          phoneWidgetPreferenceStore:
              _MemoryPhoneWidgetStore()
                ..value = const PhoneWidgetPreferences(
                  selectedIds: [_expenseRingId],
                ),
          watchSyncService: watch,
          phoneWidgetSyncService: launcher,
          readExhaustedWindows: (_) => const [],
          readPlanRecoveries: (_, _) => const [],
        ),
      );
      await tester.pumpAndSettle();
      expect(polls.single.whollySkipped, isFalse);
      expect(find.text('Local cap: USD 10.00'), findsOneWidget);
      expect(watch.payload['rings'], [
        containsPair('limit', {'minorUnits': 1000, 'currency': 'USD'}),
      ]);
      expect(launcher.payload.rows.single.cap?.minorUnits, 1000);

      scheduler.tick();
      await tester.pumpAndSettle();
      expect(polls, hasLength(2));
      expect(polls.last.whollySkipped, isTrue);
      expect(watch.syncedSnapshots, hasLength(1));
      expect(launcher.syncedSnapshots, hasLength(1));

      await _openPlatformBudgetAction(tester);
      final fields = find.descendant(
        of: find.byType(ConnectionBudgetDialog),
        matching: find.byType(TextField),
      );
      await tester.enterText(fields.first, '20.00');
      rejectEditedCap = true;
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      // The save's own check rejects the cap; its guarded cache-only reload
      // is rejected too, so the stale cap no longer shows. The retained
      // replacement reads that follow are rejected within both surfaces'
      // three-attempt bounds, and no provider poll starts.
      expect(rejectedValidations, greaterThan(1));
      expect(rejectedValidations, lessThanOrEqualTo(1 + 1 + 2 * 3));
      expect(polls, hasLength(2));
      expect(rules.writes, 1);
      final saved = rules.value.forConnection(
        ProviderConnections.openAiPlatform,
      );
      expect(saved.budget.today, 2000);
      expect(watch.syncedSnapshots, hasLength(1));
      expect(launcher.syncedSnapshots, hasLength(1));
      await tester.tap(find.text('Dashboard'));
      await tester.pumpAndSettle();
      expect(find.text('Local cap: USD 10.00'), findsNothing);
      expect(find.text('Dashboard unavailable'), findsOneWidget);

      rejectEditedCap = false;
      scheduler.tick();
      await tester.pumpAndSettle();
      expect(polls, hasLength(3));
      expect(polls.last.whollySkipped, isTrue);
      expect(find.text('Local cap: USD 20.00'), findsOneWidget);
      expect(watch.syncedSnapshots, hasLength(2));
      expect(watch.payload['rings'], [
        containsPair('limit', {'minorUnits': 2000, 'currency': 'USD'}),
      ]);
      expect(launcher.syncedSnapshots, hasLength(2));
      expect(launcher.payload.rows.single.cap?.minorUnits, 2000);

      scheduler.tick();
      await tester.pumpAndSettle();
      expect(polls, hasLength(4));
      expect(polls.last.whollySkipped, isTrue);
      expect(watch.syncedSnapshots, hasLength(2));
      expect(launcher.syncedSnapshots, hasLength(2));
    },
  );

  testWidgets(
    'a skipped foreground poll republishes for a widget owed a frame',
    (tester) async {
      final source = _surfaceSelectionSnapshot();
      final polls = <AutomaticPollContext>[];
      final repository = _CountingDashboardRepository(() {
        if (AutomaticPollContext.current case final poll?) {
          if (polls.isNotEmpty) {
            const connection = 'openai.platform';
            poll.skipped[connection] = AutomaticPollSkipped(
              connection,
              CredentialVersion({}),
              DateTime.utc(2026, 11, 6),
            );
          }
          polls.add(poll);
        }
        return source;
      });
      // What each claim saw, and what the recheck after acceptance reports:
      // whether every installed widget holds a frame. Only the recheck
      // decides a skipped poll.
      var claimedFramed = false;
      var framed = true;
      // A widget is added, or its resize refused, while the load is accepted.
      var oweFrameOnAccept = false;
      var loads = 0;
      var tickets = 0;
      // The publication boundary in call order: claims, acceptances,
      // establishment queries, tickets, commits and launcher redraws.
      final trace = <String>[];
      final published = <Map<Object?, Object?>>[];
      const publicationChannel = MethodChannel(
        'app.wardpulse/widget_publication',
      );
      const launcherChannel = MethodChannel('home_widget');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      Future<Object?> handle(MethodCall call) async {
        trace.add(call.method);
        switch (call.method) {
          case 'beginLoad':
            return {
              'load': ++loads,
              'settingsRevision': 0,
              'observed': 0,
              'established': claimedFramed,
            };
          case 'accept':
            if (oweFrameOnAccept) framed = false;
            return true;
          case 'established':
            return framed;
          case 'issue':
            return ++tickets;
          case 'publish':
            published.add(call.arguments as Map<Object?, Object?>);
            return true;
          case 'updateWidget':
            return true;
        }
        throw MissingPluginException();
      }

      for (final channel in [publicationChannel, launcherChannel]) {
        messenger.setMockMethodCallHandler(channel, handle);
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      }
      final scheduler = _ManualProviderSyncScheduler();
      addTearDown(scheduler.dispose);
      // The Watch send completes in the test zone, so no tick stays in flight
      // behind it.
      final watch = _FakeWatchSyncService();
      // The production service, with its own queue, issues the tickets.
      final launcher = HomeWidgetPhoneWidgetSyncService(
        coordinator: PhoneWidgetSyncCoordinator(
          write: HomeWidgetPhoneWidgetSyncService.writeHomeWidgetPayload,
        ),
      );
      const preferences = PhoneWidgetPreferences(selectedIds: [_expenseRingId]);
      await tester.pumpWidget(
        WardPulseApp(
          repository: repository,
          syncScheduler: scheduler,
          applyAlertSettings: (snapshot, _) => snapshot,
          modeAuthority: MemoryDataModeAuthority(),
          phoneWidgetPreferenceStore:
              _MemoryPhoneWidgetStore()..value = preferences,
          watchSyncService: watch,
          phoneWidgetSyncService: launcher,
          readExhaustedWindows: (_) => const [],
          readPlanRecoveries: (_, _) => const [],
        ),
      );
      await tester.pumpAndSettle();
      expect(polls.single.whollySkipped, isFalse);
      expect(watch.syncedSnapshots, hasLength(1));
      expect(published, hasLength(1));
      expect(trace, isNot(contains('established')));

      // The claim saw a widget owed a frame, but it was framed before the
      // recheck: no ticket and no redraw.
      var since = trace.length;
      scheduler.tick();
      await tester.pumpAndSettle();
      expect(polls, hasLength(2));
      expect(polls.last.whollySkipped, isTrue);
      expect(trace.sublist(since), ['beginLoad', 'accept', 'established']);

      // The claim sees every widget framed; one is owed a frame before the
      // recheck.
      claimedFramed = true;
      oweFrameOnAccept = true;
      since = trace.length;
      scheduler.tick();
      await tester.pumpAndSettle();
      expect(polls, hasLength(3));
      expect(polls.last.whollySkipped, isTrue);
      expect(trace.sublist(since), [
        'beginLoad',
        'accept',
        'established',
        'issue',
        'publish',
        'updateWidget',
      ]);
      // The retained input commits under the ticket issued after the recheck.
      final rows = buildPhoneWidgetPayload(source, preferences).rows;
      expect(rows, hasLength(1));
      expect(published, hasLength(2));
      expect(published.last['ticket'], tickets);
      expect(published.last['row_count'], 1);
      expect(published.last['row_0_label'], rows.single.label);
      expect(watch.syncedSnapshots, hasLength(1));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a skipped poll publishes rules reread before a failed refresh', (
    tester,
  ) async {
    const connection = 'openai.platform';
    final source = _surfaceSelectionSnapshot();
    final polls = <AutomaticPollContext>[];
    var failRefresh = false;
    final repository = _CountingDashboardRepository(() {
      if (AutomaticPollContext.current case final poll?) {
        if (polls.isNotEmpty) {
          poll.skipped[connection] = AutomaticPollSkipped(
            connection,
            CredentialVersion({}),
            DateTime.utc(2026, 11, 6),
          );
        }
        polls.add(poll);
      } else if (failRefresh) {
        throw const DashboardLoadException();
      }
      return source;
    });
    final rules = _MemoryAlertThresholdStore()..value = _savedExpenseRules;
    final scheduler = _ManualProviderSyncScheduler();
    addTearDown(scheduler.dispose);
    final watch = _FakeWatchSyncService();
    final launcher = _FakePhoneWidgetSyncService();
    await tester.pumpWidget(
      WardPulseApp(
        repository: repository,
        syncScheduler: scheduler,
        alertThresholdStore: rules,
        applyAlertSettings: _applyExpenseRules,
        watchRingPreferenceStore:
            _MemoryWatchRingStore()
              ..value = const WatchRingPreferences(
                selectedIds: [_expenseRingId],
              ),
        phoneWidgetPreferenceStore:
            _MemoryPhoneWidgetStore()
              ..value = const PhoneWidgetPreferences(
                selectedIds: [_expenseRingId],
              ),
        watchSyncService: watch,
        phoneWidgetSyncService: launcher,
        readExhaustedWindows: (_) => const [],
        readPlanRecoveries: (_, _) => const [],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Local cap: USD 10.00'), findsOneWidget);
    expect(watch.syncedSnapshots, hasLength(1));
    expect(launcher.syncedSnapshots, hasLength(1));

    rules.value = _savedExpenseRules.withConnection(
      ProviderConnections.openAiPlatform,
      const ConnectionAlertThresholds(budget: ConnectionBudget(today: 2000)),
    );
    failRefresh = true;
    await tester.tap(find.byTooltip('Refresh'));
    await tester.pumpAndSettle();
    expect(rules.reads, 2);
    expect(find.byType(DashboardScreen), findsNothing);
    expect(watch.syncedSnapshots, hasLength(1));
    expect(launcher.syncedSnapshots, hasLength(1));

    scheduler.tick();
    await tester.pumpAndSettle();
    expect(polls, hasLength(2));
    expect(polls.last.whollySkipped, isTrue);
    expect(find.text('Local cap: USD 20.00'), findsOneWidget);
    expect(watch.payload['rings'], [
      containsPair('limit', {'minorUnits': 2000, 'currency': 'USD'}),
    ]);
    expect(launcher.payload.rows.single.cap?.minorUnits, 2000);
  });

  testWidgets(
    'cold rules failure holds edits and exports while usage and recoveries advance',
    (tester) async {
      final planAccount = ProviderSnapshot.fromJson({
        ..._alertTestSnapshot().primaryAccount!.toJson(),
        'today': const BudgetState.unknownPeriod('today').toJson(),
      });
      DashboardSnapshot observations(int spent) {
        final reporting = _applyExpenseRules(
          _surfaceSelectionSnapshot(spent: spent),
          _savedExpenseRules,
        );
        return reporting.withAccounts([...reporting.accounts, planAccount]);
      }

      final repository = _PublicationRepository(observations(100));
      final rules =
          _MemoryAlertThresholdStore()
            ..value = _savedExpenseRules
            ..failRead = true;
      final watchlist = _MemoryRecoveryWatchlistStore();
      final rings = _MemoryWatchRingStore();
      final watch = _FakeWatchSyncService();
      final launcher = _FakePhoneWidgetSyncService();
      final markers = _MemoryAlertConditions();
      final notifier = _FakeAlertNotifier();
      final scheduler = _ManualProviderSyncScheduler();
      addTearDown(scheduler.dispose);
      final window = (
        accountId: planAccount.accountId,
        allowanceId: planAccount.allowances.single.id,
        historyOwner: null,
      );
      var exhausted = true;
      await tester.pumpWidget(
        WardPulseApp(
          repository: repository,
          alertThresholdStore: rules,
          watchRingPreferenceStore: rings,
          applyAlertSettings: _applyExpenseRules,
          watchSyncService: watch,
          phoneWidgetSyncService: launcher,
          recoveryWatchlistStore: watchlist,
          readExhaustedWindows: (_) => exhausted ? [window] : [],
          readPlanRecoveries: (_, _) => const [],
          alertConditionStore: markers,
          alertNotifier: notifier,
          syncScheduler: scheduler,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('USD 1.00'), findsWidgets);
      expect(find.text('Local cap: Unavailable'), findsWidgets);
      expect(watchlist.keys, [window]);

      exhausted = false;
      repository.snapshot = observations(850);
      await tester.tap(find.byTooltip('Refresh'));
      await tester.pumpAndSettle();
      expect(find.text('USD 8.50'), findsWidgets);
      expect(watchlist.reads, 2);
      expect(watchlist.keys, isEmpty);
      await tester.scrollUntilVisible(
        find.text('Alerts unavailable'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('Alerts unavailable'), findsOneWidget);

      await _openPlatformBudgetAction(tester);
      expect(find.byType(ConnectionBudgetDialog), findsNothing);
      expect(find.text('Could not update alert thresholds'), findsOneWidget);
      var edited = false;
      await expectLater(
        tester
            .widget<ProvidersScreen>(find.byType(ProvidersScreen))
            .onAlertThresholdsChanged((current) {
              edited = true;
              return current;
            }),
        throwsStateError,
      );
      expect(edited, isFalse);
      expect(rules.writes, 0);
      expect(rules.value, same(_savedExpenseRules));
      ScaffoldMessenger.of(
        tester.element(find.byType(ProvidersScreen)),
      ).removeCurrentSnackBar();

      await tester.tap(find.text('Watchface'));
      await tester.pumpAndSettle();
      final plan = find.widgetWithText(CheckboxListTile, 'Window A');
      await tester.ensureVisible(plan);
      await tester.tap(plan);
      await tester.pumpAndSettle();
      expect(find.text('Could not update ring slots'), findsOneWidget);
      expect(rings.writes, isEmpty);
      expect(rings.value.selectedIds, isNull);
      final today = find.widgetWithText(CheckboxListTile, 'Today');
      expect(tester.widget<CheckboxListTile>(today).onChanged, isNull);
      expect(find.text('Local cap unavailable.'), findsWidgets);
      ScaffoldMessenger.of(
        tester.element(find.byType(WatchfaceScreen)),
      ).removeCurrentSnackBar();

      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();
      final sync = find.widgetWithText(FilledButton, 'Sync');
      await tester.scrollUntilVisible(
        sync,
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(sync.hitTestable(), findsOneWidget);
      await tester.tap(sync);
      await tester.pumpAndSettle();
      expect(find.text('Watch sync unavailable'), findsOneWidget);
      for (final title in ['Watch summary', 'Widget summary']) {
        expect(
          find.descendant(
            of: find.widgetWithText(ListTile, title),
            matching: find.text('Unavailable'),
          ),
          findsOneWidget,
        );
      }
      expect(markers.values, isEmpty);
      expect(markers.reads, isEmpty);
      expect(notifier.posts, isEmpty);
      expect(watch.syncedSnapshots, isEmpty);
      expect(launcher.syncedSnapshots, isEmpty);

      rules.failRead = false;
      scheduler.tick();
      await tester.pumpAndSettle();
      expect(rules.reads, 3);
      expect(
        watch.payload['rings'],
        contains(containsPair('id', _expenseRingId)),
      );
      expect(launcher.payload.rows, isNotEmpty);
      expect(rings.value.selectedIds, isNull);
      await tester.tap(find.text('Watchface'));
      await tester.pumpAndSettle();
      expect(tester.widget<CheckboxListTile>(today).value, isTrue);
    },
  );

  testWidgets('Watchface rejects stale picker edits for legacy budgets', (
    tester,
  ) async {
    // A legacy OpenAI account without a connection key speaks for its source.
    const connection = 'openai.platform';
    final rings =
        _MemoryWatchRingStore()
          ..value = const WatchRingPreferences(selectedIds: []);
    await tester.pumpWidget(
      WardPulseApp(
        repository: ValueDashboardRepository(
          _surfaceSelectionSnapshot(connection: null),
        ),
        watchRingPreferenceStore: rings,
        watchSyncService: _FakeWatchSyncService(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Watchface'));
    await tester.pumpAndSettle();
    final today = find.widgetWithText(CheckboxListTile, 'Today');
    final staleToggle = tester.widget<CheckboxListTile>(today).onChanged!;

    await tester.tap(find.byTooltip('Refresh'));
    await tester.pumpAndSettle();
    staleToggle(true);
    await tester.pumpAndSettle();
    expect(rings.writes, isEmpty);
    expect(find.text('Could not update ring slots'), findsOneWidget);

    tester.widget<CheckboxListTile>(today).onChanged!(true);
    await tester.pumpAndSettle();
    expect(rings.writes.single.selectedIds, ['budget.$connection.today']);
  });

  testWidgets(
    'failed warm selection reads retain explicitly empty exports and picker bases',
    (tester) async {
      final snapshot = _surfaceSelectionSnapshot(purchased: true);
      final rings =
          _MemoryWatchRingStore()
            ..value = const WatchRingPreferences(selectedIds: []);
      final widgets =
          _MemoryPhoneWidgetStore()
            ..value = const PhoneWidgetPreferences(selectedIds: []);
      final watch = _FakeWatchSyncService();
      final launcher = _FakePhoneWidgetSyncService();
      final defaults =
          jsonDecode(
                WatchDashboardSummaryPayload.fromSnapshot(
                  snapshot,
                  const WatchRingPreferences(),
                ).encode(),
              )
              as Map<String, dynamic>;
      expect(defaults['rings'], isNotEmpty);
      expect(defaults['creditsGlance'], isNotNull);
      expect(
        buildPhoneWidgetPayload(snapshot, const PhoneWidgetPreferences()).rows,
        isNotEmpty,
      );
      await tester.pumpWidget(
        WardPulseApp(
          repository: ValueDashboardRepository(snapshot),
          watchRingPreferenceStore: rings,
          phoneWidgetPreferenceStore: widgets,
          watchSyncService: watch,
          phoneWidgetSyncService: launcher,
        ),
      );
      await tester.pumpAndSettle();
      rings.beforeRead = _unavailablePreference;
      widgets.beforeRead = _unavailablePreference;
      await tester.tap(find.byTooltip('Refresh'));
      await tester.pumpAndSettle();
      expect(rings.reads, 2);
      expect(widgets.reads, 2);
      expect(watch.syncedSnapshots, hasLength(2));
      expect(launcher.syncedSnapshots, hasLength(2));
      expect(watch.payload['rings'], isEmpty);
      expect(watch.payload['creditsGlance'], isNull);
      expect(launcher.payload.rows, isEmpty);
      for (final tab in ['Watchface', 'Widget']) {
        await tester.tap(find.text(tab));
        await tester.pumpAndSettle();
        final today = find.widgetWithText(CheckboxListTile, 'Today');
        expect(
          tester
              .widgetList<CheckboxListTile>(find.byType(CheckboxListTile))
              .map((tile) => tile.value),
          everyElement(isFalse),
        );
        await tester.ensureVisible(today);
        await tester.tap(today);
        await tester.pumpAndSettle();
      }
      expect(rings.writes.single.selectedIds, [_expenseRingId]);
      expect(widgets.writes.single.selectedIds, [_expenseRingId]);
    },
  );

  for (final watchFails in [true, false]) {
    testWidgets(
      '${watchFails ? 'watch' : 'widget'} selection recovery and removal survive failed loads and skipped polls',
      (tester) async {
        const month = 'budget.openai.platform.month';
        const connection = 'openai.platform';
        final snapshot = _surfaceSelectionSnapshot();
        final polls = <AutomaticPollContext>[];
        // The manual refresh fails; a later cache-only read finds no rows
        // under the confirmed credential, at the cache's empty order.
        const manualFailure = DashboardLoadException(
          details: 'Manual refresh failed.',
        );
        const cacheOrder = 'null:none';
        const cacheMiss = DashboardLoadException(
          connectionVersions: {
            connection: {'generation': 'platform-1', 'epoch': '1'},
          },
          snapshotOrdering: {
            connection: SnapshotOrdering(emptyCacheOrder: cacheOrder),
          },
        );
        final reads = <String>[];
        // Widget publications made before each validation of the cache miss.
        final cacheMissValidations = <int>[];
        final launcher = _FakePhoneWidgetSyncService();
        final repository = _CountingDashboardRepository(
          () {
            final poll = AutomaticPollContext.current;
            if (poll == null) {
              if (DataModeOperation.current?.cacheOnly == true) {
                reads.add('cache-only');
                throw cacheMiss;
              }
              reads.add('manual');
              throw manualFailure;
            }
            polls.add(poll);
            if (polls.length == 2) throw const DashboardLoadException();
            if (polls.length >= 3) {
              poll.skipped[connection] = AutomaticPollSkipped(
                connection,
                CredentialVersion({}),
                DateTime.utc(2026, 11, 6),
              );
            }
            return snapshot;
          },
          validateFailure: (failure) async {
            if (!identical(failure, cacheMiss)) return true;
            cacheMissValidations.add(launcher.syncedSnapshots.length);
            // The absence holds only while the cache stays at that empty
            // order; a row cached under the same credential moves it.
            return failure.snapshotOrdering[connection]?.emptyCacheOrder ==
                cacheOrder;
          },
        );
        final rings = _MemoryWatchRingStore();
        final widgets = _MemoryPhoneWidgetStore();
        if (watchFails) {
          rings.value = const WatchRingPreferences(selectedIds: [month]);
          rings.beforeRead = _unavailablePreference;
        } else {
          widgets.value = const PhoneWidgetPreferences(selectedIds: [month]);
          widgets.beforeRead = _unavailablePreference;
        }
        final watch = _FakeWatchSyncService();
        final scheduler = _ManualProviderSyncScheduler();
        addTearDown(scheduler.dispose);
        await tester.pumpWidget(
          WardPulseApp(
            repository: repository,
            watchRingPreferenceStore: rings,
            phoneWidgetPreferenceStore: widgets,
            watchSyncService: watch,
            phoneWidgetSyncService: launcher,
            syncScheduler: scheduler,
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text(watchFails ? 'Watchface' : 'Widget'));
        await tester.pumpAndSettle();
        expect(watch.syncedSnapshots, hasLength(watchFails ? 0 : 1));
        expect(launcher.syncedSnapshots, hasLength(watchFails ? 1 : 0));
        expect(
          find.text(
            watchFails
                ? 'Ring preferences unavailable'
                : 'Widget preferences unavailable',
          ),
          findsOneWidget,
        );
        expect(find.byType(CheckboxListTile), findsNothing);
        if (watchFails) {
          expect(launcher.syncedPreferences.single.usesDefaults, isTrue);
          expect(launcher.payload.rows, hasLength(3));
        } else {
          expect(watch.syncedPreferences.single.usesDefaults, isTrue);
          expect(watch.payload['rings'], hasLength(3));
        }

        rings.beforeRead = null;
        widgets.beforeRead = null;
        scheduler.tick();
        await tester.pumpAndSettle();
        expect(rings.reads, watchFails ? 2 : 1);
        expect(widgets.reads, watchFails ? 1 : 2);
        expect(polls, hasLength(2));
        expect(watch.syncedSnapshots, hasLength(watchFails ? 0 : 1));
        expect(launcher.syncedSnapshots, hasLength(watchFails ? 1 : 0));

        scheduler.tick();
        await tester.pumpAndSettle();
        expect(polls, hasLength(3));
        expect(polls.last.whollySkipped, isTrue);
        expect(rings.reads, watchFails ? 2 : 1);
        expect(widgets.reads, watchFails ? 1 : 2);
        final monthChoice = find.widgetWithText(CheckboxListTile, 'Month');
        expect(tester.widget<CheckboxListTile>(monthChoice).value, isTrue);
        if (watchFails) {
          expect(watch.syncedPreferences.single.selectedIds, [month]);
          expect(watch.payload['rings'], [containsPair('id', month)]);
        } else {
          expect(launcher.syncedPreferences.single.selectedIds, [month]);
          expect(launcher.payload.rows.single.poolLabel, 'Month');
        }

        scheduler.tick();
        await tester.pumpAndSettle();
        expect(polls, hasLength(4));
        expect(watch.syncedSnapshots, hasLength(1));
        expect(launcher.syncedSnapshots, hasLength(1));
        expect(reads, isEmpty);

        // A confirmed choice remains removable after a failed manual load.
        await tester.tap(find.byTooltip('Refresh'));
        await tester.pumpAndSettle();
        expect(reads, ['manual']);
        final savedChoice = find.byWidgetPredicate(
          (widget) => widget is CheckboxListTile && widget.value == true,
        );
        expect(savedChoice, findsOneWidget);
        await tester.ensureVisible(savedChoice);
        await tester.tap(savedChoice);
        await tester.pumpAndSettle();
        expect(polls, hasLength(4));
        if (watchFails) {
          expect(rings.writes.single.selectedIds, isEmpty);
          // The ring save retires the watch item natively. Without a
          // Dashboard acceptance, the retained reply reads the cache and
          // publishes the empty choice from its confirmed absence, validated
          // before its acceptance and again at dispatch.
          expect(reads, ['manual', 'cache-only']);
          expect(cacheMissValidations, [1, 1]);
          expect(watch.syncedSnapshots, hasLength(2));
          expect(watch.syncedSnapshots.last.accounts, isEmpty);
          expect(watch.syncedPreferences.last.selectedIds, isEmpty);
          expect(watch.payload['rings'], isEmpty);
          expect(launcher.syncedSnapshots, hasLength(1));
        } else {
          expect(watch.syncedSnapshots, hasLength(1));
          expect(widgets.writes.single.selectedIds, isEmpty);
          // Without a Dashboard acceptance, the widget-only retry reads the
          // cache and publishes the empty choice from its confirmed absence,
          // validated before its acceptance and again at dispatch.
          expect(reads, ['manual', 'cache-only']);
          expect(cacheMissValidations, [1, 1]);
          expect(launcher.syncedSnapshots, hasLength(2));
          expect(launcher.syncedSnapshots.last.accounts, isEmpty);
          expect(
            launcher.syncedSnapshots.last.connectionVersions,
            cacheMiss.connectionVersions,
          );
          final ordering = launcher.syncedSnapshots.last.snapshotOrdering;
          expect(ordering[connection]?.emptyCacheOrder, cacheOrder);
          expect(launcher.syncedPreferences.last.selectedIds, isEmpty);
          expect(launcher.payload.rows, isEmpty);
        }

        // Each surface already holds its empty choice, so the skipped poll
        // publishes neither again.
        scheduler.tick();
        await tester.pumpAndSettle();
        expect(polls, hasLength(5));
        expect(polls.last.whollySkipped, isTrue);
        expect(watch.syncedSnapshots, hasLength(watchFails ? 2 : 1));
        expect(launcher.syncedSnapshots, hasLength(watchFails ? 1 : 2));
        expect(reads, ['manual', 'cache-only']);
        if (watchFails) {
          expect(watch.payload['rings'], isEmpty);
        } else {
          expect(launcher.payload.rows, isEmpty);
        }
      },
    );
  }

  for (final rulesChangedByRead in [true, false]) {
    testWidgets(
      'a queued widget request retires on a changed rules ${rulesChangedByRead ? 'read' : 'write'}',
      (tester) async {
        final source = _surfaceSelectionSnapshot();
        final repository = _PublicationRepository(source);
        final rules = _MemoryAlertThresholdStore()..value = _savedExpenseRules;
        final newer = _savedExpenseRules.withConnection(
          ProviderConnections.openAiPlatform,
          const ConnectionAlertThresholds(
            budget: ConnectionBudget(today: 2000),
          ),
        );
        final firstWrite = Completer<void>();
        final replacementLoad = Completer<DashboardSnapshot>();
        final written = <PhoneWidgetPayload>[];
        final launcher = _QueuedPhoneWidgetSyncService(
          PhoneWidgetSyncCoordinator(
            write: (payload, {required isCurrent}) async {
              written.add(payload);
              if (written.length == 1) await firstWrite.future;
              return true;
            },
          ),
        );
        Future<void>? save;
        try {
          await tester.pumpWidget(
            WardPulseApp(
              repository: repository,
              alertThresholdStore: rules,
              phoneWidgetPreferenceStore:
                  _MemoryPhoneWidgetStore()
                    ..value = const PhoneWidgetPreferences(
                      selectedIds: [_expenseRingId],
                    ),
              applyAlertSettings: _applyExpenseRules,
              watchSyncService: _FakeWatchSyncService(),
              phoneWidgetSyncService: launcher,
            ),
          );
          await tester.pumpAndSettle();
          expect(written.single.rows.single.cap?.minorUnits, 1000);
          expect(firstWrite.isCompleted, isFalse);
          await tester.tap(find.byTooltip('Refresh'));
          await tester.pumpAndSettle();
          expect(launcher.requests, hasLength(2));
          expect(written, hasLength(1));
          var queuedSettled = false;
          unawaited(
            launcher.requests[1].then<void>((_) {
              queuedSettled = true;
            }),
          );
          expect(queuedSettled, isFalse);

          if (rulesChangedByRead) {
            rules.value = newer;
            repository.response = replacementLoad.future;
            await tester.tap(find.byTooltip('Refresh'));
            await tester.pump();
            expect(repository.loads, 3);
            expect(rules.reads, 3);
          } else {
            await tester.tap(find.text('Providers'));
            await tester.pumpAndSettle();
            repository.delayNextValidation = true;
            save = tester
                .widget<ProvidersScreen>(find.byType(ProvidersScreen))
                .onAlertThresholdsChanged((_) => newer);
            await tester.pump();
            expect(repository.validationStarted, isTrue);
            expect(repository.validation.isCompleted, isFalse);
            expect(rules.writes, 1);
            expect(rules.value, same(newer));
          }
          expect(launcher.requests, hasLength(2));
          firstWrite.complete();
          await tester.pump();
          expect(queuedSettled, isTrue);
          expect(written, hasLength(1));
          expect(launcher.requests, hasLength(2));

          if (rulesChangedByRead) {
            replacementLoad.complete(source);
          } else {
            repository.validation.complete(true);
          }
          await tester.pumpAndSettle();
          await save;
          expect(launcher.requests, hasLength(3));
          expect(
            written.map((payload) => payload.rows.single.cap?.minorUnits),
            [1000, 2000],
          );
        } finally {
          await tester.pumpWidget(const SizedBox());
          if (!firstWrite.isCompleted) firstWrite.complete();
          if (!replacementLoad.isCompleted) replacementLoad.complete(source);
          if (!repository.validation.isCompleted)
            repository.validation.complete(true);
          await tester.pumpAndSettle();
          await save;
          await Future.wait(launcher.requests);
        }
      },
    );
  }

  testWidgets('a skipped poll carries forward pending surface updates', (
    tester,
  ) async {
    final first = _surfaceSelectionSnapshot();
    final newer = _surfaceSelectionSnapshot(spent: 350);
    final polls = <AutomaticPollContext>[];
    var source = first;
    final repository = _CountingDashboardRepository(() {
      if (AutomaticPollContext.current case final poll?) {
        polls.add(poll);
        if (polls.length > 1) {
          const connection = 'openai.platform';
          poll.skipped[connection] = AutomaticPollSkipped(
            connection,
            CredentialVersion({}),
            DateTime.utc(2026, 11, 6),
          );
        }
      }
      return source;
    });
    final scheduler = _ManualProviderSyncScheduler();
    addTearDown(scheduler.dispose);
    final firstWrite = Completer<void>();
    var sendEntered = false;
    final releaseSend = Completer<void>();
    final watch = _FakeWatchSyncService();
    final spent = <int?>[];
    final launcher = _QueuedPhoneWidgetSyncService(
      PhoneWidgetSyncCoordinator(
        write: (payload, {required isCurrent}) async {
          spent.add(payload.rows.single.spent?.minorUnits);
          if (spent.length == 1) await firstWrite.future;
          return true;
        },
      ),
    );
    try {
      await tester.pumpWidget(
        WardPulseApp(
          repository: repository,
          syncScheduler: scheduler,
          watchSyncService: watch,
          phoneWidgetPreferenceStore:
              _MemoryPhoneWidgetStore()
                ..value = const PhoneWidgetPreferences(
                  selectedIds: [_expenseRingId],
                ),
          phoneWidgetSyncService: launcher,
          readExhaustedWindows: (_) => const [],
          readPlanRecoveries: (_, _) => const [],
        ),
      );
      await tester.pumpAndSettle();
      expect(spent, [100]);
      expect(watch.syncedSnapshots, [same(first)]);

      source = newer;
      // Hold the refresh's Wear send at readiness, before its ownership check.
      watch.beforeSync = () async {
        watch.beforeSync = null;
        sendEntered = true;
        await releaseSend.future;
      };
      await tester.tap(find.byTooltip('Refresh'));
      await tester.pumpAndSettle();
      expect(sendEntered, isTrue);
      expect(launcher.requests, hasLength(2));
      expect(spent, [100]);
      expect(watch.syncedSnapshots, [same(first)]);

      scheduler.tick();
      await tester.pumpAndSettle();
      expect(polls, hasLength(2));
      expect(polls.last.whollySkipped, isTrue);
      expect(launcher.requests, hasLength(3));
      expect(spent, [100]);
      expect(watch.syncedSnapshots, [same(first), same(newer)]);
      expect(watch.dropped, isEmpty);

      releaseSend.complete();
      firstWrite.complete();
      await tester.pumpAndSettle();
      // The superseded send cannot publish the reading a second time.
      expect(watch.dropped, [same(newer)]);
      expect(watch.syncedSnapshots, [same(first), same(newer)]);
      expect(spent, [100, 350]);
      final displayed =
          tester.widget<DashboardScreen>(find.byType(DashboardScreen)).snapshot;
      expect(displayed.accounts.single.today.spent?.minorUnits, 350);

      scheduler.tick();
      await tester.pumpAndSettle();
      expect(polls, hasLength(3));
      expect(launcher.requests, hasLength(3));
      expect(spent, [100, 350]);
      expect(watch.syncedSnapshots, [same(first), same(newer)]);
    } finally {
      await tester.pumpWidget(const SizedBox());
      if (!releaseSend.isCompleted) releaseSend.complete();
      if (!firstWrite.isCompleted) firstWrite.complete();
      await tester.pumpAndSettle();
      await Future.wait(launcher.requests);
    }
  });

  testWidgets('a coalesced widget request leaves its replacement pending', (
    tester,
  ) async {
    final source = _surfaceSelectionSnapshot();
    final watch = _HoldingWatchSyncService();
    final firstGuard = Completer<bool>();
    final rowCounts = <int>[];
    final launcher = _QueuedPhoneWidgetSyncService(
      PhoneWidgetSyncCoordinator(
        write: (payload, {required isCurrent}) async {
          rowCounts.add(payload.rows.length);
          return true;
        },
      ),
    );
    final polls = <AutomaticPollContext>[];
    var firstGuardEntered = false;
    var replacementRejected = false;
    final repository = _CountingDashboardRepository(
      () {
        final poll = AutomaticPollContext.current!;
        polls.add(poll);
        if (polls.length == 3) {
          const connection = 'openai.platform';
          poll.skipped[connection] = AutomaticPollSkipped(
            connection,
            CredentialVersion({}),
            DateTime.utc(2026, 11, 6),
          );
        }
        return source;
      },
      validateSnapshot: (_) async {
        if (launcher.requests.length == 2 && !firstGuardEntered) {
          firstGuardEntered = true;
          return firstGuard.future;
        }
        if (launcher.requests.length == 3 && !replacementRejected) {
          replacementRejected = true;
          return false;
        }
        return true;
      },
    );
    final scheduler = _ManualProviderSyncScheduler();
    addTearDown(scheduler.dispose);
    try {
      await tester.pumpWidget(
        WardPulseApp(
          repository: repository,
          syncScheduler: scheduler,
          watchSyncService: watch,
          phoneWidgetPreferenceStore:
              _MemoryPhoneWidgetStore()
                ..value = const PhoneWidgetPreferences(
                  selectedIds: [_expenseRingId],
                ),
          phoneWidgetSyncService: launcher,
          readExhaustedWindows: (_) => const [],
          readPlanRecoveries: (_, _) => const [],
        ),
      );
      await tester.pumpAndSettle();
      expect(rowCounts, [1]);

      watch.hold = true;
      scheduler.tick();
      await tester.pumpAndSettle();
      expect(watch.entered.isCompleted, isTrue);
      expect(polls, hasLength(2));

      await tester.tap(find.text('Widget'));
      await tester.pumpAndSettle();
      final today = find.widgetWithText(CheckboxListTile, 'Today');
      await tester.ensureVisible(today);
      await tester.tap(today);
      await tester.pumpAndSettle();
      expect(launcher.requests, hasLength(2));
      expect(firstGuardEntered, isTrue);

      // The scheduled send queues the same selection behind the picker send.
      watch.hold = false;
      watch.release.complete();
      await tester.pumpAndSettle();
      expect(launcher.requests, hasLength(3));
      expect(rowCounts, [1]);

      firstGuard.complete(true);
      await tester.pumpAndSettle();
      expect(replacementRejected, isTrue);
      expect(rowCounts, [1]);

      scheduler.tick();
      await tester.pumpAndSettle();
      expect(polls, hasLength(3));
      expect(polls.last.whollySkipped, isTrue);
      expect(launcher.requests, hasLength(4));
      expect(rowCounts, [1, 0]);
    } finally {
      await tester.pumpWidget(const SizedBox());
      if (!watch.release.isCompleted) watch.release.complete();
      if (!firstGuard.isCompleted) firstGuard.complete(true);
      await tester.pumpAndSettle();
      await Future.wait(launcher.requests);
    }
  });

  testWidgets('a rule save preserves in-flight tracking for its observation', (
    tester,
  ) async {
    final account = _alertTestSnapshot(usedPercent: 100).accounts.first;
    final source = DashboardSnapshot.empty().withAccounts([account]);
    final window = (
      accountId: account.accountId,
      allowanceId: account.allowances.single.id,
      historyOwner: account.historyOwner,
    );
    final read = Completer<void>();
    final watchlist =
        _MemoryRecoveryWatchlistStore()..beforeRead = () => read.future;
    final wake = _RecordingRecoveryWake();
    final rules = _MemoryAlertThresholdStore();
    final repository = _PublicationRepository(source);
    final watch = _FakeWatchSyncService();
    try {
      await tester.pumpWidget(
        WardPulseApp(
          repository: repository,
          alertThresholdStore: rules,
          recoveryWatchlistStore: watchlist,
          recoveryWake: wake,
          readExhaustedWindows: (_) => [window],
          readPlanRecoveries: (_, _) => const [],
          watchSyncService: watch,
          applyAlertSettings:
              (snapshot, _) => snapshot.withAccounts(snapshot.accounts),
        ),
      );
      await tester.pumpAndSettle();
      expect(watchlist.reads, 1);
      expect(watchlist.keys, isEmpty);
      final initial = watch.syncedSnapshots.single;

      await tester.tap(find.text('Providers'));
      await tester.pumpAndSettle();
      await tester
          .widget<ProvidersScreen>(find.byType(ProvidersScreen))
          .onAlertThresholdsChanged((_) => _savedExpenseRules);
      await tester.pumpAndSettle();
      expect(rules.writes, 1);
      expect(repository.loads, 1);
      expect(watch.syncedSnapshots, hasLength(2));
      expect(watch.syncedSnapshots.last, isNot(same(initial)));
      expect(watchlist.keys, isEmpty);

      read.complete();
      await tester.pumpAndSettle();
      expect(watchlist.reads, 1);
      expect(watchlist.keys, [window]);
      expect(wake.cancelled, 1);
    } finally {
      await tester.pumpWidget(const SizedBox());
      if (!read.isCompleted) read.complete();
      await tester.pumpAndSettle();
    }
  });

  testWidgets(
    'a skipped poll retires alert work for the same snapshot object',
    (tester) async {
      final source = _applyExpenseRules(
        _surfaceSelectionSnapshot(spent: 850),
        _savedExpenseRules,
      );
      final rules = _MemoryAlertThresholdStore()..value = _savedExpenseRules;
      final scheduler = _ManualProviderSyncScheduler();
      addTearDown(scheduler.dispose);
      final markers = _MemoryAlertConditions();
      final markerRead = Completer<void>();
      markers.beforeRead = (_) => markerRead.future;
      final notifier = _FakeAlertNotifier();
      final recoveries = _MemoryRecoveryWatchlistStore();
      final watch = _FakeWatchSyncService();
      final applied = <DashboardSnapshot>[];
      final polls = <AutomaticPollContext>[];
      final repository = _CountingDashboardRepository(() {
        final poll = AutomaticPollContext.current!;
        polls.add(poll);
        if (polls.length == 2) {
          final connection = _expenseAlertKey.connection;
          poll.skipped[connection] = AutomaticPollSkipped(
            connection,
            CredentialVersion({}),
            DateTime.utc(2026, 11, 6),
          );
        }
        return source;
      });
      try {
        await tester.pumpWidget(
          WardPulseApp(
            repository: repository,
            alertThresholdStore: rules,
            alertConditionStore: markers,
            alertNotifier: notifier,
            watchSyncService: watch,
            recoveryWatchlistStore: recoveries,
            readExhaustedWindows: (_) => const [],
            readPlanRecoveries: (_, _) => const [],
            syncScheduler: scheduler,
            applyAlertSettings: (snapshot, _) {
              applied.add(snapshot);
              return snapshot;
            },
          ),
        );
        await tester.pumpAndSettle();
        expect(markers.reads, [_expenseAlertKey]);
        expect(recoveries.reads, 1);
        expect(markers.values, isEmpty);
        scheduler.tick();
        await tester.pumpAndSettle();
        expect(applied, [same(source), same(source)]);
        expect(polls.last.whollySkipped, isTrue);
        expect(polls.last.observes(_expenseAlertKey.connection), isFalse);
        expect(recoveries.reads, 2);
        expect(rules.reads, 1);
        expect(watch.syncedSnapshots, [same(source)]);
        markerRead.complete();
        await tester.pumpAndSettle();
        expect(markers.reads, [_expenseAlertKey]);
        expect(markers.values, isEmpty);
        expect(notifier.posts, isEmpty);
      } finally {
        await tester.pumpWidget(const SizedBox());
        if (!markerRead.isCompleted) markerRead.complete();
        await tester.pumpAndSettle();
      }
    },
  );

  testWidgets('a reload keeps the dashboard on screen', (tester) async {
    final snapshot = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );

    await tester.pumpWidget(
      WardPulseApp(repository: ValueDashboardRepository(snapshot)),
    );
    await tester.pumpAndSettle();
    expect(find.text('Usage dashboard'), findsOneWidget);

    // The refresh used to blank the tab and draw it again, which read as a
    // flicker over the numbers the reader was looking at.
    await tester.tap(find.byTooltip('Refresh'));
    await tester.pump();
    expect(find.text('Usage dashboard'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsNothing);

    await tester.pumpAndSettle();
    expect(find.text('Usage dashboard'), findsOneWidget);
  });

  testWidgets(
    'missing saved choices remain visible and removable after a failed load',
    (tester) async {
      final store =
          _MemoryWatchRingStore()
            ..value = const WatchRingPreferences(
              selectedIds: [
                'allowance.codex.plan',
                'budget.anthropic.platform.today',
                'budget.anthropic.platform.week',
              ],
            );

      await tester.pumpWidget(
        WardPulseApp(
          repository: const _FailingDashboardRepository(
            DashboardSyncIssue.providerUnavailable,
          ),
          watchRingPreferenceStore: store,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Watchface'));
      await tester.pumpAndSettle();

      expect(find.text('No metrics yet'), findsOneWidget);
      // Undeclared Anthropic Today stays saved without a row or a slot.
      expect(find.textContaining('platform.today'), findsNothing);
      expect(find.textContaining('2 of 3 slots used'), findsOneWidget);
      final saved = find.widgetWithText(CheckboxListTile, 'Codex plan');
      expect(tester.widget<CheckboxListTile>(saved).value, isTrue);
      expect(tester.widget<CheckboxListTile>(saved).onChanged, isNotNull);
      await tester.ensureVisible(saved);
      await tester.tap(saved);
      await tester.pumpAndSettle();
      expect(store.value.selectedIds, [
        'budget.anthropic.platform.today',
        'budget.anthropic.platform.week',
      ]);
      expect(find.textContaining('1 of 3 slots used'), findsOneWidget);
    },
  );

  for (final (ids, reason, anthropicPlatform) in [
    (
      [
        codexPlanRingId,
        codexSparkRingId,
        cursorOwnPoolId,
        cursorOtherPoolId,
        claudePlanRingId,
      ],
      'two paired bands',
      false,
    ),
    (
      [
        codexPlanRingId,
        cursorOwnPoolId,
        'budget.anthropic.platform.week',
        // Saved but undeclared: it uses no band.
        'budget.anthropic.platform.today',
      ],
      '3 bands',
      true,
    ),
  ]) {
    testWidgets('Watchface rejects an addition over $reason without saving', (
      tester,
    ) async {
      final writes = <WatchRingPreferences>[];
      await tester.pumpWidget(
        _watchPicker(
          snapshot: _threePairDashboard(anthropicPlatform: anthropicPlatform),
          initial: WatchRingPreferences(selectedIds: ids),
          onChanged: writes.add,
        ),
      );
      if (anthropicPlatform) {
        expect(find.textContaining('3 of 3 slots used'), findsOneWidget);
        expect(find.text('Correct ring choices'), findsNothing);
      }
      final fable = find.widgetWithText(CheckboxListTile, 'Fable');
      expect(tester.widget<CheckboxListTile>(fable).value, isFalse);
      expect(tester.widget<CheckboxListTile>(fable).onChanged, isNull);
      expect(
        find.descendant(of: fable, matching: find.textContaining(reason)),
        findsOneWidget,
      );
      await tester.ensureVisible(fable);
      await tester.tap(fable);
      await tester.pumpAndSettle();
      expect(writes, isEmpty);
    });
  }

  testWidgets(
    'invalid saved choices allow unavailable and missing removals until corrected',
    (tester) async {
      const ids = [
        codexPlanRingId,
        codexSparkRingId,
        cursorOwnPoolId,
        cursorOtherPoolId,
        claudePlanRingId,
        claudeFableRingId,
        'missing.metric',
      ];
      final writes = <WatchRingPreferences>[];
      await tester.pumpWidget(
        _watchPicker(
          snapshot: _threePairDashboard(fableUsed: null),
          initial: const WatchRingPreferences(selectedIds: ids),
          onChanged: writes.add,
        ),
      );
      expect(find.text('Correct ring choices'), findsOneWidget);
      expect(
        find.textContaining('phone and widget updates continue'),
        findsOneWidget,
      );
      final fable = find.widgetWithText(CheckboxListTile, 'Fable');
      expect(tester.widget<CheckboxListTile>(fable).onChanged, isNotNull);
      await tester.ensureVisible(fable);
      await tester.pumpAndSettle();
      await tester.tap(fable);
      await tester.pumpAndSettle();
      expect(
        writes.single.selectedIds,
        ids.where((id) => id != claudeFableRingId),
      );
      expect(find.text('Correct ring choices'), findsOneWidget);
      final missing = find.widgetWithText(
        CheckboxListTile,
        'Saved metric: missing.metric',
      );
      expect(tester.widget<CheckboxListTile>(missing).value, isTrue);
      expect(tester.widget<CheckboxListTile>(missing).onChanged, isNotNull);
      await tester.ensureVisible(missing);
      await tester.pumpAndSettle();
      await tester.tap(missing);
      await tester.pumpAndSettle();
      expect(
        writes.last.selectedIds,
        ids.where((id) => id != claudeFableRingId && id != 'missing.metric'),
      );
      expect(find.text('Correct ring choices'), findsNothing);
      expect(tester.widget<CheckboxListTile>(fable).onChanged, isNull);
    },
  );

  testWidgets('Watchface tab owns ring slots and payload preview', (
    tester,
  ) async {
    final snapshot = _asConnection(
      DashboardSnapshot.fromJsonString(
        File(
          '../../fixtures/snapshots/dashboard_today.json',
        ).readAsStringSync(),
      ),
    );
    final store = _MemoryWatchRingStore();

    await tester.pumpWidget(
      WardPulseApp(
        repository: ValueDashboardRepository(snapshot),
        watchRingPreferenceStore: store,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Watchface'));
    await tester.pumpAndSettle();

    expect(find.text('Ring slots'), findsOneWidget);
    expect(find.text('Wear & watch face'), findsOneWidget);
    expect(find.text('Next watch payload'), findsOneWidget);
    // Budget rings are per connection, and the connection is a heading now.
    expect(find.text('Anthropic'), findsWidgets);

    await tester.scrollUntilVisible(
      find.text('Anthropic'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    // Defaults select the declared available budgets; Anthropic has no
    // Today. Toggling Week off persists an explicit list.
    expect(find.widgetWithText(CheckboxListTile, 'Today'), findsNothing);
    final weekTile =
        find.widgetWithText(CheckboxListTile, 'Week').hitTestable().first;
    // A full stack greys every unpicked row; the count is what tells that
    // apart from a fault, so it has to follow the selection.
    expect(find.textContaining('2 of 3 slots used'), findsOneWidget);
    await tester.tap(weekTile);
    await tester.pumpAndSettle();

    expect(store.value.selectedIds, isNotNull);
    expect(find.textContaining('1 of 3 slots used'), findsOneWidget);
  });

  testWidgets('a metric with nothing to show stays listed and refuses a tap', (
    tester,
  ) async {
    final source = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );
    final account =
        Map<String, Object?>.from(source.primaryAccount!.toJson())
          ..['accountId'] = 'anthropic-platform'
          ..['provider'] = 'claude'
          ..['connection'] = 'anthropic.platform'
          // No limit set for the month, so the ring has no percentage to draw.
          ..['month'] = {
            'period': 'month',
            'spent': {'minorUnits': 2500, 'currency': 'USD'},
            'limit': null,
            'remaining': null,
            'usedPercent': null,
            'projectedTotal': null,
            'status': 'ok',
          };
    final snapshot = DashboardSnapshot.fromJson({
      ...source.toJson(),
      'accounts': [account],
    });

    await tester.pumpWidget(
      WardPulseApp(
        repository: ValueDashboardRepository(snapshot),
        watchRingPreferenceStore: _MemoryWatchRingStore(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Watchface'));
    await tester.pumpAndSettle();

    final month = find.widgetWithText(CheckboxListTile, 'Month');
    await tester.scrollUntilVisible(
      month,
      200,
      scrollable: find.byType(Scrollable).first,
    );

    // Still under its connection, saying why it cannot be picked, and the box
    // refuses the tap — sunk rather than hidden.
    expect(month, findsOneWidget);
    expect(
      find.descendant(
        of: month,
        matching: find.byTooltip(
          'Set this period’s limit under Providers · Budget limits.',
        ),
      ),
      findsOneWidget,
    );
    expect(tester.widget<CheckboxListTile>(month).onChanged, isNull);
  });

  testWidgets('Widget tab owns metrics independently of Watchface', (
    tester,
  ) async {
    final snapshot = _asConnection(
      DashboardSnapshot.fromJsonString(
        File(
          '../../fixtures/snapshots/dashboard_today.json',
        ).readAsStringSync(),
      ),
    );
    final store = _MemoryPhoneWidgetStore();

    await tester.pumpWidget(
      WardPulseApp(
        repository: ValueDashboardRepository(snapshot),
        phoneWidgetPreferenceStore: store,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Widget'));
    await tester.pumpAndSettle();

    expect(find.text('Widget metrics'), findsOneWidget);
    expect(find.text('Home screen widget'), findsOneWidget);
    // The picker is an outline now, so the preview sits below its headings.
    await tester.scrollUntilVisible(
      find.text('Next widget payload'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Next widget payload'), findsOneWidget);
    expect(find.textContaining('independent of Watchface'), findsOneWidget);
    // Its own copy of the count, on a screen with six slots instead of three.
    expect(find.textContaining('of 6 slots used'), findsOneWidget);

    // The connection is a heading here now, so its rows carry only the period.
    expect(find.text('Anthropic'), findsWidgets);
    expect(find.widgetWithText(CheckboxListTile, 'Today'), findsNothing);
    final weekTile =
        find.widgetWithText(CheckboxListTile, 'Week').hitTestable().first;
    await tester.tap(weekTile);
    await tester.pumpAndSettle();

    expect(store.value.selectedIds, isNotNull);
  });

  testWidgets('saved caps follow accepted reports while spend is unknown', (
    tester,
  ) async {
    final empty = DashboardSnapshot.empty(
      generatedAt: DateTime.utc(2026, 11, 6),
    );
    final snapshot = DashboardSnapshot.fromJson({
      ...empty.toJson(),
      'accounts': [
        for (final (id, provider, connection) in [
          ('reporting-a', 'openai', ProviderConnections.openAiPlatform),
          ('reporting-b', 'claude', ProviderConnections.anthropicPlatform),
          ('reporting-c', 'cursor', ProviderConnections.cursorPlatform),
        ])
          {
            'accountId': id,
            'provider': provider,
            'connection': connection.storageKey,
            'status': 'unknown',
            'today': empty.todayTotal.toJson(),
            'week': empty.weekTotal.toJson(),
            'month': empty.monthTotal.toJson(),
            'credits': <Object>[],
            'allowances': <Object>[],
            'buckets': <Object>[],
            'modelBreakdown': <Object>[],
          },
      ],
    });
    final stored = const AlertThresholdPreferences()
        .withConnection(
          ProviderConnections.openAiPlatform,
          const ConnectionAlertThresholds(
            budget: ConnectionBudget(month: 5000),
          ),
        )
        .withConnection(
          ProviderConnections.codexPlan,
          const ConnectionAlertThresholds(
            budget: ConnectionBudget(today: 2500),
          ),
        )
        .withConnection(
          ProviderConnections.cursorPlatform,
          const ConnectionAlertThresholds(
            budget: ConnectionBudget(today: 0, week: -1),
          ),
        );
    final store = _MemoryAlertThresholdStore();
    store.value = AlertThresholdPreferences.decode(stored.encode());
    final repository = _PublicationRepository(snapshot);
    final watch = _FakeWatchSyncService();
    final phoneWidget = _FakePhoneWidgetSyncService();
    Future<void>? rejected;
    try {
      await tester.pumpWidget(
        WardPulseApp(
          repository: repository,
          alertThresholdStore: store,
          watchSyncService: watch,
          phoneWidgetSyncService: phoneWidget,
          applyAlertSettings:
              (current, settings) => applyUserAlertSettings(
                current,
                settings,
                applyJson: (input, _) => input,
              ),
        ),
      );
      await tester.pumpAndSettle();
      for (final account in snapshot.accounts) {
        final block = find.byKey(
          ValueKey('source-expenses.${account.accountId}'),
        );
        for (final period in ['today', 'week', 'month']) {
          final row = find.descendant(
            of: block,
            matching: find.byKey(ValueKey('source-expense.$period')),
          );
          // Anthropic declares no Today budget, so it has no row to report.
          if (account.accountId == 'reporting-b' && period == 'today') {
            expect(row, findsNothing);
            continue;
          }
          expect(
            find.descendant(of: row, matching: find.text('No spend reported')),
            findsOneWidget,
          );
          expect(
            find.descendant(
              of: row,
              matching: find.text(
                account.accountId == 'reporting-a' && period == 'month'
                    ? 'Local cap: Configured · Awaiting report'
                    : 'Local cap: Not set',
              ),
            ),
            findsOneWidget,
          );
        }
      }
      expect(watch.syncedSnapshots.single.toJson(), snapshot.toJson());
      expect(phoneWidget.syncedSnapshots.single.toJson(), snapshot.toJson());

      await tester.tap(find.text('Providers'));
      await tester.pumpAndSettle();
      final budgetButton = find.descendant(
        of: find.widgetWithText(ProviderConnectionRow, 'Platform reporting'),
        matching: find.byTooltip('Budget limits'),
      );
      await tester.scrollUntilVisible(
        budgetButton,
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pumpAndSettle();
      expect(budgetButton.hitTestable(), findsOneWidget);
      await tester.tap(budgetButton);
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(find.byType(TextField).at(2)).controller!.text,
        '50.00',
      );
      await tester.enterText(find.byType(TextField).at(2), '75');
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(store.writes, 0);
      await tester.tap(budgetButton);
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(find.byType(TextField).at(2)).controller!.text,
        '50.00',
      );
      await tester.enterText(find.byType(TextField).at(2), '75');
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      final saved = store.value.forConnection(
        ProviderConnections.openAiPlatform,
      );
      expect(saved.budget.month, 7500);
      expect(watch.syncedSnapshots.last.toJson(), snapshot.toJson());

      // New settings can be saved without owning publication of this report.
      repository.delayNextValidation = true;
      rejected = tester
          .widget<ProvidersScreen>(find.byType(ProvidersScreen))
          .onAlertThresholdsChanged(
            (current) => current.withConnection(
              ProviderConnections.openAiPlatform,
              const ConnectionAlertThresholds(
                budget: ConnectionBudget(today: 2500),
              ),
            ),
          );
      await tester.pumpAndSettle();
      expect(repository.validationStarted, isTrue);
      repository.validation.complete(false);
      await rejected;
      await tester.pumpAndSettle();
      final newer = store.value.forConnection(
        ProviderConnections.openAiPlatform,
      );
      expect(newer.budget.today, 2500);
      expect(newer.budget.month, isNull);
      // The rejected acceptance cannot take the saved rules, so one guarded
      // cache-only load, evaluated with them, replaces the Dashboard and both
      // surfaces without a provider poll.
      expect(watch.syncedSnapshots, hasLength(3));
      expect(phoneWidget.syncedSnapshots, hasLength(3));
      final replacement = watch.syncedSnapshots.last;
      expect(phoneWidget.syncedSnapshots.last, same(replacement));
      expect(replacement.toJson(), snapshot.toJson());
      expect(repository.cacheOnlyLoads, [false, true]);
      expect(repository.livePolls, hasLength(1));
      await tester.tap(find.text('Dashboard'));
      await tester.pumpAndSettle();
      final block = find.byKey(const ValueKey('source-expenses.reporting-a'));
      for (final period in ['today', 'week', 'month']) {
        final row = find.descendant(
          of: block,
          matching: find.byKey(ValueKey('source-expense.$period')),
        );
        expect(
          find.descendant(
            of: row,
            matching: find.text(
              period == 'today'
                  ? 'Local cap: Configured · Awaiting report'
                  : 'Local cap: Not set',
            ),
          ),
          findsOneWidget,
        );
      }
      final displayed = tester.widget<DashboardScreen>(
        find.byType(DashboardScreen),
      );
      expect(displayed.snapshot.toJson(), snapshot.toJson());
      expect(tester.takeException(), isNull);
    } finally {
      if (!repository.validation.isCompleted) {
        repository.validation.complete(false);
      }
      if (rejected != null) {
        await rejected;
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
    }
  });

  // Work elsewhere, such as a headless poll, commits a newer report after the
  // Dashboard's acceptance, so a saved cap can no longer reuse its input.
  group('a saved local cap converges without Refresh or a tick', () {
    const weekId = 'budget.openai.platform.week';
    const ringChoices = WatchRingPreferences(
      selectedIds: [_expenseRingId, weekId],
    );
    const widgetChoices = PhoneWidgetPreferences(
      selectedIds: [_expenseRingId, weekId],
    );
    late DashboardSnapshot current;
    // Whether each repository read was cache-only.
    late List<bool> reads;
    late _MemoryAlertThresholdStore rules;
    late _FakeWatchSyncService watch;
    late _FakePhoneWidgetSyncService launcher;
    late _ManualProviderSyncScheduler scheduler;
    late List<Completer<void>> holds;
    Completer<void>? heldRead;
    late bool failProof;
    late bool failNextRead;
    late bool retireNextRead;
    late int failureChecks;

    setUp(() {
      current = _surfaceSelectionSnapshot();
      reads = [];
      rules = _MemoryAlertThresholdStore()..value = _savedExpenseRules;
      watch = _FakeWatchSyncService();
      launcher = _FakePhoneWidgetSyncService();
      scheduler = _ManualProviderSyncScheduler();
      addTearDown(scheduler.dispose);
      holds = [];
      heldRead = null;
      failProof = false;
      failNextRead = false;
      retireNextRead = false;
      failureChecks = 0;
    });

    int? spentOf(DashboardSnapshot snapshot) =>
        snapshot.accounts.single.today.spent?.minorUnits;

    void commit(int spent) {
      current = _surfaceSelectionSnapshot(spent: spent);
    }

    /// Holds the next repository read until released or cleaned up.
    Completer<void> holdNextRead() {
      final hold = Completer<void>();
      holds.add(hold);
      heldRead = hold;
      return hold;
    }

    /// Disposes the app, then releases every hold and settles its work.
    Future<void> cleanUp(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      for (final hold in holds) {
        if (!hold.isCompleted) hold.complete();
      }
      await tester.pumpAndSettle();
    }

    AlertThresholdPreferences withWeek(
      AlertThresholdPreferences saved,
      int week,
    ) {
      final platform = saved.forConnection(ProviderConnections.openAiPlatform);
      return saved.withConnection(
        ProviderConnections.openAiPlatform,
        platform.copyWith(
          budget: ConnectionBudget(
            today: platform.budget.today,
            week: week,
            month: platform.budget.month,
          ),
        ),
      );
    }

    Future<void> pumpApp(WidgetTester tester) async {
      await tester.pumpWidget(
        WardPulseApp(
          repository: _CountingDashboardRepository(
            () {
              reads.add(DataModeOperation.current?.cacheOnly ?? false);
              if (failNextRead) {
                failNextRead = false;
                throw const DashboardLoadException();
              }
              final read = current;
              if (retireNextRead) {
                // Work elsewhere commits again right after this read.
                retireNextRead = false;
                commit(450);
              }
              return read;
            },
            beforeObservedLoad: (_) async {
              final hold = heldRead;
              heldRead = null;
              await hold?.future;
            },
            validateSnapshot: (snapshot) async {
              if (failProof) {
                failProof = false;
                throw StateError('Ownership unavailable');
              }
              return spentOf(snapshot) == spentOf(current);
            },
            // A load finds its own failure current; the scheduled handler's
            // recheck no longer does.
            validateFailure: (_) async => failureChecks++ == 0,
          ),
          syncScheduler: scheduler,
          alertThresholdStore: rules,
          applyAlertSettings: _applyExpenseRules,
          watchRingPreferenceStore:
              _MemoryWatchRingStore()..value = ringChoices,
          phoneWidgetPreferenceStore:
              _MemoryPhoneWidgetStore()..value = widgetChoices,
          watchSyncService: watch,
          phoneWidgetSyncService: launcher,
          readExhaustedWindows: (_) => const [],
          readPlanRecoveries: (_, _) => const [],
        ),
      );
      await tester.pumpAndSettle();
    }

    Future<void> save(
      WidgetTester tester,
      AlertThresholdPreferences Function(AlertThresholdPreferences) update,
    ) async {
      await tester.tap(find.text('Providers'));
      await tester.pumpAndSettle();
      await tester
          .widget<ProvidersScreen>(find.byType(ProvidersScreen))
          .onAlertThresholdsChanged(update);
    }

    Future<String?> subtitleOf(WidgetTester tester, String title) async {
      final tile = find.widgetWithText(ListTile, title);
      await tester.scrollUntilVisible(
        tile,
        300,
        scrollable: find.byType(Scrollable).first,
      );
      return (tester.widget<ListTile>(tile).subtitle! as Text).data;
    }

    /// Checks Watchface, and what Wear and the launcher received, for
    /// [week]'s cap over the report with [spent].
    Future<void> expectCaps(
      WidgetTester tester, {
      required int week,
      required int spent,
    }) async {
      final expected = _applyExpenseRules(
        _surfaceSelectionSnapshot(spent: spent),
        rules.value,
      );
      await tester.tap(find.text('Watchface'));
      await tester.pumpAndSettle();
      expect(find.text('Local cap unavailable.'), findsNothing);
      expect(find.byTooltip('Local cap unavailable.'), findsNothing);
      expect(
        await subtitleOf(tester, 'Next watch payload'),
        watchRingPayloadSubtitle(expected, ringChoices),
      );
      expect(spentOf(watch.syncedSnapshots.last), spent);
      expect(
        watch.payload['rings'],
        contains(
          allOf(
            containsPair('id', weekId),
            containsPair('limit', {'minorUnits': week, 'currency': 'USD'}),
          ),
        ),
      );
      expect(spentOf(launcher.syncedSnapshots.last), spent);
      expect(
        launcher.payload.rows.map(
          (row) => (row.spent?.minorUnits, row.cap?.minorUnits),
        ),
        contains((spent, week)),
      );
    }

    testWidgets('an external commit before a save converges every tab', (
      tester,
    ) async {
      await pumpApp(tester);
      // Control: a settled source takes the saved cap without another read.
      await save(tester, (saved) => withWeek(saved, 500));
      await tester.pumpAndSettle();
      expect(reads, [false]);
      await expectCaps(tester, week: 500, spent: 100);

      commit(350);
      await save(tester, (saved) => withWeek(saved, 700));
      await tester.pumpAndSettle();
      // One cache-only reload answers; neither Refresh nor a tick ran.
      expect(reads, [false, true]);
      await tester.tap(find.text('Watchface'));
      await tester.pumpAndSettle();
      // The selected Week ring shows the recovered usage, and an unselected
      // budget ring can be chosen again.
      for (final (period, left, selected) in [
        ('Week', '50% left', true),
        ('Month', '91% left', false),
      ]) {
        final row = find.widgetWithText(CheckboxListTile, period);
        await tester.scrollUntilVisible(
          row,
          300,
          scrollable: find.byType(Scrollable).first,
        );
        final tile = tester.widget<CheckboxListTile>(row);
        expect(tile.value, selected);
        expect(tile.onChanged, isNotNull);
        expect(
          find.descendant(of: row, matching: find.textContaining(left)),
          findsOneWidget,
        );
      }
      await expectCaps(tester, week: 700, spent: 350);
      final expected = _applyExpenseRules(current, rules.value);

      await tester.tap(find.text('Widget'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Cap unavailable'), findsNothing);
      expect(find.byTooltip('Local cap unavailable.'), findsNothing);
      for (final (period, cap) in [
        ('Today', 'USD 10.00'),
        ('Week', 'USD 7.00'),
        ('Month', 'USD 40.00'),
      ]) {
        final row = find.widgetWithText(CheckboxListTile, period);
        await tester.scrollUntilVisible(
          row,
          300,
          scrollable: find.byType(Scrollable).first,
        );
        expect(
          find.descendant(
            of: row,
            matching: find.textContaining('USD 3.50 spent / $cap cap'),
          ),
          findsOneWidget,
        );
      }
      expect(
        await subtitleOf(tester, 'Next widget payload'),
        phoneWidgetPayloadSubtitle(expected, widgetChoices),
      );

      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();
      expect(
        await subtitleOf(tester, 'Watch summary'),
        watchRingPayloadSubtitle(expected, ringChoices),
      );
      expect(
        await subtitleOf(tester, 'Widget summary'),
        phoneWidgetPayloadSubtitle(expected, widgetChoices),
      );

      await tester.tap(find.text('Dashboard'));
      await tester.pumpAndSettle();
      final displayed = tester.widget<DashboardScreen>(
        find.byType(DashboardScreen),
      );
      expect(displayed.snapshot.toJson(), expected.toJson());
      expect(watch.syncedSnapshots.last.toJson(), expected.toJson());
      expect(launcher.syncedSnapshots.last.toJson(), expected.toJson());
    });

    testWidgets('a save whose ownership proof throws converges', (
      tester,
    ) async {
      await pumpApp(tester);
      commit(350);
      await save(tester, (saved) {
        // The save's own ownership check cannot complete.
        failProof = true;
        return withWeek(saved, 500);
      });
      await tester.pumpAndSettle();
      expect(failProof, isFalse);
      expect(reads, [false, true]);
      await expectCaps(tester, week: 500, spent: 350);
    });

    for (final failed in [false, true]) {
      final ending = failed ? 'fails' : 'retires';

      testWidgets('a save during a scheduled load that $ending converges', (
        tester,
      ) async {
        try {
          await pumpApp(tester);
          final tick = holdNextRead();
          scheduler.tick();
          await tester.pump();
          commit(350);
          await save(tester, (saved) => withWeek(saved, 500));
          await tester.pumpAndSettle();

          failNextRead = failed;
          retireNextRead = !failed;
          tick.complete();
          await tester.pumpAndSettle();
          if (failed) expect(failureChecks, 2);
          expect(reads, [false, false, true]);
          await expectCaps(tester, week: 500, spent: failed ? 350 : 450);
        } finally {
          await cleanUp(tester);
        }
      });

      testWidgets('a scheduled load that $ending after a save converges', (
        tester,
      ) async {
        try {
          await pumpApp(tester);
          commit(350);
          // The save's reload waits while a tick overtakes it.
          holdNextRead();
          await save(tester, (saved) => withWeek(saved, 500));
          await tester.pumpAndSettle();

          failNextRead = failed;
          retireNextRead = !failed;
          scheduler.tick();
          await tester.pumpAndSettle();
          if (failed) expect(failureChecks, 2);
          expect(reads, [false, false, true]);
          await expectCaps(tester, week: 500, spent: failed ? 350 : 450);
        } finally {
          await cleanUp(tester);
        }
      });
    }
  });

  testWidgets('Providers Platform row saves a budget limit and its alert', (
    tester,
  ) async {
    final snapshot = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );
    final store = _MemoryAlertThresholdStore();
    // A connection rule the budget dialog must not clobber on save.
    store.value = store.value.withConnection(
      ProviderConnections.codexPlan,
      const ConnectionAlertThresholds(plan: AlertPercentThreshold(at: 90)),
    );

    await tester.pumpWidget(
      WardPulseApp(
        repository: ValueDashboardRepository(snapshot),
        alertThresholdStore: store,
        // Widget tests do not load libward_pulse_ffi.so; prefs UI only.
        applyAlertSettings: (current, _) => current,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Providers'));
    await tester.pumpAndSettle();

    Finder platformButton(String tooltip) => find.descendant(
      of: find.ancestor(
        of: find.text('Platform reporting'),
        matching: find.byType(ProviderConnectionRow),
      ),
      matching: find.byWidgetPredicate(
        (widget) => widget is IconButton && widget.tooltip == tooltip,
      ),
    );

    // The limit comes first: a percentage is meaningless without one.
    await tester.scrollUntilVisible(
      platformButton('Budget limits'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(platformButton('Budget limits').hitTestable(), findsOneWidget);
    await tester.tap(platformButton('Budget limits'));
    await tester.pumpAndSettle();

    expect(find.text('Budget · OpenAI · Platform reporting'), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, '25');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    await tester.tap(platformButton('Alert thresholds'));
    await tester.pumpAndSettle();

    expect(find.text('Alerts · OpenAI · Platform reporting'), findsOneWidget);
    expect(find.text('Today'), findsOneWidget);
    expect(find.text('Week'), findsOneWidget);
    expect(find.text('Month'), findsOneWidget);

    await tester.tap(find.text('Off').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('20% left').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(
      store.value.forConnection(ProviderConnections.openAiPlatform).today.at,
      80,
    );
    expect(
      store.value
          .forConnection(ProviderConnections.openAiPlatform)
          .budget
          .today,
      2500,
    );
    expect(
      store.value.forConnection(ProviderConnections.codexPlan).plan.at,
      90,
    );
  });

  testWidgets(
    'owned window catalogue ignores watch selection and survives failed writes',
    (tester) async {
      const windowIds = ['codex-primary', 'codex-secondary', 'spark-primary'];
      final base = _alertTestSnapshot();
      final account = base.primaryAccount!.toJson();
      Map<String, dynamic> allowance(
        String id,
        String label, {
        AllowanceSource source = AllowanceSource.plan,
      }) {
        return AllowanceState(
          id: id,
          source: source,
          label: label,
          usedPercent: null,
          used: null,
          limit: null,
          remaining: null,
          windowMinutes: null,
          resetsAt: null,
          status: ProviderStatus.ok,
        ).toJson();
      }

      final snapshot = DashboardSnapshot.fromJson({
        ...base.toJson(),
        'accounts': [
          {
            ...account,
            'allowances': [
              for (final (index, id) in windowIds.indexed)
                allowance(id, 'Window $index'),
              allowance(
                'codex-purchased-credits',
                'Purchased pool',
                source: AllowanceSource.purchased,
              ),
            ],
          },
          {
            ...account,
            'accountId': 'reporting',
            'connection': 'openai.platform',
            'allowances': [allowance('sibling', 'Sibling window')],
          },
        ],
      });
      final repository = _PublicationRepository(snapshot);
      final store = _MemoryAlertThresholdStore();
      final ringStore =
          _MemoryWatchRingStore()
            ..value = const WatchRingPreferences(selectedIds: []);
      await tester.pumpWidget(
        WardPulseApp(
          repository: repository,
          alertThresholdStore: store,
          watchRingPreferenceStore: ringStore,
          applyAlertSettings: (current, _) => current,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Providers'));
      await tester.pumpAndSettle();
      Future<void> open() async {
        tester
            .state<ScrollableState>(find.byType(Scrollable).first)
            .position
            .jumpTo(0);
        await tester.pumpAndSettle();
        final action = find.descendant(
          of: find.widgetWithText(ProviderConnectionRow, 'Codex plan'),
          matching: find.byTooltip('Alert thresholds'),
        );
        await tester.scrollUntilVisible(
          action,
          300,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();
        await tester.tap(action);
        await tester.pumpAndSettle();
      }

      Finder editor() =>
          find.widgetWithText(AlertPercentThresholdEditor, 'Window 2');
      Future<void> custom17() async {
        final dropdown = find.descendant(
          of: editor(),
          matching: find.byType(DropdownButton<int?>),
        );
        await tester.ensureVisible(dropdown);
        await tester.pumpAndSettle();
        await tester.tap(dropdown);
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('Custom % left').last);
        await tester.tap(find.text('Custom % left').last);
        await tester.pumpAndSettle();
        final field = find.descendant(
          of: editor(),
          matching: find.byType(TextFormField),
        );
        await tester.ensureVisible(field);
        await tester.enterText(field, '17');
      }

      await open();
      final dialog = tester.widget<ConnectionAlertsDialog>(
        find.byType(ConnectionAlertsDialog),
      );
      expect(dialog.planWindows.map((value) => value.id), windowIds);
      expect(
        dialog.planWindows.every((value) => value.usedPercent == null),
        isTrue,
      );
      expect(find.text('Sibling window'), findsNothing);
      expect(find.text('Purchased pool'), findsNothing);
      await custom17();
      store.failNextWrite = true;
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(store.value.connections, isEmpty);
      expect(find.text('Could not update alert thresholds'), findsOneWidget);
      ScaffoldMessenger.of(
        tester.element(find.byType(ProvidersScreen)),
      ).hideCurrentSnackBar();
      await tester.pumpAndSettle();
      await open();
      expect(
        tester.widget<AlertPercentThresholdEditor>(editor()).usePlanDefault,
        isTrue,
      );
      await custom17();
      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();
      expect(
        store.value
            .forConnection(ProviderConnections.codexPlan)
            .planWindows[windowIds.last]!
            .at,
        83,
      );
      expect(repository.loads, 1);

      // Reload persisted rules after an authoritative failure: no fabricated windows.
      repository.failLoad = true;
      await tester.tap(find.byTooltip('Refresh'));
      await tester.pumpAndSettle();
      await open();
      expect(find.text('Plan'), findsOneWidget);
      expect(find.text('Purchased'), findsOneWidget);
      expect(find.text('Plan window · ${windowIds.last}'), findsOneWidget);
      expect(
        tester
            .widget<ConnectionAlertsDialog>(find.byType(ConnectionAlertsDialog))
            .planWindows,
        isEmpty,
      );
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      repository.failLoad = false;
      await tester.tap(find.byTooltip('Refresh'));
      await tester.pumpAndSettle();
      await open();
      final reopened = tester.widget<AlertPercentThresholdEditor>(editor());
      expect(reopened.value.at, 83);
      expect(reopened.usePlanDefault, isFalse);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Providers plan row can save connection alert thresholds', (
    tester,
  ) async {
    final snapshot = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );
    final store = _MemoryAlertThresholdStore();

    await tester.pumpWidget(
      WardPulseApp(
        repository: ValueDashboardRepository(snapshot),
        alertThresholdStore: store,
        applyAlertSettings: (current, _) => current,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Providers'));
    await tester.pumpAndSettle();

    final alerts = find.descendant(
      of: find.widgetWithText(ProviderConnectionRow, 'Codex plan'),
      matching: find.byTooltip('Alert thresholds'),
    );
    await tester.scrollUntilVisible(
      alerts,
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(alerts);
    await tester.pumpAndSettle();
    expect(alerts.hitTestable(), findsOneWidget);
    await tester.tap(alerts);
    await tester.pumpAndSettle();

    expect(find.textContaining('Alerts ·'), findsOneWidget);
    // A plan connection offers window rules, not spend budgets.
    expect(find.text('Plan'), findsOneWidget);
    expect(find.text('Purchased'), findsOneWidget);
    expect(find.text('Today'), findsNothing);
    await tester.tap(find.text('Off').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('30% left').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(
      store.value.forConnection(ProviderConnections.codexPlan).plan.at,
      70,
    );
  });

  testWidgets('watch sync failure does not block the dashboard', (
    tester,
  ) async {
    final snapshot = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );

    await tester.pumpWidget(
      WardPulseApp(
        repository: ValueDashboardRepository(snapshot),
        watchSyncService: const _FailingWatchSyncService(),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('WardPulse'), findsOneWidget);
    expect(find.text('Dashboard unavailable'), findsNothing);
    // Nothing deviates, so the app bar says nothing at all
    // (PHONE_DASHBOARD_DESIGN.md).
    expect(find.byType(Badge), findsNothing);
  });

  testWidgets('labels previous dashboard data as stale', (tester) async {
    final original = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );
    final snapshot = original.withStaleStatus(
      syncIssue: DashboardSyncIssue.authentication,
    );

    await tester.pumpWidget(
      WardPulseApp(repository: ValueDashboardRepository(snapshot)),
    );
    await tester.pumpAndSettle();

    // The source owns its Stale glyph; family and app-bar rollups keep counts.
    final account = original.accounts.single;
    final sourceExpenses = find.byKey(
      ValueKey('source-expenses.${account.accountId}'),
    );
    expect(
      find.descendant(
        of: sourceExpenses,
        matching: find.byWidgetPredicate(
          (widget) => widget is Icon && widget.semanticLabel == 'Stale',
        ),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(of: sourceExpenses, matching: find.byTooltip('Stale')),
      findsOneWidget,
    );
    for (final budget in [account.today, account.week, account.month]) {
      final period = find.descendant(
        of: sourceExpenses,
        matching: find.byKey(ValueKey('source-expense.${budget.period}')),
      );
      expect(
        find.descendant(of: period, matching: find.text(budget.spent!.label)),
        findsOneWidget,
      );
    }
    final asOf = account.lastSuccessfulSyncAt!;
    expect(
      find.descendant(
        of: sourceExpenses,
        matching: find.text('As of ${formatLocal(asOf)}'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: sourceExpenses,
        matching: find.byTooltip(formatUtc(asOf)),
      ),
      findsOneWidget,
    );
    expect(find.byTooltip('Stale'), findsWidgets);
    expect(find.byTooltip('Go to stale'), findsOneWidget);
    expect(
      find.textContaining('Showing previous data · Updated'),
      findsOneWidget,
    );
    expect(
      find.text(DashboardSyncIssue.authentication.message),
      findsOneWidget,
    );
    expect(
      find.byTooltip(DashboardSyncIssue.authentication.message),
      findsWidgets,
    );
    final appBarMark = find.byTooltip('Go to stale');
    expect(
      tester
          .widget<Badge>(
            find.descendant(of: appBarMark, matching: find.byType(Badge)),
          )
          .backgroundColor,
      providerStatusChipColors(
        Theme.of(tester.element(appBarMark)).colorScheme,
        ProviderStatus.stale,
      ).fill,
    );
  });

  testWidgets('daily counts roll over on the open Dashboard and app bar', (
    tester,
  ) async {
    final at = DateTime.utc(2026, 12, 3, 23, 59);
    var now = at;
    final snapshot = DashboardSnapshot.fromJsonString(
      normalizeOpenRouterPlanReportJson(
        jsonEncode({
          'accountId': 'openrouter-plan-local',
          'requestedAtMicros': at.microsecondsSinceEpoch,
          'retrievedAtMicros': at.microsecondsSinceEpoch,
          'keyJson': jsonEncode({
            'data': {
              'free_model_daily_requests': {'used': 53, 'remaining': 0},
            },
          }),
        }),
      ),
    );
    try {
      await tester.pumpWidget(
        WardPulseApp(
          repository: ValueDashboardRepository(snapshot),
          clock: () => now,
          watchSyncService: _FakeWatchSyncService(),
          scheduleHeadlessSync: (_) async {},
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Used: 53 requests'), findsOneWidget);
      expect(find.text('Limit: Unavailable'), findsOneWidget);
      expect(find.text('Remaining: 0 requests'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      expect(find.textContaining('Reset'), findsNothing);
      expect(find.byType(StatusPill), findsNothing);
      expect(find.byType(Badge), findsNothing);

      now = DateTime.utc(2026, 12, 4);
      await tester.pump(const Duration(minutes: 1));
      expect(
        tester.widget<StatusPill>(find.byType(StatusPill)).status,
        ProviderStatus.stale,
      );
      void expectBadge(Finder container) {
        final badge = tester.widget<Badge>(
          find.descendant(of: container, matching: find.byType(Badge)),
        );
        expect((badge.label! as Text).data, '1');
        expect(
          badge.backgroundColor,
          providerStatusChipColors(
            Theme.of(tester.element(container)).colorScheme,
            ProviderStatus.stale,
          ).fill,
        );
      }

      expectBadge(find.byType(DashboardScreen));
      expectBadge(find.byTooltip('Go to stale'));
      expect(find.text('Remaining: 0 requests'), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('the app-bar mark opens the Dashboard at the first problem', (
    tester,
  ) async {
    final snapshot =
        DashboardSnapshot.fromJsonString(
          File(
            '../../fixtures/snapshots/dashboard_today.json',
          ).readAsStringSync(),
        ).withStaleStatus();

    await tester.pumpWidget(
      WardPulseApp(repository: ValueDashboardRepository(snapshot)),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();
    expect(find.text('Refresh interval'), findsOneWidget);

    // A rollup earns its place by leading somewhere, so it works from any tab.
    await tester.tap(find.byTooltip('Go to stale'));
    await tester.pumpAndSettle();

    // Settings is gone and the flagged section is the thing on screen — the
    // dashboard title has scrolled off above it, which is the point.
    expect(find.text('Refresh interval'), findsNothing);
    expect(find.byTooltip('Stale'), findsWidgets);
    expect(find.text('Usage dashboard'), findsNothing);

    // The request is spent: coming back later is an ordinary visit, not a
    // repeat of a tap the reader made once.
    await tester.tap(find.text('Providers'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Dashboard'));
    await tester.pumpAndSettle();
    expect(find.text('Usage dashboard'), findsOneWidget);
  });

  testWidgets(
    'saved-key check survives tab disposal and a failed Label write',
    (tester) async {
      final store = _MemoryCredentialStore()..failLabelWrite = true;
      final writeRelease = Completer<void>();
      store.pendingWrite = writeRelease.future;
      final response = Completer<String>();
      var requests = 0;
      final repository = _reportingRepository(store, (_) {
        requests++;
        return response.future;
      });
      await tester.pumpWidget(
        WardPulseApp(repository: repository, credentialStore: store),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Providers'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Organization reporting'));
      await tester.pumpAndSettle();
      await tester.enterText(_credentialValueField(), 'synthetic-key');
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Label (optional)'),
        'Synthetic label',
      );
      await tester.tap(find.text('Save'));
      await tester.pump();
      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();
      expect(requests, 0);
      writeRelease.complete();
      await tester.pumpAndSettle();
      expect(requests, 1);
      expect(find.text('Key saved. Could not update label.'), findsOneWidget);
      response.completeError(
        const ProviderReportingException(
          ProviderReportingFailure.authentication,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Providers'));
      await tester.pumpAndSettle();
      expect(find.text('Key rejected'), findsOneWidget);
      expect(
        find.textContaining('Anthropic · Organization reporting'),
        findsWidgets,
      );
      expect(find.text('synthetic-key'), findsNothing);
      expect(requests, 1);
    },
  );

  testWidgets(
    'manual and automatic refresh do not duplicate an active saved-key check',
    (tester) async {
      final store = _MemoryCredentialStore();
      final response = Completer<String>();
      final scheduler = _ManualProviderSyncScheduler();
      addTearDown(scheduler.dispose);
      var requests = 0;
      final repository = _reportingRepository(store, (_) {
        requests++;
        return response.future;
      });
      await tester.pumpWidget(
        WardPulseApp(
          repository: repository,
          credentialStore: store,
          syncScheduler: scheduler,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Providers'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Organization reporting'));
      await tester.pumpAndSettle();
      await tester.enterText(_credentialValueField(), 'synthetic-key');
      await tester.tap(find.text('Save'));
      await tester.pump();
      await tester.pump();
      expect(requests, 1);
      expect(find.text('Checking…'), findsOneWidget);
      expect(
        tester
            .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.refresh))
            .onPressed,
        isNull,
      );
      final row = tester.widget<ProviderConnectionRow>(
        find.widgetWithText(ProviderConnectionRow, 'Organization reporting'),
      );
      expect(row.onTap, isNull);
      scheduler.tick();
      await tester.pump();
      expect(requests, 1);
      response.complete(DashboardSnapshot.empty().toJsonString());
      await tester.pumpAndSettle();
      expect(find.text('Connected'), findsOneWidget);
      expect(requests, 1);
    },
  );

  for (final previousSuccess in [false, true]) {
    testWidgets(
      'scheduled all-failed retries replace ${previousSuccess ? 'a later' : 'the initial'} Dashboard failure',
      (tester) async {
        final store = _MemoryCredentialStore();
        await store.writeSecret(
          ProviderConnections.anthropicPlatform,
          'synthetic-key',
        );
        final scheduler = _ManualProviderSyncScheduler();
        addTearDown(scheduler.dispose);
        ProviderReportingFailure? failure =
            previousSuccess ? null : ProviderReportingFailure.authentication;
        var requests = 0;
        final repository = _reportingRepository(store, (_) async {
          requests++;
          if (failure != null) throw ProviderReportingException(failure);
          return DashboardSnapshot.empty().toJsonString();
        });
        await tester.pumpWidget(
          WardPulseApp(
            repository: repository,
            credentialStore: store,
            syncScheduler: scheduler,
          ),
        );
        await tester.pumpAndSettle();
        if (previousSuccess) {
          repository.invalidate();
          failure = ProviderReportingFailure.authentication;
          await tester.tap(find.byTooltip('Refresh'));
          await tester.pumpAndSettle();
        }
        expect(
          find.textContaining(
            'Anthropic · Organization reporting: Key rejected',
          ),
          findsOneWidget,
        );
        await tester.tap(find.text('Providers'));
        await tester.pumpAndSettle();
        expect(find.text('Key rejected'), findsOneWidget);
        failure = ProviderReportingFailure.permissionDenied;
        scheduler.tick();
        await tester.pumpAndSettle();
        expect(find.text('Access denied'), findsOneWidget);
        await tester.tap(find.text('Dashboard'));
        await tester.pumpAndSettle();
        expect(
          find.textContaining(
            'Anthropic · Organization reporting: Access denied',
          ),
          findsOneWidget,
        );
        expect(find.textContaining('Key rejected'), findsNothing);
        expect(requests, previousSuccess ? 3 : 2);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('Remove retires Dashboard data even when local cleanup fails', (
    tester,
  ) async {
    final store = _MemoryCredentialStore()..failDeleteAfterRetirement = true;
    await store.writeSecret(
      ProviderConnections.anthropicPlatform,
      'synthetic-key',
    );
    await store.writeLabel(
      ProviderConnections.anthropicPlatform,
      'Synthetic label',
    );
    final json =
        DashboardSnapshot.fromJsonString(
          File(
            '../../fixtures/snapshots/dashboard_today.json',
          ).readAsStringSync(),
        ).toJson();
    final account = (json['accounts'] as List).single as Map;
    account['provider'] = 'claude';
    account['connection'] = ProviderConnections.anthropicPlatform.storageKey;
    final live = DashboardSnapshot.fromJson(json);
    var requests = 0;
    final repository = _reportingRepository(store, (_) async {
      requests++;
      return live.toJsonString();
    });
    final watch = _FakeWatchSyncService();
    await tester.pumpWidget(
      WardPulseApp(
        repository: repository,
        credentialStore: store,
        watchSyncService: watch,
      ),
    );
    await tester.pumpAndSettle();
    expect(watch.syncedSnapshots.last.accounts, isNotEmpty);
    await tester.tap(find.text('Providers'));
    await tester.pumpAndSettle();
    expect(find.text('Connected'), findsOneWidget);
    await tester.tap(find.text('Synthetic label'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();
    expect(
      find.text('Connection removed. Could not finish local cleanup.'),
      findsOneWidget,
    );
    expect(find.text('Connected'), findsNothing);
    expect(
      await store.readSecret(ProviderConnections.anthropicPlatform),
      isNull,
    );
    expect(watch.syncedSnapshots.last.accounts, isEmpty);
    await tester.tap(find.text('Dashboard'));
    await tester.pumpAndSettle();
    expect(find.text('Connect a provider'), findsOneWidget);
    expect(requests, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('open Providers follows automatic and manual reporting results', (
    tester,
  ) async {
    final store = _MemoryCredentialStore();
    await store.writeSecret(
      ProviderConnections.anthropicPlatform,
      'synthetic-key',
    );
    final scheduler = _ManualProviderSyncScheduler();
    addTearDown(scheduler.dispose);
    ProviderReportingFailure? failure;
    var requests = 0;
    final repository = _reportingRepository(store, (_) async {
      requests++;
      if (failure != null) throw ProviderReportingException(failure);
      return DashboardSnapshot.empty().toJsonString();
    });
    await tester.pumpWidget(
      WardPulseApp(
        repository: repository,
        credentialStore: store,
        syncScheduler: scheduler,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Providers'));
    await tester.pumpAndSettle();
    expect(find.text('Connected'), findsOneWidget);
    failure = ProviderReportingFailure.permissionDenied;
    scheduler.tick();
    await tester.pumpAndSettle();
    expect(find.text('Access denied'), findsOneWidget);
    failure = ProviderReportingFailure.unavailable;
    await tester.tap(find.byTooltip('Refresh'));
    await tester.pumpAndSettle();
    expect(find.text('Could not check'), findsOneWidget);
    expect(find.text('Key rejected'), findsNothing);
    expect(requests, 3);
  });

  testWidgets(
    'Gemini cache reconciliation preserves only current sibling reporting access',
    (tester) async {
      const id = ProviderConnections.openAiPlatform;
      final key = id.storageKey;
      final store = _MemoryCredentialStore('synthetic-key');
      final version = store.version(id);
      final initial = _surfaceSelectionSnapshot();
      final payload = (
        era: 0,
        generatedAtMicros: initial.generatedAt.microsecondsSinceEpoch,
      );
      final success = ConnectionReportingOutcome(
        connection: id,
        category: ReportingOutcomeCategory.success,
        source: ReportingOutcomeSource.live,
        freshness: ReportingOutcomeFreshness.current,
        credentialVersion: version,
      );
      var liveReads = 0;
      var cachedReads = 0;
      var siblingProofCurrent = true;
      final repository = _CountingDashboardRepository(
        () {
          final cacheOnly = DataModeOperation.current!.cacheOnly;
          final snapshot = initial.withConnectionVersions(
            {key: version.values},
            snapshotOrdering: {
              key: SnapshotOrdering(
                payload: payload,
                attemptEra: cacheOnly ? null : 0,
              ),
            },
          );
          if (cacheOnly) {
            cachedReads++;
            return snapshot;
          }
          liveReads++;
          return snapshot.withReportingOutcomes([success]);
        },
        validateSnapshot:
            (snapshot) async =>
                snapshot.accounts.isNotEmpty ||
                snapshot.reportingOutcomes.isEmpty ||
                siblingProofCurrent,
      );
      await tester.pumpWidget(
        WardPulseApp(
          repository: repository,
          credentialStore: store,
          modeAuthority: MemoryDataModeAuthority(),
          watchSyncService: _FakeWatchSyncService(),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Providers'));
      await tester.pumpAndSettle();
      final providers = find.byType(ProvidersScreen);
      final row = find.widgetWithText(
        ProviderConnectionRow,
        'Platform reporting',
      );
      Finder status(String label) =>
          find.descendant(of: row, matching: find.text(label));

      expect(status('Connected'), findsOneWidget);
      tester.widget<ProvidersScreen>(providers).onGeminiMonitoringChanged!();
      await tester.pumpAndSettle();
      expect(status('Connected'), findsOneWidget);
      expect(cachedReads, 1);
      expect(liveReads, 1);

      siblingProofCurrent = false;
      tester.widget<ProvidersScreen>(providers).onGeminiMonitoringChanged!();
      await tester.pumpAndSettle();
      expect(status('Not verified'), findsOneWidget);
      expect(cachedReads, 2);
      expect(liveReads, 1);
    },
  );

  testWidgets('a checked cadence skip preserves verified reporting access', (
    tester,
  ) async {
    const id = ProviderConnections.openAiPlatform;
    final key = id.storageKey;
    final store = _MemoryCredentialStore('synthetic-key');
    final version = store.version(id);
    final scheduler = _ManualProviderSyncScheduler();
    addTearDown(scheduler.dispose);
    final initial = _surfaceSelectionSnapshot();
    final payload = (
      era: 0,
      generatedAtMicros: initial.generatedAt.microsecondsSinceEpoch,
    );
    final success = ConnectionReportingOutcome(
      connection: id,
      category: ReportingOutcomeCategory.success,
      source: ReportingOutcomeSource.live,
      freshness: ReportingOutcomeFreshness.current,
      credentialVersion: version,
    );
    DashboardSnapshot skipSelection(int era) => initial.withConnectionVersions(
      {key: version.values},
      snapshotOrdering: {
        key: SnapshotOrdering(
          payload: (era: era, generatedAtMicros: payload.generatedAtMicros),
        ),
      },
    );
    var currentEra = 0;
    var skipped = skipSelection(currentEra);
    final validatingSkip = Completer<void>();
    final resume = Completer<void>();
    final skippedEras = <int>[];
    final feedbackChecks = <int, ({int? attemptEra, bool current})>{};
    var skip = false;
    var requests = 0;
    final repository = _CountingDashboardRepository(
      () {
        if (skip) {
          skippedEras.add(currentEra);
          AutomaticPollContext.current!.skipped[key] = AutomaticPollSkipped(
            key,
            version,
            initial.generatedAt.add(const Duration(minutes: 5)),
          );
          return skipped;
        }
        requests++;
        return initial
            .withConnectionVersions(
              {key: version.values},
              snapshotOrdering: {
                key: SnapshotOrdering(payload: payload, attemptEra: 0),
              },
            )
            .withReportingOutcomes([success]);
      },
      validateSnapshot: (snapshot) async {
        if (identical(snapshot, skipped) && !validatingSkip.isCompleted) {
          validatingSkip.complete();
          await resume.future;
        }
        final ordering = snapshot.snapshotOrdering[key];
        if (snapshot.accounts.isEmpty &&
            snapshot.reportingOutcomes.isNotEmpty) {
          final era = ordering?.attemptEra;
          final current =
              snapshot.reportingOutcomes.single == success && era == currentEra;
          if (AutomaticPollContext.current != null) {
            feedbackChecks[currentEra] = (attemptEra: era, current: current);
          }
          return current;
        }
        if (ordering?.payload case final selected?)
          return selected.era == currentEra;
        return true;
      },
    );
    await tester.pumpWidget(
      WardPulseApp(
        repository: repository,
        credentialStore: store,
        syncScheduler: scheduler,
        // Each tick must finish any pending Wear publication in fake async.
        watchSyncService: _FakeWatchSyncService(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Providers'));
    await tester.pumpAndSettle();
    final row = find.widgetWithText(
      ProviderConnectionRow,
      'Platform reporting',
    );
    Finder status(String label) =>
        find.descendant(of: row, matching: find.text(label));
    SnapshotOrdering? displayedOrder() =>
        tester
            .widget<ProvidersScreen>(find.byType(ProvidersScreen))
            .snapshot
            ?.snapshotOrdering[key];
    final connected = status('Connected');
    expect(connected, findsOneWidget);

    try {
      skip = true;
      scheduler.tick();
      await tester.pumpAndSettle();
      expect(skippedEras, [0]);
      expect(validatingSkip.isCompleted, isTrue);
      expect(feedbackChecks[0], (attemptEra: 0, current: true));
      expect(displayedOrder()?.attemptEra, 0);
      expect(connected, findsOneWidget);

      resume.complete();
      await tester.pumpAndSettle();
      expect(displayedOrder()?.payload, payload);
      expect(displayedOrder()?.attemptEra, isNull);
      expect(connected, findsOneWidget);

      currentEra = 1;
      skipped = skipSelection(currentEra);
      scheduler.tick();
      await tester.pumpAndSettle();
      expect(skippedEras, [0, 1]);
      expect(feedbackChecks[1], (attemptEra: 0, current: false));
      expect(displayedOrder()?.payload?.era, 1);
      expect(status('Not verified'), findsOneWidget);
      expect(store.openAiSecret, 'synthetic-key');
      await tester.tap(find.text('Dashboard'));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<DashboardScreen>(find.byType(DashboardScreen))
            .snapshot
            .reportingOutcomes,
        isEmpty,
      );
      expect(requests, 1);
    } finally {
      if (!resume.isCompleted) {
        resume.complete();
        await tester.pumpAndSettle();
      }
    }
  });

  testWidgets('a checked cadence skip retires fenced reporting feedback', (
    tester,
  ) async {
    const id = ProviderConnections.openAiPlatform;
    final key = id.storageKey;
    final store = _MemoryCredentialStore('synthetic-key');
    final version = store.version(id);
    final scheduler = _ManualProviderSyncScheduler();
    addTearDown(scheduler.dispose);
    final initial = _surfaceSelectionSnapshot();
    final failure = ConnectionReportingOutcome(
      connection: id,
      category: ReportingOutcomeCategory.rateLimited,
      source: ReportingOutcomeSource.live,
      freshness: ReportingOutcomeFreshness.current,
      credentialVersion: version,
    );
    final initialOrder = SnapshotOrdering(
      payload: (
        era: 0,
        generatedAtMicros: initial.generatedAt.microsecondsSinceEpoch,
      ),
      attemptEra: 0,
    );
    var source = initial
        .withConnectionVersions(
          {key: version.values},
          snapshotOrdering: {key: initialOrder},
        )
        .withReportingOutcomes([failure]);
    var skip = false;
    final repository = _CountingDashboardRepository(() {
      if (skip) {
        AutomaticPollContext.current!.skipped[key] = AutomaticPollSkipped(
          key,
          version,
          initial.generatedAt.add(const Duration(minutes: 5)),
        );
      }
      return source;
    });
    await tester.pumpWidget(
      WardPulseApp(
        repository: repository,
        credentialStore: store,
        syncScheduler: scheduler,
      ),
    );
    await tester.pumpAndSettle();
    DashboardSnapshot dashboard() =>
        tester.widget<DashboardScreen>(find.byType(DashboardScreen)).snapshot;
    expect(dashboard().reportingOutcomes.single.category, failure.category);

    await tester.tap(find.text('Providers'));
    await tester.pumpAndSettle();
    expect(find.text(failure.label), findsOneWidget);

    final corrected = _surfaceSelectionSnapshot(spent: 700);
    source = corrected.withConnectionVersions(
      {key: version.values},
      snapshotOrdering: {
        key: SnapshotOrdering(
          payload: (
            era: 1,
            generatedAtMicros: corrected.generatedAt.microsecondsSinceEpoch,
          ),
        ),
      },
    );
    skip = true;
    scheduler.tick();
    await tester.pumpAndSettle();
    expect(find.text(failure.label), findsNothing);
    await tester.tap(find.text('Dashboard'));
    await tester.pumpAndSettle();
    expect(dashboard().reportingOutcomes, isEmpty);
    expect(dashboard().accounts.single.today.spent?.minorUnits, 700);
  });

  testWidgets('Providers rechecks the cache selection of a cadence failure', (
    tester,
  ) async {
    const id = ProviderConnections.openAiPlatform;
    final key = id.storageKey;
    final store = _MemoryCredentialStore('synthetic-key');
    final version = store.version(id);
    const emptyOrder = 'null:none';
    var currentOrder = emptyOrder;
    final feedback = ConnectionReportingOutcome(
      connection: id,
      category: ReportingOutcomeCategory.localReadFailure,
      source: ReportingOutcomeSource.local,
      freshness: ReportingOutcomeFreshness.current,
      credentialVersion: version,
    );
    final repository = _CountingDashboardRepository(
      () =>
          throw DashboardLoadException.withOutcomes(
            issue: DashboardSyncIssue.credentialUnavailable,
            connectionVersions: {key: version.values},
            snapshotOrdering: {
              key: const SnapshotOrdering(emptyCacheOrder: emptyOrder),
            },
            reportingOutcomes: [feedback],
          ),
      validateSnapshot: (snapshot) async {
        final order = snapshot.snapshotOrdering[key]?.emptyCacheOrder;
        return order == null || order == currentOrder;
      },
    );
    await tester.pumpWidget(
      WardPulseApp(repository: repository, credentialStore: store),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Providers'));
    await tester.pumpAndSettle();
    final supporting = find.text(
      '${feedback.connectionLabel}\n${feedback.supportingCopy}',
    );
    expect(supporting, findsOneWidget);

    await tester.tap(find.text('Dashboard'));
    await tester.pumpAndSettle();
    currentOrder = '0:0:1000';
    await tester.tap(find.text('Providers'));
    await tester.pumpAndSettle();
    expect(supporting, findsNothing);
    final row = find.widgetWithText(
      ProviderConnectionRow,
      'Platform reporting',
    );
    expect(
      find.descendant(of: row, matching: find.text('Not verified')),
      findsOneWidget,
    );
  });

  for (final duringAcceptance in [false, true]) {
    final stage = duringAcceptance ? 'acceptance' : 'failure validation';
    testWidgets('a scheduled load retired at $stage keeps the Dashboard', (
      tester,
    ) async {
      const id = ProviderConnections.openAiPlatform;
      final key = id.storageKey;
      final store = _MemoryCredentialStore();
      await store.writeSecret(id, 'synthetic-key');
      final versions = {key: store.version(id).values};
      final initial = _surfaceSelectionSnapshot(spent: 400);
      final ordering = {
        key: SnapshotOrdering(
          payload: (
            era: 0,
            generatedAtMicros: initial.generatedAt.microsecondsSinceEpoch,
          ),
        ),
      };
      final displayed = initial.withConnectionVersions(
        versions,
        snapshotOrdering: ordering,
      );
      final failed = displayed.withSyncIssue(
        DashboardSyncIssue.credentialUnavailable,
      );
      final entered = Completer<void>();
      final release = Completer<void>();
      var loads = 0;
      var failureChecks = 0;
      var currentEra = 0;
      final repository = _CountingDashboardRepository(
        () {
          if (++loads == 1) return displayed;
          if (duringAcceptance) return failed;
          throw DashboardLoadException(
            issue: DashboardSyncIssue.credentialUnavailable,
            connectionVersions: versions,
            snapshotOrdering: ordering,
          );
        },
        validateSnapshot: (snapshot) async {
          final era = snapshot.snapshotOrdering[key]?.payload?.era;
          if (era == null) return true;
          if ((identical(snapshot, failed) || snapshot.accounts.isEmpty) &&
              ++failureChecks == (duringAcceptance ? 2 : 1)) {
            entered.complete();
            await release.future;
          }
          return era == currentEra;
        },
      );
      final scheduler = _ManualProviderSyncScheduler();
      addTearDown(scheduler.dispose);
      final watch = _FakeWatchSyncService();
      final launcher = _FakePhoneWidgetSyncService();
      await tester.pumpWidget(
        WardPulseApp(
          repository: repository,
          credentialStore: store,
          syncScheduler: scheduler,
          watchSyncService: watch,
          phoneWidgetSyncService: launcher,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();
      final dashboard = find.byType(DashboardScreen);
      expect(dashboard, findsOneWidget);
      try {
        scheduler.tick();
        await tester.pumpAndSettle();
        expect(entered.isCompleted, isTrue);
        currentEra = 1;
      } finally {
        release.complete();
        await tester.pumpAndSettle();
      }

      expect(loads, 2);
      expect(failureChecks, duringAcceptance ? 2 : 1);
      expect(dashboard, findsOneWidget);
      final snapshot = tester.widget<DashboardScreen>(dashboard).snapshot;
      expect(snapshot.accounts.single.today.spent?.minorUnits, 400);
      expect(snapshot.syncIssue, isNull);
      expect(watch.syncedSnapshots, [displayed]);
      expect(launcher.syncedSnapshots, [displayed]);
    });
  }

  testWidgets('a rejected aggregate preserves verified reporting feedback', (
    tester,
  ) async {
    const id = ProviderConnections.openAiPlatform;
    const sibling = ProviderConnections.anthropicPlatform;
    const failed = ProviderConnections.cursorPlatform;
    final store = _MemoryCredentialStore('synthetic-key');
    await store.writeSecret(sibling, 'synthetic-sibling');
    await store.writeSecret(failed, 'synthetic-failed');
    final version = store.version(id);
    final siblingOutcome = ConnectionReportingOutcome(
      connection: sibling,
      category: ReportingOutcomeCategory.success,
      source: ReportingOutcomeSource.live,
      freshness: ReportingOutcomeFreshness.current,
      credentialVersion: store.version(sibling),
    );
    final failedOutcome = ConnectionReportingOutcome(
      connection: failed,
      category: ReportingOutcomeCategory.localReadFailure,
      source: ReportingOutcomeSource.local,
      freshness: ReportingOutcomeFreshness.current,
      credentialVersion: store.version(failed),
    );
    const siblingOrder = SnapshotOrdering(attemptEra: 1);
    const failedOrder = SnapshotOrdering(emptyCacheOrder: 'null:none');
    var cacheOrder = failedOrder.emptyCacheOrder;
    final siblingUpdate = ConnectionReportingUpdate.completed(
      siblingOutcome,
      siblingOrder,
    );
    final obsoleteUpdate = ConnectionReportingUpdate.completed(
      failedOutcome,
      failedOrder,
    );
    final verified = DashboardSnapshot.empty()
        .withConnectionVersions({id.storageKey: version.values})
        .withReportingOutcomes([
          ConnectionReportingOutcome(
            connection: id,
            category: ReportingOutcomeCategory.success,
            source: ReportingOutcomeSource.live,
            freshness: ReportingOutcomeFreshness.current,
            credentialVersion: version,
          ),
        ]);
    var source = verified;
    final release = Completer<void>();
    final repository = _CountingDashboardRepository(
      () => source,
      beforeObservedLoad: (observe) async {
        if (identical(source, verified)) return;
        observe(
          ConnectionReportingUpdate(connection: id, credentialVersion: version),
        );
        observe(siblingUpdate);
        observe(obsoleteUpdate);
        await release.future;
      },
      validateSnapshot: (snapshot) async {
        final order = snapshot.snapshotOrdering[failed.storageKey];
        if (order != null && order.emptyCacheOrder != cacheOrder) return false;
        return !snapshot.reportingOutcomes.contains(siblingOutcome) ||
            snapshot.snapshotOrdering[sibling.storageKey]?.attemptEra == 1;
      },
    );
    await tester.pumpWidget(
      WardPulseApp(repository: repository, credentialStore: store),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Providers'));
    await tester.pumpAndSettle();
    final providers = find.byType(ProvidersScreen);
    final scrollable = find.descendant(
      of: providers,
      matching: find.byType(Scrollable),
    );
    final openAiReporting = find.descendant(
      of: find.widgetWithText(Card, 'OpenAI'),
      matching: find.widgetWithText(
        ProviderConnectionRow,
        'Platform reporting',
      ),
    );
    final connected = find.descendant(
      of: openAiReporting,
      matching: find.text('Connected'),
    );
    await tester.scrollUntilVisible(
      openAiReporting,
      300,
      scrollable: scrollable,
    );
    await tester.pumpAndSettle();
    expect(connected, findsOneWidget);
    Map<ProviderConnectionId, ConnectionReportingUpdate> updates() =>
        tester.widget<ProvidersScreen>(providers).reportingUpdates;
    final verifiedUpdate = updates()[id];
    expect(verifiedUpdate?.outcome, same(verified.reportingOutcomes.single));

    source = verified
        .withConnectionVersions(
          {
            ...verified.connectionVersions,
            sibling.storageKey: store.version(sibling).values,
            failed.storageKey: store.version(failed).values,
          },
          snapshotOrdering: {
            sibling.storageKey: siblingOrder,
            failed.storageKey: failedOrder,
          },
        )
        .withReportingOutcomes([siblingOutcome, failedOutcome]);
    try {
      await tester.tap(find.byTooltip('Refresh'));
      await tester.pump();
      await tester.pump();
      expect(updates()[id]?.checking, isTrue);
      expect(updates()[sibling], same(siblingUpdate));
      expect(updates()[failed], same(obsoleteUpdate));
      cacheOrder = '0:0:1000';
    } finally {
      release.complete();
      await tester.pumpAndSettle();
    }
    expect(updates(), {id: verifiedUpdate, sibling: siblingUpdate});
    expect(updates()[id], same(verifiedUpdate));
    expect(connected, findsOneWidget);
    final anthropicReporting = find.descendant(
      of: find.widgetWithText(Card, 'Anthropic'),
      matching: find.widgetWithText(
        ProviderConnectionRow,
        'Organization reporting',
      ),
    );
    await tester.scrollUntilVisible(
      anthropicReporting,
      -300,
      scrollable: scrollable,
    );
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: anthropicReporting, matching: find.text('Connected')),
      findsOneWidget,
    );
    await tester.tap(find.text('Dashboard'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Details'));
    await tester.pumpAndSettle();
    expect(find.text('Connection changed during refresh.'), findsOneWidget);
  });

  testWidgets('a rejected aggregate rechecks retained feedback together', (
    tester,
  ) async {
    const id = ProviderConnections.openAiPlatform;
    const sibling = ProviderConnections.anthropicPlatform;
    const unobserved = ProviderConnections.cursorPlatform;
    final store = _MemoryCredentialStore('synthetic-key');
    await store.writeSecret(sibling, 'synthetic-sibling');
    await store.writeSecret(unobserved, 'synthetic-unobserved');
    ConnectionReportingOutcome success(ProviderConnectionId connection) =>
        ConnectionReportingOutcome(
          connection: connection,
          category: ReportingOutcomeCategory.success,
          source: ReportingOutcomeSource.live,
          freshness: ReportingOutcomeFreshness.current,
          credentialVersion: store.version(connection),
        );
    final prior = success(id);
    final siblingOutcome = success(sibling);
    final unobservedOutcome = success(unobserved);
    final initial = reportingUpdatesProof([
      ConnectionReportingUpdate.completed(prior, null),
      ConnectionReportingUpdate.completed(unobservedOutcome, null),
    ]);
    final checkingSibling = Completer<void>();
    final release = Completer<void>();
    var reject = false;
    var checkedPrior = false;
    final repository = _CountingDashboardRepository(
      () {
        if (reject) throw const DashboardLoadException();
        return initial;
      },
      beforeObservedLoad: (observe) async {
        if (!reject) return;
        observe(
          ConnectionReportingUpdate(
            connection: id,
            credentialVersion: prior.credentialVersion,
          ),
        );
        observe(ConnectionReportingUpdate.completed(siblingOutcome, null));
      },
      validateSnapshot: (snapshot) async {
        final versions = snapshot.connectionVersions;
        if (reject && versions.isEmpty) return false;
        if (reject && versions.length == 1) {
          if (versions.containsKey(id.storageKey)) checkedPrior = true;
          if (versions.containsKey(sibling.storageKey) &&
              !checkingSibling.isCompleted) {
            checkingSibling.complete();
            await release.future;
          }
        }
        return versions.entries.every(
          (entry) => store
              .version(ProviderConnectionId.fromStorageKey(entry.key)!)
              .sameCache(CredentialVersion(entry.value)),
        );
      },
    );
    await tester.pumpWidget(
      WardPulseApp(repository: repository, credentialStore: store),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Watchface'));
    await tester.pumpAndSettle();
    Iterable<ConnectionReportingOutcome> feedback() =>
        tester
            .widget<WatchfaceScreen>(find.byType(WatchfaceScreen))
            .reportingOutcomes;
    expect(feedback(), [prior, unobservedOutcome]);

    try {
      reject = true;
      await tester.tap(find.byTooltip('Refresh'));
      await tester.pump();
      await tester.pump();
      expect(checkingSibling.isCompleted, isTrue);
      expect(checkedPrior, isTrue);
      await store.writeSecret(id, 'synthetic-replacement');
      await store.writeSecret(unobserved, 'synthetic-unobserved-replacement');
    } finally {
      release.complete();
      await tester.pumpAndSettle();
    }
    expect(feedback(), [siblingOutcome]);
  });

  testWidgets(
    'refresh retires externally removed outcomes and keeps current sibling feedback',
    (tester) async {
      final store = _MemoryCredentialStore();
      const rejected = ProviderConnections.anthropicPlatform;
      const sibling = ProviderConnections.cursorPlatform;
      await store.writeSecret(rejected, 'synthetic-rejected');
      await store.writeSecret(sibling, 'synthetic-sibling');
      final live = _PublicationRepository(
        DashboardSnapshot.fromJsonString(
          File(
            '../../fixtures/snapshots/dashboard_today.json',
          ).readAsStringSync(),
        ),
      );
      final scheduler = _ManualProviderSyncScheduler();
      addTearDown(scheduler.dispose);
      var rejectedRequests = 0;
      var siblingRequests = 0;
      final repository = _reportingRepository(
        store,
        (_) async {
          rejectedRequests++;
          throw const ProviderReportingException(
            ProviderReportingFailure.authentication,
          );
        },
        fallback: _reportingRepository(
          store,
          (_) async {
            siblingRequests++;
            throw const ProviderReportingException(
              ProviderReportingFailure.permissionDenied,
            );
          },
          connection: sibling,
          fallback: live,
        ),
      );
      await tester.pumpWidget(
        WardPulseApp(
          repository: repository,
          credentialStore: store,
          syncScheduler: scheduler,
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.textContaining('Anthropic · Organization reporting: Key rejected'),
        findsOneWidget,
      );
      expect(find.text('Edit key'), findsNWidgets(2));

      // Another lifecycle owner removes the key without the app's callback.
      await store.deleteSecret(rejected);
      scheduler.tick();
      await tester.pumpAndSettle();
      expect(find.textContaining('Key rejected'), findsNothing);
      expect(
        find.textContaining('Cursor · Team Admin API: Access denied'),
        findsOneWidget,
      );
      expect(find.text('Edit key'), findsOneWidget);
      expect(find.text('Connect a provider'), findsNothing);
      expect(rejectedRequests, 1);
      expect(siblingRequests, 2);
      await tester.tap(find.text('Providers'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Organization reporting'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      expect(
        find.descendant(
          of: find.widgetWithText(
            ProviderConnectionRow,
            'Organization reporting',
          ),
          matching: find.text('Not connected'),
        ),
        findsOneWidget,
      );

      await store.deleteSecret(sibling);
      live.snapshot = DashboardSnapshot.empty();
      await tester.tap(find.text('Dashboard'));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Refresh'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Key rejected'), findsNothing);
      expect(find.textContaining('Access denied'), findsNothing);
      expect(find.text('Edit key'), findsNothing);
      expect(find.text('Connect a provider'), findsOneWidget);
      expect(rejectedRequests, 1);
      expect(siblingRequests, 2);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('failed key storage never checks or blames the provider', (
    tester,
  ) async {
    final store = _MemoryCredentialStore()..failKeyWrite = true;
    var requests = 0;
    final repository = _reportingRepository(store, (_) async {
      requests++;
      return DashboardSnapshot.empty().toJsonString();
    });
    await tester.pumpWidget(
      WardPulseApp(repository: repository, credentialStore: store),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Providers'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Organization reporting'));
    await tester.pumpAndSettle();
    await tester.enterText(_credentialValueField(), 'synthetic-key');
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();
    expect(find.text('Could not update credential'), findsOneWidget);
    expect(find.text('Key rejected'), findsNothing);
    expect(
      await store.readSecret(ProviderConnections.anthropicPlatform),
      isNull,
    );
    expect(requests, 0);
  });

  testWidgets(
    'initial all-failed feedback repairs the exact row despite labels and ordering',
    (tester) async {
      final store = _MemoryCredentialStore();
      const ids = [
        ProviderConnections.cursorPlatform,
        ProviderConnections.openAiPlatform,
        ProviderConnections.anthropicPlatform,
      ];
      for (final id in ids) {
        await store.writeSecret(id, 'synthetic-key');
        await store.writeLabel(id, 'Shared label');
      }
      final outcomes = [
        for (final id in ids)
          ConnectionReportingOutcome(
            connection: id,
            category: ReportingOutcomeCategory.authenticationRejected,
            source: ReportingOutcomeSource.live,
            credentialVersion: store.version(id),
            freshness: ReportingOutcomeFreshness.current,
          ),
      ];
      await tester.pumpWidget(
        WardPulseApp(
          repository: _OutcomeFailureRepository(outcomes),
          credentialStore: store,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Connect a provider'), findsNothing);
      for (final outcome in outcomes) {
        expect(
          find.textContaining('${outcome.connectionLabel}: Key rejected'),
          findsOneWidget,
        );
      }
      final repair = find.descendant(
        of:
            find
                .ancestor(
                  of: find.textContaining(
                    'Anthropic · Organization reporting: Key rejected',
                  ),
                  matching: find.byType(Column),
                )
                .first,
        matching: find.widgetWithText(TextButton, 'Edit key'),
      );
      await tester.ensureVisible(repair);
      await tester.pumpAndSettle();
      expect(repair.hitTestable(), findsOneWidget);
      await tester.tap(repair);
      await tester.pumpAndSettle();
      expect(
        find.widgetWithText(AlertDialog, 'Anthropic · Organization reporting'),
        findsOneWidget,
      );
      expect(
        tester.widget<TextFormField>(_credentialValueField()).controller!.text,
        isEmpty,
      );
      expect(find.text('Remove'), findsOneWidget);
    },
  );

  testWidgets('stores and masks an OpenAI Admin API key', (tester) async {
    final snapshot = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );
    final credentialStore = _MemoryCredentialStore();

    await tester.pumpWidget(
      WardPulseApp(
        repository: ValueDashboardRepository(snapshot),
        credentialStore: credentialStore,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Providers'));
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.text('Platform reporting'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.text('Not connected'), findsWidgets);
    await tester.tap(find.text('Platform reporting'));
    await tester.pumpAndSettle();
    await tester.enterText(_credentialValueField(), 'secret-admin-key');
    expect(
      tester.widget<TextField>(find.byType(TextField).first).obscureText,
      isTrue,
    );
    await tester.tap(find.byTooltip('Show value'));
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byType(TextField).first).obscureText,
      isFalse,
    );
    expect(find.byTooltip('Hide value'), findsOneWidget);
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(credentialStore.openAiSecret, 'secret-admin-key');
    await tester.scrollUntilVisible(
      find.text('Not verified'),
      -300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Not verified'), findsOneWidget);
    expect(find.text('secret-admin-key'), findsNothing);
  });

  testWidgets('saves an optional OpenAI Platform label', (tester) async {
    final snapshot = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );
    final credentialStore = _MemoryCredentialStore();

    await tester.pumpWidget(
      WardPulseApp(
        repository: ValueDashboardRepository(snapshot),
        credentialStore: credentialStore,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Providers'));
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.text('OpenAI'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.text('OpenAI'), findsOneWidget);
    expect(find.text('Codex plan'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.text('Platform reporting'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Platform reporting'));
    await tester.pumpAndSettle();
    await tester.enterText(_credentialValueField(), 'secret-admin-key');
    await tester.enterText(
      find.widgetWithText(TextFormField, 'Label (optional)'),
      'Work org key',
    );
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(credentialStore.openAiSecret, 'secret-admin-key');
    expect(credentialStore.openAiLabel, 'Work org key');
    await tester.scrollUntilVisible(
      find.text('Work org key'),
      -300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Work org key'), findsOneWidget);
    expect(find.text('Platform reporting'), findsNothing);

    final providersList = find.descendant(
      of: find.byType(ListView),
      matching: find.byType(Scrollable),
    );
    await tester.scrollUntilVisible(
      find.text('Anthropic'),
      300,
      scrollable: providersList,
    );
    expect(find.text('Anthropic'), findsOneWidget);

    await tester.scrollUntilVisible(
      find.text('Cursor'),
      300,
      scrollable: providersList,
    );
    expect(find.text('Cursor'), findsOneWidget);
    expect(find.text('Not connected'), findsWidgets);

    await tester.scrollUntilVisible(
      find.text('Work org key'),
      300,
      scrollable: providersList,
    );
    await tester.ensureVisible(
      find.widgetWithText(ProviderConnectionRow, 'Work org key'),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Work org key'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Remove'));
    await tester.pumpAndSettle();

    expect(credentialStore.openAiSecret, isNull);
    expect(credentialStore.openAiLabel, isNull);
    await tester.scrollUntilVisible(
      find.text('Platform reporting'),
      300,
      scrollable: providersList,
    );
    await tester.pumpAndSettle();
    expect(find.text('Platform reporting'), findsOneWidget);
  });

  testWidgets('keeps Providers catalog available after a load failure', (
    tester,
  ) async {
    final credentialStore = _MemoryCredentialStore('invalid-admin-key');
    final scheduler = _ManualProviderSyncScheduler();
    addTearDown(scheduler.dispose);

    await tester.pumpWidget(
      WardPulseApp(
        repository: const _FailingDashboardRepository(
          DashboardSyncIssue.authentication,
          'Usage · HTTP 401 · invalid_api_key',
        ),
        credentialStore: credentialStore,
        syncScheduler: scheduler,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Dashboard unavailable'), findsOneWidget);
    expect(scheduler.scheduledInterval, isNotNull);
    expect(
      find.text(DashboardSyncIssue.authentication.message),
      findsOneWidget,
    );
    expect(
      find.byTooltip(DashboardSyncIssue.authentication.message),
      findsOneWidget,
    );
    await tester.longPress(
      find.byTooltip(DashboardSyncIssue.authentication.message),
    );
    await tester.pumpAndSettle();
    expect(
      find.text(DashboardSyncIssue.authentication.message),
      findsNWidgets(2),
    );
    expect(find.text('Details'), findsOneWidget);
    await tester.tap(find.text('Details'));
    await tester.pumpAndSettle();
    expect(find.text('Error details'), findsOneWidget);
    expect(find.text('Usage · HTTP 401 · invalid_api_key'), findsOneWidget);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Providers'));
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.text('Platform reporting'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
    expect(find.text('Platform reporting'), findsOneWidget);
    expect(find.text('Not verified'), findsOneWidget);
    await tester.tap(find.text('Platform reporting'));
    await tester.pumpAndSettle();
    expect(find.text('Remove'), findsOneWidget);
  });

  testWidgets(
    'shows plan and purchased surfaces without Settings display toggles',
    (tester) async {
      final json =
          jsonDecode(
                File(
                  '../../fixtures/snapshots/dashboard_today.json',
                ).readAsStringSync(),
              )
              as Map<String, dynamic>;
      final account = (json['accounts'] as List).first as Map<String, dynamic>;
      account['provider'] = 'codex';
      account['connection'] = 'openai.plan';
      account['allowances'] = [
        {
          'id': 'codex-secondary',
          'source': 'plan',
          'label': 'Weekly plan',
          'usedPercent': 84.0,
          'used': null,
          'limit': null,
          'remaining': null,
          'windowMinutes': 10080,
          'resetsAt': '2026-07-26T09:55:37Z',
          'status': 'warning',
        },
        {
          'id': 'codex-purchased-credits',
          'source': 'purchased',
          'label': 'Purchased credits',
          'usedPercent': null,
          'used': null,
          'limit': null,
          'remaining': {'value': '12.5', 'unit': 'credits'},
          'windowMinutes': null,
          'resetsAt': null,
          'status': 'ok',
        },
      ];

      await tester.pumpWidget(
        WardPulseApp(
          repository: ValueDashboardRepository(
            DashboardSnapshot.fromJson(json),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Codex plan · Weekly plan'), findsOneWidget);
      expect(find.text('Codex plan · Purchased credits'), findsOneWidget);

      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();
      expect(find.text('Display'), findsNothing);
      expect(find.text('Platform spend'), findsNothing);
      expect(find.text('Purchased usage'), findsNothing);
    },
  );

  testWidgets('persists the global refresh interval slider', (tester) async {
    final snapshot = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );
    final preferences = _MemoryRefreshIntervalPreferenceStore();

    await tester.pumpWidget(
      WardPulseApp(
        repository: ValueDashboardRepository(snapshot),
        refreshIntervalStore: preferences,
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining(
        'Every ${PollCadence.defaultRefreshMinutes} minutes while WardPulse is open',
      ),
      findsOneWidget,
    );
    expect(
      find.textContaining(
        'about every 15 minutes in the background (Android may delay updates)',
      ),
      findsOneWidget,
    );

    final slider = find.byType(Slider);
    await tester.ensureVisible(slider);
    await tester.pumpAndSettle();
    // Advance one segmented stop past the default (15 → 20).
    final sliderWidget = tester.widget<Slider>(slider);
    final nextIndex = (sliderWidget.value + 1).clamp(
      sliderWidget.min,
      sliderWidget.max,
    );
    sliderWidget.onChanged!(nextIndex);
    await tester.pump();
    sliderWidget.onChangeEnd!(nextIndex);
    await tester.pumpAndSettle();

    expect(preferences.value.minutes, 20);
    expect(
      PollCadence.refreshIntervalStops,
      contains(preferences.value.minutes),
    );
    expect(
      find.textContaining('about every 20 minutes in the background'),
      findsOneWidget,
    );

    final sixtyIndex = PollCadence.refreshIntervalStopIndex(60).toDouble();
    tester.widget<Slider>(slider).onChanged!(sixtyIndex);
    await tester.pump();
    expect(preferences.value.minutes, 20);
    expect(
      find.textContaining('Every 60 minutes while WardPulse is open'),
      findsOneWidget,
    );
    expect(
      find.textContaining('about every 60 minutes in the background'),
      findsOneWidget,
    );
    tester.widget<Slider>(slider).onChangeEnd!(sixtyIndex);
    await tester.pumpAndSettle();
    expect(preferences.value.minutes, 60);
    expect(
      find.textContaining('about every 60 minutes in the background'),
      findsOneWidget,
    );

    final fiveIndex = PollCadence.refreshIntervalStopIndex(5).toDouble();
    tester.widget<Slider>(slider).onChanged!(fiveIndex);
    await tester.pump();
    expect(preferences.value.minutes, 60);
    expect(
      find.textContaining('Every 5 minutes while WardPulse is open'),
      findsOneWidget,
    );
    expect(
      find.textContaining('about every 15 minutes in the background'),
      findsOneWidget,
    );
    tester.widget<Slider>(slider).onChangeEnd!(fiveIndex);
    await tester.pumpAndSettle();
    expect(preferences.value.minutes, 5);
    expect(
      find.textContaining('about every 15 minutes in the background'),
      findsOneWidget,
    );
  });

  testWidgets('resyncs providers and the watch on a scheduled tick', (
    tester,
  ) async {
    final snapshot = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );
    final watchSyncService = _FakeWatchSyncService();
    final scheduler = _ManualProviderSyncScheduler();
    addTearDown(scheduler.dispose);

    await tester.pumpWidget(
      WardPulseApp(
        repository: ValueDashboardRepository(snapshot),
        watchSyncService: watchSyncService,
        syncScheduler: scheduler,
      ),
    );
    await tester.pumpAndSettle();

    expect(
      scheduler.scheduledInterval,
      const Duration(minutes: PollCadence.defaultRefreshMinutes),
    );
    expect(watchSyncService.syncedSnapshots, hasLength(1));

    scheduler.tick();
    await tester.pumpAndSettle();

    expect(watchSyncService.syncedSnapshots, hasLength(2));
  });

  testWidgets('shows Cursor freshness guidance on connection rows', (
    tester,
  ) async {
    final snapshot = DashboardSnapshot.fromJsonString(
      File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
    );

    await tester.pumpWidget(
      WardPulseApp(repository: ValueDashboardRepository(snapshot)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Providers'));
    await tester.pumpAndSettle();

    final settingsScrollable = find.descendant(
      of: find.byType(ListView),
      matching: find.byType(Scrollable),
    );
    await tester.scrollUntilVisible(
      find.text('Team Admin API'),
      300,
      scrollable: settingsScrollable,
    );

    final planTile = find.ancestor(
      of: find.text('Cursor plan'),
      matching: find.byType(ProviderConnectionRow),
    );
    final adminTile = find.ancestor(
      of: find.text('Team Admin API'),
      matching: find.byType(ProviderConnectionRow),
    );
    expect(
      find.descendant(
        of: planTile,
        matching: find.textContaining(PollCadence.cursorFreshnessNote),
      ),
      findsNothing,
    );
    expect(
      find.descendant(
        of: adminTile,
        matching: find.textContaining(PollCadence.cursorFreshnessNote),
      ),
      findsOneWidget,
    );
  });

  testWidgets(
    'Debug Mock restarts from the authority and leaves recovery history alone',
    (tester) async {
      final source = _alertTestSnapshot();
      final live = _PublicationRepository(source);
      final mock = _PublicationRepository(
        DashboardSnapshot.fromJson({
          ..._alertTestSnapshot(windowLabel: 'Sample').toJson(),
          'alertConditions': [
            const AlertCondition.crossed(
              key: _expenseAlertKey,
              alert: AlertSummary(severity: 'warning', message: 'Sample alert'),
            ).toJson(),
          ],
        }),
      );
      final authority = MemoryDataModeAuthority();
      final watch = _FakeWatchSyncService();
      final widgetSync = _FakePhoneWidgetSyncService();
      final watchlist = _MemoryRecoveryWatchlistStore();
      final notifications = _FakeAlertNotifier();
      final markers = _MemoryAlertConditions();
      final credentials = _MemoryCredentialStore();

      Widget app() => WardPulseApp(
        repository: live,
        applyAlertSettings: (snapshot, _) => snapshot,
        mockRepository: mock,
        modeAuthority: authority,
        debugDataAvailable: true,
        watchSyncService: watch,
        phoneWidgetSyncService: widgetSync,
        recoveryWatchlistStore: watchlist,
        readExhaustedWindows: (_) => const [],
        readPlanRecoveries: (_, _) => const [],
        alertNotifier: notifications,
        alertConditionStore: markers,
        credentialStore: credentials,
      );

      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      final toggle = await _openMockToggle(tester);
      expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
      final keptHistory = <WindowKey>[
        (
          accountId: 'cached-account',
          allowanceId: 'weekly',
          historyOwner: null,
        ),
      ];
      watchlist.keys = keptHistory;
      final priorNotifications = notifications.posts.length;

      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(authority.writes, [DataMode.mock]);
      expect(watch.mockModes.last, isTrue);
      expect(widgetSync.syncedSnapshots.last, same(mock.snapshot));
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      expect(find.text('Mock data'), findsOneWidget);
      await tester.tap(find.byTooltip('Refresh'));
      await tester.pumpAndSettle();
      expect(mock.loads, 3);
      expect(live.loads, 1);
      expect(watchlist.keys, keptHistory);
      expect(notifications.posts.length, priorNotifications);
      expect(markers.values, isEmpty);
      await tester.tap(find.text('Providers'));
      await tester.pumpAndSettle();
      await tester
          .widget<ProvidersScreen>(find.byType(ProvidersScreen))
          .onSaveReportingCredential!(
        ProviderConnections.openAiPlatform,
        const CredentialChange.save('synthetic-reporting-key'),
      );
      await tester.pumpAndSettle();
      expect(credentials.openAiSecret, 'synthetic-reporting-key');
      expect(live.loads, 1);

      await tester.tap(await _openMockToggle(tester));
      await tester.pumpAndSettle();
      expect(authority.writes, [DataMode.mock, DataMode.live]);
      expect(live.loads, 2);
      expect(watch.mockModes.last, isFalse);
      expect(widgetSync.syncedSnapshots.last, same(source));
    },
  );

  testWidgets(
    'a refused slot edit republishes from retained input without polling',
    (tester) async {
      final source = _alertTestSnapshot();
      final live = _PublicationRepository(source);
      final widgetSync = _FakePhoneWidgetSyncService();
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          applyAlertSettings: (snapshot, _) => snapshot,
          modeAuthority: MemoryDataModeAuthority(),
          phoneWidgetSyncService: widgetSync,
        ),
      );
      await tester.pumpAndSettle();
      expect(live.cacheOnlyLoads, [false]);

      // A headless publication was accepted after this Dashboard's load.
      widgetSync.refusals = 1;
      await tester.tap(find.text('Widget'));
      await tester.pumpAndSettle();
      await tester
          .widget<WidgetScreen>(find.byType(WidgetScreen))
          .onPreferencesChanged(
            (_) => const PhoneWidgetPreferences(selectedIds: []),
          );
      await tester.pumpAndSettle();
      expect(live.cacheOnlyLoads, [false, true]);
      expect(widgetSync.syncedPreferences, hasLength(3));
      expect(widgetSync.syncedPreferences.skip(1).map((p) => p.selectedIds), [
        isEmpty,
        isEmpty,
      ]);
      expect(widgetSync.refusals, 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a slot edit after a headless replacement republishes the cached rows',
    (tester) async {
      final source = _alertTestSnapshot();
      final live = _PublicationRepository(source);
      final widgetSync = _FakePhoneWidgetSyncService();
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          applyAlertSettings: (snapshot, _) => snapshot,
          modeAuthority: MemoryDataModeAuthority(),
          phoneWidgetSyncService: widgetSync,
        ),
      );
      await tester.pumpAndSettle();
      expect(live.cacheOnlyLoads, [false]);

      // A headless refresh replaced the cached row this Dashboard shows.
      final replacement = _alertTestSnapshot(windowLabel: 'Replacement');
      live
        ..retired = source
        ..snapshot = replacement;
      await tester.tap(find.text('Widget'));
      await tester.pumpAndSettle();
      await tester
          .widget<WidgetScreen>(find.byType(WidgetScreen))
          .onPreferencesChanged(
            (_) => const PhoneWidgetPreferences(selectedIds: []),
          );
      await tester.pumpAndSettle();
      expect(live.cacheOnlyLoads, [false, true]);
      expect(widgetSync.syncedSnapshots, hasLength(2));
      expect(widgetSync.syncedSnapshots.last, same(replacement));
      expect(widgetSync.syncedPreferences.last.selectedIds, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'removing the last saved slot after a failed load republishes the widget',
    (tester) async {
      final source = _alertTestSnapshot();
      final live = _PublicationRepository(source)..failPolling = true;
      final widgetSync = _FakePhoneWidgetSyncService();
      final store =
          _MemoryPhoneWidgetStore()
            ..value = const PhoneWidgetPreferences(
              selectedIds: ['budget.openai.platform.today'],
            );
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          applyAlertSettings: (snapshot, _) => snapshot,
          modeAuthority: MemoryDataModeAuthority(),
          phoneWidgetPreferenceStore: store,
          phoneWidgetSyncService: widgetSync,
        ),
      );
      await tester.pumpAndSettle();
      expect(live.cacheOnlyLoads.first, isFalse);
      final loads = live.cacheOnlyLoads.length;
      final syncs = widgetSync.syncedSnapshots.length;

      await tester.tap(find.text('Widget'));
      await tester.pumpAndSettle();
      await tester
          .widget<WidgetScreen>(find.byType(WidgetScreen))
          .onPreferencesChanged(
            (_) => const PhoneWidgetPreferences(selectedIds: []),
          );
      await tester.pumpAndSettle();
      expect(store.value.selectedIds, isEmpty);
      // The retry reads retained input only; it polls no provider.
      expect(live.cacheOnlyLoads.skip(loads), [true]);
      expect(widgetSync.syncedSnapshots, hasLength(syncs + 1));
      expect(widgetSync.syncedSnapshots.last, same(source));
      expect(widgetSync.syncedPreferences.last.selectedIds, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a slot edit after a failed Mock load republishes the sample rows',
    (tester) async {
      final live = _PublicationRepository(_alertTestSnapshot());
      final sample = _PublicationRepository(
        _alertTestSnapshot(windowLabel: 'Sample'),
      )..failPolling = true;
      final watch = _FakeWatchSyncService();
      final widgetSync = _FakePhoneWidgetSyncService();
      final store = _MemoryPhoneWidgetStore()..value = _savedSampleSlots;
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          mockRepository: sample,
          applyAlertSettings: (snapshot, _) => snapshot,
          modeAuthority: MemoryDataModeAuthority(mode: DataMode.mock),
          debugDataAvailable: true,
          watchSyncService: watch,
          phoneWidgetPreferenceStore: store,
          phoneWidgetSyncService: widgetSync,
        ),
      );
      await tester.pumpAndSettle();
      expect(sample.cacheOnlyLoads, [false]);
      expect(widgetSync.syncedSnapshots, isEmpty);
      final pushes = watch.syncedSnapshots.length;

      await _removeSavedWidgetSlot(tester, _savedPlatformSlot);
      expect(store.value.selectedIds, [_sampleWindowSlot]);
      // The retry reads the captured sample source only; no provider runs.
      expect(sample.cacheOnlyLoads, [false, true]);
      expect(live.loads, 0);
      expect(widgetSync.syncedSnapshots.single, same(sample.snapshot));
      expect(widgetSync.syncedPreferences.single.selectedIds, [
        _sampleWindowSlot,
      ]);
      expect(widgetSync.payload.rows.single.label, contains('Sample'));
      // Wear and the Dashboard keep the failed load's state.
      expect(watch.syncedSnapshots, hasLength(pushes));
      await tester.tap(find.text('Dashboard'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Sample'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('an empty Mock sample read keeps the slot edit pending', (
    tester,
  ) async {
    final live = _PublicationRepository(_alertTestSnapshot());
    final sample = _PublicationRepository(
      _alertTestSnapshot(windowLabel: 'Sample'),
    )..failPolling = true;
    final widgetSync = _FakePhoneWidgetSyncService();
    final store = _MemoryPhoneWidgetStore()..value = _savedSampleSlots;
    await tester.pumpWidget(
      WardPulseApp(
        repository: live,
        mockRepository: sample,
        applyAlertSettings: (snapshot, _) => snapshot,
        modeAuthority: MemoryDataModeAuthority(mode: DataMode.mock),
        debugDataAvailable: true,
        phoneWidgetPreferenceStore: store,
        phoneWidgetSyncService: widgetSync,
      ),
    );
    await tester.pumpAndSettle();
    expect(sample.cacheOnlyLoads, [false]);

    // The captured sample source answers with no sample data.
    sample.snapshot = DashboardSnapshot.empty();
    await _removeSavedWidgetSlot(tester, _savedPlatformSlot);
    expect(store.value.selectedIds, [_sampleWindowSlot]);
    expect(sample.cacheOnlyLoads, [false, true]);
    expect(live.loads, 0);
    // Nothing replaces the launcher rows, so the edit stays unpublished.
    expect(widgetSync.syncedSnapshots, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a Mock sample without an eligible slot row keeps the edit pending',
    (tester) async {
      final live = _PublicationRepository(_alertTestSnapshot());
      final sample = _PublicationRepository(
        _alertTestSnapshot(windowLabel: 'Sample'),
      )..failPolling = true;
      final widgetSync = _FakePhoneWidgetSyncService();
      final store = _MemoryPhoneWidgetStore()..value = _savedSampleSlots;
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          mockRepository: sample,
          applyAlertSettings: (snapshot, _) => snapshot,
          modeAuthority: MemoryDataModeAuthority(mode: DataMode.mock),
          debugDataAvailable: true,
          phoneWidgetPreferenceStore: store,
          phoneWidgetSyncService: widgetSync,
        ),
      );
      await tester.pumpAndSettle();
      expect(sample.cacheOnlyLoads, [false]);

      // The sample has accounts, but none supplies the remaining saved slot.
      sample.snapshot = _surfaceSelectionSnapshot();
      expect(sample.snapshot.accounts, isNotEmpty);
      expect(
        buildPhoneWidgetPayload(
          sample.snapshot,
          const PhoneWidgetPreferences(selectedIds: [_sampleWindowSlot]),
        ).isEmpty,
        isTrue,
      );
      await _removeSavedWidgetSlot(tester, _savedPlatformSlot);
      expect(store.value.selectedIds, [_sampleWindowSlot]);
      expect(sample.cacheOnlyLoads, [false, true]);
      expect(live.loads, 0);
      expect(widgetSync.syncedSnapshots, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('a held Mock widget retry retires with its mode generation', (
    tester,
  ) async {
    final live = _PublicationRepository(_alertTestSnapshot());
    final sample = _PublicationRepository(
      _alertTestSnapshot(windowLabel: 'Sample'),
    )..failPolling = true;
    final authority = MemoryDataModeAuthority(mode: DataMode.mock);
    final widgetSync = _FakePhoneWidgetSyncService();
    final store = _MemoryPhoneWidgetStore()..value = _savedSampleSlots;
    await tester.pumpWidget(
      WardPulseApp(
        repository: live,
        mockRepository: sample,
        applyAlertSettings: (snapshot, _) => snapshot,
        modeAuthority: authority,
        debugDataAvailable: true,
        phoneWidgetPreferenceStore: store,
        phoneWidgetSyncService: widgetSync,
      ),
    );
    await tester.pumpAndSettle();
    expect(sample.cacheOnlyLoads, [false]);

    final held = Completer<DashboardSnapshot>();
    addTearDown(() {
      if (!held.isCompleted) held.complete(sample.snapshot);
    });
    sample.response = held.future;
    await _removeSavedWidgetSlot(tester, _savedPlatformSlot);
    expect(store.value.selectedIds, [_sampleWindowSlot]);
    expect(sample.cacheOnlyLoads, [false, true]);

    await tester.tap(await _openMockToggle(tester));
    await tester.pumpAndSettle();
    expect(authority.writes, [DataMode.live]);
    held.complete(sample.snapshot);
    await tester.pumpAndSettle();
    // The retired generation's sample rows never reach the launcher.
    expect(
      widgetSync.syncedSnapshots.where((s) => identical(s, sample.snapshot)),
      isEmpty,
    );
    expect(widgetSync.syncedSnapshots.last, same(live.snapshot));
    expect(widgetSync.syncedPreferences.last.selectedIds, [_sampleWindowSlot]);
    expect(sample.cacheOnlyLoads, [false, true]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a held launcher acceptance yields to a newer foreground load', (
    tester,
  ) async {
    final source = _alertTestSnapshot();
    final newer = _alertTestSnapshot(windowLabel: 'Window B');
    final live = _PublicationRepository(source);
    final widgetSync =
        _FakePhoneWidgetSyncService()
          ..input = const PhoneWidgetPublicationInput(
            load: 1,
            settingsRevision: 0,
            observed: 0,
          );
    final held = Completer<bool>();
    var accepts = 0;
    const channel = MethodChannel('app.wardpulse/widget_publication');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method != 'accept') return null;
      if (++accepts == 1) return held.future;
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    await tester.pumpWidget(
      WardPulseApp(
        repository: live,
        applyAlertSettings: (snapshot, _) => snapshot,
        modeAuthority: MemoryDataModeAuthority(),
        phoneWidgetSyncService: widgetSync,
      ),
    );
    for (var i = 0; i < 20 && accepts == 0; i++) {
      await tester.pump();
    }
    expect(accepts, 1);

    final refresh = Completer<DashboardSnapshot>();
    live.response = refresh.future;
    await tester.tap(find.byTooltip('Refresh'));
    await tester.pump();
    held.complete(true);
    for (var i = 0; i < 5; i++) {
      await tester.pump();
    }
    // The retired load installs neither its acceptance nor its rows.
    expect(widgetSync.syncedSnapshots, isEmpty);

    live
      ..snapshot = newer
      ..response = null;
    refresh.complete(newer);
    await tester.pumpAndSettle();
    expect(accepts, 2);
    expect(widgetSync.syncedSnapshots, hasLength(1));
    expect(widgetSync.syncedSnapshots.single, same(newer));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'installed widgets redraw on startup, each switch and a failed restart',
    (tester) async {
      final source = _alertTestSnapshot();
      final live = _PublicationRepository(source);
      final mock = _PublicationRepository(
        _alertTestSnapshot(windowLabel: 'Sample'),
      );
      final authority = MemoryDataModeAuthority();
      final widgetSync = _FakePhoneWidgetSyncService();
      Widget app() => WardPulseApp(
        repository: live,
        applyAlertSettings: (snapshot, _) => snapshot,
        mockRepository: mock,
        modeAuthority: authority,
        debugDataAvailable: true,
        phoneWidgetSyncService: widgetSync,
      );

      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      expect(widgetSync.redraws, 1);
      expect(widgetSync.syncedSnapshots, [source]);

      await tester.tap(await _openMockToggle(tester));
      await tester.pumpAndSettle();
      expect(widgetSync.redraws, 2);
      expect(widgetSync.syncedSnapshots.last, same(mock.snapshot));

      await tester.tap(await _openMockToggle(tester));
      await tester.pumpAndSettle();
      expect(widgetSync.redraws, 3);
      expect(widgetSync.syncedSnapshots.last, same(source));

      // The process dies after the Mock write; Live is written before the
      // restart and its first load fails.
      await tester.tap(await _openMockToggle(tester));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox());
      await authority.switchTo(DataMode.live);
      live.failLoad = true;
      final published = List.of(widgetSync.syncedSnapshots);
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      expect(widgetSync.redraws, 5);
      expect(widgetSync.syncedSnapshots, published);
      expect(tester.takeException(), isNull);
    },
  );

  for (final (fail, owned) in [(false, true), (true, true), (true, false)]) {
    testWidgets(
      'a held mode write survives an overlapping scheduled tick (failure: $fail, retained: $owned)',
      (tester) async {
        final source = _alertTestSnapshot();
        final live = _PublicationRepository(source);
        final mock = _PublicationRepository(
          _alertTestSnapshot(windowLabel: 'Sample'),
        );
        final authority = MemoryDataModeAuthority()..failWrite = fail;
        final scheduler = _ManualProviderSyncScheduler();
        addTearDown(scheduler.dispose);
        final watch = _FakeWatchSyncService();
        final widgetSync = _FakePhoneWidgetSyncService();
        await tester.pumpWidget(
          WardPulseApp(
            repository: live,
            applyAlertSettings: (snapshot, _) => snapshot,
            mockRepository: mock,
            modeAuthority: authority,
            debugDataAvailable: true,
            syncScheduler: scheduler,
            watchSyncService: watch,
            phoneWidgetSyncService: widgetSync,
          ),
        );
        await tester.pumpAndSettle();

        final toggle = await _openMockToggle(tester);
        final release = Completer<void>();
        authority.pendingWrite = release;
        live.current = owned;
        try {
          await tester.tap(toggle);
          await tester.pumpAndSettle();
          expect(authority.switching, isTrue);
          scheduler.tick();
          await tester.pumpAndSettle();
          expect(live.loads, 1);
        } finally {
          release.complete();
        }
        await tester.pumpAndSettle();
        expect(tester.widget<SwitchListTile>(toggle).value, !fail);
        expect(watch.mockModes.last, !fail);
        expect(live.cacheOnlyLoads, owned ? [false] : [false, true]);
        expect(mock.loads, fail ? 0 : 1);
        if (fail) {
          expect(
            find.text('Could not update mock data setting'),
            findsOneWidget,
          );
          final settings = tester.widget<SettingsScreen>(
            find.byType(SettingsScreen),
          );
          if (!owned) {
            await expectLater(settings.onSyncWatch(), throwsStateError);
            expect(watch.syncedSnapshots, [source]);
            expect(widgetSync.syncedSnapshots, [source]);
            return;
          }
          await settings.onSyncWatch();
          await tester.pumpAndSettle();
          expect(watch.syncedSnapshots, [source, source]);
          await tester.tap(find.text('Widget'));
          await tester.pumpAndSettle();
          await tester
              .widget<WidgetScreen>(find.byType(WidgetScreen))
              .onPreferencesChanged(
                (_) => const PhoneWidgetPreferences(selectedIds: []),
              );
          await tester.pumpAndSettle();
          expect(widgetSync.syncedSnapshots, [source, source]);
        }
        expect(tester.takeException(), isNull);
      },
    );
  }

  for (final failWrite in [false, true]) {
    testWidgets(
      'Settings surfaces failed OAuth settlement (mode write failed: $failWrite)',
      (tester) async {
        final authority = MemoryDataModeAuthority()..failWrite = failWrite;
        final live = _PublicationRepository(_alertTestSnapshot());
        final watch = _FakeWatchSyncService();
        await tester.pumpWidget(
          WardPulseApp(
            repository: live,
            mockRepository: const NoProvidersDashboardRepository(),
            applyAlertSettings: (snapshot, _) => snapshot,
            modeAuthority: authority,
            debugDataAvailable: true,
            watchSyncService: watch,
          ),
        );
        await tester.pumpAndSettle();
        final toggle = await _openMockToggle(tester);
        final lease = (await authority.enter(0, settlement: true))!;
        try {
          await tester.tap(toggle);
          await tester.pumpAndSettle();
          expect(authority.switching, isTrue);
        } finally {
          await authority.exit(lease, unresolved: true);
        }
        await tester.pumpAndSettle();
        expect(tester.widget<SwitchListTile>(toggle).value, !failWrite);
        final warning = find.text('Could not save an updated account session');
        await tester.scrollUntilVisible(
          warning,
          -120,
          scrollable: find.byType(Scrollable).first,
        );
        expect(warning, findsOneWidget);
        expect(authority.writes, failWrite ? isEmpty : [DataMode.mock]);
        if (failWrite) {
          await tester
              .widget<SettingsScreen>(find.byType(SettingsScreen))
              .onSyncWatch();
          await tester.pumpAndSettle();
          expect(live.loads, 1);
          expect(watch.syncedSnapshots, [live.snapshot, live.snapshot]);
        }
      },
    );
  }

  for (final fail in [false, true]) {
    testWidgets(
      'an in-flight Live result cannot replace Mock (failure: $fail)',
      (tester) async {
        final authority = MemoryDataModeAuthority();
        final live = _PublicationRepository(_alertTestSnapshot());
        final sample = _PublicationRepository(
          _alertTestSnapshot(windowLabel: 'Sample'),
        );
        final watch = _FakeWatchSyncService();
        final widgetSync = _FakePhoneWidgetSyncService();
        await tester.pumpWidget(
          WardPulseApp(
            repository: live,
            applyAlertSettings: (snapshot, _) => snapshot,
            mockRepository: sample,
            modeAuthority: authority,
            debugDataAvailable: true,
            watchSyncService: watch,
            phoneWidgetSyncService: widgetSync,
          ),
        );
        await tester.pumpAndSettle();
        final toggle = await _openMockToggle(tester);
        final held = Completer<DashboardSnapshot>();
        live.response = held.future;
        try {
          await tester.tap(find.byTooltip('Refresh'));
          await tester.pumpAndSettle();
          expect(live.loads, 2);
          await tester.tap(toggle);
          await tester.pumpAndSettle();
          expect(authority.writes, [DataMode.mock]);
        } finally {
          if (fail) {
            held.completeError(const DashboardLoadException());
          } else {
            held.complete(_alertTestSnapshot(windowLabel: 'Retired'));
          }
        }
        await tester.pumpAndSettle();
        expect(watch.syncedSnapshots, [live.snapshot, sample.snapshot]);
        expect(widgetSync.syncedSnapshots, [live.snapshot, sample.snapshot]);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('a cold Wear tap queued across an ABA switch starts cache-only', (
    tester,
  ) async {
    final authority = MemoryDataModeAuthority();
    final captured = _legacyWatchIntent(authority.state);
    final pending = Completer<WatchRefreshIntent?>();
    final watch = _FakeWatchSyncService()..initialRequest = pending.future;
    final launcher = _FakePhoneWidgetSyncService();
    final foreground = _ManualProviderSyncScheduler();
    addTearDown(foreground.dispose);
    final headlessRegistrations = <Duration>[];
    final live = _PublicationRepository(_alertTestSnapshot());

    await tester.pumpWidget(
      WardPulseApp(
        modeAuthority: authority,
        repository: live,
        applyAlertSettings: (snapshot, _) => snapshot,
        watchSyncService: watch,
        phoneWidgetSyncService: launcher,
        syncScheduler: foreground,
        scheduleHeadlessSync:
            (interval) async => headlessRegistrations.add(interval),
      ),
    );
    expect(live.loads, 0);
    await authority.switchTo(DataMode.mock);
    await authority.switchTo(DataMode.live);
    pending.complete(captured);
    await tester.pumpAndSettle();
    expect(live.cacheOnlyLoads, [true]);
    expect(watch.syncedSnapshots, [live.snapshot]);

    watch.receive!(captured);
    await tester.pumpAndSettle();
    expect(live.cacheOnlyLoads, [true]);
    expect(watch.syncedSnapshots, [live.snapshot, live.snapshot]);
    expect(launcher.syncedSnapshots, isEmpty);
    expect(foreground.scheduledInterval, isNotNull);
    // Fresh install: registering the absent job would permit an immediate tick.
    expect(headlessRegistrations, isEmpty);
  });

  testWidgets(
    'an owned cold Wear tap within the retained refresh floor only resends',
    (tester) async {
      final authority = MemoryDataModeAuthority();
      final watch =
          _FakeWatchSyncService()
            ..initialRequest = Future.value(
              _legacyWatchIntent(authority.state),
            );
      final report = DashboardSnapshot.fromJson({
        ..._alertTestSnapshot().toJson(),
        'generatedAt': DateTime.now().toUtc().toIso8601String(),
      });
      final live = _PublicationRepository(report);
      final registrations = <Duration>[];
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          modeAuthority: authority,
          watchSyncService: watch,
          applyAlertSettings: (snapshot, _) => snapshot,
          scheduleHeadlessSync: (interval) async => registrations.add(interval),
        ),
      );
      await tester.pumpAndSettle();
      expect(live.cacheOnlyLoads, [true]);
      expect(registrations, isEmpty);
      expect(watch.syncedSnapshots, [report]);
      expect(watch.payload['manualRefreshAllowed'], isFalse);
      expect(
        watch.payload['manualRefreshAvailableAt'],
        report.generatedAt.add(ManualRefreshWindow.floor).toIso8601String(),
      );
    },
  );

  testWidgets('an owned cold Wear tap ignores a newer wallet report', (
    tester,
  ) async {
    final now = DateTime.utc(2026, 12, 3, 12);
    final planAt = now.subtract(const Duration(hours: 3));
    final plan = freshnessAccount('cursor', 'cursor.plan', at: planAt);
    final report = withWalletReport(freshnessSnapshot([plan], at: planAt), now);
    final authority = MemoryDataModeAuthority();
    final watch =
        _FakeWatchSyncService()
          ..initialRequest = Future.value(_legacyWatchIntent(authority.state));
    final live = _PublicationRepository(report);
    await tester.pumpWidget(
      WardPulseApp(
        clock: () => now,
        repository: live,
        modeAuthority: authority,
        watchSyncService: watch,
        applyAlertSettings: (snapshot, _) => snapshot,
        scheduleHeadlessSync: (_) async {},
      ),
    );
    await tester.pumpAndSettle();
    expect(live.cacheOnlyLoads, [true, false]);
    expect(watch.anchors.last, now);
  });

  testWidgets('Dashboard revalidates report ownership during acceptance', (
    tester,
  ) async {
    final inner = MemoryDataModeAuthority();
    final entered = Completer<void>();
    final release = Completer<void>();
    final authority = _StartupModeAuthority(inner)
      ..beforeEnter = () async {
        if (!entered.isCompleted) entered.complete();
        await release.future;
      };
    final repository = _PublicationRepository(_alertTestSnapshot());
    final watch = _FakeWatchSyncService();
    final launcher = _FakePhoneWidgetSyncService();
    try {
      await tester.pumpWidget(
        WardPulseApp(
          repository: repository,
          modeAuthority: authority,
          watchSyncService: watch,
          phoneWidgetSyncService: launcher,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pump();
      expect(entered.isCompleted, isTrue);
      expect(repository.loads, 1);
      expect(await inner.isCurrent(0), isTrue);
      repository.current = false;
    } finally {
      release.complete();
    }
    await tester.pumpAndSettle();
    expect(find.byType(DashboardScreen), findsNothing);
    expect(watch.syncedSnapshots, isEmpty);
    expect(launcher.syncedSnapshots, isEmpty);
    await tester.tap(find.text('Providers'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<ProvidersScreen>(find.byType(ProvidersScreen))
          .reportingUpdates,
      isEmpty,
    );
  });

  testWidgets(
    'a Wear resend waiting on an old load lets a newer phone refresh answer',
    (tester) async {
      final authority = MemoryDataModeAuthority();
      final retired = _legacyWatchIntent(authority.state);
      await authority.switchTo(DataMode.mock);
      await authority.switchTo(DataMode.live);
      final older = Completer<DashboardSnapshot>();
      final newer = Completer<DashboardSnapshot>();
      final report = _alertTestSnapshot(windowLabel: 'New refresh');
      final live = _PublicationRepository(_alertTestSnapshot())
        ..response = older.future;
      final watch = _FakeWatchSyncService();
      try {
        await tester.pumpWidget(
          WardPulseApp(
            repository: live,
            modeAuthority: authority,
            watchSyncService: watch,
            applyAlertSettings: (snapshot, _) => snapshot,
          ),
        );
        await tester.pump();
        expect(live.cacheOnlyLoads, [false]);
        watch.receive!(retired);
        await tester.pump();
        live.response = newer.future;
        await tester.tap(find.byTooltip('Refresh'));
        await tester.pump();
        expect(live.cacheOnlyLoads, [false, false]);
        older.complete(live.snapshot);
        await tester.pump();
        expect(live.cacheOnlyLoads, [false, false]);
        expect(watch.syncedSnapshots, isEmpty);
      } finally {
        if (!older.isCompleted) older.complete(live.snapshot);
        newer.complete(report);
        await tester.pumpAndSettle();
      }
      expect(live.cacheOnlyLoads, [false, false]);
      expect(watch.syncedSnapshots, [report, report]);
      expect(
        tester
            .widget<DashboardScreen>(find.byType(DashboardScreen))
            .snapshot
            .accounts
            .first
            .allowances
            .single
            .label,
        'New refresh',
      );
    },
  );

  for (final (scheduled, fails) in [
    (false, false),
    (true, false),
    (false, true),
  ]) {
    testWidgets(
      'a Wear resend leaves a newer ${scheduled ? 'scheduled' : 'explicit'} load in charge (fails: $fails)',
      (tester) async {
        final accepted = _alertTestSnapshot();
        final retained = _alertTestSnapshot(windowLabel: 'Retained');
        final report = _alertTestSnapshot(windowLabel: 'New refresh');
        final live = _PublicationRepository(accepted);
        final scheduler = _ManualProviderSyncScheduler();
        addTearDown(scheduler.dispose);
        final watch = _FakeWatchSyncService();
        await tester.pumpWidget(
          WardPulseApp(
            repository: live,
            modeAuthority: MemoryDataModeAuthority(),
            watchSyncService: watch,
            syncScheduler: scheduler,
            applyAlertSettings: (snapshot, _) => snapshot,
          ),
        );
        await tester.pumpAndSettle();
        expect(live.cacheOnlyLoads, [false]);
        final held = Completer<DashboardSnapshot>();
        live.response = held.future;
        try {
          if (scheduled) {
            scheduler.tick();
          } else {
            await tester.tap(find.byTooltip('Refresh'));
          }
          await tester.pump();
          expect(live.cacheOnlyLoads, [false, false]);
          live.response = null;
          // Wear's resend cannot reuse the old acceptance once it retires.
          live.retired = accepted;
          live.snapshot = retained;
          watch.receive!(const WatchRefreshIntent.resend());
          await tester.pump();
          expect(live.cacheOnlyLoads, [false, false]);
        } finally {
          if (fails) {
            held.completeError(const DashboardLoadException());
          } else {
            held.complete(report);
          }
        }
        await tester.pumpAndSettle();
        if (fails) {
          // The watch-only reply leaves Dashboard on the failure.
          expect(live.cacheOnlyLoads, [false, false, true]);
          expect(watch.syncedSnapshots.last, same(retained));
          expect(find.text('Dashboard unavailable'), findsOneWidget);
          expect(find.byType(DashboardScreen), findsNothing);
          return;
        }
        expect(live.cacheOnlyLoads, [false, false]);
        expect(watch.syncedSnapshots.last, same(report));
        expect(
          tester
              .widget<DashboardScreen>(find.byType(DashboardScreen))
              .snapshot
              .accounts
              .first
              .allowances
              .single
              .label,
          'New refresh',
        );
      },
    );
  }

  testWidgets(
    'a cold Wear tap retired before its probe leaves the repository to the newer load',
    (tester) async {
      final authority = MemoryDataModeAuthority();
      final watch =
          _FakeWatchSyncService()
            ..initialRequest = Future.value(
              _legacyWatchIntent(authority.state),
            );
      final interval = _HeldRefreshIntervalStore();
      final report = _alertTestSnapshot(windowLabel: 'New refresh');
      final live = _PublicationRepository(report);
      try {
        await tester.pumpWidget(
          WardPulseApp(
            repository: live,
            modeAuthority: authority,
            watchSyncService: watch,
            refreshIntervalStore: interval,
            applyAlertSettings: (snapshot, _) => snapshot,
          ),
        );
        await tester.pump();
        expect(interval.entered.isCompleted, isTrue);
        await tester.pump();
        await tester.tap(find.byTooltip('Refresh'));
        await tester.pump();
      } finally {
        interval.release.complete();
      }
      await tester.pumpAndSettle();
      // A cache probe from the retired tap would retire the newer collection.
      expect(live.cacheOnlyLoads, [false]);
      expect(watch.syncedSnapshots, isNotEmpty);
      expect(watch.syncedSnapshots, everyElement(same(report)));
      expect(
        tester
            .widget<DashboardScreen>(find.byType(DashboardScreen))
            .snapshot
            .accounts
            .first
            .allowances
            .single
            .label,
        'New refresh',
      );
    },
  );

  testWidgets(
    'an admitted cold Wear refresh that only keeps an old report holds the floor',
    (tester) async {
      final authority = MemoryDataModeAuthority();
      final watch =
          _FakeWatchSyncService()
            ..initialRequest = Future.value(
              _legacyWatchIntent(authority.state),
            );
      final old = DateTime.now().toUtc().subtract(const Duration(hours: 1));
      // Provider work failed, so the load falls back to the old report.
      final report = DashboardSnapshot.fromJson({
        ..._alertTestSnapshot().toJson(),
        'generatedAt': old.toIso8601String(),
      });
      final live = _PublicationRepository(report);
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          modeAuthority: authority,
          watchSyncService: watch,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();
      expect(live.cacheOnlyLoads, [true, false]);
      // An explicit tap neither claims nor advances the automatic anchor.
      expect(live.livePolls, [null]);
      expect(watch.syncedSnapshots.last, same(report));
      final anchor = watch.anchors.last!;
      expect(anchor.isAfter(old), isTrue);
      expect(
        ManualRefreshWindow.fromLastSync(lastSyncAt: anchor).allowed,
        isFalse,
      );

      watch.receive!(_legacyWatchIntent(authority.state));
      await tester.pumpAndSettle();
      expect(live.cacheOnlyLoads, [true, false]);
      expect(watch.anchors.last, anchor);
    },
  );

  testWidgets('a failed cold Wear probe keeps only the foreground timer', (
    tester,
  ) async {
    final authority = MemoryDataModeAuthority();
    final watch =
        _FakeWatchSyncService()
          ..initialRequest = Future.value(_legacyWatchIntent(authority.state));
    final scheduler = _ManualProviderSyncScheduler();
    addTearDown(scheduler.dispose);
    final registrations = <Duration>[];
    var failRegistration = false;
    final live = _PublicationRepository(_alertTestSnapshot())..failLoad = true;
    await tester.pumpWidget(
      WardPulseApp(
        repository: live,
        modeAuthority: authority,
        watchSyncService: watch,
        syncScheduler: scheduler,
        scheduleHeadlessSync: (interval) async {
          registrations.add(interval);
          if (failRegistration) throw StateError('WorkManager unavailable');
        },
        applyAlertSettings: (snapshot, _) => snapshot,
      ),
    );
    await tester.pumpAndSettle();
    expect(live.cacheOnlyLoads, [true]);
    expect(find.text('Dashboard unavailable'), findsOneWidget);
    expect(
      scheduler.scheduledInterval,
      const Duration(minutes: PollCadence.defaultRefreshMinutes),
    );
    // A resend-only launch registers no network-capable background work.
    expect(registrations, isEmpty);

    const cadence = Duration(minutes: PollCadence.defaultRefreshMinutes);
    live.failLoad = false;
    failRegistration = true;
    scheduler.tick();
    await tester.pumpAndSettle();
    expect(live.cacheOnlyLoads, [true, false]);
    expect(find.byType(DashboardScreen), findsOneWidget);
    expect(registrations, [cadence]);
    expect(tester.takeException(), isNull);

    // A failed registration stays eligible for the next ordinary Live tick.
    failRegistration = false;
    scheduler.tick();
    await tester.pumpAndSettle();
    expect(registrations, [cadence, cadence]);

    // Ordinary Live polling restored the deferred periodic registration.
    scheduler.tick();
    await tester.pumpAndSettle();
    expect(live.cacheOnlyLoads, [true, false, false, false]);
    expect(registrations, [cadence, cadence]);
    expect(tester.takeException(), isNull);
  });

  for (final (fails, rejected) in [
    (false, false),
    (true, false),
    (true, true),
  ]) {
    testWidgets(
      'a recent native dispatch keeps an older retained report in Wear cooldown${fails ? (rejected ? ' after a sibling retires its failed load' : ' after its load fails') : ''}',
      (tester) async {
        final authority = MemoryDataModeAuthority();
        final scheduler = _ManualProviderSyncScheduler();
        addTearDown(scheduler.dispose);
        final watch = _FakeWatchSyncService();
        final report = DashboardSnapshot.fromJson({
          ..._alertTestSnapshot().toJson(),
          'generatedAt':
              DateTime.now()
                  .toUtc()
                  .subtract(const Duration(hours: 1))
                  .toIso8601String(),
        });
        final live = _PublicationRepository(report);
        await tester.pumpWidget(
          WardPulseApp(
            repository: live,
            modeAuthority: authority,
            watchSyncService: watch,
            syncScheduler: scheduler,
            applyAlertSettings: (snapshot, _) => snapshot,
          ),
        );
        await tester.pumpAndSettle();
        expect(live.loads, 1);

        // Automatic collection failed after dispatch; the old report remains.
        final dispatched = DateTime.now().toUtc().subtract(
          const Duration(minutes: 1),
        );
        live
          ..dispatchedAt = dispatched
          // The native claim precedes transport, so a failed load keeps it,
          // even when its aggregate is rejected while the claim is owned.
          ..failPolling = fails
          ..failureCurrent = !rejected;
        scheduler.tick();
        await tester.pumpAndSettle();
        expect(live.loads, 2);
        expect(live.livePolls.last, isNotNull);
        final polls = live.livePolls.length;

        watch.receive!(_legacyWatchIntent(authority.state));
        await tester.pumpAndSettle();
        expect(live.loads, 2);
        expect(watch.syncedSnapshots.last, same(report));
        expect(watch.anchors.last, dispatched);
        expect(
          ManualRefreshWindow.fromLastSync(lastSyncAt: dispatched).allowed,
          isFalse,
        );
        // The refused tap neither claims nor advances the automatic anchor.
        expect(live.livePolls, hasLength(polls));
      },
    );
  }

  testWidgets(
    'a native dispatch correction after a clock rollback replaces the Wear floor',
    (tester) async {
      final authority = MemoryDataModeAuthority();
      final scheduler = _ManualProviderSyncScheduler();
      addTearDown(scheduler.dispose);
      final watch = _FakeWatchSyncService();
      final now = DateTime.now().toUtc();
      final report = DashboardSnapshot.fromJson({
        ..._alertTestSnapshot().toJson(),
        'generatedAt': now.subtract(const Duration(hours: 1)).toIso8601String(),
      });
      final live = _PublicationRepository(report);
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          modeAuthority: authority,
          watchSyncService: watch,
          syncScheduler: scheduler,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();

      // Native recorded this dispatch before the device clock moved back.
      final superseded = now.add(const Duration(hours: 1));
      live.dispatchedAt = superseded;
      scheduler.tick();
      await tester.pumpAndSettle();
      watch.receive!(_legacyWatchIntent(authority.state));
      await tester.pumpAndSettle();
      expect(live.loads, 2);
      expect(watch.anchors.last, superseded);

      // Native corrects the same connection's anchor to the current clock.
      final corrected = now.subtract(const Duration(minutes: 10));
      live.dispatchedAt = corrected;
      scheduler.tick();
      await tester.pumpAndSettle();
      expect(live.loads, 3);
      expect(watch.anchors.last, corrected);

      watch.receive!(_legacyWatchIntent(authority.state));
      await tester.pumpAndSettle();
      expect(live.loads, 4);
      // The explicit refresh neither claims nor advances the automatic anchor.
      expect(live.livePolls.last, isNull);
      expect(watch.syncedSnapshots.last, same(report));
      expect(watch.anchors.last!.isAfter(corrected), isTrue);
      expect(watch.anchors.last!.isBefore(superseded), isTrue);
    },
  );

  testWidgets(
    'a report dated before a clock rollback stays out of Wear cooldown once the clock passes it',
    (tester) async {
      final authority = MemoryDataModeAuthority();
      final scheduler = _ManualProviderSyncScheduler();
      addTearDown(scheduler.dispose);
      final watch = _FakeWatchSyncService();
      var now = DateTime.now().toUtc();
      // The report was written while the device clock ran ahead.
      final reportAt = now.add(const Duration(hours: 1));
      final report = DashboardSnapshot.fromJson({
        ..._alertTestSnapshot().toJson(),
        'generatedAt': reportAt.toIso8601String(),
      });
      final live = _PublicationRepository(report);
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          modeAuthority: authority,
          watchSyncService: watch,
          syncScheduler: scheduler,
          applyAlertSettings: (snapshot, _) => snapshot,
          clock: () => now,
        ),
      );
      await tester.pumpAndSettle();
      expect(live.loads, 1);
      watch.receive!(const WatchRefreshIntent.resend());
      await tester.pumpAndSettle();
      expect(watch.syncedSnapshots.last, same(report));
      expect(watch.anchors.last, ManualRefreshWindow.open);

      // The clock reaches the report's time again without a new attempt.
      now = reportAt.add(const Duration(minutes: 1));
      watch.receive!(const WatchRefreshIntent.resend());
      await tester.pumpAndSettle();
      expect(live.loads, 1);
      expect(watch.syncedSnapshots.last, same(report));
      expect(watch.anchors.last, ManualRefreshWindow.open);

      // The same retained report still cannot refuse a manual refresh.
      watch.receive!(_legacyWatchIntent(authority.state));
      await tester.pumpAndSettle();
      expect(live.loads, 2);
      expect(live.livePolls.last, isNull);
      // Display keeps the report's own time.
      expect(watch.syncedSnapshots.last.generatedAt, reportAt);
    },
  );

  testWidgets(
    'overlapping automatic loads keep the later native cadence sample',
    (tester) async {
      final authority = MemoryDataModeAuthority();
      final scheduler = _ManualProviderSyncScheduler();
      addTearDown(scheduler.dispose);
      final watch = _FakeWatchSyncService();
      final now = DateTime.now().toUtc();
      final report = DashboardSnapshot.fromJson({
        ..._alertTestSnapshot().toJson(),
        'generatedAt': now.subtract(const Duration(hours: 1)).toIso8601String(),
      });
      final corrected = now.subtract(const Duration(minutes: 10));
      final superseded = now.add(const Duration(hours: 1));
      final startup = Completer<DashboardSnapshot>();
      // The startup load starts first in Dart, but Android claims its sample
      // after the clock rollback correction.
      final live =
          _PublicationRepository(report)
            ..response = startup.future
            ..dispatchedAt = corrected
            ..dispatchSample = 2;
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          modeAuthority: authority,
          watchSyncService: watch,
          syncScheduler: scheduler,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      for (var i = 0; i < 20 && live.loads < 1; i++) {
        await tester.pump();
      }
      expect(live.loads, 1);

      // The tick starts later, yet observed the earlier, superseded sample.
      live
        ..response = null
        ..dispatchedAt = superseded
        ..dispatchSample = 1;
      scheduler.tick();
      await tester.pumpAndSettle();
      expect(live.loads, 2);
      startup.complete(report);
      await tester.pumpAndSettle();

      watch.receive!(_legacyWatchIntent(authority.state));
      await tester.pumpAndSettle();
      // The correction, not the tick's late evidence, sets the floor.
      expect(live.loads, 3);
      expect(watch.anchors.last!.isAfter(corrected), isTrue);
      expect(watch.anchors.last!.isBefore(superseded), isTrue);
    },
  );

  for (final replacedHere in [false, true]) {
    testWidgets(
      'a source ${replacedHere ? 'replaced here' : 'retired elsewhere'} after a clock rollback frees the remaining source',
      (tester) async {
        final authority = MemoryDataModeAuthority();
        final scheduler = _ManualProviderSyncScheduler();
        addTearDown(scheduler.dispose);
        final watch = _FakeWatchSyncService();
        final now = DateTime.now().toUtc();
        final codex = ProviderConnections.codexPlan.storageKey;
        final superseded = now.add(const Duration(hours: 1));
        final healthy = now.subtract(const Duration(minutes: 10));
        // Codex reported while the device clock ran an hour ahead.
        final report = DashboardSnapshot.fromJson({
          ..._alertTestSnapshot().toJson(),
          'generatedAt': superseded.toIso8601String(),
        }).withConnectionVersions({
          codex: {'generation': 'codex-1', 'epoch': '1'},
        });
        // The remaining source's retained report also predates the rollback.
        final remaining = DashboardSnapshot.fromJson({
          ..._alertTestSnapshot().toJson(),
          'generatedAt': now.add(const Duration(minutes: 30)).toIso8601String(),
        });
        final live = _PublicationRepository(report);
        await tester.pumpWidget(
          WardPulseApp(
            repository: live,
            modeAuthority: authority,
            watchSyncService: watch,
            syncScheduler: scheduler,
            applyAlertSettings: (snapshot, _) => snapshot,
          ),
        );
        await tester.pumpAndSettle();

        // Native admitted Codex under the same clock.
        live.dispatches
          ..[codex] = (
            at: superseded,
            version: CredentialVersion({'generation': 'codex-1', 'epoch': '1'}),
          )
          ..[ProviderConnections.anthropicPlatform.storageKey] = (
            at: healthy,
            version: CredentialVersion({
              'generation': 'platform-1',
              'epoch': '1',
            }),
          );
        scheduler.tick();
        await tester.pumpAndSettle();
        watch.receive!(_legacyWatchIntent(authority.state));
        await tester.pumpAndSettle();
        expect(live.loads, 2);
        expect(watch.anchors.last, superseded);

        // The clock is corrected, then Codex loses its credential before
        // native can correct its anchor. Its accepted report retires too.
        live
          ..dispatches.remove(codex)
          ..retiredGenerations.add('codex-1')
          ..snapshot = remaining;
        if (replacedHere) {
          await tester.tap(find.text('Providers'));
          await tester.pumpAndSettle();
          final before = live.loads;
          tester
              .widget<ProvidersScreen>(find.byType(ProvidersScreen))
              .onCredentialsChanged();
          await tester.pumpAndSettle();
          expect(live.loads, before + 1);
          expect(live.livePolls.last, isNull);
        } else {
          watch.receive!(const WatchRefreshIntent.resend());
          await tester.pumpAndSettle();
          // The retired acceptance cannot answer; the retained read does.
          expect(live.cacheOnlyLoads, [false, false, true]);
          expect(watch.syncedSnapshots.last, same(remaining));
          // Wear no longer advertises the retired source's cooldown.
          expect(watch.anchors.last, healthy);
        }
        final loads = live.loads;

        // The healthy remaining source can refresh manually. A retired
        // acceptance first yields to a probe of current retained evidence.
        watch.receive!(_legacyWatchIntent(authority.state));
        await tester.pumpAndSettle();
        expect(
          live.cacheOnlyLoads.sublist(loads),
          replacedHere ? [false] : [true, false],
        );
        expect(live.livePolls.last, isNull);
        expect(watch.syncedSnapshots.last, same(remaining));
        expect(watch.anchors.last!.isAfter(healthy), isTrue);
        expect(watch.anchors.last!.isBefore(superseded), isTrue);
      },
    );
  }

  for (final fallback in [false, true]) {
    testWidgets(
      'a Wear ${fallback ? 'fallback clear' : 'summary'} retired while readiness is pending is not submitted',
      (tester) async {
        final accepted = _alertTestSnapshot();
        final retained = _alertTestSnapshot(windowLabel: 'Retained');
        final live = _PublicationRepository(accepted);
        final watch = _FakeWatchSyncService();
        await tester.pumpWidget(
          WardPulseApp(
            repository: live,
            modeAuthority: MemoryDataModeAuthority(),
            watchSyncService: watch,
            applyAlertSettings: (snapshot, _) => snapshot,
          ),
        );
        await tester.pumpAndSettle();
        final sent = watch.syncedSnapshots.length;
        if (fallback) {
          // Only a confirmed absence may clear Wear.
          live
            ..retired = accepted
            ..failLoad = true;
        }
        final waiting = Completer<void>();
        final ready = Completer<void>();
        watch.beforeSync = () async {
          watch.beforeSync = null;
          waiting.complete();
          await ready.future;
        };
        watch.receive!(const WatchRefreshIntent.resend());
        await tester.pumpAndSettle();
        expect(waiting.isCompleted, isTrue);

        // Work outside this isolate retires the proof in the same generation.
        if (fallback) {
          live.failureCurrent = false;
        } else {
          live
            ..retired = accepted
            ..snapshot = retained;
        }
        ready.complete();
        await tester.pumpAndSettle();
        if (fallback) {
          expect(watch.dropped.single.accounts, isEmpty);
          expect(watch.syncedSnapshots, hasLength(sent));
          expect(live.cacheOnlyLoads, [false, true, true, true]);
          return;
        }
        expect(watch.dropped.single, same(accepted));
        // The replacement reply reads the current retained report.
        expect(watch.syncedSnapshots.sublist(sent).single, same(retained));
        expect(live.cacheOnlyLoads, [false, true]);
      },
    );
  }

  testWidgets(
    'a Wear resend with no retained report clears the watch summary',
    (tester) async {
      final live = _PublicationRepository(_alertTestSnapshot())
        ..failLoad = true;
      final watch = _FakeWatchSyncService();
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          modeAuthority: MemoryDataModeAuthority(),
          watchSyncService: watch,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Dashboard unavailable'), findsOneWidget);
      final sent = watch.syncedSnapshots.length;

      watch.receive!(const WatchRefreshIntent.resend());
      await tester.pumpAndSettle();
      expect(live.cacheOnlyLoads, [false, true]);
      expect(live.livePolls, hasLength(1));
      expect(watch.syncedSnapshots, hasLength(sent + 1));
      expect(watch.syncedSnapshots.last.accounts, isEmpty);
      expect(watch.mockModes.last, isFalse);
      // The Dashboard keeps its own failure.
      expect(find.text('Dashboard unavailable'), findsOneWidget);
    },
  );

  for (final request in ['stale', 'unowned', 'resend-only']) {
    testWidgets(
      'a cold $request Wear request clears the watch when its read fails',
      (tester) async {
        final authority = MemoryDataModeAuthority();
        final intent = switch (request) {
          'stale' => _legacyWatchIntent(authority.state),
          'unowned' => WatchRefreshIntent.fromMessage({
            'kind': 'refresh',
            'installId': 'earlier-install',
            'generation': 0,
            'mode': 'live',
            'requestId': 'unowned-tap',
          }),
          _ => const WatchRefreshIntent.resend(),
        };
        if (request == 'stale') {
          await authority.switchTo(DataMode.mock);
          await authority.switchTo(DataMode.live);
        }
        final watch =
            _FakeWatchSyncService()..initialRequest = Future.value(intent);
        final rings =
            _MemoryWatchRingStore()
              ..value = const WatchRingPreferences(
                selectedIds: [claudePlanRingId],
              );
        final registrations = <Duration>[];
        final live = _PublicationRepository(_alertTestSnapshot())
          ..failLoad = true;
        await tester.pumpWidget(
          WardPulseApp(
            repository: live,
            modeAuthority: authority,
            watchSyncService: watch,
            watchRingPreferenceStore: rings,
            scheduleHeadlessSync:
                (interval) async => registrations.add(interval),
            applyAlertSettings: (snapshot, _) => snapshot,
          ),
        );
        await tester.pumpAndSettle();
        // The startup read and the watch-only reply both stay cache-only.
        expect(live.cacheOnlyLoads, [true, true]);
        expect(live.livePolls, isEmpty);
        expect(registrations, isEmpty);
        expect(watch.syncedSnapshots, hasLength(1));
        expect(watch.syncedSnapshots.single.accounts, isEmpty);
        expect(watch.syncedPreferences.single.selectedIds, [claudePlanRingId]);
        expect(watch.mockModes, [false]);
        // The Dashboard keeps its own failure.
        expect(find.text('Dashboard unavailable'), findsOneWidget);
      },
    );
  }

  // A retired Demo tap reaches Dart as a native resend or as the ordered
  // operation native captured before Live committed.
  for (final captured in [false, true]) {
    testWidgets(
      'a cold ${captured ? 'captured Demo tap' : 'Demo resend'} after Live commits resends without provider work',
      (tester) async {
        final authority = MemoryDataModeAuthority();
        await authority.switchTo(DataMode.demo);
        final demo = authority.state;
        await authority.switchTo(DataMode.live);
        expect(authority.state.generation, greaterThan(demo.generation));
        final intent =
            captured
                ? WatchRefreshIntent.fromMessage({
                  'kind': 'refresh',
                  'installId': demo.installId,
                  'generation': demo.generation,
                  'mode': 'demo',
                  'requestId': 'demo-tap',
                  'ordered': true,
                })
                : const WatchRefreshIntent.resend();
        final watch =
            _FakeWatchSyncService()..initialRequest = Future.value(intent);
        final live = _PublicationRepository(_alertTestSnapshot());
        final sample = _PublicationRepository(
          _alertTestSnapshot(windowLabel: 'Sample'),
        );
        await tester.pumpWidget(
          WardPulseApp(
            repository: live,
            mockRepository: sample,
            modeAuthority: authority,
            watchSyncService: watch,
            applyAlertSettings: (snapshot, _) => snapshot,
          ),
        );
        await tester.pumpAndSettle();
        expect(live.livePolls, isEmpty);
        expect(live.cacheOnlyLoads, everyElement(isTrue));
        expect(sample.loads, 0);
        expect(watch.syncedSnapshots, isNotEmpty);
        expect(watch.syncedSnapshots.last, live.snapshot);
        expect(watch.mockModes, everyElement(isFalse));
        expect(authority.state.mode, DataMode.live);
      },
    );
  }

  // Launcher state when the resend's load began: a frame awaiting its first
  // delivery (observed ticket 3), one every widget holds, or none yet.
  for (final (frame, observed, awaiting, established) in [
    ('replaces the launcher frame it retired', 3, true, false),
    ('leaves an established launcher alone', 3, false, true),
    ('creates no launcher frame it did not retire', 0, false, false),
  ]) {
    testWidgets(
      'a cold retired-Demo resend over observed launcher ticket $observed $frame',
      (tester) async {
        final authority = MemoryDataModeAuthority();
        await authority.switchTo(DataMode.demo);
        await authority.switchTo(DataMode.live);
        final watch =
            _FakeWatchSyncService()
              ..initialRequest = Future.value(
                const WatchRefreshIntent.resend(),
              );
        // A headless load may have committed a frame native has not
        // delivered; accepting the resend's read retires that delivery.
        final launcher =
            _FakePhoneWidgetSyncService()
              ..input = PhoneWidgetPublicationInput(
                load: 7,
                settingsRevision: 0,
                observed: observed,
                established: established,
                awaitingDelivery: awaiting,
              );
        _answerLauncherAuthority(established: established);
        final headlessRegistrations = <Duration>[];
        final live = _PublicationRepository(_alertTestSnapshot());
        await tester.pumpWidget(
          WardPulseApp(
            repository: live,
            modeAuthority: authority,
            watchSyncService: watch,
            phoneWidgetPreferenceStore: _MemoryPhoneWidgetStore(),
            phoneWidgetSyncService: launcher,
            scheduleHeadlessSync:
                (interval) async => headlessRegistrations.add(interval),
            applyAlertSettings: (snapshot, _) => snapshot,
          ),
        );
        await tester.pumpAndSettle();
        expect(live.livePolls, isEmpty);
        expect(live.cacheOnlyLoads, everyElement(isTrue));
        expect(watch.syncedSnapshots.last, live.snapshot);
        expect(headlessRegistrations, isEmpty);
        if (awaiting) {
          // The same accepted input replaces it, not a newer load.
          expect(launcher.syncedSnapshots, [live.snapshot]);
          expect(launcher.syncedInputs.single?.load, 7);
        } else {
          expect(launcher.syncedSnapshots, isEmpty);
        }
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'a cold retired-Demo resend with unread alert rules replaces no launcher frame',
    (tester) async {
      final authority = MemoryDataModeAuthority();
      await authority.switchTo(DataMode.demo);
      await authority.switchTo(DataMode.live);
      final watch =
          _FakeWatchSyncService()
            ..initialRequest = Future.value(const WatchRefreshIntent.resend());
      // The resend's acceptance retires a frame awaiting its first delivery,
      // but rows without rules would drop local caps and alerts.
      final launcher =
          _FakePhoneWidgetSyncService()
            ..input = const PhoneWidgetPublicationInput(
              load: 7,
              settingsRevision: 0,
              observed: 3,
              established: false,
              awaitingDelivery: true,
            );
      _answerLauncherAuthority(established: false);
      final live = _PublicationRepository(_alertTestSnapshot());
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          modeAuthority: authority,
          watchSyncService: watch,
          alertThresholdStore: _MemoryAlertThresholdStore()..failRead = true,
          phoneWidgetPreferenceStore: _MemoryPhoneWidgetStore(),
          phoneWidgetSyncService: launcher,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();
      expect(live.livePolls, isEmpty);
      expect(live.cacheOnlyLoads, isNotEmpty);
      expect(live.cacheOnlyLoads, everyElement(isTrue));
      // Both exports wait for a load that reads the rules.
      expect(launcher.syncedSnapshots, isEmpty);
      expect(watch.syncedSnapshots, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a warm resume resumes native publication and resends an owed summary',
    (tester) async {
      final live = _PublicationRepository(_alertTestSnapshot());
      final watch = _FakeWatchSyncService()..fail = true;
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          modeAuthority: MemoryDataModeAuthority(),
          watchSyncService: watch,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();
      // The startup publication failed and stays owed.
      final attempts = watch.syncedSnapshots.length;
      expect(attempts, isPositive);
      final loads = live.loads;
      watch.fail = false;

      await _notificationLifecycle(tester, AppLifecycleState.paused);
      await _notificationLifecycle(tester, AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(watch.resumes, 1);
      expect(watch.syncedSnapshots, hasLength(attempts + 1));
      expect(watch.syncedSnapshots.last, live.snapshot);
      expect(live.loads, loads);

      // Once published, a resume only resumes native work.
      await _notificationLifecycle(tester, AppLifecycleState.paused);
      await _notificationLifecycle(tester, AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(watch.resumes, 2);
      expect(watch.syncedSnapshots, hasLength(attempts + 1));
    },
  );

  testWidgets(
    'Settings Sync, a cadence-denied Wear reply and a slot save each publish afresh',
    (tester) async {
      final fixture = _asConnection(
        DashboardSnapshot.fromJsonString(
          File(
            '../../fixtures/snapshots/dashboard_today.json',
          ).readAsStringSync(),
        ),
      );
      // Inside the manual refresh floor, so a Wear tap cannot poll.
      final report = DashboardSnapshot.fromJson({
        ...fixture.toJson(),
        'generatedAt':
            DateTime.now()
                .toUtc()
                .subtract(const Duration(minutes: 1))
                .toIso8601String(),
      });
      final authority = MemoryDataModeAuthority();
      final live = _PublicationRepository(report);
      final watch = _FakeWatchSyncService();
      final store = _MemoryWatchRingStore();
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          modeAuthority: authority,
          watchSyncService: watch,
          watchRingPreferenceStore: store,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();
      var sent = watch.syncedSnapshots.length;
      expect(sent, isPositive);
      final loads = live.loads;
      final polls = live.livePolls.length;

      // Each trigger is a separate native submission, so Android allocates a
      // fresh order above any late headless publication.
      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Send to watch'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.drag(find.byType(Scrollable).first, const Offset(0, -160));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Sync'));
      await tester.pumpAndSettle();
      expect(find.text('Watch summary queued'), findsOneWidget);
      expect(watch.syncedSnapshots, hasLength(++sent));
      expect(watch.syncedSnapshots.last, same(report));
      expect(watch.resumes, 0);

      watch.receive!(_legacyWatchIntent(authority.state));
      await tester.pumpAndSettle();
      expect(watch.syncedSnapshots, hasLength(++sent));
      expect(watch.syncedSnapshots.last, same(report));
      expect(live.loads, loads);
      expect(live.livePolls, hasLength(polls));

      await tester.tap(find.text('Watchface'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Anthropic'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      // Anthropic Platform declares no Today, whatever spend it carries.
      expect(find.widgetWithText(CheckboxListTile, 'Today'), findsNothing);
      await tester.tap(
        find.widgetWithText(CheckboxListTile, 'Week').hitTestable().first,
      );
      await tester.pumpAndSettle();
      expect(store.value.selectedIds, isNotNull);
      expect(watch.syncedSnapshots.length, greaterThan(sent));
      expect(watch.syncedPreferences.last.selectedIds, store.value.selectedIds);
      expect(live.livePolls, hasLength(polls));
    },
  );

  testWidgets(
    'a ring save between a widget commit and its first delivery republishes the launcher',
    (tester) async {
      final report = _asConnection(
        DashboardSnapshot.fromJsonString(
          File(
            '../../fixtures/snapshots/dashboard_today.json',
          ).readAsStringSync(),
        ),
      );
      final live = _PublicationRepository(report);
      final watch = _FakeWatchSyncService();
      final store = _MemoryWatchRingStore();
      // A native authority: each save settles a newer shared revision.
      final launcher = _FakePhoneWidgetSyncService()..settingsRevision = 0;
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          modeAuthority: MemoryDataModeAuthority(),
          watchSyncService: watch,
          watchRingPreferenceStore: store,
          phoneWidgetPreferenceStore: _MemoryPhoneWidgetStore(),
          phoneWidgetSyncService: launcher,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();
      // The startup frame is committed; native has not delivered it yet.
      final committed = launcher.syncedSnapshots.length;
      expect(committed, isPositive);
      final saves = launcher.settingsSaves;
      final loads = live.loads;

      await tester.tap(find.text('Watchface'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Anthropic'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      // Anthropic Platform declares no Today, whatever spend it carries.
      expect(find.widgetWithText(CheckboxListTile, 'Today'), findsNothing);
      await tester.tap(
        find.widgetWithText(CheckboxListTile, 'Week').hitTestable().first,
      );
      await tester.pumpAndSettle();

      // The ring-only save advanced the shared revision, which retires that
      // frame; the launcher gets a replacement under it without a new load.
      expect(launcher.settingsSaves, saves + 1);
      expect(watch.syncedPreferences.last.selectedIds, store.value.selectedIds);
      expect(launcher.syncedSnapshots, hasLength(committed + 1));
      expect(launcher.syncedSnapshots.last, same(report));
      expect(
        launcher.syncedInputs.last?.settingsRevision,
        launcher.settingsRevision,
      );
      expect(live.loads, loads);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a launcher-only edit under a native authority keeps the watch summary',
    (tester) async {
      final report = _asConnection(
        DashboardSnapshot.fromJsonString(
          File(
            '../../fixtures/snapshots/dashboard_today.json',
          ).readAsStringSync(),
        ),
      );
      final live = _PublicationRepository(report);
      final watch = _FakeWatchSyncService();
      final preferences = _MemoryPhoneWidgetStore();
      // A native authority: each save settles a newer shared revision. A
      // launcher-only one keeps the watch item and its send authority.
      final launcher = _FakePhoneWidgetSyncService()..settingsRevision = 0;
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          modeAuthority: MemoryDataModeAuthority(),
          watchSyncService: watch,
          phoneWidgetPreferenceStore: preferences,
          phoneWidgetSyncService: launcher,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();
      final sent = watch.syncedSnapshots.length;
      expect(sent, isPositive);
      final committed = launcher.syncedSnapshots.length;
      final saves = launcher.settingsSaves;
      final loads = live.loads;

      await tester.tap(find.text('Widget'));
      await tester.pumpAndSettle();
      // Anthropic Platform declares no Today, whatever spend it carries.
      expect(find.widgetWithText(CheckboxListTile, 'Today'), findsNothing);
      final week = find.widgetWithText(CheckboxListTile, 'Week').first;
      await tester.ensureVisible(week);
      await tester.tap(week);
      await tester.pumpAndSettle();

      // Only the launcher publishes under the settled revision, without a
      // new load; an identical watch summary would only churn its order.
      expect(launcher.settingsSaves, saves + 1);
      expect(launcher.watchSaves.last, isFalse);
      expect(watch.syncedSnapshots, hasLength(sent));
      expect(launcher.syncedSnapshots, hasLength(committed + 1));
      expect(launcher.syncedSnapshots.last, same(report));
      expect(
        launcher.syncedInputs.last?.settingsRevision,
        launcher.settingsRevision,
      );
      expect(live.loads, loads);

      // A later owner request is answered from the same accepted load.
      watch.receive!(const WatchRefreshIntent.resend());
      await tester.pumpAndSettle();
      expect(watch.syncedSnapshots, hasLength(sent + 1));
      expect(watch.syncedSnapshots.last, same(report));
      expect(live.loads, loads);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a launcher-only edit over invalid ring choices leaves the watch item answerable',
    (tester) async {
      final live = _PublicationRepository(_threePairDashboard(fableUsed: null));
      final watch = _FakeWatchSyncService();
      // Choices beyond capacity build no watch replacement.
      final rings =
          _MemoryWatchRingStore()
            ..value = const WatchRingPreferences(
              selectedIds: [
                codexPlanRingId,
                codexSparkRingId,
                cursorOwnPoolId,
                cursorOtherPoolId,
                claudePlanRingId,
                claudeFableRingId,
              ],
            );
      final launcher = _FakePhoneWidgetSyncService()..settingsRevision = 0;
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          modeAuthority: MemoryDataModeAuthority(),
          watchSyncService: watch,
          watchRingPreferenceStore: rings,
          phoneWidgetPreferenceStore: _MemoryPhoneWidgetStore(),
          phoneWidgetSyncService: launcher,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();
      expect(watch.syncedSnapshots, isEmpty);
      final loads = live.loads;
      final resumes = watch.resumes;

      await tester.tap(find.text('Widget'));
      await tester.pumpAndSettle();
      // Plan sources declare no budget periods, whatever spend they carry.
      expect(find.widgetWithText(CheckboxListTile, 'Today'), findsNothing);
      final models = find.widgetWithText(CheckboxListTile, 'Cursor Models');
      await tester.ensureVisible(models);
      await tester.tap(models);
      await tester.pumpAndSettle();

      // The save leaves the durable watch item alone, so native still answers
      // Wear's owner proof for it; nothing replaces it, and pending native
      // work resumes.
      expect(launcher.watchSaves.last, isFalse);
      expect(watch.syncedSnapshots, isEmpty);
      expect(watch.resumes, greaterThan(resumes));
      expect(live.loads, loads);

      // A later owner request queues nothing either, without a new load.
      watch.receive!(const WatchRefreshIntent.resend());
      await tester.pumpAndSettle();
      expect(watch.syncedSnapshots, isEmpty);
      expect(live.loads, loads);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a launcher-only edit with unread ring choices publishes the Demo acceptance',
    (tester) async {
      final watch = _FakeWatchSyncService();
      // The saved ring choices cannot be read, so no watch summary builds.
      final rings = _MemoryWatchRingStore();
      rings.beforeRead = () async => throw StateError('Storage unavailable');
      final launcher = _FakePhoneWidgetSyncService()..settingsRevision = 0;
      await tester.pumpWidget(
        WardPulseApp(
          repository: _PublicationRepository(_alertTestSnapshot()),
          modeAuthority: MemoryDataModeAuthority(mode: DataMode.demo),
          watchSyncService: watch,
          watchRingPreferenceStore: rings,
          phoneWidgetPreferenceStore: _MemoryPhoneWidgetStore(),
          phoneWidgetSyncService: launcher,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();
      expect(watch.syncedSnapshots, isEmpty);
      final committed = launcher.syncedSnapshots.length;

      await tester.tap(find.text('Widget'));
      await tester.pumpAndSettle();
      await tester
          .widget<WidgetScreen>(find.byType(WidgetScreen))
          .onPreferencesChanged(
            (_) => const PhoneWidgetPreferences(selectedIds: []),
          );
      await tester.pumpAndSettle();

      // The watch is unavailable rather than superseded, so the Demo
      // acceptance publishes the edit; Demo has no retained rows to read.
      expect(launcher.watchSaves.last, isFalse);
      expect(launcher.syncedSnapshots, hasLength(committed + 1));
      expect(launcher.syncedSnapshots.last.accounts, isEmpty);
      expect(launcher.syncedPreferences.last.selectedIds, isEmpty);
      expect(
        launcher.syncedInputs.last?.settingsRevision,
        launcher.settingsRevision,
      );
      expect(watch.syncedSnapshots, isEmpty);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a failed ring write that native settled replaces both surfaces under its revision',
    (tester) async {
      final report = _asConnection(
        DashboardSnapshot.fromJsonString(
          File(
            '../../fixtures/snapshots/dashboard_today.json',
          ).readAsStringSync(),
        ),
      );
      final live = _PublicationRepository(report);
      final watch = _FakeWatchSyncService();
      final revisions = <int?>[];
      watch.onSync = (_) {
        revisions.add(PhoneWidgetPublicationInput.current?.settingsRevision);
      };
      final store = _MemoryWatchRingStore();
      final launcher = _FakePhoneWidgetSyncService()..settingsRevision = 0;
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          modeAuthority: MemoryDataModeAuthority(),
          watchSyncService: watch,
          watchRingPreferenceStore: store,
          phoneWidgetPreferenceStore: _MemoryPhoneWidgetStore(),
          phoneWidgetSyncService: launcher,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();
      final sent = watch.syncedSnapshots.length;
      final committed = launcher.syncedSnapshots.length;
      final saved = store.value;
      final loads = live.loads;
      // Secure storage refuses the write once native retired both surfaces.
      store.beforeWrite = (_) async => throw StateError('Storage unavailable');

      await tester.tap(find.text('Watchface'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Anthropic'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      // Anthropic Platform declares no Today, whatever spend it carries.
      expect(find.widgetWithText(CheckboxListTile, 'Today'), findsNothing);
      await tester.tap(
        find.widgetWithText(CheckboxListTile, 'Week').hitTestable().first,
      );
      await tester.pumpAndSettle();

      // The choices in force replace both surfaces under the settled
      // revision, without a new load.
      expect(launcher.settingsRevision, 1);
      expect(store.value, same(saved));
      expect(watch.syncedSnapshots, hasLength(sent + 1));
      expect(watch.syncedSnapshots.last, same(report));
      expect(watch.syncedPreferences.last, same(saved));
      expect(revisions.last, 1);
      expect(launcher.syncedSnapshots, hasLength(committed + 1));
      expect(launcher.syncedSnapshots.last, same(report));
      expect(launcher.syncedInputs.last?.settingsRevision, 1);
      expect(live.loads, loads);

      // Later sends carry the settled revision too.
      watch.receive!(const WatchRefreshIntent.resend());
      await tester.pumpAndSettle();
      expect(watch.syncedSnapshots, hasLength(sent + 2));
      expect(revisions.last, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a failed ring write overlapping a launcher-only save is replaced once that save settles',
    (tester) async {
      final report = _asConnection(
        DashboardSnapshot.fromJsonString(
          File(
            '../../fixtures/snapshots/dashboard_today.json',
          ).readAsStringSync(),
        ),
      );
      final live = _PublicationRepository(report);
      final watch = _FakeWatchSyncService();
      final revisions = <int?>[];
      watch.onSync = (_) {
        revisions.add(PhoneWidgetPublicationInput.current?.settingsRevision);
      };
      final rings = _MemoryWatchRingStore();
      final launcherChoices = _MemoryPhoneWidgetStore();
      final launcher = _FakePhoneWidgetSyncService()..settingsRevision = 0;
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          modeAuthority: MemoryDataModeAuthority(),
          watchSyncService: watch,
          watchRingPreferenceStore: rings,
          phoneWidgetPreferenceStore: launcherChoices,
          phoneWidgetSyncService: launcher,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();
      final sent = watch.syncedSnapshots.length;
      final committed = launcher.syncedSnapshots.length;
      final saved = rings.value;
      final loads = live.loads;
      final launcherWrite = Completer<void>();
      final ringWrite = Completer<void>();
      launcherChoices.beforeWrite = (_) => launcherWrite.future;
      rings.beforeWrite = (_) => ringWrite.future;

      // A launcher-only save is in flight when a ring save begins.
      await tester.tap(find.text('Widget'));
      await tester.pumpAndSettle();
      final saves = launcher.watchSaves.length;
      final screen = tester.widget<WidgetScreen>(find.byType(WidgetScreen));
      final launcherSave = screen.onPreferencesChanged(
        (_) => const PhoneWidgetPreferences(selectedIds: []),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Watchface'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Anthropic'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      // Anthropic Platform declares no Today, whatever spend it carries.
      expect(find.widgetWithText(CheckboxListTile, 'Today'), findsNothing);
      await tester.tap(
        find.widgetWithText(CheckboxListTile, 'Week').hitTestable().first,
      );
      await tester.pumpAndSettle();
      expect(launcher.watchSaves.sublist(saves), [false, true]);

      // The ring write fails while the launcher save is still in flight, so
      // no revision settles for it yet.
      ringWrite.completeError(StateError('Storage unavailable'));
      await tester.pumpAndSettle();
      expect(watch.syncedSnapshots, hasLength(sent));

      // The launcher save settles the revision and replaces the watch item
      // the ring save retired too, from the same acceptance.
      launcherWrite.complete();
      await launcherSave;
      await tester.pumpAndSettle();
      expect(launcher.settingsRevision, 2);
      expect(rings.value, same(saved));
      expect(watch.syncedSnapshots, hasLength(sent + 1));
      expect(watch.syncedSnapshots.last, same(report));
      expect(watch.syncedPreferences.last, same(saved));
      expect(revisions.last, 2);
      expect(launcher.syncedSnapshots, hasLength(committed + 1));
      expect(launcher.syncedSnapshots.last, same(report));
      expect(launcher.syncedPreferences.last.selectedIds, isEmpty);
      expect(launcher.syncedInputs.last?.settingsRevision, 2);
      expect(live.loads, loads);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'an unchanged alert-rule save overlapping a launcher-only save is replaced once that save settles',
    (tester) async {
      final source = _alertTestSnapshot();
      final repository = _PublicationRepository(source);
      final watch = _FakeWatchSyncService();
      final revisions = <int?>[];
      watch.onSync = (_) {
        revisions.add(PhoneWidgetPublicationInput.current?.settingsRevision);
      };
      final launcherChoices = _MemoryPhoneWidgetStore();
      // The Dashboard's load read native's settled revision 0.
      final launcher =
          _FakePhoneWidgetSyncService()
            ..settingsRevision = 0
            ..input = const PhoneWidgetPublicationInput(settingsRevision: 0);
      await tester.pumpWidget(
        WardPulseApp(
          repository: repository,
          modeAuthority: MemoryDataModeAuthority(),
          alertThresholdStore: _MemoryAlertThresholdStore(),
          watchSyncService: watch,
          phoneWidgetPreferenceStore: launcherChoices,
          phoneWidgetSyncService: launcher,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();
      expect(watch.syncedSnapshots, [source]);
      final committed = launcher.syncedSnapshots.length;
      final loads = repository.loads;
      final launcherWrite = Completer<void>();
      launcherChoices.beforeWrite = (_) => launcherWrite.future;

      // A launcher-only save is in flight when the alert-rule save runs.
      await tester.tap(find.text('Widget'));
      await tester.pumpAndSettle();
      final launcherSave = tester
          .widget<WidgetScreen>(find.byType(WidgetScreen))
          .onPreferencesChanged(
            (_) => const PhoneWidgetPreferences(selectedIds: []),
          );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Providers'));
      await tester.pumpAndSettle();
      // Native retires the watch item but settles no revision while the
      // launcher save is in flight, and the save's ownership check cannot
      // complete; the unchanged rules mark nothing owed.
      repository.beforeValidation = () {
        repository.beforeValidation = null;
        throw StateError('Ownership unavailable');
      };
      await tester
          .widget<ProvidersScreen>(find.byType(ProvidersScreen))
          .onAlertThresholdsChanged((current) => current);
      await tester.pumpAndSettle();
      expect(watch.syncedSnapshots, [source]);

      // The launcher save settles the revision and replaces the watch item
      // the alert-rule save retired too, from the same acceptance.
      launcherWrite.complete();
      await launcherSave;
      await tester.pumpAndSettle();
      expect(launcher.settingsRevision, 2);
      expect(watch.syncedSnapshots, [source, source]);
      expect(revisions.last, 2);
      expect(launcher.syncedSnapshots, hasLength(committed + 1));
      expect(launcher.syncedInputs.last?.settingsRevision, 2);
      expect(repository.loads, loads);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a send finishing after an overlapping ring save failed leaves the watch owed to the save that settles',
    (tester) async {
      final report = _asConnection(
        DashboardSnapshot.fromJsonString(
          File(
            '../../fixtures/snapshots/dashboard_today.json',
          ).readAsStringSync(),
        ),
      );
      final live = _PublicationRepository(report);
      final watch = _FakeWatchSyncService();
      final revisions = <int?>[];
      watch.onSync = (_) {
        revisions.add(PhoneWidgetPublicationInput.current?.settingsRevision);
      };
      final rings = _MemoryWatchRingStore();
      final launcherChoices = _MemoryPhoneWidgetStore();
      final launcher = _FakePhoneWidgetSyncService()..settingsRevision = 0;
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          modeAuthority: MemoryDataModeAuthority(),
          watchSyncService: watch,
          watchRingPreferenceStore: rings,
          phoneWidgetPreferenceStore: launcherChoices,
          phoneWidgetSyncService: launcher,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();
      final sent = watch.syncedSnapshots.length;
      final saved = rings.value;

      // A resend's put was leased before the saves below begin; it finishes
      // after them.
      final leased = Completer<void>();
      var held = false;
      watch.beforeSync = () async {
        if (held) return;
        held = true;
        await leased.future;
      };
      watch.receive!(const WatchRefreshIntent.resend());
      await tester.pumpAndSettle();
      expect(held, isTrue);

      // A launcher-only save is in flight when a ring save begins and fails,
      // so no revision settles for the ring save.
      final launcherWrite = Completer<void>();
      final ringWrite = Completer<void>();
      launcherChoices.beforeWrite = (_) => launcherWrite.future;
      rings.beforeWrite = (_) => ringWrite.future;
      await tester.tap(find.text('Widget'));
      await tester.pumpAndSettle();
      final launcherSave = tester
          .widget<WidgetScreen>(find.byType(WidgetScreen))
          .onPreferencesChanged(
            (_) => const PhoneWidgetPreferences(selectedIds: []),
          );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Watchface'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Anthropic'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      // Anthropic Platform declares no Today, whatever spend it carries.
      expect(find.widgetWithText(CheckboxListTile, 'Today'), findsNothing);
      await tester.tap(
        find.widgetWithText(CheckboxListTile, 'Week').hitTestable().first,
      );
      await tester.pumpAndSettle();
      ringWrite.completeError(StateError('Storage unavailable'));
      await tester.pumpAndSettle();

      // The leased send completes, but its input predates the ring save, so
      // it cannot cover the item that save retired.
      leased.complete();
      await tester.pumpAndSettle();
      expect(watch.syncedSnapshots, hasLength(sent + 1));

      // The launcher save settles the revision and replaces the watch item.
      launcherWrite.complete();
      await launcherSave;
      await tester.pumpAndSettle();
      expect(launcher.settingsRevision, 2);
      expect(rings.value, same(saved));
      expect(watch.syncedSnapshots, hasLength(sent + 2));
      expect(watch.syncedSnapshots.last, same(report));
      expect(revisions.last, 2);
      expect(launcher.syncedInputs.last?.settingsRevision, 2);
      expect(tester.takeException(), isNull);
    },
  );

  for (final established in [true, false]) {
    testWidgets(
      established
          ? 'a launcher retry from retained input asks Wear state, which adopts a waiting watch item'
          : 'a launcher retry from retained input sends Wear its acceptance when no watch item is established',
      (tester) async {
        final source = _alertTestSnapshot();
        final repository = _PublicationRepository(source);
        final watch = _FakeWatchSyncService();
        final launcher = _FakePhoneWidgetSyncService();
        await tester.pumpWidget(
          WardPulseApp(
            repository: repository,
            modeAuthority: MemoryDataModeAuthority(),
            alertThresholdStore: _MemoryAlertThresholdStore(),
            watchSyncService: watch,
            phoneWidgetPreferenceStore: _MemoryPhoneWidgetStore(),
            phoneWidgetSyncService: launcher,
            applyAlertSettings: (snapshot, _) => snapshot,
          ),
        );
        await tester.pumpAndSettle();
        final sent = watch.syncedSnapshots.length;
        final committed = launcher.syncedSnapshots.length;
        final checks = watch.establishedChecks;
        // Without an established item, such as when the acceptance below
        // retires a headless summary still in flight, Wear is owed it too.
        watch.established = established;

        // Native refuses the launcher-only save's publication, so the
        // launcher retries from retained input under its own accepted load.
        launcher.refusals = 1;
        await tester.tap(find.text('Widget'));
        await tester.pumpAndSettle();
        await tester
            .widget<WidgetScreen>(find.byType(WidgetScreen))
            .onPreferencesChanged(
              (_) => const PhoneWidgetPreferences(selectedIds: []),
            );
        await tester.pumpAndSettle();
        expect(launcher.syncedSnapshots, hasLength(committed + 2));
        expect(launcher.syncedSnapshots.last, same(source));
        expect(repository.cacheOnlyLoads.last, isTrue);

        // That acceptance retired a pending watch item's send authority, so
        // it asks Wear's state once, which adopts and resumes a still-valid
        // item natively; otherwise the same acceptance publishes to Wear.
        expect(watch.establishedChecks, checks + 1);
        if (established) {
          expect(watch.syncedSnapshots, hasLength(sent));
        } else {
          expect(watch.syncedSnapshots, hasLength(sent + 1));
          expect(
            watch.syncedSnapshots.last,
            same(launcher.syncedSnapshots.last),
          );
        }
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'a launcher-only save settling during a retained Wear reply retags its next attempt',
    (tester) async {
      final accepted = _alertTestSnapshot();
      final retained = _alertTestSnapshot(windowLabel: 'Retained');
      final live = _PublicationRepository(accepted);
      final watch = _FakeWatchSyncService();
      // The Dashboard's load reads native's settled revision 0.
      final launcher =
          _FakePhoneWidgetSyncService()
            ..settingsRevision = 0
            ..input = const PhoneWidgetPublicationInput(settingsRevision: 0);
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          modeAuthority: MemoryDataModeAuthority(),
          watchSyncService: watch,
          phoneWidgetPreferenceStore: _MemoryPhoneWidgetStore(),
          phoneWidgetSyncService: launcher,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();
      final sent = watch.syncedSnapshots.length;
      final polls = live.livePolls.length;
      // Native refuses a summary tagged with any but the settled revision.
      final revisions = <int?>[];
      watch.beforeSync = () async {
        revisions.add(PhoneWidgetPublicationInput.current?.settingsRevision);
        if (revisions.last != launcher.settingsRevision) {
          throw const WatchSummarySuperseded();
        }
      };

      // Work elsewhere retired the acceptance, so the reply reads retained
      // input; its first cache read waits.
      final read = Completer<DashboardSnapshot>();
      live.retired = accepted;
      live.snapshot = retained;
      live.response = read.future;
      final loads = live.loads;
      watch.receive!(const WatchRefreshIntent.resend());
      await tester.pump();
      expect(live.loads, loads + 1);

      // A launcher-only save settles a newer revision meanwhile.
      await tester.tap(find.text('Widget'));
      await tester.pumpAndSettle();
      final screen = tester.widget<WidgetScreen>(find.byType(WidgetScreen));
      await screen.onPreferencesChanged(
        (_) => const PhoneWidgetPreferences(selectedIds: []),
      );
      await tester.pumpAndSettle();
      expect(launcher.settingsRevision, 1);

      // The attempt tagged before the save is refused; the next one carries
      // the settled revision and is sent, without a provider poll.
      read.complete(retained);
      await tester.pumpAndSettle();
      expect(revisions, [0, 1]);
      expect(watch.syncedSnapshots, hasLength(sent + 1));
      expect(watch.syncedSnapshots.last, same(retained));
      expect(live.livePolls, hasLength(polls));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a retained Wear resend between a widget commit and its first delivery republishes the launcher',
    (tester) async {
      final accepted = _alertTestSnapshot();
      final retained = _alertTestSnapshot(windowLabel: 'Retained');
      final live = _PublicationRepository(accepted);
      final watch = _FakeWatchSyncService();
      final launcher = _FakePhoneWidgetSyncService();
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          modeAuthority: MemoryDataModeAuthority(),
          watchSyncService: watch,
          phoneWidgetPreferenceStore: _MemoryPhoneWidgetStore(),
          phoneWidgetSyncService: launcher,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();
      final committed = launcher.syncedSnapshots.length;
      expect(committed, isPositive);

      // Work elsewhere retired the acceptance, so the resend reads retained
      // input. Its acceptance retires the first delivery of rows a widget has
      // not received yet, which leaves the launcher unestablished.
      live.retired = accepted;
      live.snapshot = retained;
      launcher.input = const PhoneWidgetPublicationInput(
        load: 7,
        settingsRevision: 0,
        observed: 3,
        established: false,
        awaitingDelivery: true,
      );
      _answerLauncherAuthority(established: false);
      watch.receive!(const WatchRefreshIntent.resend());
      await tester.pumpAndSettle();
      expect(live.cacheOnlyLoads.last, isTrue);
      expect(watch.syncedSnapshots.last, same(retained));
      // The launcher publishes the same accepted input, not a newer load.
      expect(launcher.syncedSnapshots, hasLength(committed + 1));
      expect(launcher.syncedSnapshots.last, same(retained));
      expect(launcher.syncedInputs.last?.load, 7);

      // A launcher that holds its frame needs no replacement.
      final resent = watch.syncedSnapshots.length;
      launcher.input = const PhoneWidgetPublicationInput(
        load: 8,
        settingsRevision: 0,
        observed: 0,
      );
      watch.receive!(const WatchRefreshIntent.resend());
      await tester.pumpAndSettle();
      expect(watch.syncedSnapshots, hasLength(resent + 1));
      expect(watch.syncedSnapshots.last, same(retained));
      expect(launcher.syncedSnapshots, hasLength(committed + 1));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a retained Wear resend over rows committed after its load began republishes the launcher',
    (tester) async {
      final accepted = _alertTestSnapshot();
      final retained = _alertTestSnapshot(windowLabel: 'Retained');
      final live = _PublicationRepository(accepted);
      final watch = _FakeWatchSyncService();
      final launcher = _FakePhoneWidgetSyncService();
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          modeAuthority: MemoryDataModeAuthority(),
          watchSyncService: watch,
          phoneWidgetPreferenceStore: _MemoryPhoneWidgetStore(),
          phoneWidgetSyncService: launcher,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();
      final committed = launcher.syncedSnapshots.length;
      expect(committed, isPositive);

      // The resend's load began with no rows awaiting delivery; another load
      // committed some before the resend's acceptance retired their first
      // delivery, which only native's answer after that acceptance shows.
      live.retired = accepted;
      live.snapshot = retained;
      launcher.input = const PhoneWidgetPublicationInput(
        load: 7,
        settingsRevision: 0,
        observed: 3,
        established: false,
      );
      final trace = <String>[];
      const channel = MethodChannel('app.wardpulse/widget_publication');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        trace.add(call.method);
        switch (call.method) {
          case 'accept':
            return true;
          case 'awaitingDelivery':
            return true;
          case 'established':
            return false;
        }
        throw MissingPluginException();
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      watch.receive!(const WatchRefreshIntent.resend());
      await tester.pumpAndSettle();
      // Native is asked once the resend's acceptance retired the delivery.
      expect(trace, ['accept', 'awaitingDelivery', 'established']);
      expect(watch.syncedSnapshots.last, same(retained));
      // The launcher publishes the same accepted input, not a newer load.
      expect(launcher.syncedSnapshots, hasLength(committed + 1));
      expect(launcher.syncedSnapshots.last, same(retained));
      expect(launcher.syncedInputs.last?.load, 7);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a retained reply whose rules an alert-rule save replaced leaves the launcher frame to that save',
    (tester) async {
      final report = _asConnection(
        DashboardSnapshot.fromJsonString(
          File(
            '../../fixtures/snapshots/dashboard_today.json',
          ).readAsStringSync(),
        ),
      );
      // The report work elsewhere left, which the cache now holds, and the
      // same report evaluated with the saved rules.
      final later = report.generatedAt.add(const Duration(minutes: 5));
      final retained = DashboardSnapshot.fromJson({
        ...report.toJson(),
        'generatedAt': later.toUtc().toIso8601String(),
      });
      final evaluated = DashboardSnapshot.fromJson(retained.toJson());
      final saved = const AlertThresholdPreferences().withConnection(
        ProviderConnections.codexPlan,
        const ConnectionAlertThresholds(plan: AlertPercentThreshold(at: 85)),
      );
      DashboardSnapshot evaluate(
        DashboardSnapshot snapshot,
        AlertThresholdPreferences rules,
      ) {
        if (identical(snapshot, retained) && identical(rules, saved)) {
          return evaluated;
        }
        return snapshot;
      }

      // Native accepts each load; once armed, each acceptance waits.
      var holding = false;
      final held = <Completer<bool>>[];
      const channel = MethodChannel('app.wardpulse/widget_publication');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'accept':
            if (!holding) return true;
            final release = Completer<bool>();
            held.add(release);
            return release.future;
          case 'established':
            return true;
        }
        throw MissingPluginException();
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final live = _PublicationRepository(report);
      final watch = _FakeWatchSyncService();
      final launcher =
          _FakePhoneWidgetSyncService()
            ..settingsRevision = 0
            ..input = const PhoneWidgetPublicationInput(
              load: 7,
              settingsRevision: 0,
              observed: 0,
            );
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          modeAuthority: MemoryDataModeAuthority(),
          watchSyncService: watch,
          watchRingPreferenceStore: _MemoryWatchRingStore(),
          alertThresholdStore: _MemoryAlertThresholdStore(),
          phoneWidgetPreferenceStore: _MemoryPhoneWidgetStore(),
          phoneWidgetSyncService: launcher,
          applyAlertSettings: evaluate,
        ),
      );
      await tester.pumpAndSettle();
      final committed = launcher.syncedSnapshots.length;
      expect(committed, isPositive);
      final polls = live.livePolls.length;

      // Work elsewhere retired the acceptance, so a ring save's reply reads
      // retained input with the current rules; its acceptance waits.
      live.retired = report;
      live.snapshot = retained;
      holding = true;
      await tester.tap(find.text('Watchface'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Anthropic'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      // Anthropic Platform declares no Today, whatever spend it carries.
      expect(find.widgetWithText(CheckboxListTile, 'Today'), findsNothing);
      await tester.tap(
        find.widgetWithText(CheckboxListTile, 'Week').hitTestable().first,
      );
      await tester.pumpAndSettle();
      expect(launcher.settingsRevision, 1);
      expect(held, hasLength(1));

      // An alert-rule save settles a newer revision meanwhile; its own reply
      // reads the same input with the saved rules.
      await tester.tap(find.text('Providers'));
      await tester.pumpAndSettle();
      await tester
          .widget<ProvidersScreen>(find.byType(ProvidersScreen))
          .onAlertThresholdsChanged((_) => saved);
      await tester.pumpAndSettle();
      expect(launcher.settingsRevision, 2);
      expect(held, hasLength(2));

      // Rows built with the replaced rules are refused under any revision,
      // and the launcher stays owed.
      held[0].complete(true);
      await tester.pumpAndSettle();
      expect(launcher.syncedSnapshots, hasLength(committed));

      // The replies made with the saved rules publish both surfaces under
      // the revision that save settled, without a provider poll.
      holding = false;
      for (final release in held.skip(1)) {
        release.complete(true);
      }
      await tester.pumpAndSettle();
      expect(launcher.syncedSnapshots.length, greaterThan(committed));
      expect(
        launcher.syncedSnapshots.skip(committed),
        everyElement(same(evaluated)),
      );
      expect(launcher.syncedInputs.last?.settingsRevision, 2);
      expect(watch.syncedSnapshots.last, same(evaluated));
      expect(live.cacheOnlyLoads.last, isTrue);
      expect(live.livePolls, hasLength(polls));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a retained reply covers the pending publication, so a resume sends nothing more',
    (tester) async {
      final report = _asConnection(
        DashboardSnapshot.fromJsonString(
          File(
            '../../fixtures/snapshots/dashboard_today.json',
          ).readAsStringSync(),
        ),
      );
      final live = _PublicationRepository(report);
      final watch = _FakeWatchSyncService();
      final store = _MemoryWatchRingStore();
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          modeAuthority: MemoryDataModeAuthority(),
          watchSyncService: watch,
          watchRingPreferenceStore: store,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();
      final sent = watch.syncedSnapshots.length;
      expect(sent, isPositive);

      // A newer load accepted in another engine refuses the slot save's send
      // natively, so the retained input answers instead.
      var refusals = 1;
      watch.beforeSync = () async {
        if (refusals == 0) return;
        refusals--;
        throw const WatchSummarySuperseded();
      };
      await tester.tap(find.text('Watchface'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Anthropic'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      // Anthropic Platform declares no Today, whatever spend it carries.
      expect(find.widgetWithText(CheckboxListTile, 'Today'), findsNothing);
      await tester.tap(
        find.widgetWithText(CheckboxListTile, 'Week').hitTestable().first,
      );
      await tester.pumpAndSettle();
      expect(refusals, 0);
      expect(live.cacheOnlyLoads.last, isTrue);
      expect(watch.syncedSnapshots, hasLength(sent + 1));
      expect(watch.syncedPreferences.last.selectedIds, store.value.selectedIds);

      // That reply published what the save left pending; a resume only
      // resumes native work.
      final resumes = watch.resumes;
      await _notificationLifecycle(tester, AppLifecycleState.paused);
      await _notificationLifecycle(tester, AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(watch.resumes, resumes + 1);
      expect(watch.syncedSnapshots, hasLength(sent + 1));
      expect(tester.takeException(), isNull);
    },
  );

  // Work in another engine, such as a headless poll, accepted a newer load
  // after the Dashboard's, so its acceptance can no longer publish a save:
  // its source retired, or, with the source still current, native refuses
  // the older load.
  for (final (save, sourceCurrent) in [
    ('ring', false),
    ('alert-rule', false),
    ('ring', true),
    ('alert-rule', true),
  ]) {
    testWidgets(
      'a $save save over a retired acceptance${sourceCurrent ? ' with a current source' : ''} lands both surfaces under one retained acceptance',
      (tester) async {
        final report = _asConnection(
          DashboardSnapshot.fromJsonString(
            File(
              '../../fixtures/snapshots/dashboard_today.json',
            ).readAsStringSync(),
          ),
        );
        // The report the newer load left, which the cache now holds.
        final later = report.generatedAt.add(const Duration(minutes: 5));
        final retained = DashboardSnapshot.fromJson({
          ...report.toJson(),
          'generatedAt': later.toUtc().toIso8601String(),
        });
        // Native admission as the shared engine applies it: a launcher ticket
        // or watch summary is admitted only under the newest accepted load
        // and the settled settings revision.
        var loads = 0;
        var acceptedLoad = 0;
        var settingsRevision = 0;
        final watchSends = <(int, int, Object?)>[];
        final launcherTickets = <(int, int)>[];
        final refused = <String>[];
        const publicationChannel = MethodChannel(
          'app.wardpulse/widget_publication',
        );
        const launcherChannel = MethodChannel('home_widget');
        const watchChannel = MethodChannel('app.wardpulse/watch_sync');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        Future<Object?> publication(MethodCall call) async {
          switch (call.method) {
            case 'beginLoad':
              return {
                'load': ++loads,
                'settingsRevision': settingsRevision,
                'observed': 0,
                'established': true,
              };
            case 'accept':
              final accepted = (call.arguments as Map)['load'] as int;
              if (accepted < acceptedLoad) {
                refused.add('accept');
                return false;
              }
              acceptedLoad = accepted;
              return true;
            case 'established':
              return true;
            case 'beginSettingsWrite':
              return settingsRevision;
            case 'finishSettingsWrite':
              return ++settingsRevision;
            case 'issue':
              final arguments = call.arguments as Map;
              final load = arguments['load'];
              final revision = arguments['settingsRevision'];
              if (load != acceptedLoad || revision != settingsRevision) {
                refused.add('issue');
                return null;
              }
              launcherTickets.add((load as int, revision as int));
              return launcherTickets.length;
            case 'publish':
            case 'updateWidget':
              return true;
          }
          throw MissingPluginException();
        }

        Future<Object?> watchSync(MethodCall call) async {
          switch (call.method) {
            case 'resumeWatchSummary':
              return null;
            case 'watchSummaryEstablished':
              return true;
            case 'syncWatchSummary':
              final arguments = call.arguments as Map;
              final load = arguments['load'];
              final revision = arguments['settingsRevision'];
              if (load != acceptedLoad || revision != settingsRevision) {
                refused.add('watch');
                throw PlatformException(code: 'watch_summary_superseded');
              }
              final payload = arguments['payload'];
              watchSends.add((load as int, revision as int, payload));
              return null;
          }
          throw MissingPluginException();
        }

        messenger.setMockMethodCallHandler(publicationChannel, publication);
        messenger.setMockMethodCallHandler(launcherChannel, publication);
        messenger.setMockMethodCallHandler(watchChannel, watchSync);
        addTearDown(() {
          for (final channel in [
            publicationChannel,
            launcherChannel,
            watchChannel,
          ]) {
            messenger.setMockMethodCallHandler(channel, null);
          }
        });
        final live = _PublicationRepository(report);
        await tester.pumpWidget(
          WardPulseApp(
            repository: live,
            modeAuthority: MemoryDataModeAuthority(),
            watchRingPreferenceStore: _MemoryWatchRingStore(),
            alertThresholdStore: _MemoryAlertThresholdStore(),
            phoneWidgetPreferenceStore: _MemoryPhoneWidgetStore(),
            phoneWidgetSyncService: HomeWidgetPhoneWidgetSyncService(
              coordinator: PhoneWidgetSyncCoordinator(
                write: HomeWidgetPhoneWidgetSyncService.writeHomeWidgetPayload,
              ),
            ),
            applyAlertSettings: (snapshot, _) => snapshot,
          ),
        );
        await tester.pumpAndSettle();
        expect(watchSends, isNotEmpty);
        expect(launcherTickets, isNotEmpty);
        expect(refused, isEmpty);
        if (sourceCurrent) {
          // The newer load left the cache as it was.
          acceptedLoad = ++loads;
        } else {
          live.retired = report;
          live.snapshot = retained;
        }
        final began = loads;
        final sent = watchSends.length;
        final issued = launcherTickets.length;
        final polls = live.livePolls.length;
        if (save == 'ring') {
          await tester.tap(find.text('Watchface'));
          await tester.pumpAndSettle();
          await tester.scrollUntilVisible(
            find.text('Anthropic'),
            200,
            scrollable: find.byType(Scrollable).first,
          );
          // Anthropic Platform declares no Today, whatever spend it carries.
          expect(find.widgetWithText(CheckboxListTile, 'Today'), findsNothing);
          await tester.tap(
            find.widgetWithText(CheckboxListTile, 'Week').hitTestable().first,
          );
        } else {
          await tester.tap(find.text('Providers'));
          await tester.pumpAndSettle();
          await tester
              .widget<ProvidersScreen>(find.byType(ProvidersScreen))
              .onAlertThresholdsChanged(
                (current) => current.withConnection(
                  ProviderConnections.codexPlan,
                  const ConnectionAlertThresholds(
                    plan: AlertPercentThreshold(at: 85),
                  ),
                ),
              );
        }
        await tester.pumpAndSettle();

        // The save retired both natively. One retained acceptance replaces
        // them under the settled revision, so neither retires the other; only
        // Wear's sends from the older load are refused.
        expect(settingsRevision, 1);
        expect(loads, began + 1);
        if (sourceCurrent) {
          expect(refused, isNotEmpty);
          expect(refused, everyElement('watch'));
        } else {
          expect(refused, isEmpty);
        }
        expect(watchSends, hasLength(sent + 1));
        final (load, revision, payload) = watchSends.last;
        expect((load, revision), (loads, 1));
        final cached = sourceCurrent ? report : retained;
        expect(
          jsonDecode(payload as String)['generatedAt'],
          cached.generatedAt.toUtc().toIso8601String(),
        );
        expect(launcherTickets, hasLength(issued + 1));
        expect(launcherTickets.last, (loads, 1));
        expect(live.cacheOnlyLoads.last, isTrue);
        expect(live.livePolls, hasLength(polls));
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'a refresh whose source retires after its native acceptance republishes both surfaces',
    (tester) async {
      final source = _alertTestSnapshot();
      final retained = _alertTestSnapshot(windowLabel: 'Retained');
      final repository = _PublicationRepository(source);
      final watch = _FakeWatchSyncService();
      final launcher =
          _FakePhoneWidgetSyncService()
            ..input = const PhoneWidgetPublicationInput(
              load: 7,
              settingsRevision: 0,
              observed: 0,
            );
      // Native accepts each load. Once armed, a headless poll writes the
      // cache just after the refresh's acceptance wins, so native refuses
      // that poll's own acceptance and publications.
      var headlessWrite = false;
      const channel = MethodChannel('app.wardpulse/widget_publication');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        switch (call.method) {
          case 'accept':
            if (headlessWrite) {
              headlessWrite = false;
              repository.retired = source;
              repository.snapshot = retained;
            }
            return true;
          case 'established':
            return true;
        }
        throw MissingPluginException();
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await tester.pumpWidget(
        WardPulseApp(
          repository: repository,
          modeAuthority: MemoryDataModeAuthority(),
          watchSyncService: watch,
          phoneWidgetSyncService: launcher,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();
      expect(watch.syncedSnapshots, [source]);
      expect(launcher.syncedSnapshots, [source]);
      final loads = repository.loads;
      final polls = repository.livePolls.length;

      headlessWrite = true;
      await tester.tap(find.byTooltip('Refresh'));
      await tester.pumpAndSettle();

      // The refresh's ownership recheck fails after native accepted it. One
      // cache-only retained read replaces both with the headless report,
      // without another provider poll.
      expect(headlessWrite, isFalse);
      expect(repository.loads, loads + 2);
      expect(repository.cacheOnlyLoads.last, isTrue);
      expect(repository.livePolls, hasLength(polls + 1));
      expect(watch.syncedSnapshots, [source, retained]);
      expect(launcher.syncedSnapshots, [source, retained]);
      expect(launcher.syncedInputs.last?.load, 7);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'the production sender hands each trigger its accepted load and settings to native admission',
    (tester) async {
      final fixture = _asConnection(
        DashboardSnapshot.fromJsonString(
          File(
            '../../fixtures/snapshots/dashboard_today.json',
          ).readAsStringSync(),
        ),
      );
      // Inside the manual refresh floor, so a Wear tap cannot poll.
      final report = DashboardSnapshot.fromJson({
        ...fixture.toJson(),
        'generatedAt':
            DateTime.now()
                .toUtc()
                .subtract(const Duration(minutes: 1))
                .toIso8601String(),
      });
      // Native admission as the shared engine applies it: a summary is
      // ordered only under the newest accepted load and the settled settings
      // revision it was built from; anything else is superseded.
      var loads = 0;
      var acceptedLoad = 0;
      var settingsRevision = 0;
      var sequence = 0;
      final admitted = <({int sequence, int load, int settingsRevision})>[];
      final refused = <Map<Object?, Object?>>[];
      Completer<void>? holdAdmission;
      final heldBeforeAdmission = <Map<Object?, Object?>>[];
      const publicationChannel = MethodChannel(
        'app.wardpulse/widget_publication',
      );
      const launcherChannel = MethodChannel('home_widget');
      const watchChannel = MethodChannel('app.wardpulse/watch_sync');
      const refreshChannel = MethodChannel('app.wardpulse/watch_refresh');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      Future<Object?> publication(MethodCall call) async {
        switch (call.method) {
          case 'beginLoad':
            return {
              'load': ++loads,
              'settingsRevision': settingsRevision,
              'observed': 0,
              'established': true,
            };
          case 'accept':
            final load = (call.arguments as Map)['load'] as int;
            if (load < acceptedLoad) return false;
            acceptedLoad = load;
            return true;
          case 'established':
            return true;
          case 'beginSettingsWrite':
            return settingsRevision;
          case 'finishSettingsWrite':
            return ++settingsRevision;
          case 'issue':
            return ++sequence;
          case 'publish':
          case 'updateWidget':
            return true;
        }
        throw MissingPluginException();
      }

      Future<Object?> watchSync(MethodCall call) async {
        switch (call.method) {
          case 'resumeWatchSummary':
            return null;
          case 'watchSummaryEstablished':
            return true;
          case 'syncWatchSummary':
            final arguments = call.arguments as Map<Object?, Object?>;
            final gate = holdAdmission;
            if (gate != null) {
              holdAdmission = null;
              heldBeforeAdmission.add(arguments);
              await gate.future;
            }
            final load = arguments['load'];
            final revision = arguments['settingsRevision'];
            if (load != acceptedLoad || revision != settingsRevision) {
              refused.add(arguments);
              throw PlatformException(code: 'watch_summary_superseded');
            }
            admitted.add((
              sequence: ++sequence,
              load: load as int,
              settingsRevision: revision as int,
            ));
            return null;
        }
        throw MissingPluginException();
      }

      messenger.setMockMethodCallHandler(publicationChannel, publication);
      messenger.setMockMethodCallHandler(launcherChannel, publication);
      messenger.setMockMethodCallHandler(watchChannel, watchSync);
      messenger.setMockMethodCallHandler(refreshChannel, (_) async => null);
      addTearDown(() {
        for (final channel in [
          publicationChannel,
          launcherChannel,
          watchChannel,
          refreshChannel,
        ]) {
          messenger.setMockMethodCallHandler(channel, null);
        }
      });
      final authority = MemoryDataModeAuthority();
      final live = _PublicationRepository(report);
      final store = _MemoryWatchRingStore();
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          modeAuthority: authority,
          watchRingPreferenceStore: store,
          applyAlertSettings: (snapshot, _) => snapshot,
          phoneWidgetPreferenceStore: _MemoryPhoneWidgetStore(),
          phoneWidgetSyncService: HomeWidgetPhoneWidgetSyncService(
            coordinator: PhoneWidgetSyncCoordinator(
              write: HomeWidgetPhoneWidgetSyncService.writeHomeWidgetPayload,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(admitted, isNotEmpty);
      expect(refused, isEmpty);
      final load = acceptedLoad;
      expect(load, isPositive);
      expect(admitted.last.load, load);
      final loaded = live.loads;
      final polls = live.livePolls.length;
      var sent = admitted.length;

      // Explicit Settings Sync: the same accepted load, a fresh order.
      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Send to watch'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.drag(find.byType(Scrollable).first, const Offset(0, -160));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Sync'));
      await tester.pumpAndSettle();
      expect(find.text('Watch summary queued'), findsOneWidget);
      expect(admitted, hasLength(++sent));
      expect(admitted.last.load, load);
      expect(admitted.last.settingsRevision, 0);

      // A cadence-denied Wear reply, delivered as native delivers it.
      final state = authority.state;
      await messenger.handlePlatformMessage(
        refreshChannel.name,
        refreshChannel.codec.encodeMethodCall(
          MethodCall('watchRefreshRequested', {
            'kind': 'refresh',
            'installId': state.installId,
            'generation': state.generation,
            'mode': state.mode.name,
            'requestId': 'cadence-tap',
          }),
        ),
        (_) {},
      );
      await tester.pumpAndSettle();
      expect(admitted, hasLength(++sent));
      expect(admitted.last.load, load);
      expect(admitted.last.settingsRevision, 0);
      expect(live.loads, loaded);
      expect(live.livePolls, hasLength(polls));

      // Headless work read the ring choice before the save and reaches the
      // sender with its claim; native holds it before admission.
      holdAdmission = Completer<void>();
      final release = holdAdmission!;
      Object? headless;
      const sender = MethodChannelWatchSyncService();
      final claim = PhoneWidgetPublicationInput(
        load: load,
        settingsRevision: 0,
      );
      final read = store.value;
      unawaited(
        claim
            .run(() => sender.sync(report, read))
            .then<void>(
              (_) => headless = 'admitted',
              onError: (Object error) {
                headless = error;
              },
            ),
      );
      await tester.pump();
      expect(heldBeforeAdmission.single['settingsRevision'], 0);

      // A slot save settles a new revision and publishes the same snapshot
      // under it, above the held one.
      await tester.tap(find.text('Watchface'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Anthropic'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      // Anthropic Platform declares no Today, whatever spend it carries.
      expect(find.widgetWithText(CheckboxListTile, 'Today'), findsNothing);
      await tester.tap(
        find.widgetWithText(CheckboxListTile, 'Week').hitTestable().first,
      );
      await tester.pumpAndSettle();
      expect(settingsRevision, 1);
      expect(admitted, hasLength(++sent));
      expect(admitted.last.load, load);
      expect(admitted.last.settingsRevision, 1);

      // Released after the save, the older headless summary is refused.
      release.complete();
      await tester.pumpAndSettle();
      expect(headless, isA<WatchSummarySuperseded>());
      expect(refused.single['settingsRevision'], 0);
      expect(admitted, hasLength(sent));

      // Each trigger took a fresh, increasing order for the same snapshot.
      final orders = [for (final entry in admitted) entry.sequence];
      expect(orders, [...orders]..sort());
      expect(orders.toSet(), hasLength(orders.length));
      expect(live.livePolls, hasLength(polls));
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a Wear reply reads again when work outside the Dashboard retires its proof',
    (tester) async {
      final accepted = _alertTestSnapshot();
      final retained = _alertTestSnapshot(windowLabel: 'Retained');
      final live = _PublicationRepository(accepted);
      final watch = _FakeWatchSyncService();
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          modeAuthority: MemoryDataModeAuthority(),
          watchSyncService: watch,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();
      live.retired = accepted;
      live.snapshot = retained;
      // Headless work replaces the first cache read before it is proven.
      live.staleValidations = 1;
      watch.receive!(const WatchRefreshIntent.resend());
      await tester.pumpAndSettle();
      expect(live.staleValidations, 0);
      expect(live.cacheOnlyLoads, [false, true, true]);
      expect(watch.syncedSnapshots.last, same(retained));
      expect(
        tester
            .widget<DashboardScreen>(find.byType(DashboardScreen))
            .snapshot
            .accounts
            .first
            .allowances
            .single
            .label,
        'Window A',
      );
    },
  );

  testWidgets(
    'a Wear resend answers once a newer load settles while an older one is held',
    (tester) async {
      final live = _PublicationRepository(_alertTestSnapshot());
      final watch = _FakeWatchSyncService();
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          modeAuthority: MemoryDataModeAuthority(),
          watchSyncService: watch,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();
      final older = Completer<DashboardSnapshot>();
      final newer = Completer<DashboardSnapshot>();
      final report = _alertTestSnapshot(windowLabel: 'New refresh');
      try {
        live.response = older.future;
        await tester.tap(find.byTooltip('Refresh'));
        await tester.pump();
        watch.receive!(const WatchRefreshIntent.resend());
        await tester.pump();
        live.response = newer.future;
        await tester.tap(find.byTooltip('Refresh'));
        await tester.pump();
        final sent = watch.syncedSnapshots.length;
        newer.complete(report);
        await tester.pumpAndSettle();
        expect(older.isCompleted, isFalse);
        // Ordinary publication and the pending reply both carry the newer
        // report while the older load is still held.
        expect(watch.syncedSnapshots, hasLength(sent + 2));
        expect(watch.syncedSnapshots[sent], same(report));
        expect(watch.syncedSnapshots[sent + 1], same(report));
      } finally {
        if (!older.isCompleted) older.complete(live.snapshot);
        if (!newer.isCompleted) newer.complete(report);
        await tester.pumpAndSettle();
      }
      expect(live.cacheOnlyLoads, [false, false, false]);
    },
  );

  testWidgets(
    'a Wear fallback yields to a load started during its mode proof',
    (tester) async {
      final accepted = _alertTestSnapshot();
      final report = _alertTestSnapshot(windowLabel: 'New refresh');
      final live = _PublicationRepository(accepted);
      final watch = _FakeWatchSyncService();
      final authority = _StartupModeAuthority(MemoryDataModeAuthority());
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          modeAuthority: authority,
          watchSyncService: watch,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();
      // The resend operation begins first, then the fallback's own operation.
      var begins = 0;
      final held = Completer<void>();
      final release = Completer<void>();
      final newer = Completer<DashboardSnapshot>();
      authority.beforeBegin = () async {
        begins++;
      };
      authority.beforeCurrent = () async {
        if (begins < 2 || held.isCompleted) return;
        held.complete();
        await release.future;
      };
      live.retired = accepted;
      try {
        watch.receive!(const WatchRefreshIntent.resend());
        await tester.pump();
        expect(held.isCompleted, isTrue);
        live.response = newer.future;
        await tester.tap(find.byTooltip('Refresh'));
        await tester.pump();
        release.complete();
        await tester.pump();
        // The shared repository never served the fallback a cache read.
        expect(live.cacheOnlyLoads, [false, false]);
        newer.complete(report);
        await tester.pumpAndSettle();
      } finally {
        if (!release.isCompleted) release.complete();
        if (!newer.isCompleted) newer.complete(report);
        await tester.pumpAndSettle();
      }
      expect(live.cacheOnlyLoads, [false, false]);
      expect(watch.syncedSnapshots.last, same(report));
      expect(
        tester
            .widget<DashboardScreen>(find.byType(DashboardScreen))
            .snapshot
            .accounts
            .first
            .allowances
            .single
            .label,
        'New refresh',
      );
    },
  );

  testWidgets(
    'a Wear resend with only an obsolete acceptance replies without Dashboard',
    (tester) async {
      final accepted = _alertTestSnapshot();
      final retained = _alertTestSnapshot(windowLabel: 'Retained');
      final live = _PublicationRepository(accepted);
      final watch = _FakeWatchSyncService();
      await tester.pumpWidget(
        WardPulseApp(
          repository: live,
          modeAuthority: MemoryDataModeAuthority(),
          watchSyncService: watch,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();
      live.retired = accepted;
      live.snapshot = retained;
      watch.receive!(const WatchRefreshIntent.resend());
      await tester.pumpAndSettle();
      expect(live.cacheOnlyLoads, [false, true]);
      expect(watch.syncedSnapshots.last, same(retained));
      expect(
        tester
            .widget<DashboardScreen>(find.byType(DashboardScreen))
            .snapshot
            .accounts
            .first
            .allowances
            .single
            .label,
        'Window A',
      );
    },
  );

  testWidgets(
    'an admitted Wear refresh replies from cache when its send retires and Live fails',
    (tester) async {
      final authority = MemoryDataModeAuthority();
      final sendEntered = Completer<void>();
      final releaseSend = Completer<void>();
      final live = _PublicationRepository(_alertTestSnapshot());
      final sample = _PublicationRepository(
        _alertTestSnapshot(windowLabel: 'Sample'),
      );
      final watch =
          _FakeWatchSyncService()
            ..initialRequest = Future.value(_legacyWatchIntent(authority.state))
            ..beforeSync = () async {
              final operation = DataModeOperation.current!;
              if (operation.generation != 0 || sendEntered.isCompleted) return;
              sendEntered.complete();
              await releaseSend.future;
              if (!await operation.isCurrent()) throw DataModeRetired();
            };
      try {
        await tester.pumpWidget(
          WardPulseApp(
            repository: live,
            mockRepository: sample,
            modeAuthority: authority,
            debugDataAvailable: true,
            watchSyncService: watch,
            applyAlertSettings: (snapshot, _) => snapshot,
          ),
        );
        await tester.pumpAndSettle();
        expect(sendEntered.isCompleted, isTrue);
        expect(live.cacheOnlyLoads, [true, false]);

        final toggle = await _openMockToggle(tester);
        await tester.tap(toggle);
        await tester.pumpAndSettle();
        expect(watch.syncedSnapshots, [sample.snapshot]);
        live.failPolling = true;
        await tester.tap(toggle);
        await tester.pumpAndSettle();
        expect(authority.writes, [DataMode.mock, DataMode.live]);
        expect(live.cacheOnlyLoads, [true, false, false]);
        expect(watch.syncedSnapshots, [sample.snapshot]);
      } finally {
        releaseSend.complete();
        await tester.pumpAndSettle();
      }
      expect(live.cacheOnlyLoads, [true, false, false, true]);
      expect(watch.syncedSnapshots, [sample.snapshot, live.snapshot]);
      expect(watch.mockModes, [true, false]);
    },
  );

  for (final cold in [false, true]) {
    testWidgets(
      'a switch draining during ${cold ? 'cold' : 'warm'} Wear handoff resends',
      (tester) async {
        final inner = MemoryDataModeAuthority();
        final authority = _StartupModeAuthority(inner);
        final request = _legacyWatchIntent(inner.state);
        final readEntered = Completer<void>();
        final releaseRead = Completer<void>();
        final releaseSwitch = Completer<void>();
        authority.beforeRead = () async {
          readEntered.complete();
          await releaseRead.future;
        };
        final watch = _FakeWatchSyncService();
        if (cold) watch.initialRequest = Future.value(request);
        final live = _PublicationRepository(_alertTestSnapshot());
        final sample = _PublicationRepository(
          _alertTestSnapshot(windowLabel: 'Sample'),
        );
        Future<DataModeSwitch>? switching;
        try {
          await tester.pumpWidget(
            WardPulseApp(
              repository: live,
              mockRepository: sample,
              modeAuthority: authority,
              watchSyncService: watch,
              applyAlertSettings: (snapshot, _) => snapshot,
            ),
          );
          if (!cold) {
            await tester.pumpAndSettle();
            watch.receive!(request);
          }
          await tester.pump();
          expect(readEntered.isCompleted, isTrue);
          inner.pendingWrite = releaseSwitch;
          switching = inner.switchTo(DataMode.mock);
          expect(inner.switching, isTrue);
          releaseRead.complete();
          await tester.pump();
          expect(sample.loads, 0);
          expect(live.loads, cold ? 0 : 1);
        } finally {
          if (!releaseRead.isCompleted) releaseRead.complete();
          releaseSwitch.complete();
          await switching;
        }
        await tester.pumpAndSettle();
        expect(live.cacheOnlyLoads, cold ? isEmpty : [false]);
        expect(sample.cacheOnlyLoads, [true]);
        expect(watch.syncedSnapshots, [
          if (!cold) live.snapshot,
          sample.snapshot,
        ]);
        expect(watch.mockModes.last, isTrue);
      },
    );
  }

  testWidgets('the Mock switch waits until startup has read the saved mode', (
    tester,
  ) async {
    final inner = MemoryDataModeAuthority(mode: DataMode.mock);
    final opened = Completer<void>();
    final release = Completer<void>();
    final authority = _StartupModeAuthority(inner)
      ..beforeBegin = () async {
        if (!opened.isCompleted) opened.complete();
        await release.future;
      };
    await tester.pumpWidget(
      WardPulseApp(
        repository: const NoProvidersDashboardRepository(),
        mockRepository: const NoProvidersDashboardRepository(),
        applyAlertSettings: (snapshot, _) => snapshot,
        debugDataAvailable: true,
        modeAuthority: authority,
      ),
    );
    try {
      expect(opened.isCompleted, isTrue);
      final toggle = await _openMockToggle(tester);
      expect(tester.widget<SwitchListTile>(toggle).onChanged, isNull);
      await tester.tap(toggle);
      await tester.pump();
      expect(inner.writes, isEmpty);
    } finally {
      release.complete();
    }
    await tester.pumpAndSettle();
    final toggle = find.widgetWithText(SwitchListTile, 'Mock data');
    expect(tester.widget<SwitchListTile>(toggle).onChanged, isNotNull);
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(inner.writes, [DataMode.live]);
  });

  testWidgets('the recovery switch is on, and says when Android blocks it', (
    tester,
  ) async {
    final store = _MemoryRecoveryNotificationStore();
    final notifier = _BlockedRecoveryNotifier();

    await tester.pumpWidget(
      WardPulseApp(
        repository: ValueDashboardRepository(
          DashboardSnapshot.empty(generatedAt: DateTime.utc(2026, 8, 17)),
        ),
        recoveryNotificationStore: store,
        recoveryNotifier: notifier,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();

    final toggle = find.widgetWithText(SwitchListTile, 'Plan recovery');
    await tester.scrollUntilVisible(
      toggle,
      300,
      scrollable: find.byType(Scrollable).first,
    );

    // This isolated switch fixture has no startup coordinator.
    expect(tester.widget<SwitchListTile>(toggle).value, isTrue);

    // Off and on again, so the ask runs with Android refusing it.
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(store.enabled, isFalse);
    await tester.tap(toggle);
    await tester.pumpAndSettle();

    expect(store.enabled, isTrue);
    expect(notifier.asked, 1);
    // The reader said yes and Android said no; leaving the switch on without a
    // word would promise an interruption that cannot arrive.
    expect(
      find.text('Android is blocking WardPulse notifications'),
      findsOneWidget,
    );
  });

  testWidgets(
    'alert delivery choice persists and explicit Off to On reports denial',
    (tester) async {
      final storage = FakeSecureStorage();
      final store = SecureAlertNotificationPreferenceStore(storage: storage);
      final recovery = _MemoryRecoveryNotificationStore()..enabled = false;
      final notifier = _FakeAlertNotifier();
      Widget app() => WardPulseApp(
        repository: ValueDashboardRepository(DashboardSnapshot.empty()),
        alertNotificationStore: store,
        alertNotifier: notifier,
        recoveryNotificationStore: recovery,
      );
      Future<void> openSettings() async {
        await tester.tap(find.text('Settings'));
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.widgetWithText(SwitchListTile, 'Alert notifications'),
          300,
          scrollable: find.byType(Scrollable).first,
        );
      }

      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await openSettings();
      final toggle = find.widgetWithText(SwitchListTile, 'Alert notifications');
      expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
      expect(notifier.asked, 0);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(await store.read(), isFalse);
      storage.failRead = true;
      final refresh =
          tester
              .widget<SettingsScreen>(find.byType(SettingsScreen))
              .onRefresh();
      await tester.pumpAndSettle();
      await refresh;
      expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
      storage.failRead = false;
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      await openSettings();
      expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(await store.read(), isTrue);
      expect(recovery.enabled, isFalse);
      expect(notifier.asked, 1);
      expect(
        find.text('Android is blocking WardPulse notifications'),
        findsOneWidget,
      );
    },
  );

  testWidgets(
    'scheduled acceptance runs recovery and alerts independently of a failed preference',
    (tester) async {
      const key = AlertConditionKey(
        provider: 'claude',
        accountId: 'account-a',
        connection: 'anthropic.plan',
        target: AllowanceAlertTarget(
          source: AllowanceSource.plan,
          id: 'weekly',
        ),
      );
      DashboardSnapshot source(AlertCondition condition) =>
          DashboardSnapshot.fromJson({
            ...DashboardSnapshot.empty().toJson(),
            'alertConditions': [condition.toJson()],
          });
      final repository = _PublicationRepository(
        source(const AlertCondition.clear(key: key)),
      );
      final recovery = _MemoryRecoveryWatchlistStore();
      final preference = _MemoryRecoveryNotificationStore()..failRead = true;
      final notifier = _FakeAlertNotifier();
      final watch = _FakeWatchSyncService();
      final widget = _FakePhoneWidgetSyncService();
      final scheduler = _ManualProviderSyncScheduler();
      addTearDown(scheduler.dispose);
      await tester.pumpWidget(
        WardPulseApp(
          repository: repository,
          applyAlertSettings: (snapshot, _) => snapshot,
          syncScheduler: scheduler,
          watchSyncService: watch,
          phoneWidgetSyncService: widget,
          recoveryWatchlistStore: recovery,
          recoveryNotificationStore: preference,
          alertConditionStore: _MemoryAlertConditions(),
          alertNotifier: notifier,
        ),
      );
      await tester.pumpAndSettle();
      expect(recovery.reads, 1);
      repository.snapshot = source(
        const AlertCondition.crossed(
          key: key,
          alert: AlertSummary(
            severity: 'warning',
            message: 'Configured threshold',
          ),
        ),
      );
      scheduler.tick();
      await tester.pumpAndSettle();
      expect(recovery.reads, 2);
      expect(notifier.posts, [key]);
      expect(watch.syncedSnapshots, hasLength(2));
      expect(widget.syncedSnapshots, hasLength(2));
    },
  );

  testWidgets('a threshold edit retains the consumed notification identity', (
    tester,
  ) async {
    final source = _alertTestSnapshot(usedPercent: 90);
    final account = source.accounts.first;
    final window = account.allowances.single;
    final key = AlertConditionKey(
      provider: account.provider,
      accountId: account.accountId,
      connection: account.connection!,
      target: AllowanceAlertTarget(source: window.source, id: window.id),
    );
    final rules = _MemoryAlertThresholdStore();
    rules.value = rules.value.withConnection(
      ProviderConnections.codexPlan,
      const ConnectionAlertThresholds(plan: AlertPercentThreshold(at: 80)),
    );
    final notifier = _FakeAlertNotifier();
    final markers = _MemoryAlertConditions();
    final scheduler = _ManualProviderSyncScheduler();
    addTearDown(scheduler.dispose);
    try {
      await tester.pumpWidget(
        WardPulseApp(
          repository: ValueDashboardRepository(source),
          alertThresholdStore: rules,
          alertConditionStore: markers,
          alertNotifier: notifier,
          syncScheduler: scheduler,
          watchSyncService: _FakeWatchSyncService(),
          phoneWidgetSyncService: _FakePhoneWidgetSyncService(),
          readExhaustedWindows: (_) => const [],
          readPlanRecoveries: (_, _) => const [],
          applyAlertSettings: (snapshot, settings) {
            final at =
                settings.forConnection(ProviderConnections.codexPlan).plan.at;
            final used = snapshot.accounts.first.allowances.single.usedPercent!;
            final crossed = AlertCondition.crossed(
              key: key,
              alert: const AlertSummary(
                severity: 'warning',
                message: 'Configured window',
              ),
            );
            return DashboardSnapshot.fromJson({
              ...snapshot.toJson(),
              'alertConditions': [
                if (at != null)
                  (used >= at ? crossed : AlertCondition.clear(key: key))
                      .toJson(),
              ],
            });
          },
        ),
      );
      await tester.pumpAndSettle();
      expect(notifier.posts, [key]);
      expect(notifier.bodies, ['Reached your alert threshold: 20% left.']);
      expect(markers.values[key], isTrue);

      await tester.tap(find.text('Providers'));
      await tester.pumpAndSettle();
      await tester
          .widget<ProvidersScreen>(find.byType(ProvidersScreen))
          .onAlertThresholdsChanged(
            (current) => current.withConnection(
              ProviderConnections.codexPlan,
              const ConnectionAlertThresholds(
                plan: AlertPercentThreshold(at: 85),
              ),
            ),
          );
      await tester.pumpAndSettle();
      expect(
        rules.value.forConnection(ProviderConnections.codexPlan).plan.at,
        85,
      );
      expect(notifier.posts, [key]);
      expect(notifier.bodies, ['Reached your alert threshold: 20% left.']);
      expect(markers.values, {key: true});
    } finally {
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
    }
  });

  testWidgets(
    'a read begun during a delivery toggle cannot replace the saved Off',
    (tester) async {
      final store = _DelayedAlertPreferenceStore();
      await tester.pumpWidget(
        WardPulseApp(
          repository: ValueDashboardRepository(DashboardSnapshot.empty()),
          alertNotificationStore: store,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();
      final settings = tester.widget<SettingsScreen>(
        find.byType(SettingsScreen),
      );
      store
        ..holdRead = true
        ..holdWrite = true;
      final saving = settings.onAlertNotificationsChanged(false);
      await store.writeStarted.future;
      final refreshing = settings.onRefresh();
      await store.readStarted.future;
      store.releaseWrite.complete();
      await saving;
      store.releaseRead.complete();
      await refreshing;
      await tester.pumpAndSettle();
      final toggle = find.widgetWithText(SwitchListTile, 'Alert notifications');
      await tester.scrollUntilVisible(
        toggle,
        300,
        scrollable: find.byType(Scrollable).first,
      );
      expect(store.enabled, isFalse);
      expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
    },
  );

  testWidgets(
    'saved Alert Off suppresses an older On read without replaying the crossing',
    (tester) async {
      const key = AlertConditionKey(
        provider: 'claude',
        accountId: 'account-a',
        connection: 'anthropic.plan',
        target: AllowanceAlertTarget(
          source: AllowanceSource.plan,
          id: 'weekly',
        ),
      );
      DashboardSnapshot source(AlertCondition condition) =>
          DashboardSnapshot.fromJson({
            ...DashboardSnapshot.empty().toJson(),
            'alertConditions': [condition.toJson()],
          });
      final clear = source(const AlertCondition.clear(key: key));
      final crossed = source(
        const AlertCondition.crossed(
          key: key,
          alert: AlertSummary(
            severity: 'warning',
            message: 'Configured threshold',
          ),
        ),
      );
      final repository = _PublicationRepository(clear);
      final preference = _DelayedAlertPreferenceStore();
      final markers = _MemoryAlertConditions();
      final notifier = _FakeAlertNotifier();
      final scheduler = _ManualProviderSyncScheduler();
      addTearDown(scheduler.dispose);
      try {
        await tester.pumpWidget(
          WardPulseApp(
            repository: repository,
            applyAlertSettings: (snapshot, _) => snapshot,
            alertNotificationStore: preference,
            alertConditionStore: markers,
            alertNotifier: notifier,
            watchSyncService: _FakeWatchSyncService(),
            syncScheduler: scheduler,
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Settings'));
        await tester.pumpAndSettle();
        final settings = tester.widget<SettingsScreen>(
          find.byType(SettingsScreen),
        );
        repository.snapshot = crossed;
        preference.holdRead = true;
        scheduler.tick();
        await tester.pump();
        await preference.readStarted.future;
        expect(markers.values[key], isTrue);
        await settings.onAlertNotificationsChanged(false);
        expect(preference.enabled, isFalse);
        preference.holdRead = false;
        preference.releaseRead.complete();
        await tester.pumpAndSettle();
        expect(notifier.posts, isEmpty);
        expect(markers.values[key], isTrue);

        repository.snapshot = clear;
        scheduler.tick();
        await tester.pumpAndSettle();
        expect(markers.values[key], isFalse);
        repository.snapshot = crossed;
        scheduler.tick();
        await tester.pumpAndSettle();
        expect(markers.values[key], isTrue);
        expect(notifier.posts, isEmpty);

        await settings.onAlertNotificationsChanged(true);
        scheduler.tick();
        await tester.pumpAndSettle();
        expect(notifier.posts, isEmpty);
        expect(markers.values[key], isTrue);
        repository.snapshot = clear;
        scheduler.tick();
        await tester.pumpAndSettle();
        expect(markers.values[key], isFalse);
        repository.snapshot = crossed;
        scheduler.tick();
        await tester.pumpAndSettle();
        expect(notifier.posts, [key]);
      } finally {
        preference.holdRead = false;
        if (!preference.releaseRead.isCompleted)
          preference.releaseRead.complete();
        try {
          await tester.pumpWidget(const SizedBox());
        } finally {
          await tester.pumpAndSettle();
        }
      }
    },
  );

  testWidgets(
    'saved Recovery Off during validation preserves tracking and wake work',
    (tester) async {
      const window = (
        accountId: 'account-a',
        allowanceId: 'weekly',
        historyOwner: null,
      );
      final repository = _PublicationRepository(DashboardSnapshot.empty());
      final preference = _MemoryRecoveryNotificationStore();
      final watchlist = _MemoryRecoveryWatchlistStore();
      final notifier = _BlockedRecoveryNotifier();
      final wake = _RecordingRecoveryWake();
      final scheduler = _ManualProviderSyncScheduler();
      addTearDown(scheduler.dispose);
      var spent = true;
      try {
        await tester.pumpWidget(
          WardPulseApp(
            repository: repository,
            recoveryNotificationStore: preference,
            recoveryWatchlistStore: watchlist,
            recoveryNotifier: notifier,
            recoveryWake: wake,
            watchSyncService: _FakeWatchSyncService(),
            readExhaustedWindows: (_) => spent ? const [window] : const [],
            readPlanRecoveries:
                (_, remembered) => [
                  for (final key in remembered)
                    (
                      accountId: key.accountId,
                      historyOwner: null,
                      provider: 'claude',
                      allowanceId: key.allowanceId,
                      label: 'Weekly plan',
                      resetsAt: null,
                    ),
                ],
            syncScheduler: scheduler,
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Settings'));
        await tester.pumpAndSettle();
        final settings = tester.widget<SettingsScreen>(
          find.byType(SettingsScreen),
        );
        expect(watchlist.keys, const [window]);
        expect(wake.cancelled, 1);
        spent = false;
        preference.beforeRead = () {
          preference.beforeRead = null;
          repository.delayNextValidation = true;
        };
        scheduler.tick();
        await tester.pump();
        await repository.validationEntered.future;
        await settings.onRecoveryNotificationsChanged(false);
        expect(preference.enabled, isFalse);
        expect(watchlist.keys, const [window]);
        repository.validation.complete(true);
        await tester.pumpAndSettle();
        expect(notifier.reported, isEmpty);
        expect(watchlist.reads, 2);
        expect(watchlist.keys, isEmpty);
        expect(wake.cancelled, 2);
        expect(wake.booked, isEmpty);
      } finally {
        if (!repository.validation.isCompleted)
          repository.validation.complete(true);
        try {
          await tester.pumpWidget(const SizedBox());
        } finally {
          await tester.pumpAndSettle();
        }
      }
    },
  );

  testWidgets(
    'a Mock switch during the final recovery proof leaves the window pending',
    (tester) async {
      const window = (
        accountId: 'account-a',
        allowanceId: 'weekly',
        historyOwner: null,
      );
      final repository = _PublicationRepository(DashboardSnapshot.empty());
      final authority = MemoryDataModeAuthority();
      final watchlist = _MemoryRecoveryWatchlistStore();
      final notifier = _BlockedRecoveryNotifier();
      final wake = _RecordingRecoveryWake();
      final scheduler = _ManualProviderSyncScheduler();
      addTearDown(scheduler.dispose);
      // Repository proofs since the latest history read; the last one before
      // a post is that post's final proof.
      var proofs = 0;
      var finalProof = 0;
      int? holdAt;
      watchlist.beforeRead = () async {
        proofs = 0;
      };
      repository.beforeValidation = () {
        if (++proofs == holdAt) {
          holdAt = null;
          repository.delayNextValidation = true;
        }
        if (notifier.reported.isEmpty) finalProof = proofs;
      };
      try {
        await tester.pumpWidget(
          WardPulseApp(
            repository: repository,
            modeAuthority: authority,
            debugDataAvailable: true,
            recoveryNotificationStore: _MemoryRecoveryNotificationStore(),
            recoveryWatchlistStore: watchlist,
            recoveryNotifier: notifier,
            recoveryWake: wake,
            watchSyncService: _FakeWatchSyncService(),
            readExhaustedWindows: (_) => const [],
            readPlanRecoveries:
                (_, remembered) => [
                  for (final key in remembered)
                    (
                      accountId: key.accountId,
                      historyOwner: null,
                      provider: 'claude',
                      allowanceId: key.allowanceId,
                      label: 'Weekly plan',
                      resetsAt: null,
                    ),
                ],
            syncScheduler: scheduler,
          ),
        );
        await tester.pumpAndSettle();
        final toggle = await _openMockToggle(tester);

        // An ordinary same-mode pass posts and consumes the window.
        watchlist.keys = const [window];
        scheduler.tick();
        await tester.pumpAndSettle();
        expect(notifier.reported, hasLength(1));
        expect(watchlist.keys, isEmpty);
        expect(finalProof, greaterThan(0));
        final cancelled = wake.cancelled;

        // The switch begins after the mode reply, while the last repository
        // proof is held under the recovery lease.
        watchlist.keys = const [window];
        holdAt = finalProof;
        scheduler.tick();
        await tester.pump();
        await repository.validationEntered.future;
        await tester.tap(toggle);
        await tester.pump();
        expect(authority.switching, isTrue);
        expect(authority.writes, isEmpty);
        repository.validation.complete(true);
        await tester.pumpAndSettle();
        expect(authority.writes, [DataMode.mock]);
        expect(notifier.reported, hasLength(1));
        expect(watchlist.keys, const [window]);
        expect(wake.cancelled, cancelled);
        expect(wake.booked, isEmpty);

        // Live observes the still-pending window again.
        await tester.tap(await _openMockToggle(tester));
        await tester.pumpAndSettle();
        expect(authority.writes, [DataMode.mock, DataMode.live]);
        expect(notifier.reported, hasLength(2));
        expect(watchlist.keys, isEmpty);
      } finally {
        if (!repository.validation.isCompleted)
          repository.validation.complete(true);
        try {
          await tester.pumpWidget(const SizedBox());
        } finally {
          await tester.pumpAndSettle();
        }
      }
    },
  );

  testWidgets(
    'scheduled delivery retains the rules used for its accepted observations',
    (tester) async {
      const key = AlertConditionKey(
        provider: 'claude',
        accountId: 'account-a',
        connection: 'anthropic.plan',
        target: AllowanceAlertTarget(
          source: AllowanceSource.plan,
          id: 'weekly',
        ),
      );
      DashboardSnapshot source(AlertCondition condition) =>
          DashboardSnapshot.fromJson({
            ...DashboardSnapshot.empty().toJson(),
            'alertConditions': [condition.toJson()],
          });
      final clear = source(const AlertCondition.clear(key: key));
      final repository = _PublicationRepository(clear);
      final rules =
          _MemoryAlertThresholdStore()
            ..value = const AlertThresholdPreferences(
              connections: {
                'anthropic.plan': ConnectionAlertThresholds(
                  plan: AlertPercentThreshold(at: 80),
                ),
              },
            );
      final notifier = _FakeAlertNotifier();
      final markers = _MemoryAlertConditions();
      final watch = _HoldingWatchSyncService();
      final scheduler = _ManualProviderSyncScheduler();
      addTearDown(scheduler.dispose);
      await tester.pumpWidget(
        WardPulseApp(
          repository: repository,
          applyAlertSettings: (snapshot, _) => snapshot,
          alertThresholdStore: rules,
          alertConditionStore: markers,
          alertNotifier: notifier,
          watchSyncService: watch,
          syncScheduler: scheduler,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();
      repository.snapshot = source(
        const AlertCondition.crossed(
          key: key,
          alert: AlertSummary(
            severity: 'warning',
            message: 'Configured threshold',
          ),
        ),
      );
      watch.hold = true;
      scheduler.tick();
      await tester.pump();
      await watch.entered.future;
      final nextLoad = Completer<DashboardSnapshot>();
      repository.response = nextLoad.future;
      rules.value = const AlertThresholdPreferences();
      final refreshing =
          tester
              .widget<SettingsScreen>(find.byType(SettingsScreen))
              .onRefresh();
      await tester.pump();
      final loadsBeforeRelease = repository.loads;
      watch.release.complete();
      await tester.pump();
      final consumedBeforeNextLoad = markers.values[key];
      watch.hold = false;
      nextLoad.complete(clear);
      await refreshing;
      await tester.pumpAndSettle();
      expect(loadsBeforeRelease, 3);
      expect(consumedBeforeNextLoad, isFalse);
      expect(notifier.posts, isEmpty);
    },
  );

  testWidgets('hides mock data outside debug builds', (tester) async {
    await tester.pumpWidget(
      WardPulseApp(
        repository: ValueDashboardRepository(
          DashboardSnapshot.fromJsonString(
            File(
              '../../fixtures/snapshots/dashboard_today.json',
            ).readAsStringSync(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();

    expect(find.text('Mock data'), findsNothing);
  });

  testWidgets(
    'production Demo runs without credentials and returns to intact Live data',
    (tester) async {
      final authority = MemoryDataModeAuthority(
        policy: const DataModePolicy(debugBuild: false),
      );
      // Mock data stays Debug-only.
      expect(() => authority.switchTo(DataMode.mock), throwsArgumentError);
      final live = _PublicationRepository(_alertTestSnapshot());
      const sampleAlert = AlertSummary(
        severity: 'warning',
        message: 'Sample alert',
      );
      final demo = _PublicationRepository(
        DashboardSnapshot.fromJson({
          ..._surfaceSelectionSnapshot(spent: 900).toJson(),
          'alerts': [sampleAlert.toJson()],
          'alertConditions': [
            const AlertCondition.crossed(
              key: _expenseAlertKey,
              alert: sampleAlert,
            ).toJson(),
          ],
        }),
      );
      // Custom live caps and rules, which never shape the sample.
      final rules = _MemoryAlertThresholdStore()..value = _savedExpenseRules;
      final evaluated = <DashboardSnapshot>[];
      final evaluatedRules = <AlertThresholdPreferences>[];
      final watch = _FakeWatchSyncService();
      final launcher = _FakePhoneWidgetSyncService();
      final keptHistory = <WindowKey>[
        (
          accountId: 'cached-account',
          allowanceId: 'weekly',
          historyOwner: null,
        ),
      ];
      final watchlist = _MemoryRecoveryWatchlistStore()..keys = keptHistory;
      final notifications = _FakeAlertNotifier();
      final markers = _MemoryAlertConditions();
      final scheduler = _ManualProviderSyncScheduler();
      addTearDown(scheduler.dispose);
      final notices = _RejectionNotices(
        const ConnectionRejectionNotice(
          connection: ProviderConnections.cursorPlatform,
          eventId: 'synthetic-event',
          dismissed: false,
        ),
      );
      Widget app() => WardPulseApp(
        repository: live,
        demoRepository: demo,
        modeAuthority: authority,
        claudePlanPaused: true,
        alertThresholdStore: rules,
        applyAlertSettings: (snapshot, settings) {
          evaluated.add(snapshot);
          evaluatedRules.add(settings);
          return snapshot;
        },
        watchSyncService: watch,
        phoneWidgetSyncService: launcher,
        syncScheduler: scheduler,
        recoveryWatchlistStore: watchlist,
        // Live still sees the window spent, so Live keeps its saved history.
        readExhaustedWindows: (_) => keptHistory,
        readPlanRecoveries: (_, _) => const [],
        alertNotifier: notifications,
        alertConditionStore: markers,
        rejectionNotices: notices,
      );
      final notice = find.byTooltip(
        'Review Cursor · Team Admin API connection',
      );
      void expectSample(DashboardSnapshot snapshot) {
        expect(snapshot.accounts, same(demo.snapshot.accounts));
        expect(snapshot.alerts, isEmpty);
        expect(snapshot.alertConditions, isEmpty);
        expect(snapshot.reportingOutcomes, isEmpty);
      }

      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      expect(notice, findsWidgets);
      expect(find.text('Demo data'), findsNothing);
      expect(watchlist.keys, keptHistory);
      final liveLoads = live.loads;
      final livePolls = live.livePolls.length;
      final historyReads = watchlist.reads;
      final historyWrites = watchlist.writes.length;
      final markerReads = markers.reads.length;

      final toggle = await _openDemoToggle(tester);
      expect(find.widgetWithText(SwitchListTile, 'Mock data'), findsNothing);
      expect(tester.widget<SwitchListTile>(toggle).value, isFalse);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(authority.writes, [DataMode.demo]);
      expect(tester.widget<SwitchListTile>(toggle).value, isTrue);
      expectSample(watch.syncedSnapshots.last);
      expectSample(launcher.syncedSnapshots.last);
      expect(watch.mockModes.last, isFalse);
      expect(evaluated, isNot(contains(same(demo.snapshot))));

      await tester.tap(find.text('Dashboard'));
      await tester.pumpAndSettle();
      expect(find.text('Demo data'), findsOneWidget);
      expect(notice, findsNothing);
      final dashboard = tester.widget<DashboardScreen>(
        find.byType(DashboardScreen),
      );
      expectSample(dashboard.snapshot);
      // The sample's own limits set its budget periods.
      expect(dashboard.configuredBudgetPeriods, {
        'openai.platform': {'today', 'week', 'month'},
      });
      await tester.tap(find.text('Watchface'));
      await tester.pumpAndSettle();
      final picker = tester.widget<WatchfaceScreen>(
        find.byType(WatchfaceScreen),
      );
      expect(picker.reportingOutcomes, isEmpty);
      expect(picker.claudePlanPaused, isTrue);

      // Live rules stay editable for the return to Live.
      await tester.tap(find.text('Providers'));
      await tester.pumpAndSettle();
      final providers = tester.widget<ProvidersScreen>(
        find.byType(ProvidersScreen),
      );
      expect(providers.snapshot, isNull);
      expect(providers.statuses, isEmpty);
      expect(providers.demoDataEnabled, isTrue);
      expect(providers.alertThresholds, same(_savedExpenseRules));
      const platform = ProviderConnections.openAiPlatform;
      const edited = ConnectionBudget(today: 1000, week: 3000, month: 4000);
      await providers.onAlertThresholdsChanged((current) {
        final saved = current.forConnection(platform);
        return current.withConnection(platform, saved.copyWith(budget: edited));
      });
      await tester.pumpAndSettle();
      expect(rules.writes, 1);
      expect(evaluated, isNot(contains(same(demo.snapshot))));
      expectSample(watch.syncedSnapshots.last);

      // Neither foreground ticks nor a restart reach a provider.
      scheduler.tick();
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(app());
      await tester.pumpAndSettle();
      expect(find.text('Demo data'), findsOneWidget);
      expect(notice, findsNothing);
      expectSample(watch.syncedSnapshots.last);
      expect(live.loads, liveLoads);
      expect(live.livePolls, hasLength(livePolls));
      expect(watchlist.reads, historyReads);
      expect(watchlist.writes, hasLength(historyWrites));
      expect(markers.reads, hasLength(markerReads));
      expect(notifications.posts, isEmpty);

      await tester.tap(await _openDemoToggle(tester));
      await tester.pumpAndSettle();
      expect(authority.writes, [DataMode.demo, DataMode.live]);
      expect(live.loads, greaterThan(liveLoads));
      expect(watch.syncedSnapshots.last, same(live.snapshot));
      expect(launcher.syncedSnapshots.last, same(live.snapshot));
      // Live evaluates the rules edited during Demo.
      final returned = evaluatedRules.last.forConnection(platform);
      expect(returned.budget.week, 3000);
      expect(watchlist.keys, keptHistory);
      // No transition ever wrote the saved history away.
      expect(watchlist.writes, everyElement(keptHistory));
      expect(notifications.posts, isEmpty);
      await tester.tap(find.text('Dashboard'));
      await tester.pumpAndSettle();
      expect(find.text('Demo data'), findsNothing);
      expect(notice, findsWidgets);
    },
  );

  testWidgets('Demo without connected providers returns to the empty state', (
    tester,
  ) async {
    final authority = MemoryDataModeAuthority(
      policy: const DataModePolicy(debugBuild: false),
    );
    final demo = _PublicationRepository(_surfaceSelectionSnapshot());
    final watch = _FakeWatchSyncService();
    final launcher = _FakePhoneWidgetSyncService();
    Widget app() => WardPulseApp(
      repository: const NoProvidersDashboardRepository(),
      demoRepository: demo,
      modeAuthority: authority,
      claudePlanPaused: true,
      applyAlertSettings: (snapshot, _) => snapshot,
      watchSyncService: watch,
      phoneWidgetSyncService: launcher,
    );

    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    expect(watch.syncedSnapshots.last.accounts, isEmpty);
    await tester.tap(await _openDemoToggle(tester));
    await tester.pumpAndSettle();
    expect(watch.syncedSnapshots.last.accounts, same(demo.snapshot.accounts));
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(app());
    await tester.pumpAndSettle();
    expect(find.text('Demo data'), findsOneWidget);
    expect(watch.syncedSnapshots.last.accounts, same(demo.snapshot.accounts));

    await tester.tap(await _openDemoToggle(tester));
    await tester.pumpAndSettle();
    expect(authority.writes, [DataMode.demo, DataMode.live]);
    // The existing publication flow replaces the sample on both surfaces.
    expect(watch.syncedSnapshots.last.accounts, isEmpty);
    expect(launcher.syncedSnapshots.last.accounts, isEmpty);
    await tester.tap(find.text('Dashboard'));
    await tester.pumpAndSettle();
    expect(find.text('Demo data'), findsNothing);
  });

  testWidgets(
    'Debug Demo replaces Mock and keeps preselected Claude slots off the count',
    (tester) async {
      const todayId = 'budget.openai.platform.today';
      const weekId = 'budget.openai.platform.week';
      const monthId = 'budget.openai.platform.month';
      const saved = [claudePlanRingId, claudeFableRingId, todayId, weekId];
      final rings =
          _MemoryWatchRingStore()
            ..value = const WatchRingPreferences(selectedIds: saved);
      final authority = MemoryDataModeAuthority();
      final watch = _FakeWatchSyncService();
      final sample = _surfaceSelectionSnapshot();
      final demo = _PublicationRepository(sample);
      await tester.pumpWidget(
        WardPulseApp(
          repository: ValueDashboardRepository(sample),
          demoRepository: demo,
          mockRepository: _PublicationRepository(sample),
          debugDataAvailable: true,
          modeAuthority: authority,
          watchRingPreferenceStore: rings,
          watchSyncService: watch,
          applyAlertSettings: (snapshot, _) => snapshot,
        ),
      );
      await tester.pumpAndSettle();
      final month = find.widgetWithText(CheckboxListTile, 'Month');
      Future<void> openWatchface() async {
        await tester.tap(find.text('Watchface'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(month);
        await tester.pumpAndSettle();
      }

      // A Debug Live build counts the saved Claude pair as a band.
      await openWatchface();
      expect(tester.widget<CheckboxListTile>(month).onChanged, isNull);

      await tester.tap(await _openMockToggle(tester));
      await tester.pumpAndSettle();
      final demoToggle = await _openDemoToggle(tester);
      await tester.tap(demoToggle);
      await tester.pumpAndSettle();
      // One switch replaces Mock with Demo.
      expect(authority.writes, [DataMode.mock, DataMode.demo]);
      expect(tester.widget<SwitchListTile>(demoToggle).value, isTrue);
      final mockToggle = await _openMockToggle(tester);
      expect(tester.widget<SwitchListTile>(mockToggle).value, isFalse);

      // Demo follows the Play build: saved Claude choices use no slots.
      await openWatchface();
      final picker = tester.widget<WatchfaceScreen>(
        find.byType(WatchfaceScreen),
      );
      expect(picker.claudePlanPaused, isTrue);
      await tester.tap(month);
      await tester.pumpAndSettle();
      expect(rings.value.selectedIds, [...saved, monthId]);
      expect(watch.syncedPreferences.last.selectedIds, [...saved, monthId]);
      expect(watch.syncedSnapshots.last.accounts, same(sample.accounts));
      expect(tester.takeException(), isNull);
    },
  );
}

/// Native launcher authority for an ordered [_FakePhoneWidgetSyncService]
/// input, whose acceptance and recheck reach the publication channel: each
/// acceptance wins, and [established] answers the recheck.
void _answerLauncherAuthority({required bool established}) {
  const channel = MethodChannel('app.wardpulse/widget_publication');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (call) async {
    switch (call.method) {
      case 'accept':
        return true;
      case 'established':
        return established;
    }
    throw MissingPluginException();
  });
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
}

Future<void> _notificationLifecycle(
  WidgetTester tester,
  AppLifecycleState state,
) async {
  await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
    SystemChannels.lifecycle.name,
    SystemChannels.lifecycle.codec.encodeMessage(
      'AppLifecycleState.${state.name}',
    ),
    (_) {},
  );
}

Widget _notificationApp(
  PhoneNotificationCoordinator coordinator, {
  DashboardRepository? repository,
  AlertNotificationPreferenceStore? alerts,
  RecoveryNotificationPreferenceStore? recoveries,
}) => WardPulseApp(
  repository: repository ?? ValueDashboardRepository(DashboardSnapshot.empty()),
  notificationCoordinator: coordinator,
  alertNotificationStore:
      alerts ?? const DefaultAlertNotificationPreferenceStore(),
  recoveryNotificationStore:
      recoveries ?? const DefaultRecoveryNotificationPreferenceStore(),
  scheduleHeadlessSync: (_) async {},
);

final class _NotificationChoice
    implements
        AlertNotificationPreferenceStore,
        RecoveryNotificationPreferenceStore {
  bool enabled = true;
  int writes = 0;
  bool failRead = false;
  Future<void>? hold;
  @override
  Future<bool> read() async {
    final value = enabled;
    await hold;
    if (failRead) throw StateError('Delivery choice unavailable.');
    return value;
  }

  @override
  Future<void> write(bool value) async {
    writes++;
    enabled = value;
  }
}

Finder _credentialValueField() => find.ancestor(
  of: find.byWidgetPredicate(
    (widget) =>
        widget is TextField &&
        (widget.decoration?.labelText?.startsWith('Value') ?? false),
  ),
  matching: find.byType(TextFormField),
);

/// Mock fixture as a real connection: mock accounts hold no metric slots.
DashboardSnapshot _asConnection(DashboardSnapshot snapshot) {
  final account =
      Map<String, Object?>.from(snapshot.primaryAccount!.toJson())
        ..['accountId'] = 'anthropic-platform'
        ..['provider'] = 'claude'
        ..['connection'] = ProviderConnections.anthropicPlatform.storageKey;
  return DashboardSnapshot.fromJson({
    ...snapshot.toJson(),
    'accounts': [account],
  });
}

const _expenseRingId = 'budget.openai.platform.today';
const _expenseAlertKey = AlertConditionKey(
  provider: 'openai',
  accountId: 'openai-report',
  connection: 'openai.platform',
  target: BudgetAlertTarget(period: AlertBudgetPeriod.today),
);
const _savedExpenseRules = AlertThresholdPreferences(
  connections: {
    'openai.platform': ConnectionAlertThresholds(
      today: AlertPercentThreshold(at: 80),
      week: AlertPercentThreshold(at: 85),
      month: AlertPercentThreshold(at: 95),
      budget: ConnectionBudget(today: 1000, week: 2600, month: 4000),
    ),
    'openai.plan': ConnectionAlertThresholds(
      plan: AlertPercentThreshold(at: 90),
    ),
  },
);

Future<void> _unavailablePreference() async =>
    throw StateError('Preference unavailable');

Future<void> _openPlatformBudgetAction(WidgetTester tester) async {
  await tester.tap(find.text('Providers'));
  await tester.pumpAndSettle();
  final button = find.descendant(
    of: find.widgetWithText(ProviderConnectionRow, 'Platform reporting'),
    matching: find.byTooltip('Budget limits'),
  );
  await tester.scrollUntilVisible(
    button,
    300,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.pumpAndSettle();
  expect(button.hitTestable(), findsOneWidget);
  await tester.tap(button);
  await tester.pumpAndSettle();
}

// Supply only the test's reporting connection and Today's alert observation
// through the app's core evaluation seam.
DashboardSnapshot _applyExpenseRules(
  DashboardSnapshot source,
  AlertThresholdPreferences preferences,
) {
  final rules = preferences.forConnection(ProviderConnections.openAiPlatform);
  final reporting = source.accounts.first;
  Map<String, Object?> budget(BudgetState actual, int? cap) {
    final spent = actual.spent!.minorUnits;
    return {
      ...actual.toJson(),
      'limit': cap == null ? null : {'minorUnits': cap, 'currency': 'USD'},
      'remaining':
          cap == null ? null : {'minorUnits': cap - spent, 'currency': 'USD'},
      'usedPercent': cap == null ? null : spent * 100 / cap,
    };
  }

  final today = budget(reporting.today, rules.budget.today);
  final at = rules.today.at;
  final used = today['usedPercent'] as double?;
  const alert = AlertSummary(
    severity: 'warning',
    message: 'Configured threshold',
  );
  final condition =
      at == null || used == null
          ? null
          : used >= at
          ? const AlertCondition.crossed(key: _expenseAlertKey, alert: alert)
          : const AlertCondition.clear(key: _expenseAlertKey);
  return DashboardSnapshot.fromJson({
    ...source.toJson(),
    'accounts': [
      {
        ...reporting.toJson(),
        'today': today,
        'week': budget(reporting.week, rules.budget.week),
        'month': budget(reporting.month, rules.budget.month),
      },
      for (final account in source.accounts.skip(1)) account.toJson(),
    ],
    'alertConditions': [if (condition != null) condition.toJson()],
    'alerts': [
      if (condition?.state == AlertConditionState.crossed) alert.toJson(),
    ],
  });
}

DashboardSnapshot _surfaceSelectionSnapshot({
  int spent = 100,
  bool purchased = false,
  String? connection = 'openai.platform',
}) {
  final empty = DashboardSnapshot.empty(generatedAt: DateTime.utc(2026, 11, 6));
  return DashboardSnapshot.fromJson({
    ...empty.toJson(),
    'accounts': [
      {
        'accountId': 'openai-report',
        'provider': 'openai',
        if (connection != null) 'connection': connection,
        'status': 'ok',
        'credits': <Object>[],
        'allowances': <Object>[],
        'buckets': <Object>[],
        'modelBreakdown': <Object>[],
        for (final period in ['today', 'week', 'month'])
          period: {
            ...BudgetState.unknownPeriod(period).toJson(),
            'spent': {'minorUnits': spent, 'currency': 'USD'},
            'limit': {'minorUnits': 1000, 'currency': 'USD'},
            'remaining': {'minorUnits': 1000 - spent, 'currency': 'USD'},
            'usedPercent': spent / 10,
            'status': 'ok',
          },
      },
      if (purchased)
        {
          'accountId': 'codex-plan',
          'provider': 'codex',
          'connection': 'openai.plan',
          'status': 'ok',
          'credits': <Object>[],
          'buckets': <Object>[],
          'modelBreakdown': <Object>[],
          for (final period in ['today', 'week', 'month'])
            period: BudgetState.unknownPeriod(period).toJson(),
          'allowances': [
            {
              'id': 'codex-purchased-credits',
              'source': 'purchased',
              'label': 'Purchased',
              'usedPercent': 40.0,
              'remaining': {'value': '60', 'unit': 'credits'},
              'status': 'ok',
            },
          ],
        },
    ],
  });
}

DashboardSnapshot _alertTestSnapshot({
  bool includeWindow = true,
  String windowLabel = 'Window A',
  double usedPercent = 75,
}) {
  final empty = DashboardSnapshot.empty(
    generatedAt: DateTime.utc(2026, 10, 26),
  );
  final budget = {
    ...empty.todayTotal.toJson(),
    'spent': {'minorUnits': 2501, 'currency': 'USD'},
    'limit': {'minorUnits': 2500, 'currency': 'USD'},
    'remaining': {'minorUnits': -1, 'currency': 'USD'},
    'usedPercent': 100.04,
    'status': 'warning',
  };
  final account = {
    'accountId': 'plan-a',
    'provider': 'codex',
    'connection': ProviderConnections.codexPlan.storageKey,
    'status': 'ok',
    'today': budget,
    'week': empty.weekTotal.toJson(),
    'month': empty.monthTotal.toJson(),
    'credits': <Object>[],
    'allowances': [
      if (includeWindow)
        {
          'id': 'window-a-primary',
          'source': 'plan',
          'label': windowLabel,
          'usedPercent': usedPercent,
          'status': 'ok',
        },
    ],
    'buckets': <Object>[],
    'modelBreakdown': <Object>[],
  };
  return DashboardSnapshot.fromJson({
        ...empty.toJson(),
        'overallStatus': 'authRequired',
        'todayTotal': budget,
        'accounts': [
          account,
          for (final status in ['warning', 'rateLimited', 'authRequired'])
            {
              ...account,
              'accountId': 'source-$status',
              'provider': 'claude',
              'connection': ProviderConnections.claudePlan.storageKey,
              'status': status,
              'allowances': <Object>[],
            },
        ],
      })
      .withConnectionVersions({
        ProviderConnections.codexPlan.storageKey: {'generation': 'g1'},
      })
      .withReportingOutcomes([
        const ConnectionReportingOutcome(
          connection: ProviderConnections.openAiPlatform,
          category: ReportingOutcomeCategory.accessDenied,
          source: ReportingOutcomeSource.live,
        ),
      ])
      .withSyncIssue(
        DashboardSyncIssue.permissionDenied,
        details: 'Sanitized source issue',
      );
}

class _GeminiAppsDialogObserver extends NavigatorObserver {
  final opened = Completer<DialogRoute<void>>();
  final closed = Completer<void>();

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is DialogRoute<void>) opened.complete(route);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (route is DialogRoute<void>) closed.complete();
  }
}

class _MemoryRecoveryNotificationStore
    implements RecoveryNotificationPreferenceStore {
  bool enabled = true;
  bool failRead = false;
  void Function()? beforeRead;

  @override
  Future<bool> read() async {
    beforeRead?.call();
    if (failRead) throw StateError('Preference unavailable.');
    return enabled;
  }

  @override
  Future<void> write(bool value) async => enabled = value;
}

/// Android refusing the permission, which the switch alone cannot detect.
class _BlockedRecoveryNotifier implements RecoveryNotifier {
  var asked = 0;
  final reported = <PlanRecovery>[];

  @override
  Future<void> notify(PlanRecovery recovery) async => reported.add(recovery);

  @override
  Future<bool> requestPermission() async {
    asked++;
    return false;
  }
}

class _MemoryRecoveryWatchlistStore implements RecoveryWatchlistStore {
  List<WindowKey> keys = const [];
  int reads = 0;
  final writes = <List<WindowKey>>[];
  Future<void> Function()? beforeRead;

  @override
  Future<List<WindowKey>> read() async {
    reads++;
    await beforeRead?.call();
    return keys;
  }

  @override
  Future<void> write(List<WindowKey> value) async {
    writes.add(value);
    keys = value;
  }
}

class _RecordingRecoveryWake implements RecoveryWakeScheduler {
  final booked = <DateTime>[];
  var cancelled = 0;

  @override
  Future<void> scheduleAt(DateTime resetsAt) async => booked.add(resetsAt);

  @override
  Future<void> cancel() async => cancelled++;
}

class _DelayedAlertPreferenceStore implements AlertNotificationPreferenceStore {
  bool enabled = true;
  bool holdRead = false;
  bool holdWrite = false;
  final readStarted = Completer<void>();
  final writeStarted = Completer<void>();
  final releaseRead = Completer<void>();
  final releaseWrite = Completer<void>();
  @override
  Future<bool> read() async {
    final captured = enabled;
    if (holdRead) {
      readStarted.complete();
      await releaseRead.future;
    }
    return captured;
  }

  @override
  Future<void> write(bool value) async {
    if (holdWrite) {
      writeStarted.complete();
      await releaseWrite.future;
    }
    enabled = value;
  }
}

class _MemoryAlertConditions implements AlertConditionStore {
  final values = <AlertConditionKey, bool>{};
  final reads = <AlertConditionKey>[];
  Future<void> Function(AlertConditionKey)? beforeRead;

  @override
  Future<bool> read(AlertConditionKey key) async {
    reads.add(key);
    if (beforeRead case final hook?) await hook(key);
    return values[key] ?? false;
  }

  @override
  Future<void> write(AlertConditionKey key, bool value) async =>
      values[key] = value;
}

class _FakeAlertNotifier implements AlertNotifier {
  int asked = 0;
  final posts = <AlertConditionKey>[];
  final bodies = <String>[];
  @override
  Future<bool> canPost() async => true;
  @override
  Future<bool> requestPermission() async {
    asked++;
    return false;
  }

  @override
  Future<void> notify(
    AlertConditionKey key, {
    required String title,
    required String body,
  }) async {
    posts.add(key);
    bodies.add(body);
  }
}

/// Opens Settings from Dashboard, so its list starts at the top.
Future<Finder> _openDemoToggle(WidgetTester tester) async {
  await tester.tap(find.text('Dashboard'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Settings'));
  await tester.pumpAndSettle();
  final toggle = find.widgetWithText(SwitchListTile, 'Demo mode');
  await tester.scrollUntilVisible(
    toggle,
    300,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.pumpAndSettle();
  return toggle;
}

Future<Finder> _openMockToggle(WidgetTester tester) async {
  await tester.tap(find.text('Settings'));
  await tester.pumpAndSettle();
  final toggle = find.widgetWithText(SwitchListTile, 'Mock data');
  await tester.scrollUntilVisible(
    toggle,
    300,
    scrollable: find.byType(Scrollable).first,
  );
  await tester.pumpAndSettle();
  return toggle;
}

WatchRefreshIntent _legacyWatchIntent(DataModeState state) =>
    WatchRefreshIntent.fromMessage({
      'kind': 'refresh',
      'installId': state.installId,
      'generation': state.generation,
      'mode': state.mode.name,
      'requestId': 'legacy-tap',
    });

class _StartupModeAuthority implements DataModeAuthority {
  _StartupModeAuthority(this.inner);

  final DataModeAuthority inner;
  Future<void> Function()? beforeRead;
  Future<void> Function()? beforeBegin;
  Future<void> Function()? beforeEnter;
  Future<void> Function()? beforeCurrent;

  @override
  Future<DataModeState> read() async {
    await beforeRead?.call();
    return inner.read();
  }

  @override
  Future<DataModeOperation> begin({
    bool cacheOnly = false,
    bool waitForSwitch = false,
  }) async {
    await beforeBegin?.call();
    final operation = await inner.begin(
      cacheOnly: cacheOnly,
      waitForSwitch: waitForSwitch,
    );
    return DataModeOperation(
      authority: this,
      state: operation.state,
      requestId: operation.requestId,
      cacheOnly: operation.cacheOnly,
    );
  }

  @override
  Future<bool> isCurrent(int generation) async {
    await beforeCurrent?.call();
    return inner.isCurrent(generation);
  }

  @override
  Future<String?> enter(int generation, {bool settlement = false}) async {
    await beforeEnter?.call();
    return inner.enter(generation, settlement: settlement);
  }

  @override
  Future<void> exit(String lease, {bool unresolved = false}) =>
      inner.exit(lease, unresolved: unresolved);

  @override
  Future<DataModeSwitch> switchTo(DataMode mode) => inner.switchTo(mode);
}

class _FakeWatchSyncService implements WatchSyncService {
  final syncedSnapshots = <DashboardSnapshot>[];
  final syncedPreferences = <WatchRingPreferences>[];
  Map<String, dynamic> get payload =>
      jsonDecode(
            WatchDashboardSummaryPayload.fromSnapshot(
              syncedSnapshots.last,
              syncedPreferences.last,
            ).encode(),
          )
          as Map<String, dynamic>;
  final mockModes = <bool>[];

  /// The refresh anchor each summary advertised.
  final anchors = <DateTime?>[];
  bool fail = false;

  /// Whether Wear already holds a v10 summary of the current generation.
  bool established = true;
  void Function(WatchRefreshIntent)? receive;
  Future<WatchRefreshIntent?>? initialRequest;
  void Function()? get refreshHandler =>
      receive == null
          ? null
          : () => receive!(_legacyWatchIntent(MemoryDataModeAuthority().state));
  void Function(DashboardSnapshot)? onSync;

  /// Holds a send as Google Play services readiness would.
  Future<void> Function()? beforeSync;

  /// Summaries the native ownership check dropped after readiness.
  final dropped = <DashboardSnapshot>[];
  void Function(DashboardSnapshot)? onDrop;

  /// Native resumes of pending or owed publication.
  var resumes = 0;

  @override
  Future<void> resume() async => resumes++;

  @override
  Future<void> sync(
    DashboardSnapshot snapshot,
    WatchRingPreferences ringPreferences, {
    DateTime? manualRefreshAnchorAt,
    bool mockDataMode = false,
    Future<bool> Function()? isCurrent,
  }) async {
    final before = beforeSync;
    if (before != null) await before();
    if (isCurrent != null && !await isCurrent()) {
      // Native refuses it as superseded.
      dropped.add(snapshot);
      onDrop?.call(snapshot);
      throw const WatchSummarySuperseded();
    }
    syncedSnapshots.add(snapshot);
    syncedPreferences.add(ringPreferences);
    mockModes.add(mockDataMode);
    anchors.add(manualRefreshAnchorAt);
    onSync?.call(snapshot);
    if (fail) throw StateError('Watch unavailable');
  }

  @override
  Future<WatchRefreshIntent?> bindWatchRefreshListener(
    void Function(WatchRefreshIntent) onRefresh,
  ) async {
    receive = onRefresh;
    return await initialRequest;
  }

  @override
  void unbindWatchRefreshListener() {
    receive = null;
  }

  /// Asks of Wear's state, which natively also adopts and resumes a still
  /// valid pending item.
  var establishedChecks = 0;

  @override
  Future<bool> isEstablished() async {
    establishedChecks++;
    return established;
  }
}

class _HoldingWatchSyncService extends _FakeWatchSyncService {
  bool hold = false;
  final entered = Completer<void>();
  final release = Completer<void>();
  @override
  Future<void> sync(
    DashboardSnapshot snapshot,
    WatchRingPreferences preferences, {
    DateTime? manualRefreshAnchorAt,
    bool mockDataMode = false,
    Future<bool> Function()? isCurrent,
  }) async {
    if (hold) {
      if (!entered.isCompleted) entered.complete();
      await release.future;
    }
    await super.sync(
      snapshot,
      preferences,
      manualRefreshAnchorAt: manualRefreshAnchorAt,
      mockDataMode: mockDataMode,
      isCurrent: isCurrent,
    );
  }
}

class _FakePhoneWidgetSyncService implements PhoneWidgetSyncService {
  final syncedSnapshots = <DashboardSnapshot>[];
  final syncedPreferences = <PhoneWidgetPreferences>[];
  final syncedInputs = <PhoneWidgetPublicationInput?>[];
  PhoneWidgetPayload get payload =>
      buildPhoneWidgetPayload(syncedSnapshots.last, syncedPreferences.last);
  bool fail = false;
  var redraws = 0;
  var settingsSaves = 0;

  /// Requests native refuses next, as when a newer load in another engine
  /// owns the launcher.
  var refusals = 0;
  PhoneWidgetPublicationInput input = PhoneWidgetPublicationInput.unordered;
  Future<void> Function()? beforeLoad;
  Future<void> Function(DashboardSnapshot)? beforeSync;
  void Function(DashboardSnapshot)? onSync;

  @override
  Future<bool> sync(
    DashboardSnapshot snapshot,
    PhoneWidgetPreferences preferences, {
    PhoneWidgetSyncGuard? isCurrent,
  }) async {
    if (beforeSync case final hold?) await hold(snapshot);
    if (isCurrent != null && !await isCurrent()) return false;
    syncedSnapshots.add(snapshot);
    syncedPreferences.add(preferences);
    syncedInputs.add(PhoneWidgetPublicationInput.current);
    onSync?.call(snapshot);
    if (fail) throw StateError('Widget unavailable');
    if (refusals == 0) return true;
    refusals--;
    return false;
  }

  @override
  Future<PhoneWidgetPublicationInput> beginLoad() async {
    if (beforeLoad case final hold?) await hold();
    return input;
  }

  /// The shared revision a native authority last settled; each save advances
  /// it. Null without a native authority, whose saves settle no revision.
  int? settingsRevision;

  /// Whether each save changed settings the watch summary reads.
  final watchSaves = <bool>[];

  // Saves a native authority began and has not finished.
  var _writes = 0;

  @override
  Future<int?> saveSettings(
    Future<void> Function() save, {
    bool watch = true,
  }) async {
    settingsSaves++;
    watchSaves.add(watch);
    if (settingsRevision == null) {
      await save();
      return null;
    }
    _writes++;
    try {
      await save();
    } catch (error, stackTrace) {
      throw SettingsWriteFailure(error, stackTrace, _finish());
    }
    return _finish();
  }

  /// Native settles each save's revision whether or not its write lands, and
  /// reports it only once no other save is in flight.
  int? _finish() {
    final revision = settingsRevision = settingsRevision! + 1;
    return --_writes == 0 ? revision : null;
  }

  @override
  Future<void> redraw() async {
    redraws++;
  }
}

final class _QueuedPhoneWidgetSyncService implements PhoneWidgetSyncService {
  _QueuedPhoneWidgetSyncService(this.coordinator);

  final PhoneWidgetSyncCoordinator coordinator;
  final requests = <Future<void>>[];

  @override
  Future<bool> sync(
    DashboardSnapshot snapshot,
    PhoneWidgetPreferences preferences, {
    PhoneWidgetSyncGuard? isCurrent,
  }) {
    final request =
        isCurrent == null
            ? coordinator.sync(snapshot, preferences)
            : coordinator.sync(snapshot, preferences, isCurrent: isCurrent);
    requests.add(request);
    return request;
  }

  @override
  Future<PhoneWidgetPublicationInput> beginLoad() async =>
      PhoneWidgetPublicationInput.unordered;

  @override
  Future<int?> saveSettings(
    Future<void> Function() save, {
    bool watch = true,
  }) async {
    await save();
    return null;
  }

  @override
  Future<void> redraw() async {}
}

class _FailingWatchSyncService implements WatchSyncService {
  const _FailingWatchSyncService();

  @override
  Future<void> sync(
    DashboardSnapshot snapshot,
    WatchRingPreferences ringPreferences, {
    DateTime? manualRefreshAnchorAt,
    bool mockDataMode = false,
    Future<bool> Function()? isCurrent,
  }) {
    return Future.error(StateError('Watch unavailable'));
  }

  @override
  Future<bool> isEstablished() async => true;

  @override
  Future<void> resume() async {}

  @override
  Future<WatchRefreshIntent?> bindWatchRefreshListener(
    void Function(WatchRefreshIntent) onRefresh,
  ) async => null;

  @override
  void unbindWatchRefreshListener() {}
}

final class _FailingDashboardRepository extends DashboardRepository {
  const _FailingDashboardRepository(this.issue, [this.details, this.rejection]);

  final DashboardSyncIssue issue;
  final String? details;
  final ConnectionRejection? rejection;

  @override
  Future<DashboardSnapshot> load() {
    return Future.error(
      DashboardLoadException(
        issue: issue,
        details: details,
        syncRejection: rejection,
      ),
    );
  }
}

final class _CountingDashboardRepository extends DashboardRepository {
  _CountingDashboardRepository(
    this._load, {
    this.beforeObservedLoad,
    this.validateSnapshot,
    this.validateFailure,
  });

  final DashboardSnapshot Function() _load;
  final Future<void> Function(ReportingObserver)? beforeObservedLoad;
  final Future<bool> Function(DashboardSnapshot)? validateSnapshot;
  final Future<bool> Function(DashboardLoadException)? validateFailure;

  @override
  Future<DashboardSnapshot> load() async => _load();

  @override
  Future<DashboardSnapshot> loadObserved(ReportingObserver observer) {
    final beforeLoad = beforeObservedLoad;
    return beforeLoad == null
        ? load()
        : beforeLoad(observer).then((_) => load());
  }

  @override
  Future<bool> isSnapshotCurrent(DashboardSnapshot snapshot) =>
      validateSnapshot?.call(snapshot) ?? super.isSnapshotCurrent(snapshot);

  @override
  Future<bool> isFailureCurrent(DashboardLoadException failure) =>
      validateFailure?.call(failure) ?? super.isFailureCurrent(failure);
}

/// The `_alertTestSnapshot` plan window, and a saved slot no source reports.
const _sampleWindowSlot = 'allowance.codex.window-a-primary';
const _savedPlatformSlot = 'budget.anthropic.platform.week';
const _savedSampleSlots = PhoneWidgetPreferences(
  selectedIds: [_sampleWindowSlot, _savedPlatformSlot],
);

/// Clears [slot]'s picker checkbox on the Widget tab.
Future<void> _removeSavedWidgetSlot(WidgetTester tester, String slot) async {
  await tester.tap(find.text('Widget'));
  await tester.pumpAndSettle();
  final tile = find.ancestor(
    of: find.textContaining(slot),
    matching: find.byType(CheckboxListTile),
  );
  await tester.ensureVisible(tile);
  await tester.tap(tile);
  await tester.pumpAndSettle();
}

class _MemoryPhoneWidgetStore implements PhoneWidgetPreferenceStore {
  PhoneWidgetPreferences value = const PhoneWidgetPreferences();
  final writes = <PhoneWidgetPreferences>[];
  int reads = 0;
  Future<void> Function()? beforeRead;
  Future<void> Function(PhoneWidgetPreferences)? beforeWrite;

  @override
  Future<PhoneWidgetPreferences> read() async {
    reads++;
    final captured = value;
    await beforeRead?.call();
    return captured;
  }

  @override
  Future<void> write(PhoneWidgetPreferences next) async {
    writes.add(next);
    await beforeWrite?.call(next);
    value = next;
  }
}

Widget _watchPicker({
  required DashboardSnapshot snapshot,
  required WatchRingPreferences initial,
  required ValueChanged<WatchRingPreferences> onChanged,
}) {
  var preferences = initial;
  return MaterialApp(
    home: Scaffold(
      body: StatefulBuilder(
        builder:
            (context, setState) => WatchfaceScreen(
              snapshot: snapshot,
              ringPreferences: preferences,
              onRefresh: () async {},
              onRingPreferencesChanged: (
                update, {
                String? ringId,
                bool? selected,
              }) async {
                final next = update(preferences);
                if (identical(next, preferences)) return;
                onChanged(next);
                setState(() => preferences = next);
              },
            ),
      ),
    ),
  );
}

/// Synthetic catalogue with all three supported pairs and an optional unknown half.
///
/// [anthropicPlatform] adds a reporting source with known Week spend under a
/// usable cap, so a budget can take a band beside the pairs.
DashboardSnapshot _threePairDashboard({
  double? fableUsed = 90,
  bool anthropicPlatform = false,
}) {
  final source = DashboardSnapshot.fromJsonString(
    File('../../fixtures/snapshots/dashboard_today.json').readAsStringSync(),
  );
  return DashboardSnapshot.fromJson(
    source.toJson()
      ..['accounts'] = [
        for (final (provider, connection, limits) in [
          (
            'claude',
            'anthropic.plan',
            [
              ('claude-five-hour', '5h', 40.0),
              ('claude-seven-day-fable', 'Fable weekly', fableUsed),
            ],
          ),
          (
            'codex',
            'openai.plan',
            [
              ('codex-primary', '5h', 30.0),
              ('spark-primary', 'Spark 5h', 20.0),
            ],
          ),
          (
            'cursor',
            'cursor.plan',
            [
              ('cursor-plan-models', 'Cursor Models', 70.0),
              ('cursor-plan-other', 'Other Models', 20.0),
            ],
          ),
        ])
          {
            ...source.primaryAccount!.toJson(),
            'provider': provider,
            'connection': connection,
            'allowances': [
              for (final (id, label, used) in limits)
                {
                  'id': id,
                  'label': label,
                  'source': 'plan',
                  'usedPercent': used,
                  'status': used == null ? 'unknown' : 'ok',
                },
            ],
          },
        if (anthropicPlatform) _asConnection(source).primaryAccount!.toJson(),
      ],
  );
}

class _MemoryWatchRingStore implements WatchRingPreferenceStore {
  WatchRingPreferences value = const WatchRingPreferences();
  final writes = <WatchRingPreferences>[];
  int reads = 0;
  Future<void> Function()? beforeRead;
  Future<void> Function(WatchRingPreferences)? beforeWrite;

  @override
  Future<WatchRingPreferences> read() async {
    reads++;
    final captured = value;
    await beforeRead?.call();
    return captured;
  }

  @override
  Future<void> write(WatchRingPreferences next) async {
    writes.add(next);
    await beforeWrite?.call(next);
    value = next;
  }
}

class _MemoryAlertThresholdStore implements AlertThresholdPreferenceStore {
  AlertThresholdPreferences value = const AlertThresholdPreferences();
  int reads = 0;
  int writes = 0;
  bool failRead = false;
  bool failNextWrite = false;

  @override
  Future<AlertThresholdPreferences> read() async {
    reads++;
    if (failRead) throw StateError('Storage unavailable');
    return value;
  }

  @override
  Future<void> write(AlertThresholdPreferences next) async {
    writes++;
    if (failNextWrite) {
      failNextWrite = false;
      throw StateError('Storage unavailable');
    }
    value = next;
  }
}

class _MemoryCredentialStore
    implements ProviderCredentialStore, VersionedProviderCredentialStore {
  final _generations = <ProviderConnectionId, int>{};
  Future<void>? pendingWrite;
  Future<void> Function(ProviderConnectionId)? beforeReadLabel;
  bool failLabelWrite = false;
  bool failKeyWrite = false;
  bool failDeleteAfterRetirement = false;
  CredentialVersion version(ProviderConnectionId id) => CredentialVersion({
    'generation': '${_generations[id] ?? 0}',
    'revision': 'revision',
    'epoch': 'epoch',
    'identity': id.storageKey,
  });
  @override
  ConnectionCredentialAccess credentialAccess(ProviderConnectionId id) =>
      _MemoryCredentialAccess(this, id);
  _MemoryCredentialStore([String? openAiAdminKey]) {
    if (openAiAdminKey != null) {
      _secrets[ProviderConnections.openAiPlatform] = openAiAdminKey;
    }
  }

  final _secrets = <ProviderConnectionId, String>{};
  final _labels = <ProviderConnectionId, String>{};

  String? get openAiSecret => _secrets[ProviderConnections.openAiPlatform];

  String? get openAiLabel => _labels[ProviderConnections.openAiPlatform];

  @override
  Future<String?> readSecret(ProviderConnectionId id) async => _secrets[id];

  @override
  Future<void> writeSecret(ProviderConnectionId id, String value) async {
    await pendingWrite;
    if (failKeyWrite) throw StateError('Synthetic write failure');
    _generations[id] = (_generations[id] ?? 0) + 1;
    _secrets[id] = value;
  }

  @override
  Future<void> deleteSecret(
    ProviderConnectionId id, {
    void Function(CredentialVersion)? onRetired,
  }) async {
    _generations[id] = (_generations[id] ?? 0) + 1;
    _secrets.remove(id);
    onRetired?.call(version(id));
    if (failDeleteAfterRetirement)
      throw StateError('Synthetic cleanup failure');
    _labels.remove(id);
  }

  @override
  Future<String?> readLabel(ProviderConnectionId id) async {
    await beforeReadLabel?.call(id);
    return _labels[id];
  }

  @override
  Future<void> writeLabel(ProviderConnectionId id, String? value) async {
    if (failLabelWrite) throw StateError('Synthetic label failure');
    final trimmed = value?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      _labels.remove(id);
      return;
    }
    _labels[id] = trimmed;
  }
}

class _MemoryRefreshIntervalPreferenceStore
    implements RefreshIntervalPreferenceStore {
  RefreshIntervalPreference value = const RefreshIntervalPreference();

  @override
  Future<RefreshIntervalPreference> read() async => value;

  @override
  Future<void> write(RefreshIntervalPreference value) async {
    this.value = value;
  }
}

/// Holds every read until [release].
class _HeldRefreshIntervalStore extends _MemoryRefreshIntervalPreferenceStore {
  final entered = Completer<void>();
  final release = Completer<void>();

  @override
  Future<RefreshIntervalPreference> read() async {
    if (!entered.isCompleted) entered.complete();
    await release.future;
    return super.read();
  }
}

class _ManualProviderSyncScheduler implements ProviderSyncScheduler {
  final _ticks = StreamController<void>.broadcast();

  Duration? scheduledInterval;

  @override
  Stream<void> get ticks => _ticks.stream;

  @override
  Future<void> schedule(Duration interval) async {
    scheduledInterval = interval;
  }

  @override
  Future<void> cancel() async {}

  void tick() => _ticks.add(null);

  Future<void> dispose() => _ticks.close();
}

class _PublicationRepository extends DashboardRepository {
  _PublicationRepository(this.snapshot);
  DashboardSnapshot snapshot;
  int loads = 0;
  bool failLoad = false;
  bool failPolling = false;
  final cacheOnlyLoads = <bool>[];
  Future<DashboardSnapshot>? response;
  bool current = true;

  /// A report that has lost ownership while others stay current.
  DashboardSnapshot? retired;

  /// The automatic poll context each provider-capable load ran under.
  final livePolls = <AutomaticPollContext?>[];

  /// A native automatic dispatch an automatic load reports.
  DateTime? dispatchedAt;

  /// Further native dispatches by connection, with the claiming credential.
  final dispatches = <String, ({DateTime at, CredentialVersion version})>{};

  /// Native observation order the next load's platform claim reports.
  int? dispatchSample;

  /// Credential generations that a removal or replacement retired.
  final retiredGenerations = <String>{};

  static final _dispatchCredential = CredentialVersion({
    'generation': 'platform-1',
    'epoch': '1',
  });

  /// Validations of current reports that work elsewhere retires first.
  int staleValidations = 0;
  bool delayNextValidation = false;
  bool validationStarted = false;
  final validationEntered = Completer<void>();
  final validation = Completer<bool>();

  /// Runs as each snapshot validation starts, before [delayNextValidation].
  void Function()? beforeValidation;
  @override
  Future<DashboardSnapshot> load() async {
    loads++;
    final cacheOnly = DataModeOperation.current?.cacheOnly ?? false;
    cacheOnlyLoads.add(cacheOnly);
    if (!cacheOnly) livePolls.add(AutomaticPollContext.current);
    final poll = AutomaticPollContext.current;
    for (final MapEntry(key: connection, value: (:at, :version))
        in {
          if (dispatchedAt case final at?)
            'anthropic.platform': (at: at, version: _dispatchCredential),
          ...dispatches,
        }.entries) {
      poll?.automaticAt[connection] = at;
      poll?.admittedVersions[connection] = version;
    }
    if (dispatchSample case final sample? when dispatchedAt != null) {
      poll?.samples['anthropic.platform'] = sample;
    }
    if (failLoad || (failPolling && !cacheOnly))
      throw const DashboardLoadException();
    if (response != null) return response!;
    return snapshot;
  }

  /// Whether a failed load stays current; a sibling retirement rejects it.
  bool failureCurrent = true;

  // The failed request can be current after its previous data loses ownership.
  @override
  Future<bool> isFailureCurrent(DashboardLoadException failure) async =>
      failureCurrent;

  @override
  Future<bool> ownsAutomaticCadence(
    String connection,
    CredentialVersion version,
  ) async => !retiredGenerations.contains(version.generation);

  @override
  Future<bool> isSnapshotCurrent(DashboardSnapshot snapshot) async {
    beforeValidation?.call();
    if (snapshot.connectionVersions.values.any(
      (values) => retiredGenerations.contains(values['generation']),
    )) {
      return false;
    }
    if (delayNextValidation) {
      delayNextValidation = false;
      validationStarted = true;
      if (!validationEntered.isCompleted) validationEntered.complete();
      return validation.future;
    }
    if (staleValidations > 0 && !identical(snapshot, retired)) {
      staleValidations--;
      return false;
    }
    return current && !identical(snapshot, retired);
  }
}

class _DelayedAlertThresholdStore implements AlertThresholdPreferenceStore {
  final release = Completer<void>();
  bool started = false;
  AlertThresholdPreferences value = const AlertThresholdPreferences();
  @override
  Future<AlertThresholdPreferences> read() async => value;
  @override
  Future<void> write(AlertThresholdPreferences next) async {
    started = true;
    await release.future;
    value = next;
  }
}

MergingConnectionRepository _reportingRepository(
  _MemoryCredentialStore store,
  Future<String> Function(String) fetch, {
  ProviderConnectionId connection = ProviderConnections.anthropicPlatform,
  DashboardRepository fallback = const NoProvidersDashboardRepository(),
}) => MergingConnectionRepository(
  connection: connection,
  credentialStore: store,
  loadCredentialReport: (key, _) => fetch(key),
  normalizeReport: (value) => value,
  fallback: fallback,
  logger: const NullProviderSyncLogger(),
  mapError: (error) => mapReportingError(error, const NullProviderSyncLogger()),
);

final class _MemoryCredentialAccess implements ConnectionCredentialAccess {
  @override
  Future<void> observeLifecycle(
    void Function(String, CredentialVersion?) observer,
  ) async {
    final value = await store.readSecret(id);
    observer(value == null ? 'deleted' : 'active', store.version(id));
  }

  @override
  Future<void> admitAutomatic(CredentialVersion expected) async {}
  const _MemoryCredentialAccess(this.store, this.id);
  final _MemoryCredentialStore store;
  final ProviderConnectionId id;
  @override
  Future<VersionedCredential<String>?> read() async {
    final value = await store.readSecret(id);
    return value == null ? null : VersionedCredential(value, store.version(id));
  }

  @override
  Future<bool> isCurrent(CredentialVersion expected) async =>
      await store.readSecret(id) != null &&
      expected.sameCache(store.version(id));
  @override
  Future<R> serializeFetch<R>(Future<R> Function() operation) => operation();
}

final class _OutcomeFailureRepository extends DashboardRepository {
  const _OutcomeFailureRepository(this.outcomes);
  final List<ConnectionReportingOutcome> outcomes;
  @override
  Future<DashboardSnapshot> load() async =>
      throw DashboardLoadException.withOutcomes(
        issue: DashboardSyncIssue.authentication,
        reportingOutcomes: outcomes,
      );
}

final class _RejectionNotices implements ConnectionRejectionNoticeStore {
  _RejectionNotices(ConnectionRejectionNotice event) : _event = event;
  _RejectionNotices.empty();
  ConnectionRejectionNotice? _event;
  ConnectionRejectionNotice get event => _event!;
  bool failDismiss = false;
  Future<List<ConnectionRejectionNotice>>? nextRead;
  @override
  Future<List<ConnectionRejectionNotice>> read() {
    final pending = nextRead;
    nextRead = null;
    return pending ?? Future.value([if (_event case final event?) event]);
  }

  @override
  Future<bool> dismiss(ConnectionRejectionNotice notice) async {
    if (failDismiss) throw StateError('Synthetic storage failure');
    if (notice.eventId != event.eventId) return false;
    _event = ConnectionRejectionNotice(
      connection: event.connection,
      eventId: event.eventId,
      dismissed: true,
    );
    return true;
  }
}

final class _PlanCodexTransport implements CodexHttpTransport {
  @override
  Future<CodexHttpResponse> send(
    String method,
    Uri uri, {
    required Map<String, String> headers,
    String? body,
  }) async => CodexHttpResponse(
    statusCode: 200,
    body: jsonEncode(
      uri.path.endsWith('/profiles/me')
          ? {
            'stats': {'daily_usage_buckets': <Object>[]},
          }
          : {
            'plan_type': 'plus',
            'rate_limit': {
              'primary_window': {
                'used_percent': 20,
                'limit_window_seconds': 18000,
                'reset_at': 1795006800,
              },
            },
            'credits': {
              'has_credits': false,
              'unlimited': false,
              'balance': '0',
            },
          },
    ),
  );
}

final class _RecordingClaudeTransport implements ClaudeHttpTransport {
  const _RecordingClaudeTransport(this.requests);

  final List<Uri> requests;

  @override
  Future<ClaudeHttpResponse> send(
    String method,
    Uri uri, {
    required Map<String, String> headers,
    String? body,
    Duration? timeout,
  }) async {
    requests.add(uri);
    return const ClaudeHttpResponse(statusCode: 503, body: '{}');
  }
}

final class _OpenRouterPollTransport extends Fake
    implements ProviderStreamingHttpTransport {
  _OpenRouterPollTransport(this.respond);

  final Future<ProviderStreamResponse> Function(Uri) respond;

  @override
  Future<ProviderStreamRequest> openGet(Uri uri) async => (
    send: (_) => respond(uri),
    abort: () {},
  );
}

final class _PlanReportingTransport implements ProviderHttpTransport {
  @override
  Future<ProviderHttpResponse> get(
    Uri uri, {
    required Map<String, String> headers,
  }) async {
    final now = DateTime.utc(2026, 11, 17, 12);
    final response =
        uri.path == '/api/usage-summary'
            ? {
              'billingCycleStart':
                  now.subtract(const Duration(days: 1)).toIso8601String(),
              'billingCycleEnd':
                  now.add(const Duration(days: 29)).toIso8601String(),
              'membershipType': 'pro',
              'isUnlimited': false,
              'individualUsage': {
                'plan': {
                  'enabled': true,
                  'used': 20,
                  'limit': 100,
                  'remaining': 80,
                  'totalPercentUsed': 20,
                },
              },
            }
            : {'object': 'page', 'has_more': false, 'data': <Object>[]};
    return ProviderHttpResponse(
      statusCode: 200,
      headers: const {},
      body: jsonEncode(response),
    );
  }

  @override
  Future<ProviderHttpResponse> post(
    Uri uri, {
    required Map<String, String> headers,
    String? body,
  }) async => throw StateError('Unexpected synthetic reporting request.');
}
